<#
.SYNOPSIS
    Prepares an exported M365DSC configuration for deployment to a target tenant.

.DESCRIPTION
    Takes a source-tenant exported PS1 configuration and rewrites all credential
    and tenant-specific references to target tenant values. Produces a
    deployment-ready PS1 that can be compiled and applied to the target.

    Operations performed:
    - Replaces source TenantId with target TenantId
    - Replaces source ApplicationId with target ApplicationId
    - Replaces source CertificateThumbprint with target CertificateThumbprint
    - Optionally replaces ApplicationSecret
    - Removes or rewrites domain-specific values (e.g., source onmicrosoft.com)
    - Filters out excluded resource types
    - Injects deployment metadata header

.PARAMETER SourceConfigPath
    Path to the exported PS1 file from the source tenant.

.PARAMETER OutputPath
    Path to write the deployment-ready PS1 file.

.PARAMETER DeploySettingsPath
    Path to the DeploySettings.psd1 file with target tenant credentials.

.PARAMETER ExcludeResources
    Additional resource types to exclude from deployment.

.PARAMETER WhatIf
    Show what changes would be made without writing the file.

.EXAMPLE
    .\Prepare-TargetConfig.ps1 `
        -SourceConfigPath "./artifacts/M365Config-Set1.ps1" `
        -OutputPath "./deploy/M365Config-Set1-Target.ps1" `
        -DeploySettingsPath "./config/DeploySettings.psd1"
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [string]$SourceConfigPath,

    [Parameter(Mandatory)]
    [string]$OutputPath,

    [Parameter(Mandatory)]
    [string]$DeploySettingsPath,

    [Parameter()]
    [string[]]$ExcludeResources = @()
)

$ErrorActionPreference = 'Stop'

Write-Host "========================================" -ForegroundColor Cyan
Write-Host "Prepare Configuration for Target Tenant" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""

# --------------------------------------------------------------------------
#  Load deploy settings
# --------------------------------------------------------------------------
if (-not (Test-Path $DeploySettingsPath)) {
    throw "Deploy settings not found: $DeploySettingsPath"
}
$deploy = Import-PowerShellDataFile -Path $DeploySettingsPath

# Validate required fields
$required = @('TargetTenantId', 'TargetApplicationId')
foreach ($field in $required) {
    if (-not $deploy[$field]) {
        throw "Missing required field '$field' in $DeploySettingsPath"
    }
}

Write-Host "Target Tenant:  $($deploy.TargetTenantId)" -ForegroundColor Gray
Write-Host "Target App ID:  $($deploy.TargetApplicationId)" -ForegroundColor Gray
Write-Host ""

# --------------------------------------------------------------------------
#  Load source configuration
# --------------------------------------------------------------------------
if (-not (Test-Path $SourceConfigPath)) {
    throw "Source configuration not found: $SourceConfigPath"
}
$sourceContent = Get-Content $SourceConfigPath -Raw
$originalLength = $sourceContent.Length

Write-Host "Source file: $SourceConfigPath ($([math]::Round($originalLength / 1KB, 2)) KB)" -ForegroundColor Gray

# --------------------------------------------------------------------------
#  Extract source tenant references for replacement
# --------------------------------------------------------------------------
$sourceTenantId    = $deploy.SourceTenantId
$sourceAppId       = $deploy.SourceApplicationId
$sourceCertThumb   = $deploy.SourceCertificateThumbprint
$sourceDomain      = $deploy.SourceDomain    # e.g., "contoso.onmicrosoft.com"

$targetTenantId    = $deploy.TargetTenantId
$targetAppId       = $deploy.TargetApplicationId
$targetCertThumb   = $deploy.TargetCertificateThumbprint
$targetSecret      = $deploy.TargetApplicationSecret
$targetDomain      = $deploy.TargetDomain    # e.g., "fabrikam.onmicrosoft.com"

$modified = $sourceContent
$changes  = [System.Collections.ArrayList]::new()

# --------------------------------------------------------------------------
#  Credential substitution
# --------------------------------------------------------------------------
if ($sourceTenantId -and $targetTenantId) {
    $count = ([regex]::Matches($modified, [regex]::Escape($sourceTenantId))).Count
    if ($count -gt 0) {
        $modified = $modified -replace [regex]::Escape($sourceTenantId), $targetTenantId
        [void]$changes.Add("TenantId: replaced $count occurrence(s)")
        Write-Host "  Replaced TenantId ($count occurrences)" -ForegroundColor Green
    }
}

if ($sourceAppId -and $targetAppId) {
    $count = ([regex]::Matches($modified, [regex]::Escape($sourceAppId))).Count
    if ($count -gt 0) {
        $modified = $modified -replace [regex]::Escape($sourceAppId), $targetAppId
        [void]$changes.Add("ApplicationId: replaced $count occurrence(s)")
        Write-Host "  Replaced ApplicationId ($count occurrences)" -ForegroundColor Green
    }
}

if ($sourceCertThumb -and $targetCertThumb) {
    $count = ([regex]::Matches($modified, [regex]::Escape($sourceCertThumb))).Count
    if ($count -gt 0) {
        $modified = $modified -replace [regex]::Escape($sourceCertThumb), $targetCertThumb
        [void]$changes.Add("CertificateThumbprint: replaced $count occurrence(s)")
        Write-Host "  Replaced CertificateThumbprint ($count occurrences)" -ForegroundColor Green
    }
}

# --------------------------------------------------------------------------
#  Domain substitution (onmicrosoft.com)
# --------------------------------------------------------------------------
if ($sourceDomain -and $targetDomain) {
    $count = ([regex]::Matches($modified, [regex]::Escape($sourceDomain))).Count
    if ($count -gt 0) {
        $modified = $modified -replace [regex]::Escape($sourceDomain), $targetDomain
        [void]$changes.Add("Domain: replaced '$sourceDomain' -> '$targetDomain' ($count occurrences)")
        Write-Host "  Replaced domain: $sourceDomain -> $targetDomain ($count occurrences)" -ForegroundColor Green
    }
}

# Also handle custom domains if specified
if ($deploy.DomainMappings) {
    foreach ($mapping in $deploy.DomainMappings.GetEnumerator()) {
        $count = ([regex]::Matches($modified, [regex]::Escape($mapping.Key))).Count
        if ($count -gt 0) {
            $modified = $modified -replace [regex]::Escape($mapping.Key), $mapping.Value
            [void]$changes.Add("Domain mapping: '$($mapping.Key)' -> '$($mapping.Value)' ($count)")
            Write-Host "  Replaced domain: $($mapping.Key) -> $($mapping.Value) ($count occurrences)" -ForegroundColor Green
        }
    }
}

# --------------------------------------------------------------------------
#  Exclude resource blocks
# --------------------------------------------------------------------------
$allExclusions = @()
if ($deploy.ExcludeFromDeployment) { $allExclusions += $deploy.ExcludeFromDeployment }
if ($ExcludeResources.Count -gt 0) { $allExclusions += $ExcludeResources }

# Resources that should never be deployed to a different tenant
$neverDeploy = @(
    'AADServicePrincipal'       # Tenant-specific app registrations
    'AADApplication'            # App registrations are tenant-bound
    'AADTokenLifetimePolicy'    # Often linked to specific apps
    'O365OrgCustomizationSetting'  # Triggers org customization, may already be enabled
)
$allExclusions += $neverDeploy
$allExclusions = $allExclusions | Select-Object -Unique

if ($allExclusions.Count -gt 0) {
    Write-Host ""
    Write-Host "Excluding resources from deployment:" -ForegroundColor Yellow

    foreach ($res in $allExclusions) {
        # Remove entire resource blocks: lines from the resource type declaration to its closing brace
        # M365DSC exports resources as: ResourceType "InstanceName" { ... }
        $pattern = "(?ms)^\s*$res\s+[`"'].*?^\s*\}"
        $matches = [regex]::Matches($modified, $pattern, [System.Text.RegularExpressions.RegexOptions]::Multiline)
        if ($matches.Count -gt 0) {
            $modified = [regex]::Replace($modified, $pattern, "# EXCLUDED: $res (removed for target tenant deployment)", [System.Text.RegularExpressions.RegexOptions]::Multiline)
            [void]$changes.Add("Excluded: $res ($($matches.Count) instance(s))")
            Write-Host "  Excluded: $res ($($matches.Count) instance(s))" -ForegroundColor DarkYellow
        }
    }
}

