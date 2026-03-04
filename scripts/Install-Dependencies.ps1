<#
.SYNOPSIS
    Installs required PowerShell modules for M365DSC Export Framework.

.PARAMETER M365DSCVersion
    Specific version of Microsoft365DSC to install. Default is 'latest'.

.PARAMETER Scope
    Installation scope: CurrentUser or AllUsers. Default is CurrentUser.
#>

[CmdletBinding()]
param(
    [Parameter()]
    [string]$M365DSCVersion = 'latest',

    [Parameter()]
    [ValidateSet('CurrentUser', 'AllUsers')]
    [string]$Scope = 'CurrentUser'
)

$ErrorActionPreference = 'Stop'

Write-Host "========================================" -ForegroundColor Cyan
Write-Host "Installing M365DSC Dependencies" -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan

try {
    $gallery = Get-PSRepository -Name PSGallery -ErrorAction SilentlyContinue
    if ($gallery.InstallationPolicy -ne 'Trusted') {
        Write-Host "Setting PSGallery as trusted..."
        Set-PSRepository -Name PSGallery -InstallationPolicy Trusted
    }

    $installed = Get-Module -Name Microsoft365DSC -ListAvailable |
        Sort-Object Version -Descending | Select-Object -First 1

    if ($M365DSCVersion -eq 'latest') {
        $available = Find-Module -Name Microsoft365DSC -Repository PSGallery
        $targetVersion = $available.Version
    } else {
        $targetVersion = [Version]$M365DSCVersion
    }

    if ($installed -and $installed.Version -ge $targetVersion) {
        Write-Host "Microsoft365DSC $($installed.Version) already installed (target: $targetVersion)" -ForegroundColor Green
    } else {
        Write-Host "Installing Microsoft365DSC $targetVersion..."
        if ($M365DSCVersion -eq 'latest') {
            Install-Module -Name Microsoft365DSC -Scope $Scope -Force -AllowClobber
        } else {
            Install-Module -Name Microsoft365DSC -RequiredVersion $M365DSCVersion -Scope $Scope -Force -AllowClobber
        }
        Write-Host "Microsoft365DSC installed successfully" -ForegroundColor Green
    }

    Write-Host "Updating M365DSC dependencies..."
    Import-Module Microsoft365DSC -Force
    Update-M365DSCDependencies -Scope $Scope
    Write-Host "Dependencies updated successfully" -ForegroundColor Green

    $ver = (Get-Module Microsoft365DSC -ListAvailable |
        Sort-Object Version -Descending | Select-Object -First 1).Version
    Write-Host "Verified Microsoft365DSC version: $ver" -ForegroundColor Green

} catch {
    Write-Host "ERROR: Failed to install dependencies" -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red
    throw
}
