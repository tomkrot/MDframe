<#
.SYNOPSIS
    Deploys an M365DSC configuration to a target tenant.

.DESCRIPTION
    Takes a deployment-ready PS1 configuration (prepared by Prepare-TargetConfig.ps1)
    and applies it to the target tenant. Supports three modes:

    - Plan:   Compiles to MOF, runs Test-DscConfiguration to show what would change.
              No changes are made. Produces a drift report.
    - Apply:  Compiles to MOF, runs Start-DscConfiguration to push changes.
    - Verify: After Apply, re-runs Test-DscConfiguration to confirm compliance.

    The script tracks per-resource deployment results and produces a summary JSON.

.PARAMETER ConfigPath
    Path to the deployment-ready PS1 configuration file.

.PARAMETER Mode
    Deployment mode: Plan (dry run), Apply (push changes), or Verify (post-apply check).

.PARAMETER OutputPath
    Path to store deployment logs, MOF files, and reports.

.PARAMETER ApplicationId
    Target tenant Azure AD Application (Client) ID.

.PARAMETER TenantId
    Target tenant Azure AD Tenant ID.

.PARAMETER CertificateThumbprint
    Certificate thumbprint for target tenant authentication.

.PARAMETER ApplicationSecret
    Application secret for target tenant authentication.

.PARAMETER ManagedIdentity
    Use Managed Identity for target tenant authentication.

.PARAMETER MaxWaitMinutes
    Maximum time to wait for DSC configuration to apply. Default: 60.

.PARAMETER Force
    Skip confirmation prompt in Apply mode.

.EXAMPLE
    # Plan (dry run)
    .\Deploy-M365Config.ps1 -ConfigPath "./deploy/config.ps1" -Mode Plan `
        -ApplicationId "xxx" -TenantId "xxx" -CertificateThumbprint "xxx"

    # Apply (push)
    .\Deploy-M365Config.ps1 -ConfigPath "./deploy/config.ps1" -Mode Apply `
        -ApplicationId "xxx" -TenantId "xxx" -CertificateThumbprint "xxx" -Force
#>

