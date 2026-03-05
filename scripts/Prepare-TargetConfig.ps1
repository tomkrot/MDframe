<#
.SYNOPSIS
    Prepares an exported M365DSC configuration for deployment to a target tenant.

.DESCRIPTION
    Takes a source-tenant exported PS1 configuration and rewrites credential
    and domain references for the target tenant. Uses PowerShell AST to parse
    the configuration, ensuring replacements only occur within string literal
    values in DSC property assignments — never in comments, variable names, or
    code structure.

    All credentials are accepted as script parameters (sourced from pipeline
    environment variables at runtime). No credentials are written to disk.

    Operations performed:
    - AST-targeted replacement of TenantId, ApplicationId, CertificateThumbprint
    - AST-targeted domain rewriting within string literals only
    - DSC resource block exclusion for tenant-specific resources
    - Deployment metadata header injection

.PARAMETER SourceConfigPath
    Path to the exported PS1 file from the source tenant.

.PARAMETER OutputPath
    Path to write the deployment-ready PS1 file.

.PARAMETER SourceTenantId
    Tenant ID GUID from the source export.

.PARAMETER TargetTenantId
    Tenant ID GUID for the target tenant.

.PARAMETER SourceApplicationId
    Application (Client) ID from the source export.

.PARAMETER TargetApplicationId
    Application (Client) ID for the target tenant.

.PARAMETER SourceCertificateThumbprint
    Certificate thumbprint from the source export.

.PARAMETER TargetCertificateThumbprint
    Certificate thumbprint for the target tenant.

.PARAMETER SourceDomain
    Primary onmicrosoft.com domain of the source tenant.

.PARAMETER TargetDomain
    Primary onmicrosoft.com domain of the target tenant.

.PARAMETER DomainMappingsJson
    JSON string mapping additional source domains to target domains.
    Example: '{"contoso.com":"fabrikam.com","mail.contoso.com":"mail.fabrikam.com"}'

.PARAMETER ExcludeResources
    Additional resource types to exclude from deployment.

.PARAMETER ExcludeFromDeploymentJson
    JSON array of resource types to exclude.
    Example: '["AADGroup","EXOSharedMailbox"]'

.PARAMETER WhatIf
    Show what changes would be made without writing the file.

.EXAMPLE
    # Pipeline usage — credentials come from environment variables, never touch disk
    .\Prepare-TargetConfig.ps1 `
        -SourceConfigPath "./artifacts/M365Config-Set1.ps1" `
        -OutputPath "./deploy/M365Config-Set1-Target.ps1" `
        -SourceTenantId $env:SOURCE_TENANT_ID `
        -TargetTenantId $env:TARGET_TENANT_ID `
        -SourceApplicationId $env:SOURCE_APP_ID `
        -TargetApplicationId $env:TARGET_APP_ID `
        -SourceCertificateThumbprint $env:SOURCE_CERT_THUMB `
        -TargetCertificateThumbprint $env:TARGET_CERT_THUMB `
        -SourceDomain "source.onmicrosoft.com" `
        -TargetDomain "target.onmicrosoft.com"
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [string]$SourceConfigPath,

    [Parameter(Mandatory)]
    [string]$OutputPath,

    # --- Credentials as parameters (never written to disk) ----------------
    [Parameter(Mandatory)]
    [string]$SourceTenantId,

    [Parameter(Mandatory)]
    [string]$TargetTenantId,

    [Parameter(Mandatory)]
    [string]$SourceApplicationId,

    [Parameter(Mandatory)]
    [string]$TargetApplicationId,

    [Parameter()]
    [string]$SourceCertificateThumbprint,

    [Parameter()]
    [string]$TargetCertificateThumbprint,

    [Parameter()]
    [string]$SourceDomain,

    [Parameter()]
    [string]$TargetDomain,

    [Parameter()]
    [string]$DomainMappingsJson = '{}',

    [Parameter()]
    [string[]]$ExcludeResources = @(),

    [Parameter()]
    [string]$ExcludeFromDeploymentJson = '[]'
)

$ErrorActionPreference = 'Stop'

Write-Host "========================================" -ForegroundColor Cyan
Write-Host "Prepare Configuration for Target Tenant" -ForegroundColor Cyan
Write-Host "  (AST-based rewriting)"                 -ForegroundColor DarkCyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "Target Tenant:  $TargetTenantId"    -ForegroundColor Gray
Write-Host "Target App ID:  $TargetApplicationId" -ForegroundColor Gray
Write-Host ""

