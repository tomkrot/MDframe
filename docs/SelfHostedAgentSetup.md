# Self-Hosted Agent Setup Guide

Complete instructions for provisioning a Windows self-hosted Azure DevOps agent to run the M365DSC Export and Deployment pipelines. Covers machine sizing, OS preparation, agent installation, M365DSC dependencies, certificate installation, and dual-agent parallel configuration.

---

## 1. Machine Requirements

### 1.1 Minimum Specifications

| Resource | Single Agent | Dual Agent (parallel) | Notes |
|----------|-------------|----------------------|-------|
| OS | Windows Server 2022 | Windows Server 2022 | 2019 also supported; Desktop OS (Win 10/11) works for dev/test |
| CPU | 4 vCPU | 4-8 vCPU | M365DSC is moderately CPU-bound during export |
| RAM | 8 GB | 16 GB | Each export process uses 2-4 GB |
| Disk | 50 GB SSD | 80 GB SSD | Artifacts, module cache, and work directories |
| Network | Outbound HTTPS (443) | Outbound HTTPS (443) | No inbound ports required |

### 1.2 Network Requirements

The agent needs outbound HTTPS access to these endpoints (no inbound ports, no VPN required):

| Destination | Purpose |
|-------------|---------|
| `dev.azure.com` / `*.visualstudio.com` | Azure DevOps service |
| `vstsagentpackage.azureedge.net` | Agent package download |
| `login.microsoftonline.com` | Entra ID authentication |
| `graph.microsoft.com` | Microsoft Graph API (M365DSC) |
| `outlook.office365.com` | Exchange Online PowerShell |
| `*.sharepoint.com` | SharePoint Online |
| `*.compliance.microsoft.com` | Security & Compliance Center |
| `www.powershellgallery.com` | PowerShell module installation |
| `onegetcdn.azureedge.net` | PackageManagement provider |

If using a proxy or firewall, whitelist all of the above. Azure DevOps has a full list at `https://learn.microsoft.com/en-us/azure/devops/organizations/security/allow-list-ip-url`.

---

## 2. OS Preparation

Run all commands in an **elevated PowerShell 5.1 prompt** (right-click > Run as Administrator).

### 2.1 Windows Updates and Features

```powershell
# Ensure Windows is up to date
Install-Module PSWindowsUpdate -Force -Scope AllUsers
Get-WindowsUpdate -Install -AcceptAll -AutoReboot

# Verify .NET Framework 4.8+ is installed
(Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full").Release
# Should be 528040 or higher (4.8)

# If missing, download from:
# https://dotnet.microsoft.com/download/dotnet-framework/net48
```

### 2.2 Enable WinRM and PowerShell Remoting

DSC (Desired State Configuration) requires WinRM for the Local Configuration Manager:

```powershell
# Enable WinRM
Enable-PSRemoting -Force -SkipNetworkProfileCheck

# Verify WinRM is running
Get-Service WinRM
# Status should be "Running"

# Verify LCM is accessible
Get-DscLocalConfigurationManager
# Should return LCM settings without errors
```

### 2.3 PowerShell Execution Policy

```powershell
# Set execution policy for both 5.1 and 7
Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope LocalMachine -Force

# Verify
Get-ExecutionPolicy -List
# LocalMachine should be RemoteSigned or Unrestricted
```

### 2.4 Install PowerShell 7 (Required for Pipeline pwsh Tasks)

The Azure DevOps agent uses `pwsh` (PowerShell 7) for pipeline tasks. Both PS 5.1 and PS 7 must be available:

```powershell
# Install PowerShell 7 via winget (Server 2022) or MSI
winget install Microsoft.PowerShell --accept-source-agreements --accept-package-agreements

# If winget is not available, download the MSI from:
# https://github.com/PowerShell/PowerShell/releases/latest
# Choose: PowerShell-7.x.x-win-x64.msi

# Verify both versions are available
powershell -Command "$PSVersionTable.PSVersion"  # Should be 5.1.x
pwsh -Command "$PSVersionTable.PSVersion"         # Should be 7.x.x
```

### 2.5 Install Git

```powershell
winget install Git.Git --accept-source-agreements --accept-package-agreements

# Or download from https://git-scm.com/download/win

# Verify
git --version
```

---

## 3. Install M365DSC and Dependencies

### 3.1 Trust PSGallery

