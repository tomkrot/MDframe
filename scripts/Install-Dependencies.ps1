<#
.SYNOPSIS
    Installs required PowerShell modules for M365DSC Export Framework.

.DESCRIPTION
    Idempotent, parallel-safe module installer with optional dependency locking.

    When a RequiredModules.psd1 lock file is present, installs the exact pinned
    versions of every module. Update-M365DSCDependencies is NOT called in this
    mode — all versions are controlled by the manifest.

    When no lock file is present, falls back to installing M365DSC and running
    Update-M365DSCDependencies (dynamic resolution).

    Uses a marker file to track whether the install has already been completed.
    On self-hosted agents with parallel jobs, a system mutex prevents concurrent
    installs.

.PARAMETER M365DSCVersion
    Specific version of Microsoft365DSC to install. Default is 'latest'.
    Ignored when a lock file is present (the lock file version takes priority).

.PARAMETER Scope
    Installation scope: CurrentUser or AllUsers. Default is CurrentUser.
    Use AllUsers on self-hosted agents so both agent instances share modules.

.PARAMETER LockFilePath
    Path to RequiredModules.psd1 lock file. Default: config/RequiredModules.psd1
    relative to the script directory. Set to empty string to disable.

.PARAMETER VerifyOnly
    Quick check: verify modules are loadable, skip install.

.PARAMETER ForceUpdate
    Force reinstall even if the marker indicates everything is current.
#>

[CmdletBinding()]
param(
    [Parameter()]
    [string]$M365DSCVersion = 'latest',

    [Parameter()]
    [ValidateSet('CurrentUser', 'AllUsers')]
    [string]$Scope = 'CurrentUser',

    [Parameter()]
    [string]$LockFilePath,

    [Parameter()]
    [switch]$VerifyOnly,

    [Parameter()]
    [switch]$ForceUpdate
)

$ErrorActionPreference = 'Stop'

# --------------------------------------------------------------------------
#  Resolve lock file path
# --------------------------------------------------------------------------
if (-not $PSBoundParameters.ContainsKey('LockFilePath')) {
    # Default: look for RequiredModules.psd1 relative to script location
    $scriptDir   = $PSScriptRoot
    $defaultLock = Join-Path (Split-Path $scriptDir -Parent) "config/RequiredModules.psd1"
    if (Test-Path $defaultLock) {
        $LockFilePath = $defaultLock
    } else {
        $LockFilePath = ''
    }
}

$useLockFile = $false
$lockManifest = $null
if ($LockFilePath -and (Test-Path $LockFilePath)) {
    $lockManifest = Import-PowerShellDataFile -Path $LockFilePath
    $useLockFile  = $true
    # Override M365DSCVersion from lock file
    if ($lockManifest['Microsoft365DSC']) {
        $M365DSCVersion = $lockManifest['Microsoft365DSC']
    }
}

# Marker file location: records which version + deps are fully installed
$markerDir  = Join-Path $env:ProgramData "M365DSC-Framework"
$markerFile = Join-Path $markerDir ".m365dsc-installed"

Write-Host "========================================" -ForegroundColor Cyan
Write-Host "M365DSC Dependency Manager"              -ForegroundColor Cyan
Write-Host "========================================" -ForegroundColor Cyan
Write-Host "Mode:      $(if ($VerifyOnly) { 'Verify Only' } elseif ($useLockFile) { 'Locked (RequiredModules.psd1)' } else { 'Dynamic' })" -ForegroundColor Gray
Write-Host "Version:   $M365DSCVersion"  -ForegroundColor Gray
Write-Host "Scope:     $Scope"           -ForegroundColor Gray
if ($useLockFile) {
    Write-Host "Lock file: $LockFilePath ($($lockManifest.Count) modules pinned)" -ForegroundColor Gray
}
Write-Host ""