# --------------------------------------------------------------------------
#  Inject deployment metadata header
# --------------------------------------------------------------------------
$header = @"
# ============================================================================
# DEPLOYMENT-READY CONFIGURATION
# ============================================================================
# Prepared:       $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss UTC')
# Source:          $SourceConfigPath
# Target Tenant:  $targetTenantId
# Target App ID:  $targetAppId
# Changes Applied: $($changes.Count)
# Exclusions:     $($allExclusions.Count) resource type(s)
#
# WARNING: Review this file before applying to the target tenant.
#          Domain-specific settings, user references, and group memberships
#          may need manual adjustment.
# ============================================================================

"@

$modified = $header + $modified

# --------------------------------------------------------------------------
#  Write output
# --------------------------------------------------------------------------
if ($PSCmdlet.ShouldProcess($OutputPath, "Write deployment-ready configuration")) {
    $outputDir = Split-Path $OutputPath -Parent
    if ($outputDir -and -not (Test-Path $outputDir)) {
        New-Item -ItemType Directory -Path $outputDir -Force | Out-Null
    }

    $modified | Out-File $OutputPath -Encoding UTF8
    $newLength = (Get-Item $OutputPath).Length

    Write-Host ""
    Write-Host "========================================" -ForegroundColor Cyan
    Write-Host "Preparation Complete"                    -ForegroundColor Cyan
    Write-Host "========================================" -ForegroundColor Cyan
    Write-Host "Output:     $OutputPath" -ForegroundColor Green
    Write-Host "Size:       $([math]::Round($newLength / 1KB, 2)) KB"
    Write-Host "Changes:    $($changes.Count)"
    Write-Host "Exclusions: $($allExclusions.Count) resource type(s)"

    # Write preparation metadata
    $metaFile = [IO.Path]::ChangeExtension($OutputPath, '.preparation.json')
    @{
        PreparedAt     = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss UTC')
        SourceFile     = $SourceConfigPath
        OutputFile     = $OutputPath
        TargetTenantId = $targetTenantId
        TargetAppId    = $targetAppId
        Changes        = @($changes)
        Exclusions     = @($allExclusions)
    } | ConvertTo-Json -Depth 5 | Out-File $metaFile -Encoding UTF8
    Write-Host "Metadata:   $metaFile" -ForegroundColor Gray
}