```powershell
# Run in both PowerShell 5.1 AND PowerShell 7
Set-PSRepository -Name PSGallery -InstallationPolicy Trusted

# Update PackageManagement and PowerShellGet
Install-Module -Name PowerShellGet -Force -AllowClobber -Scope AllUsers
Install-Module -Name PackageManagement -Force -AllowClobber -Scope AllUsers
```

### 3.2 Install Microsoft365DSC

```powershell
# Pin to a specific version for reproducibility
# Check https://www.powershellgallery.com/packages/Microsoft365DSC for latest
$m365dscVersion = "1.25.205.1"   # <-- set your target version here

Install-Module -Name Microsoft365DSC `
    -RequiredVersion $m365dscVersion `
    -Scope AllUsers `
    -Force `
    -AllowClobber

# Install all sub-dependencies (Exchange, SharePoint, Teams, Graph modules)
Import-Module Microsoft365DSC
Update-M365DSCDependencies -Scope AllUsers

# Verify installation
Get-Module Microsoft365DSC -ListAvailable | Select-Object Name, Version
```

This step installs approximately 30-40 dependent modules (Microsoft.Graph.*, ExchangeOnlineManagement, PnP.PowerShell, MicrosoftTeams, etc.). It takes 10-20 minutes on first run.

### 3.3 Install Additional Modules

```powershell
# YAML validation (used by Convert-DscToYaml.ps1)
Install-Module -Name powershell-yaml -Scope AllUsers -Force

# Verify all critical modules
$required = @(
    'Microsoft365DSC',
    'Microsoft.Graph.Authentication',
    'ExchangeOnlineManagement',
    'MicrosoftTeams',
    'PnP.PowerShell'
)
foreach ($mod in $required) {
    $v = (Get-Module $mod -ListAvailable | Select-Object -First 1).Version
    if ($v) { Write-Host "OK: $mod $v" -ForegroundColor Green }
    else     { Write-Host "MISSING: $mod" -ForegroundColor Red }
}
```

### 3.4 Configure DSC LCM

Set the Local Configuration Manager to ApplyAndMonitor mode (needed for deployment):

```powershell
[DSCLocalConfigurationManager()]
Configuration LCMConfig {
    Node localhost {
        Settings {
            RefreshMode                    = 'Push'
            ActionAfterReboot              = 'ContinueConfiguration'
            ConfigurationMode              = 'ApplyAndMonitor'
            RebootNodeIfNeeded             = $false
            ConfigurationModeFrequencyMins = 15
            AllowModuleOverwrite           = $true
        }
    }
}

LCMConfig -OutputPath .\LCMConfig
Set-DscLocalConfigurationManager -Path .\LCMConfig -Force
Remove-Item .\LCMConfig -Recurse -Force

# Verify
Get-DscLocalConfigurationManager | Select-Object RefreshMode, ConfigurationMode
# RefreshMode=Push, ConfigurationMode=ApplyAndMonitor
```

---

## 4. Install Azure DevOps Agent

### 4.1 Create the Agent Pool in Azure DevOps

1. Go to **Azure DevOps** > **Organization Settings** > **Agent pools**
2. Click **Add pool**
3. Pool type: **Self-hosted**
4. Name: `M365DSC-AgentPool`
5. Grant access to all pipelines (or scope per-project)

### 4.2 Generate a Personal Access Token (PAT)

1. Go to **Azure DevOps** > **User Settings** (top right) > **Personal access tokens**
2. Click **New Token**
3. Name: `M365DSC-Agent`
4. Scope: **Agent Pools (Read & Manage)**
5. Expiration: Set per your organization's policy
6. Copy the token — you will need it during agent configuration

### 4.3 Download and Install Agent 1

```powershell
# Create agent directory
New-Item -ItemType Directory -Path C:\agents\agent1 -Force
Set-Location C:\agents\agent1

# Download the latest agent (check Azure DevOps for current URL)
$agentUrl = "https://vstsagentpackage.azureedge.net/agent/3.248.0/vsts-agent-win-x64-3.248.0.zip"
Invoke-WebRequest -Uri $agentUrl -OutFile agent.zip

# Extract
Expand-Archive -Path agent.zip -DestinationPath .
Remove-Item agent.zip

# Configure the agent
.\config.cmd `
    --url "https://dev.azure.com/YOUR-ORGANIZATION" `
    --auth pat `
    --token "YOUR-PAT-TOKEN" `
    --pool "M365DSC-AgentPool" `
    --agent "M365DSC-Agent-01" `
    --work "_work" `
    --runAsService `
    --windowsLogonAccount "NT AUTHORITY\SYSTEM"
```