# -------------------------------------------------------------------------
#  VERIFY-ONLY MODE: just check modules are loadable
# -------------------------------------------------------------------------
if ($VerifyOnly) {
    $mod = Get-Module -Name Microsoft365DSC -ListAvailable -EA SilentlyContinue |
        Sort-Object Version -Descending | Select-Object -First 1

    if ($mod) {
        Write-Host "Microsoft365DSC $($mod.Version) is available" -ForegroundColor Green

        try {
            Import-Module Microsoft365DSC -Force -EA Stop
            Write-Host "Module loaded successfully" -ForegroundColor Green
        } catch {
            Write-Host "##vso[task.logissue type=warning;]Microsoft365DSC found but failed to load: $($_.Exception.Message)"
            Write-Host "WARNING: Module found but failed to load. Run without -VerifyOnly to reinstall." -ForegroundColor Red
        }

        # If lock file present, verify critical sub-modules match pinned versions
        if ($useLockFile) {
            $mismatched = 0
            foreach ($modName in $lockManifest.Keys) {
                if ($modName -eq 'Microsoft365DSC') { continue }
                $installed = Get-Module $modName -ListAvailable -EA SilentlyContinue |
                    Sort-Object Version -Descending | Select-Object -First 1
                if (-not $installed) {
                    Write-Host "  MISSING: $modName (expected $($lockManifest[$modName]))" -ForegroundColor Red
                    $mismatched++
                } elseif ($installed.Version.ToString() -ne $lockManifest[$modName]) {
                    Write-Host "  MISMATCH: $modName $($installed.Version) (expected $($lockManifest[$modName]))" -ForegroundColor Yellow
                    $mismatched++
                }
            }
            if ($mismatched -gt 0) {
                Write-Host "##vso[task.logissue type=warning;]$mismatched module(s) do not match lock file. Run without -VerifyOnly to fix."
            } else {
                Write-Host "All $($lockManifest.Count) locked modules verified" -ForegroundColor Green
            }
        }
    } else {
        Write-Host "##vso[task.logissue type=error;]Microsoft365DSC not installed. Run without -VerifyOnly first."
        throw "Microsoft365DSC is not installed. Run Install-Dependencies.ps1 without -VerifyOnly."
    }
    return
}

# -------------------------------------------------------------------------
#  MUTEX: Prevent parallel installs on the same machine
# -------------------------------------------------------------------------
$mutexName  = "Global\M365DSC-Install-Mutex"
$mutex      = $null
$ownsMutex  = $false