[CmdletBinding(DefaultParameterSetName = 'Certificate')]
param(
    [Parameter(Mandatory)]
    [string]$ConfigPath,

    [Parameter(Mandatory)]
    [ValidateSet('Plan', 'Apply', 'Verify')]
    [string]$Mode,

    [Parameter()]
    [string]$OutputPath = './deploy-output',

    [Parameter(Mandatory)]
    [string]$ApplicationId,

    [Parameter(Mandatory)]
    [string]$TenantId,

    [Parameter(Mandatory, ParameterSetName = 'Certificate')]
    [string]$CertificateThumbprint,

    [Parameter(Mandatory, ParameterSetName = 'Secret')]
    [string]$ApplicationSecret,

    [Parameter(Mandatory, ParameterSetName = 'ManagedIdentity')]
    [switch]$ManagedIdentity,

    [Parameter()]
    [int]$MaxWaitMinutes = 60,

    [Parameter()]
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$deployStart = Get-Date

# --------------------------------------------------------------------------
#  Banner
# --------------------------------------------------------------------------
$modeColor = switch ($Mode) {
    'Plan'   { 'Yellow' }
    'Apply'  { 'Red' }
    'Verify' { 'Cyan' }
}

Write-Host ""
Write-Host "========================================" -ForegroundColor $modeColor
Write-Host "M365DSC Deployment - $Mode Mode"         -ForegroundColor $modeColor
Write-Host "========================================" -ForegroundColor $modeColor
Write-Host "Config:    $ConfigPath"      -ForegroundColor Gray
Write-Host "Tenant:    $TenantId"        -ForegroundColor Gray
Write-Host "App ID:    $ApplicationId"   -ForegroundColor Gray
Write-Host "Output:    $OutputPath"      -ForegroundColor Gray
Write-Host "Max Wait:  $MaxWaitMinutes min" -ForegroundColor Gray
Write-Host ""

if ($Mode -eq 'Apply' -and -not $Force) {
    Write-Host "##vso[task.logissue type=warning;]APPLY mode will push configuration changes to tenant $TenantId"
    Write-Host "WARNING: This will modify the target tenant configuration!" -ForegroundColor Red
    Write-Host "Press Enter to continue or Ctrl+C to abort..." -ForegroundColor Yellow
    Read-Host
}

# --------------------------------------------------------------------------
#  Setup
# --------------------------------------------------------------------------
$env:PSModulePath = [Environment]::GetEnvironmentVariable("PSModulePath","Machine") + ";" +
                    [Environment]::GetEnvironmentVariable("PSModulePath","User")
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

foreach ($d in @($OutputPath, "$OutputPath/logs", "$OutputPath/MOF")) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

$logFile      = Join-Path $OutputPath "logs/deploy_${Mode}.log"
$summaryFile  = Join-Path $OutputPath "logs/deploy_${Mode}_summary.json"
$driftFile    = Join-Path $OutputPath "logs/drift_report.json"

Start-Transcript -Path $logFile -Append

$results = @{
    Mode          = $Mode
    StartTime     = $deployStart.ToString("yyyy-MM-dd HH:mm:ss")
    EndTime       = $null
    Duration      = $null
    TenantId      = $TenantId
    ConfigFile    = $ConfigPath
    Status        = 'Unknown'
    MofCompiled   = $false
    TestResult    = $null
    ApplyResult   = $null
    ResourceCount = 0
    DriftReport   = $null
    Errors        = [System.Collections.ArrayList]::new()
}

try {
    # --------------------------------------------------------------------------
    #  Load module
    # --------------------------------------------------------------------------
    Write-Host "Loading Microsoft365DSC..."
    Import-Module Microsoft365DSC -Force -ErrorAction Stop

    if (-not (Test-Path $ConfigPath)) {
        throw "Configuration file not found: $ConfigPath"
    }

    # --------------------------------------------------------------------------
    #  STEP 1: Compile to MOF
    # --------------------------------------------------------------------------
    Write-Host ""
    Write-Host "Step 1: Compiling configuration to MOF..." -ForegroundColor Yellow

    $mofPath = Join-Path $OutputPath "MOF"

    # Dot-source the configuration file
    . $ConfigPath

    # Find the configuration command
    $configName = (Get-Command -CommandType Configuration -EA SilentlyContinue |
        Select-Object -First 1).Name

    if (-not $configName) {
        $content = Get-Content $ConfigPath -Raw
        if ($content -match 'Configuration\s+([^\s{]+)') {
            $configName = $Matches[1]
        } else {
            throw "Could not determine configuration name from file"
        }
    }

    Write-Host "  Configuration name: $configName" -ForegroundColor Gray

    $configData = @{
        AllNodes = @(
            @{
                NodeName                    = 'localhost'
                PSDscAllowPlainTextPassword = $true
                PSDscAllowDomainUser        = $true
            }
        )
    }

    & $configName -ConfigurationData $configData -OutputPath $mofPath

    $mofFiles = Get-ChildItem -Path $mofPath -Filter '*.mof' -EA SilentlyContinue
    if (-not $mofFiles) {
        throw "MOF compilation failed - no .mof files in $mofPath"
    }

    $results.MofCompiled = $true
    foreach ($mf in $mofFiles) {
        $sz = [math]::Round($mf.Length / 1KB, 2)
        Write-Host "  MOF: $($mf.Name) ($sz KB)" -ForegroundColor Green
    }

    # Count resources in MOF
    $mofContent = Get-Content $mofFiles[0].FullName -Raw
    $resourceMatches = [regex]::Matches($mofContent, 'instance of [A-Z]')
    $results.ResourceCount = $resourceMatches.Count
    Write-Host "  Resources in MOF: $($results.ResourceCount)" -ForegroundColor Gray

    # --------------------------------------------------------------------------
    #  STEP 2: Test (Plan) - always runs before Apply
    # --------------------------------------------------------------------------
    Write-Host ""
    Write-Host "Step 2: Testing configuration (drift detection)..." -ForegroundColor Yellow
    Write-Host "  This checks what would change without making modifications."

    $testStart  = Get-Date
    $testResult = Test-DscConfiguration -Path $mofPath -Detailed -EA Stop
    $testEnd    = Get-Date
    $testDuration = ($testEnd - $testStart).ToString("hh\:mm\:ss")

    Write-Host "  Test completed in $testDuration" -ForegroundColor Gray

    $results.TestResult = @{
        InDesiredState  = $testResult.InDesiredState
        Duration        = $testDuration
        ResourcesInState    = ($testResult.ResourcesInDesiredState | Measure-Object).Count
        ResourcesNotInState = ($testResult.ResourcesNotInDesiredState | Measure-Object).Count
    }

    # Build drift report
    $drift = @{
        TestDate        = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss UTC')
        InDesiredState  = $testResult.InDesiredState
        Compliant       = @()
        NonCompliant    = @()
    }

    if ($testResult.ResourcesInDesiredState) {
        foreach ($r in $testResult.ResourcesInDesiredState) {
            $drift.Compliant += @{
                ResourceName = $r.ResourceId
                Type         = ($r.ResourceId -split '::')[0]
                InState      = $true
            }
        }
    }

    if ($testResult.ResourcesNotInDesiredState) {
        foreach ($r in $testResult.ResourcesNotInDesiredState) {
            $drift.NonCompliant += @{
                ResourceName = $r.ResourceId
                Type         = ($r.ResourceId -split '::')[0]
                InState      = $false
            }
        }
    }

    $drift | ConvertTo-Json -Depth 10 | Out-File $driftFile -Encoding UTF8
    $results.DriftReport = $driftFile

    # Display drift summary
    if ($testResult.InDesiredState) {
        Write-Host ""
        Write-Host "  TARGET IS ALREADY IN DESIRED STATE" -ForegroundColor Green
        Write-Host "  No changes needed." -ForegroundColor Green
        $results.Status = 'AlreadyCompliant'
    } else {
        Write-Host ""
        Write-Host "  DRIFT DETECTED" -ForegroundColor Yellow
        Write-Host "  In desired state:     $($drift.Compliant.Count) resources" -ForegroundColor Green
        Write-Host "  NOT in desired state:  $($drift.NonCompliant.Count) resources" -ForegroundColor Yellow
        Write-Host ""
        Write-Host "  Resources requiring changes:" -ForegroundColor Yellow
        foreach ($nc in $drift.NonCompliant) {
            Write-Host "    - $($nc.ResourceName)" -ForegroundColor DarkYellow
            Write-Host "##vso[task.logissue type=warning;]Drift: $($nc.ResourceName)"
        }
    }

    # --------------------------------------------------------------------------
    #  STEP 3: Apply (only in Apply mode)
    # --------------------------------------------------------------------------
    if ($Mode -eq 'Apply') {
        if ($testResult.InDesiredState) {
            Write-Host ""
            Write-Host "Target is already compliant. Skipping Apply." -ForegroundColor Green
            $results.Status = 'AlreadyCompliant'
        } else {
            Write-Host ""
            Write-Host "Step 3: Applying configuration..." -ForegroundColor Red
            Write-Host "  Pushing $($drift.NonCompliant.Count) resource change(s)..." -ForegroundColor Yellow

            $applyStart = Get-Date
            Start-DscConfiguration -Path $mofPath -Wait -Verbose -Force -EA Stop
            $applyEnd = Get-Date
            $applyDuration = ($applyEnd - $applyStart).ToString("hh\:mm\:ss")

            $results.ApplyResult = @{
                Duration    = $applyDuration
                CompletedAt = $applyEnd.ToString("yyyy-MM-dd HH:mm:ss")
            }

            Write-Host ""
            Write-Host "  Configuration applied in $applyDuration" -ForegroundColor Green
            Write-Host "##vso[task.logissue type=warning;]Configuration applied to tenant $TenantId ($($drift.NonCompliant.Count) resources changed)"

            # Post-apply verification
            Write-Host ""
            Write-Host "Step 4: Post-apply verification..." -ForegroundColor Yellow

            $verifyResult = Test-DscConfiguration -Path $mofPath -Detailed -EA Stop

            if ($verifyResult.InDesiredState) {
                Write-Host "  VERIFIED: Target is now in desired state" -ForegroundColor Green
                $results.Status = 'AppliedAndVerified'
            } else {
                $stillDrift = ($verifyResult.ResourcesNotInDesiredState | Measure-Object).Count
                Write-Host "##vso[task.logissue type=warning;]$stillDrift resource(s) still not in desired state after Apply"
                Write-Host "  WARNING: $stillDrift resource(s) still not in desired state" -ForegroundColor Red
                Write-Host "  These may require manual remediation or additional permissions." -ForegroundColor Yellow
                $results.Status = 'AppliedWithDrift'

                foreach ($r in $verifyResult.ResourcesNotInDesiredState) {
                    Write-Host "    - $($r.ResourceId)" -ForegroundColor Red
                }
            }
        }
    } elseif ($Mode -eq 'Plan') {
        $results.Status = if ($testResult.InDesiredState) { 'AlreadyCompliant' } else { 'DriftDetected' }
        Write-Host ""
        Write-Host "Plan complete. Use -Mode Apply to push changes." -ForegroundColor Cyan
    } elseif ($Mode -eq 'Verify') {
        $results.Status = if ($testResult.InDesiredState) { 'Compliant' } else { 'NonCompliant' }
    }

} catch {
    $results.Status = 'Failed'
    [void]$results.Errors.Add($_.Exception.Message)
    Write-Host "##vso[task.logissue type=error;]Deployment failed: $($_.Exception.Message)"
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    throw
} finally {
    $deployEnd = Get-Date
    $results.EndTime  = $deployEnd.ToString("yyyy-MM-dd HH:mm:ss")
    $results.Duration = ($deployEnd - $deployStart).ToString("hh\:mm\:ss")

    $results | ConvertTo-Json -Depth 10 | Out-File $summaryFile -Encoding UTF8

    Write-Host ""
    Write-Host "========================================" -ForegroundColor $modeColor
    Write-Host "Deployment Summary - $Mode"             -ForegroundColor $modeColor
    Write-Host "========================================" -ForegroundColor $modeColor
    Write-Host "Status:   $($results.Status)"
    Write-Host "Duration: $($results.Duration)"
    Write-Host "MOF:      $(if ($results.MofCompiled) { 'Compiled' } else { 'Failed' })"
    Write-Host "Resources: $($results.ResourceCount)"
    if ($results.TestResult) {
        Write-Host "Compliant:     $($results.TestResult.ResourcesInState)"
        Write-Host "Non-compliant: $($results.TestResult.ResourcesNotInState)"
    }
    if ($results.Errors.Count -gt 0) {
        Write-Host "Errors: $($results.Errors.Count)" -ForegroundColor Red
    }
    Write-Host ""
    Write-Host "Summary: $summaryFile" -ForegroundColor Gray
    Write-Host "Log:     $logFile" -ForegroundColor Gray

    Stop-Transcript -ErrorAction SilentlyContinue
}