The agent will prompt for confirmation. After configuration:

```powershell
# Install and start as Windows service
.\svc.cmd install
.\svc.cmd start

# Verify the service is running
Get-Service vstsagent* | Select-Object Name, Status
```

### 4.4 Install Agent 2 (For Parallel Export)

If you want both export sets to run simultaneously, install a second agent:

```powershell
# Create separate directory
New-Item -ItemType Directory -Path C:\agents\agent2 -Force
Set-Location C:\agents\agent2

# Download same agent package
Copy-Item C:\agents\agent1\agent.zip .  # or re-download
Expand-Archive -Path agent.zip -DestinationPath .
Remove-Item agent.zip

# Configure with a DIFFERENT agent name and work directory
.\config.cmd `
    --url "https://dev.azure.com/YOUR-ORGANIZATION" `
    --auth pat `
    --token "YOUR-PAT-TOKEN" `
    --pool "M365DSC-AgentPool" `
    --agent "M365DSC-Agent-02" `
    --work "_work" `
    --runAsService `
    --windowsLogonAccount "NT AUTHORITY\SYSTEM"

# Install and start
.\svc.cmd install
.\svc.cmd start

# Verify both agents are running
Get-Service vstsagent* | Select-Object Name, Status
# Should show two services, both Running
```

### 4.5 Verify Agents in Azure DevOps

1. Go to **Organization Settings** > **Agent pools** > **M365DSC-AgentPool**
2. Click **Agents** tab
3. Both `M365DSC-Agent-01` and `M365DSC-Agent-02` should show as **Online**

### 4.6 Update Pipeline YAML to Use Self-Hosted Pool

In `azure-pipelines.yml` and `azure-pipelines-deploy.yml`, change:

```yaml
# FROM (Microsoft-hosted):
pool:
  vmImage: 'windows-latest'

# TO (self-hosted):
pool:
  name: 'M365DSC-AgentPool'
```

---

## 5. Install Authentication Certificates

### 5.1 Import the PFX Certificate

The M365DSC app registration certificate must be in `LocalMachine\My` so the agent service account can access it:

```powershell
# Import for source tenant (export pipeline)
$pfxPass = Read-Host "Source tenant PFX password" -AsSecureString
Import-PfxCertificate `
    -FilePath "C:\certs\M365DSC-Export.pfx" `
    -CertStoreLocation Cert:\LocalMachine\My `
    -Password $pfxPass

# Import for target tenant (deployment pipeline)
$pfxPass2 = Read-Host "Target tenant PFX password" -AsSecureString
Import-PfxCertificate `
    -FilePath "C:\certs\M365DSC-Deploy.pfx" `
    -CertStoreLocation Cert:\LocalMachine\My `
    -Password $pfxPass2

# Verify both certificates
Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -like "*M365DSC*" } |
    Select-Object Subject, Thumbprint, NotAfter | Format-Table -AutoSize
```

### 5.2 Grant Certificate Private Key Access

If the agent runs as `NT AUTHORITY\SYSTEM` (default), it already has access. If running under a service account:

```powershell
# Find the certificate
$cert = Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Thumbprint -eq "YOUR-THUMBPRINT" }

# Get the private key file
$keyPath = $cert.PrivateKey.CspKeyContainerInfo.UniqueKeyContainerName
$fullPath = "C:\ProgramData\Microsoft\Crypto\RSA\MachineKeys\$keyPath"

# Grant read access to the agent service account
$acl = Get-Acl $fullPath
$rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
    "NT AUTHORITY\SYSTEM", "Read", "Allow")
$acl.AddAccessRule($rule)
Set-Acl $fullPath $acl
```

### 5.3 Test Certificate Authentication

```powershell
# Test from the agent machine
Connect-MgGraph `
    -TenantId "YOUR-TENANT-ID" `
    -ClientId "YOUR-APP-ID" `
    -CertificateThumbprint "YOUR-THUMBPRINT"

Get-MgOrganization | Select-Object DisplayName, Id
Disconnect-MgGraph
Write-Host "Graph authentication OK" -ForegroundColor Green
```

---

## 6. Agent Maintenance

### 6.1 Update M365DSC

When updating M365DSC, both agents use the same system-wide module path so you only update once:

```powershell
# Check for updates
$current = (Get-Module Microsoft365DSC -ListAvailable | Sort-Object Version -Descending | Select-Object -First 1).Version
$latest  = (Find-Module Microsoft365DSC).Version
Write-Host "Current: $current, Latest: $latest"

