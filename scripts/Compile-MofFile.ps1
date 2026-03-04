<#
.SYNOPSIS
    Compiles an exported M365DSC PowerShell configuration to MOF format.

.PARAMETER ConfigurationPath
    Path to the exported .ps1 configuration file.

.PARAMETER OutputPath
    Path to store the compiled MOF file. Default is './output/MOF'.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ConfigurationPath,

    [Parameter()]
    [string]$OutputPath = './output/MOF'
)

$ErrorActionPreference = 'Stop'

Write-Host "========================================" -ForegroundColor Cyan
Write-Host "Compiling Configuration to MOF" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "Input:  $ConfigurationPath" -ForegroundColor Gray
Write-Host "Output: $OutputPath" -ForegroundColor Gray
Write-Host ""

try {
    if (-not (Test-Path $ConfigurationPath)) {
        throw "Configuration file not found: $ConfigurationPath"
    }

    if (-not (Test-Path $OutputPath)) {
        New-Item -ItemType Directory -Path $OutputPath -Force | Out-Null
    }

    # Import the configuration
    Write-Host "Loading configuration..."
    . $ConfigurationPath

    # Get the configuration name (typically 'M365TenantConfig' or similar)
    $configName = (Get-Command -CommandType Configuration -ErrorAction SilentlyContinue |
        Select-Object -First 1).Name

    if (-not $configName) {
        # Fallback: parse the file for Configuration block name
        $content = Get-Content $ConfigurationPath -Raw
        if ($content -match 'Configuration\s+([^\s{]+)') {
            $configName = $Matches[1]
        } else {
            throw "Could not determine configuration name from file"
        }
    }

    Write-Host "Compiling configuration: $configName"

    # Generate MOF
    $configData = @{
        AllNodes = @(
            @{
                NodeName                    = 'localhost'
                PSDscAllowPlainTextPassword = $true
                PSDscAllowDomainUser        = $true
            }
        )
    }

    & $configName -ConfigurationData $configData -OutputPath $OutputPath

    # Verify MOF was created
    $mofFiles = Get-ChildItem -Path $OutputPath -Filter '*.mof' -ErrorAction SilentlyContinue
    if ($mofFiles) {
        foreach ($mof in $mofFiles) {
            $size = [math]::Round($mof.Length / 1KB, 2)
            Write-Host "MOF created: $($mof.Name) ($size KB)" -ForegroundColor Green
        }
    } else {
        throw "No MOF files were generated in $OutputPath"
    }

} catch {
    Write-Host "ERROR compiling MOF: $($_.Exception.Message)" -ForegroundColor Red
    throw
}
