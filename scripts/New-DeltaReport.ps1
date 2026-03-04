<#
.SYNOPSIS
    Generates a delta report between the current export and a previous baseline.

.DESCRIPTION
    Uses New-M365DSCDeltaReport to compare two M365DSC exported configurations
    and produce an HTML delta report showing what changed. Designed to run in
    the Consolidate stage after both parallel export jobs complete.

    The script locates the merged PS1 exports from each set, combines them, and
    compares against the previous run's combined export (downloaded as a
    pipeline artifact from the last successful build).

.PARAMETER CurrentExportPath
    Path to the directory containing the current run's exported PS1 files.

.PARAMETER PreviousExportPath
    Path to the directory containing the previous run's exported PS1 files.
    If not found or empty, the delta step is skipped gracefully.

.PARAMETER OutputPath
    Path to write the delta report HTML file.

.PARAMETER OutputFormat
    Report format: HTML (default) or Excel.
    Excel requires the ImportExcel module.

.EXAMPLE
    .\New-DeltaReport.ps1 -CurrentExportPath ./current -PreviousExportPath ./previous -OutputPath ./delta
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$CurrentExportPath,

    [Parameter(Mandatory)]
    [string]$PreviousExportPath,

    [Parameter()]
    [string]$OutputPath = './delta',

    [Parameter()]
    [ValidateSet('HTML', 'Excel')]
    [string]$OutputFormat = 'HTML'
)

$ErrorActionPreference = 'Stop'

Write-Host "========================================" -ForegroundColor Cyan
Write-Host "M365DSC Delta Report Generator"          -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "Current:  $CurrentExportPath"  -ForegroundColor Gray
Write-Host "Previous: $PreviousExportPath" -ForegroundColor Gray
Write-Host "Output:   $OutputPath"         -ForegroundColor Gray
Write-Host ""

if (-not (Test-Path $OutputPath)) {
    New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null
}

# --------------------------------------------------------------------------
#  Locate exported PS1 files
# --------------------------------------------------------------------------
$currentFiles  = Get-ChildItem -Path $CurrentExportPath  -Filter '*.ps1' -Recurse -EA SilentlyContinue
$previousFiles = Get-ChildItem -Path $PreviousExportPath -Filter '*.ps1' -Recurse -EA SilentlyContinue

if (-not $currentFiles -or $currentFiles.Count -eq 0) {
    Write-Host "##vso[task.logissue type=warning;]No current export files found in $CurrentExportPath"
    Write-Host "No current export files found. Skipping delta." -ForegroundColor Yellow
    exit 0
}

if (-not $previousFiles -or $previousFiles.Count -eq 0) {
    Write-Host "##vso[task.logissue type=warning;]No previous export found. First run - delta report skipped."
    Write-Host "No previous export found. This is likely the first run." -ForegroundColor Yellow
    Write-Host "Delta reports will be generated from the next run onward."

    # Write a placeholder so downstream steps know why there's no delta
    @{
        Status  = 'Skipped'
        Reason  = 'No previous baseline available'
        Date    = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss UTC')
    } | ConvertTo-Json | Out-File (Join-Path $OutputPath 'DeltaReport-Skipped.json') -Encoding UTF8
    exit 0
}

Write-Host "Current exports:  $($currentFiles.Count) file(s)" -ForegroundColor Green
Write-Host "Previous exports: $($previousFiles.Count) file(s)" -ForegroundColor Green

# --------------------------------------------------------------------------
#  Pick the main merged config files for comparison
#  (prefer M365Config-Set*.ps1, fall back to any PS1)
# --------------------------------------------------------------------------
function Find-MergedConfig {
    param([string]$Dir)
    $candidates = Get-ChildItem -Path $Dir -Filter 'M365Config-*.ps1' -Recurse -EA SilentlyContinue
    if (-not $candidates) {
        $candidates = Get-ChildItem -Path $Dir -Filter '*.ps1' -Recurse -EA SilentlyContinue |
            Where-Object { $_.Name -notmatch '^[A-Z]{2,}[a-z]' }  # skip per-resource files
    }
    return $candidates
}

$currentConfigs  = Find-MergedConfig -Dir $CurrentExportPath
$previousConfigs = Find-MergedConfig -Dir $PreviousExportPath

# --------------------------------------------------------------------------
#  Generate delta for each matching pair
# --------------------------------------------------------------------------
try {
    Import-Module Microsoft365DSC -Force -EA Stop

    $deltaCount = 0
    foreach ($cur in $currentConfigs) {
        # Try to find matching previous file by name
        $prevMatch = $previousConfigs | Where-Object { $_.Name -eq $cur.Name } | Select-Object -First 1

        if (-not $prevMatch) {
            Write-Host "No previous match for $($cur.Name) - skipping" -ForegroundColor DarkYellow
            continue
        }

        $reportName = "DeltaReport-$([IO.Path]::GetFileNameWithoutExtension($cur.Name))"
        $reportFile = Join-Path $OutputPath "$reportName.html"

        Write-Host "Generating delta: $($cur.Name) vs previous..." -ForegroundColor White

        $deltaParams = @{
            Source             = $prevMatch.FullName
            Destination        = $cur.FullName
            OutputPath         = $reportFile
            DriftOnly          = $true
            IsBlueprintAssessment = $false
        }

        if ($OutputFormat -eq 'Excel') {
            $deltaParams['Type'] = 'Excel'
            $reportFile = $reportFile -replace '\.html$', '.xlsx'
            $deltaParams['OutputPath'] = $reportFile
        } else {
            $deltaParams['Type'] = 'HTML'
        }

        New-M365DSCDeltaReport @deltaParams

        if (Test-Path $reportFile) {
            $sz = [math]::Round((Get-Item $reportFile).Length / 1KB, 2)
            Write-Host "  Delta report: $reportFile ($sz KB)" -ForegroundColor Green
            $deltaCount++
        } else {
            Write-Host "##vso[task.logissue type=warning;]Delta report was not created for $($cur.Name)"
        }
    }

    if ($deltaCount -eq 0) {
        Write-Host "No delta reports generated (no matching config pairs found)" -ForegroundColor Yellow
    } else {
        Write-Host ""
        Write-Host "$deltaCount delta report(s) generated." -ForegroundColor Green
    }

    # Write metadata
    @{
        Status       = 'Completed'
        ReportsCount = $deltaCount
        Date         = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss UTC')
        CurrentPath  = $CurrentExportPath
        PreviousPath = $PreviousExportPath
        Files        = @($currentConfigs | ForEach-Object { $_.Name })
    } | ConvertTo-Json -Depth 5 | Out-File (Join-Path $OutputPath 'DeltaReport-Metadata.json') -Encoding UTF8

} catch {
    Write-Host "##vso[task.logissue type=error;]Delta report generation failed: $($_.Exception.Message)"
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red

    # Non-fatal: write error metadata but don't fail the pipeline
    @{
        Status = 'Failed'
        Error  = $_.Exception.Message
        Date   = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss UTC')
    } | ConvertTo-Json | Out-File (Join-Path $OutputPath 'DeltaReport-Error.json') -Encoding UTF8
}