# --------------------------------------------------------------------------
#  Parse domain mappings and exclusion lists from JSON
# --------------------------------------------------------------------------
$domainMappings = @{}
if ($DomainMappingsJson -and $DomainMappingsJson -ne '{}') {
    try {
        $parsed = $DomainMappingsJson | ConvertFrom-Json
        foreach ($prop in $parsed.PSObject.Properties) {
            $domainMappings[$prop.Name] = $prop.Value
        }
    } catch {
        Write-Host "##vso[task.logissue type=warning;]Failed to parse DomainMappingsJson: $($_.Exception.Message)"
    }
}

$additionalExclusions = @()
if ($ExcludeFromDeploymentJson -and $ExcludeFromDeploymentJson -ne '[]') {
    try {
        $additionalExclusions = $ExcludeFromDeploymentJson | ConvertFrom-Json
    } catch {
        Write-Host "##vso[task.logissue type=warning;]Failed to parse ExcludeFromDeploymentJson: $($_.Exception.Message)"
    }
}

# --------------------------------------------------------------------------
#  Load and parse source configuration with AST
# --------------------------------------------------------------------------
if (-not (Test-Path $SourceConfigPath)) {
    throw "Source configuration not found: $SourceConfigPath"
}

$sourceContent = Get-Content $SourceConfigPath -Raw
$originalLength = $sourceContent.Length
Write-Host "Source file: $SourceConfigPath ($([math]::Round($originalLength / 1KB, 2)) KB)" -ForegroundColor Gray

# Parse AST
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseInput(
    $sourceContent, [ref]$tokens, [ref]$parseErrors
)

if ($parseErrors.Count -gt 0) {
    Write-Host "##vso[task.logissue type=warning;]AST parse warnings: $($parseErrors.Count)"
    foreach ($pe in $parseErrors | Select-Object -First 5) {
        Write-Host "  Warning: $($pe.Message)" -ForegroundColor Yellow
    }
}

# --------------------------------------------------------------------------
#  Build replacement map from AST string literals
# --------------------------------------------------------------------------
# Find all StringConstantExpressionAst nodes — these are every string literal
# in the file. We only modify values WITHIN these nodes.
$stringNodes = $ast.FindAll(
    { param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] },
    $true
)
Write-Host "AST: found $($stringNodes.Count) string literal nodes" -ForegroundColor Gray

# Build the source -> target value map
$valueMap = [ordered]@{}

if ($SourceTenantId -and $TargetTenantId -and $SourceTenantId -ne $TargetTenantId) {
    $valueMap[$SourceTenantId] = @{ Target = $TargetTenantId; Label = 'TenantId' }
}
if ($SourceApplicationId -and $TargetApplicationId -and $SourceApplicationId -ne $TargetApplicationId) {
    $valueMap[$SourceApplicationId] = @{ Target = $TargetApplicationId; Label = 'ApplicationId' }
}
if ($SourceCertificateThumbprint -and $TargetCertificateThumbprint -and $SourceCertificateThumbprint -ne $TargetCertificateThumbprint) {
    $valueMap[$SourceCertificateThumbprint] = @{ Target = $TargetCertificateThumbprint; Label = 'CertificateThumbprint' }
}

# Domain map: primary + custom mappings
$allDomainMappings = [ordered]@{}
if ($SourceDomain -and $TargetDomain -and $SourceDomain -ne $TargetDomain) {
    $allDomainMappings[$SourceDomain] = $TargetDomain
}
foreach ($k in $domainMappings.Keys) {
    $allDomainMappings[$k] = $domainMappings[$k]
}

# --------------------------------------------------------------------------
#  AST-targeted replacement
# --------------------------------------------------------------------------
# Strategy: collect all replacements as (offset, length, newText) tuples,
# then apply from end-to-start to preserve character positions.

$replacements = [System.Collections.ArrayList]::new()
$changes      = [System.Collections.ArrayList]::new()
$changeCounts = @{}

