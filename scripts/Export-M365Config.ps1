<#
.SYNOPSIS
    Exports M365 tenant configuration with per-resource timing.
.DESCRIPTION
    Iterates each component individually, measures export duration per resource,
    produces a detailed timing summary JSON alongside the merged config file.
#>

[CmdletBinding(DefaultParameterSetName = 'Certificate')]
param(
    [Parameter(Mandatory)] [string]$ApplicationId,
    [Parameter(Mandatory)] [string]$TenantId,
    [Parameter(Mandatory, ParameterSetName = 'Certificate')]  [string]$CertificateThumbprint,
    [Parameter(Mandatory, ParameterSetName = 'Secret')]       [string]$ApplicationSecret,
    [Parameter(Mandatory, ParameterSetName = 'ManagedIdentity')] [switch]$ManagedIdentity,
    [string]$OutputPath = './output',
    [string]$ConfigPath = './config/ExportSettings.psd1',
    [string]$FileName   = 'M365TenantConfig.ps1',
    [string[]]$ExcludeComponents = @()
)

$ErrorActionPreference = 'Continue'
$pipelineStart = Get-Date

Write-Host "========================================" -ForegroundColor Cyan
Write-Host "M365DSC Configuration Export"            -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "Start Time : $($pipelineStart.ToString('yyyy-MM-dd HH:mm:ss'))" -ForegroundColor Gray
Write-Host "Config     : $ConfigPath"  -ForegroundColor Gray
Write-Host "Output     : $FileName"    -ForegroundColor Gray
Write-Host ""

$env:PSModulePath = [Environment]::GetEnvironmentVariable("PSModulePath","Machine") + ";" +
                    [Environment]::GetEnvironmentVariable("PSModulePath","User")
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

if (-not (Test-Path $OutputPath)) { New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null }
$logsDir   = Join-Path $OutputPath "logs"
$perResDir = Join-Path $OutputPath "_per_resource"
foreach ($d in @($logsDir, $perResDir)) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

$setTag       = [IO.Path]::GetFileNameWithoutExtension($FileName)
$logFile      = Join-Path $logsDir "export_${setTag}.log"
$errorLogFile = Join-Path $logsDir "export_${setTag}_errors.log"
$summaryFile  = Join-Path $logsDir "export_${setTag}_summary.json"
$timingFile   = Join-Path $logsDir "export_${setTag}_timing.json"

Start-Transcript -Path $logFile -Append

$knownBad = @(
    'IntuneAlertRuleWindows365'
    'IntuneAzureNetworkConnectionWindows365'
    'IntuneCloudProvisioningPolicyWindows365'
    'IntuneUserSettingsPolicyWindows365'
)

$script:results = @{
    StartTime       = $pipelineStart.ToString("yyyy-MM-dd HH:mm:ss")
    EndTime         = $null
    Duration        = $null
    ConfigFile      = $ConfigPath
    OutputFile      = $FileName
    TotalComponents = 0
    Succeeded       = [System.Collections.ArrayList]::new()
    Failed          = [System.Collections.ArrayList]::new()
    Skipped         = [System.Collections.ArrayList]::new()
    ResourceTiming  = [System.Collections.ArrayList]::new()
}