try {
    $mutex = [System.Threading.Mutex]::new($false, $mutexName)
    Write-Host "Acquiring install lock..." -ForegroundColor Gray

    # Wait up to 30 minutes for another install to finish
    $ownsMutex = $mutex.WaitOne([TimeSpan]::FromMinutes(30))

    if (-not $ownsMutex) {
        throw "Timed out waiting for another install process (30 min). Check for stuck installs."
    }
    Write-Host "Install lock acquired" -ForegroundColor Gray

    # ---------------------------------------------------------------------
    #  CHECK MARKER: Skip if already installed this exact version
    # ---------------------------------------------------------------------
    $skipInstall = $false

    # Compute lock file hash (if present) so marker invalidates on lock changes
    $lockHash = ''
    if ($useLockFile) {
        $lockContent = Get-Content $LockFilePath -Raw
        $lockHash = [System.BitConverter]::ToString(
            [System.Security.Cryptography.SHA256]::Create().ComputeHash(
                [System.Text.Encoding]::UTF8.GetBytes($lockContent)
            )
        ).Replace('-', '').Substring(0, 16)
    }

    if (-not $ForceUpdate -and (Test-Path $markerFile)) {
        $marker = Get-Content $markerFile -Raw | ConvertFrom-Json -EA SilentlyContinue
        if ($marker) {
            $markerVer      = $marker.Version
            $markerDate     = $marker.InstalledAt
            $markerDepsOk   = $marker.DependenciesUpdated
            $markerLockHash = if ($marker.LockFileHash) { $marker.LockFileHash } else { '' }

            $versionMatch = ($markerVer -eq $M365DSCVersion)
            $lockMatch    = ($markerLockHash -eq $lockHash)

            if ($versionMatch -and $markerDepsOk -and $lockMatch) {
                Write-Host "M365DSC $markerVer already fully installed (marker: $markerDate)" -ForegroundColor Green
                if ($useLockFile) {
                    Write-Host "Lock file hash matches: $lockHash" -ForegroundColor Gray
                }
                Write-Host "Skipping install. Use -ForceUpdate to override." -ForegroundColor Gray

                Import-Module Microsoft365DSC -Force -EA Stop
                Write-Host "Module verified: loads OK" -ForegroundColor Green
                $skipInstall = $true
            }
        }
    }

    if ($skipInstall) { return }

    # ---------------------------------------------------------------------
    #  FULL INSTALL
    # ---------------------------------------------------------------------
    $installStart = Get-Date
    Write-Host ""
    Write-Host "Starting full install..." -ForegroundColor Yellow

    # Trust PSGallery
    $gallery = Get-PSRepository -Name PSGallery -EA SilentlyContinue
    if ($gallery.InstallationPolicy -ne 'Trusted') {
        Write-Host "Setting PSGallery as trusted..."
        Set-PSRepository -Name PSGallery -InstallationPolicy Trusted
    }

    if ($useLockFile) {
        # ==================================================================
        #  LOCKED MODE: Install exact versions from RequiredModules.psd1
        # ==================================================================
        Write-Host "Installing from lock file ($($lockManifest.Count) modules)..." -ForegroundColor Yellow
        Write-Host ""

        $installed = 0
        $skipped   = 0
        $failed    = 0

        foreach ($modName in $lockManifest.Keys) {
            $requiredVer = $lockManifest[$modName]

            $existing = Get-Module $modName -ListAvailable -EA SilentlyContinue |
                Where-Object { $_.Version.ToString() -eq $requiredVer } |
                Select-Object -First 1

            if ($existing) {
                $skipped++
                Write-Host "  OK:      $modName $requiredVer (already installed)" -ForegroundColor DarkGray
                continue
            }

            try {
                Write-Host "  Install: $modName $requiredVer..." -ForegroundColor White -NoNewline
                Install-Module -Name $modName `
                    -RequiredVersion $requiredVer `
                    -Scope $Scope `
                    -Force `
                    -AllowClobber `
                    -SkipPublisherCheck `
                    -EA Stop
                $installed++
                Write-Host " OK" -ForegroundColor Green
            } catch {
                $failed++
                Write-Host " FAILED" -ForegroundColor Red
                Write-Host "    $($_.Exception.Message)" -ForegroundColor DarkRed
                Write-Host "##vso[task.logissue type=warning;]Failed to install $modName $requiredVer`: $($_.Exception.Message)"
            }
        }

        Write-Host ""
        Write-Host "Lock file install: $installed installed, $skipped already present, $failed failed" -ForegroundColor Cyan

        if ($failed -gt 0) {
            Write-Host "##vso[task.logissue type=warning;]$failed module(s) failed to install from lock file"
        }

    } else {
        # ==================================================================
        #  DYNAMIC MODE: Install M365DSC + Update-M365DSCDependencies
        # ==================================================================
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
            Write-Host "Microsoft365DSC installed" -ForegroundColor Green
        }

        Write-Host "Updating M365DSC sub-dependencies (this may take several minutes on first run)..."
        Import-Module Microsoft365DSC -Force
        Update-M365DSCDependencies -Scope $Scope
        Write-Host "Dependencies updated" -ForegroundColor Green
    }

    # Verify final version
    $ver = (Get-Module Microsoft365DSC -ListAvailable |
        Sort-Object Version -Descending | Select-Object -First 1).Version
    Write-Host "Verified Microsoft365DSC version: $ver" -ForegroundColor Green

    $installEnd = Get-Date
    $duration   = ($installEnd - $installStart).ToString("hh\:mm\:ss")
    Write-Host "Install duration: $duration" -ForegroundColor Gray

    # Write marker file
    if (-not (Test-Path $markerDir)) {
        New-Item -ItemType Directory -Path $markerDir -Force | Out-Null
    }
    @{
        Version             = $ver.ToString()
        InstalledAt         = $installEnd.ToString("yyyy-MM-dd HH:mm:ss UTC")
        DependenciesUpdated = $true
        Duration            = $duration
        Scope               = $Scope
        InstallMode         = if ($useLockFile) { 'Locked' } else { 'Dynamic' }
        LockFileHash        = $lockHash
        Agent               = $env:AGENT_NAME
        Build               = $env:BUILD_BUILDNUMBER
    } | ConvertTo-Json | Out-File $markerFile -Encoding UTF8 -Force

    Write-Host "Marker written: $markerFile" -ForegroundColor Gray

} catch {
    Write-Host "##vso[task.logissue type=error;]Dependency installation failed: $($_.Exception.Message)"
    Write-Host "ERROR: Failed to install dependencies" -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red
    throw
} finally {
    # Release mutex
    if ($ownsMutex -and $mutex) {
        $mutex.ReleaseMutex()
        Write-Host "Install lock released" -ForegroundColor Gray
    }
    if ($mutex) {
        $mutex.Dispose()
    }
}