foreach ($node in $stringNodes) {
    $nodeText  = $node.Value        # The string content (without quotes)
    $extent    = $node.Extent
    $startCol  = $extent.StartOffset
    $endCol    = $extent.EndOffset

    # Full text in source (including quotes)
    $fullText = $sourceContent.Substring($startCol, $endCol - $startCol)

    $newFullText = $fullText
    $modified    = $false

    # --- Credential value replacements (exact match within string) ---
    foreach ($sourceVal in $valueMap.Keys) {
        if ($nodeText -ceq $sourceVal) {
            # Exact match: the entire string literal IS the source value
            $targetVal   = $valueMap[$sourceVal].Target
            $label       = $valueMap[$sourceVal].Label
            $newFullText = $newFullText -creplace [regex]::Escape($sourceVal), $targetVal
            $modified    = $true

            if (-not $changeCounts[$label]) { $changeCounts[$label] = 0 }
            $changeCounts[$label]++
        } elseif ($nodeText.Contains($sourceVal)) {
            # Substring match: source value embedded in a longer string
            # (e.g., a URL containing the tenant ID)
            $targetVal   = $valueMap[$sourceVal].Target
            $label       = $valueMap[$sourceVal].Label
            $newFullText = $newFullText -creplace [regex]::Escape($sourceVal), $targetVal
            $modified    = $true

            $embLabel = "${label} (embedded)"
            if (-not $changeCounts[$embLabel]) { $changeCounts[$embLabel] = 0 }
            $changeCounts[$embLabel]++
        }
    }

    # --- Domain replacements (substring within string literals) ---
    foreach ($srcDomain in $allDomainMappings.Keys) {
        if ($nodeText.Contains($srcDomain)) {
            $tgtDomain   = $allDomainMappings[$srcDomain]
            $newFullText = $newFullText -creplace [regex]::Escape($srcDomain), $tgtDomain
            $modified    = $true

            $dLabel = "Domain: $srcDomain -> $tgtDomain"
            if (-not $changeCounts[$dLabel]) { $changeCounts[$dLabel] = 0 }
            $changeCounts[$dLabel]++
        }
    }

    if ($modified) {
        [void]$replacements.Add(@{
            Start   = $startCol
            End     = $endCol
            OldText = $fullText
            NewText = $newFullText
        })
    }
}

# Sort replacements from end-to-start (preserve offsets during apply)
$sorted = $replacements | Sort-Object { $_.Start } -Descending

Write-Host ""
Write-Host "AST replacements: $($sorted.Count) string literal(s) modified" -ForegroundColor Green

foreach ($label in $changeCounts.Keys) {
    $ct = $changeCounts[$label]
    [void]$changes.Add("$label`: $ct occurrence(s)")
    Write-Host "  $label`: $ct occurrence(s)" -ForegroundColor Green
}

# Apply replacements to the source content
$modified = $sourceContent
foreach ($r in $sorted) {
    $before = $modified.Substring(0, $r.Start)
    $after  = $modified.Substring($r.End)
    $modified = $before + $r.NewText + $after
}

# --------------------------------------------------------------------------
#  Exclude resource blocks
# --------------------------------------------------------------------------
$allExclusions = @()
if ($additionalExclusions.Count -gt 0) { $allExclusions += $additionalExclusions }
if ($ExcludeResources.Count -gt 0)     { $allExclusions += $ExcludeResources }

# Resources that should never be deployed to a different tenant
$neverDeploy = @(
    'AADServicePrincipal'          # Tenant-specific app registrations
    'AADApplication'               # App registrations are tenant-bound
    'AADTokenLifetimePolicy'       # Often linked to specific apps
    'O365OrgCustomizationSetting'  # Triggers org customization, may already be enabled
)
$allExclusions += $neverDeploy
$allExclusions = $allExclusions | Select-Object -Unique

if ($allExclusions.Count -gt 0) {
    Write-Host ""
    Write-Host "Excluding resources from deployment:" -ForegroundColor Yellow

    foreach ($res in $allExclusions) {
        # Remove entire DSC resource blocks: ResourceType "InstanceName" { ... }
        $pattern = "(?ms)^\s*$res\s+[`"'].*?^\s*\}"
        $blockMatches = [regex]::Matches($modified, $pattern, [System.Text.RegularExpressions.RegexOptions]::Multiline)
        if ($blockMatches.Count -gt 0) {
            $modified = [regex]::Replace(
                $modified, $pattern,
                "# EXCLUDED: $res (removed for target tenant deployment)",
                [System.Text.RegularExpressions.RegexOptions]::Multiline
            )
            [void]$changes.Add("Excluded: $res ($($blockMatches.Count) instance(s))")
            Write-Host "  Excluded: $res ($($blockMatches.Count) instance(s))" -ForegroundColor DarkYellow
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
# Target Tenant:  $TargetTenantId
# Target App ID:  $TargetApplicationId
# Rewrite Method: PowerShell AST (string literal targeting)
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

    # Write preparation metadata (no credentials — only labels and counts)
    $metaFile = [IO.Path]::ChangeExtension($OutputPath, '.preparation.json')
    @{
        PreparedAt       = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss UTC')
        SourceFile       = $SourceConfigPath
        OutputFile       = $OutputPath
        RewriteMethod    = 'AST'
        ASTStringNodes   = $stringNodes.Count
        ASTReplacements  = $sorted.Count
        ChangesSummary   = @($changes)
        Exclusions       = @($allExclusions)
    } | ConvertTo-Json -Depth 5 | Out-File $metaFile -Encoding UTF8
    Write-Host "Metadata:   $metaFile" -ForegroundColor Gray
}