try {
    Write-Host "Loading Microsoft365DSC..."
    Import-Module Microsoft365DSC -Force -ErrorAction Stop

    if (-not (Test-Path $ConfigPath)) { throw "Config not found: $ConfigPath" }
    $config  = Import-PowerShellDataFile -Path $ConfigPath
    $setName = if ($config.SetName) { $config.SetName } else { 'Default' }
    Write-Host "Export Set: $setName" -ForegroundColor Cyan

    $components = @()
    if ($config.Components) {
        $components = $config.Components
    } elseif ($config.Workloads) {
        $all = Get-M365DSCAllResources
        foreach ($w in $config.Workloads) { $components += $all | Where-Object { $_ -like "$w*" } }
    }
    if ($config.ExcludeComponents) {
        $components = $components | Where-Object { $_ -notin $config.ExcludeComponents }
    }
    if ($ExcludeComponents.Count -gt 0) {
        $components = $components | Where-Object { $_ -notin $ExcludeComponents }
    }
    $before = $components.Count
    $components = $components | Where-Object { $_ -notin $knownBad }
    if ($before -gt $components.Count) {
        Write-Host "Skipped $($before - $components.Count) known problematic components" -ForegroundColor Yellow
        foreach ($c in $knownBad) {
            [void]$script:results.Skipped.Add(@{ Component = $c; Reason = 'Known problematic' })
        }
    }

    $script:results.TotalComponents = $components.Count
    Write-Host "Components to export: $($components.Count)" -ForegroundColor Green
    Write-Host "##vso[task.setvariable variable=exportedComponentCount;isOutput=true]$($components.Count)"
    Write-Host ($components -join ', ') -ForegroundColor Gray

    $auth = @{ ApplicationId = $ApplicationId; TenantId = $TenantId }
    switch ($PSCmdlet.ParameterSetName) {
        'Certificate'     { $auth['CertificateThumbprint'] = $CertificateThumbprint }
        'Secret'          { $auth['ApplicationSecret']     = $ApplicationSecret }
        'ManagedIdentity' { $auth['ManagedIdentity']       = $true }
    }

    Write-Host ""
    Write-Host "Starting per-resource export..." -ForegroundColor Yellow
    Write-Host ("=" * 80) -ForegroundColor DarkGray

    # Retry settings from config (defaults: 2 retries, 30s delay)
    $maxRetries = if ($config.RetryCount)    { [int]$config.RetryCount }    else { 2 }
    $retryDelay = if ($config.RetryDelaySec) { [int]$config.RetryDelaySec } else { 30 }
    Write-Host "Retry policy: $maxRetries retries, ${retryDelay}s backoff" -ForegroundColor Gray

    $counter = 0
    foreach ($component in $components) {
        $counter++
        $resFile = "${component}.ps1"
        Write-Host ""
        Write-Host "[$counter/$($components.Count)] Exporting: $component" -ForegroundColor White

        $resStart    = Get-Date
        $status      = 'Succeeded'
        $errorDetail = $null
        $attempt     = 0

        $ep = @{ Components = @($component); Path = $perResDir; FileName = $resFile }
        if ($config.Filters -and $config.Filters[$component]) {
            $ep['Filters'] = @{ $component = $config.Filters[$component] }
        }
        foreach ($k in $auth.Keys) { $ep[$k] = $auth[$k] }

        # Retry loop with exponential backoff for transient failures
        $exportSucceeded = $false
        while ($attempt -le $maxRetries -and -not $exportSucceeded) {
            $attempt++
            if ($attempt -gt 1) {
                $backoff = $retryDelay * ($attempt - 1)
                Write-Host "  Retry $($attempt - 1)/$maxRetries after ${backoff}s..." -ForegroundColor Yellow
                Write-Host "##vso[task.logissue type=warning;]$component - retry $($attempt - 1)/$maxRetries after transient failure"
                Start-Sleep -Seconds $backoff
            }
            try {
                Export-M365DSCConfiguration @ep -ErrorAction Stop
                $exportSucceeded = $true
            } catch {
                $errorDetail = $_.Exception.Message
                $isTransient = $errorDetail -match '429|503|throttl|timeout|temporarily|Too Many Requests|Service Unavailable'
                if ($isTransient -and $attempt -le $maxRetries) {
                    Write-Host "  Transient error: $errorDetail" -ForegroundColor Yellow
                    continue
                }
                $status = 'Failed'
                Write-Host "##vso[task.logissue type=error;]$component failed: $errorDetail"
                $errorDetail | Out-File $errorLogFile -Append
            }
        }

        $resEnd   = Get-Date
        $resDur   = $resEnd - $resStart
        $outFile  = Join-Path $perResDir $resFile
        $exists   = Test-Path $outFile
        if ($status -eq 'Succeeded' -and -not $exists) { $status = 'Empty' }

        $te = @{
            Component   = $component
            Status      = $status
            DurationSec = [math]::Round($resDur.TotalSeconds, 2)
            Duration    = $resDur.ToString("hh\:mm\:ss\.ff")
            StartTime   = $resStart.ToString("HH:mm:ss")
            EndTime     = $resEnd.ToString("HH:mm:ss")
            FileCreated = $exists
            Attempts    = $attempt
        }
        if ($errorDetail -and $status -eq 'Failed') { $te['Error'] = $errorDetail }
        [void]$script:results.ResourceTiming.Add($te)

        if ($status -eq 'Succeeded') {
            [void]$script:results.Succeeded.Add($component)
            $retryNote = if ($attempt -gt 1) { " (after $($attempt - 1) retries)" } else { "" }
            Write-Host "  OK ($($te.Duration))$retryNote" -ForegroundColor Green
        } elseif ($status -eq 'Empty') {
            [void]$script:results.Succeeded.Add($component)
            Write-Host "  OK - no instances ($($te.Duration))" -ForegroundColor DarkYellow
        } else {
            [void]$script:results.Failed.Add($component)
            Write-Host "  FAILED ($($te.Duration)) after $attempt attempt(s)" -ForegroundColor Red
        }
    }

    Write-Host ""
    Write-Host ("=" * 80) -ForegroundColor DarkGray
    Write-Host "All resources processed." -ForegroundColor Cyan

    Write-Host ""
    Write-Host "Merging exports into $FileName ..." -ForegroundColor Yellow

    $merged = [System.Collections.ArrayList]::new()
    [void]$merged.Add("# Generated by M365DSC Export Framework")
    [void]$merged.Add("# Set: $setName")
    [void]$merged.Add("# Date: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss UTC')")
    [void]$merged.Add("# Components: $($components.Count)")
    [void]$merged.Add("")

    $files = Get-ChildItem -Path $perResDir -Filter '*.ps1' -EA SilentlyContinue | Sort-Object Name
    if ($files) {
        foreach ($f in $files) {
            $c = Get-Content $f.FullName -Raw -EA SilentlyContinue
            if ($c) {
                $rn = [IO.Path]::GetFileNameWithoutExtension($f.Name)
                [void]$merged.Add("# ----- Resource: $rn -----")
                [void]$merged.Add($c)
                [void]$merged.Add("")
            }
        }
    }

    $mergedPath = Join-Path $OutputPath $FileName
    ($merged -join "`n") | Out-File $mergedPath -Encoding UTF8
    if (Test-Path $mergedPath) {
        $sz = [math]::Round((Get-Item $mergedPath).Length / 1KB, 2)
        Write-Host "Merged export: $mergedPath ($sz KB)" -ForegroundColor Green
    }

} catch {
    Write-Host "##vso[task.logissue type=error;]FATAL: $($_.Exception.Message)"
    Write-Host "FATAL: $($_.Exception.Message)" -ForegroundColor Red
    $_.Exception.Message | Out-File $errorLogFile -Append
    [void]$script:results.Failed.Add("FATAL: $($_.Exception.Message)")
    throw
} finally {
    $pipelineEnd = Get-Date
    $script:results.EndTime  = $pipelineEnd.ToString("yyyy-MM-dd HH:mm:ss")
    $script:results.Duration = ($pipelineEnd - $pipelineStart).ToString()

    $script:results | ConvertTo-Json -Depth 10 | Out-File $summaryFile -Encoding UTF8

    $sorted = $script:results.ResourceTiming |
        Sort-Object { [double]$_.DurationSec } -Descending

    $avgSec = 0
    if ($sorted.Count -gt 0) {
        $avgSec = [math]::Round(
            ($sorted | Measure-Object -Property DurationSec -Average).Average, 2)
    }

    $timingReport = @{
        SetName            = $setName
        ExportDate         = $pipelineEnd.ToString("yyyy-MM-dd HH:mm:ss UTC")
        TotalComponents    = $script:results.TotalComponents
        TotalDuration      = ($pipelineEnd - $pipelineStart).ToString("hh\:mm\:ss")
        TotalDurationSec   = [math]::Round(($pipelineEnd - $pipelineStart).TotalSeconds, 2)
        Succeeded          = $script:results.Succeeded.Count
        Failed             = $script:results.Failed.Count
        Skipped            = $script:results.Skipped.Count
        AverageDurationSec = $avgSec
        Top10Slowest       = @($sorted | Select-Object -First 10)
        Top5Fastest        = @($sorted | Select-Object -Last 5)
        AllResources       = @($sorted)
    }
    $timingReport | ConvertTo-Json -Depth 10 | Out-File $timingFile -Encoding UTF8

    Write-Host ""
    Write-Host "========================================" -ForegroundColor Cyan
    Write-Host "Export Summary - $setName"              -ForegroundColor Cyan
    Write-Host "========================================" -ForegroundColor Cyan
    Write-Host "Total Duration:   $(($pipelineEnd - $pipelineStart).ToString('hh\:mm\:ss'))"
    Write-Host "Components:       $($script:results.TotalComponents)"
    Write-Host "Succeeded:        $($script:results.Succeeded.Count)" -ForegroundColor Green
    if ($script:results.Failed.Count -gt 0) {
        Write-Host "Failed:           $($script:results.Failed.Count)" -ForegroundColor Red
        Write-Host "##vso[task.logissue type=warning;]$($script:results.Failed.Count) resource(s) failed to export in set $setName"
    } else {
        Write-Host "Failed:           0" -ForegroundColor Green
    }
    if ($script:results.Skipped.Count -gt 0) {
        Write-Host "Skipped:          $($script:results.Skipped.Count)" -ForegroundColor Yellow
    }
    Write-Host "Avg per resource: ${avgSec}s" -ForegroundColor Gray
    Write-Host ""

    Write-Host "Resource Timing (slowest first):" -ForegroundColor Cyan
    Write-Host ("-" * 80) -ForegroundColor DarkGray
    $hdr = "{0,-50} {1,12} {2,8}" -f "Component","Duration","Status"
    Write-Host $hdr -ForegroundColor DarkGray
    Write-Host ("-" * 80) -ForegroundColor DarkGray

    foreach ($e in $sorted) {
        $clr = switch ($e.Status) {
            'Succeeded' { 'Green' }
            'Empty'     { 'DarkYellow' }
            'Failed'    { 'Red' }
            default     { 'White' }
        }
        $row = "{0,-50} {1,12} {2,8}" -f $e.Component, $e.Duration, $e.Status
        Write-Host $row -ForegroundColor $clr
    }
    Write-Host ("-" * 80) -ForegroundColor DarkGray
    Write-Host ""

    Stop-Transcript -ErrorAction SilentlyContinue
}