# Update if needed
if ($latest -gt $current) {
    # Stop both agent services during update
    Get-Service vstsagent* | Stop-Service -Force

    Install-Module -Name Microsoft365DSC -RequiredVersion $latest -Scope AllUsers -Force -AllowClobber
    Import-Module Microsoft365DSC -RequiredVersion $latest
    Update-M365DSCDependencies -Scope AllUsers

    # Restart agents
    Get-Service vstsagent* | Start-Service
    Write-Host "Updated to $latest and restarted agents" -ForegroundColor Green
}
```

### 6.2 Update the Azure DevOps Agent

Azure DevOps agents auto-update by default. To update manually:

```powershell
# Check current agent version
Get-Content C:\agents\agent1\.agent | ConvertFrom-Json | Select-Object agentVersion

# To force update, the simplest approach is:
# 1. Stop the service
Set-Location C:\agents\agent1
.\svc.cmd stop

# 2. Reconfigure (preserves settings)
.\config.cmd remove --auth pat --token "YOUR-PAT"
# Re-download latest agent zip and reconfigure
```

### 6.3 Disk Cleanup

Pipeline work directories grow over time. Schedule a monthly cleanup:

```powershell
# Clean work directories older than 30 days
$cutoff = (Get-Date).AddDays(-30)
foreach ($agentDir in @("C:\agents\agent1\_work", "C:\agents\agent2\_work")) {
    Get-ChildItem $agentDir -Directory -EA SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt $cutoff } |
        Remove-Item -Recurse -Force
}

# Clean old M365DSC module versions (keep only latest)
$allVersions = Get-Module Microsoft365DSC -ListAvailable | Sort-Object Version -Descending
if ($allVersions.Count -gt 1) {
    $allVersions | Select-Object -Skip 1 | ForEach-Object {
        Remove-Item $_.ModuleBase -Recurse -Force
        Write-Host "Removed old version: $($_.Version)"
    }
}
```

### 6.4 Certificate Renewal

Certificates typically expire after 1-2 years. Set a calendar reminder:

```powershell
# Check certificate expiry
Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -like "*M365DSC*" } |
    Select-Object Subject, Thumbprint, NotAfter |
    ForEach-Object {
        $days = ($_.NotAfter - (Get-Date)).Days
        $color = if ($days -lt 30) { 'Red' } elseif ($days -lt 90) { 'Yellow' } else { 'Green' }
        Write-Host "$($_.Subject): expires in $days days ($($_.NotAfter.ToString('yyyy-MM-dd')))" -ForegroundColor $color
    }
```

When renewing: generate a new certificate, upload the public key to the Entra ID app registration, import the new PFX on the agent, and update the `CertificateThumbprint` in the Azure DevOps Variable Group.

---

## 7. Quick Reference: Complete Setup Checklist

Run through this checklist when provisioning a new agent machine:

```
[ ] Windows Server 2022 provisioned with 4+ vCPU, 8+ GB RAM, 50+ GB SSD
[ ] Windows Update applied
[ ] .NET Framework 4.8+ confirmed
[ ] PowerShell execution policy set to RemoteSigned
[ ] WinRM enabled (Enable-PSRemoting)
[ ] PowerShell 7 installed (winget install Microsoft.PowerShell)
[ ] Git installed
[ ] PSGallery set to Trusted
[ ] Microsoft365DSC installed (specific version pinned)
[ ] Update-M365DSCDependencies completed
[ ] powershell-yaml module installed
[ ] DSC LCM configured (Push mode, ApplyAndMonitor)
[ ] Agent pool created in Azure DevOps
[ ] PAT generated with Agent Pools scope
[ ] Agent 1 installed and running as service
[ ] Agent 2 installed and running as service (if parallel)
[ ] Both agents showing Online in Azure DevOps
[ ] Source tenant PFX imported to Cert:\LocalMachine\My
[ ] Target tenant PFX imported to Cert:\LocalMachine\My (if deploying)
[ ] Certificate authentication tested (Connect-MgGraph)
[ ] Pipeline YAML updated to use self-hosted pool
[ ] Variable Group M365DSC-Credentials populated
[ ] First pipeline run tested successfully
```
