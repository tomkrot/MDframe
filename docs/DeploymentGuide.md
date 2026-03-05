# M365DSC Deployment Guide

Deploying an exported M365DSC configuration to a different tenant. This guide covers all prerequisites, the permissions matrix, step-by-step setup, and operational considerations.

---

## How It Works

The deployment workflow has three phases:

```
SOURCE TENANT                     DEPLOYMENT PIPELINE                  TARGET TENANT
=============                     ===================                  =============
                                                                       
Export Pipeline                                                        
  |                                                                    
  v                                                                    
[PS1 + MOF + YAML]  ------>  1. Prepare-TargetConfig.ps1              
  (artifacts)                    - Rewrites TenantId, AppId,           
                                   CertThumbprint, domains             
                                 - Excludes tenant-specific resources  
                                    |                                  
                                    v                                  
                              2. Deploy-M365Config.ps1 -Mode Plan      
                                 - Compiles to MOF                     
                                 - Test-DscConfiguration  -----------> [Read tenant state]
                                 - Shows drift report                  
                                    |                                  
                                    v                                  
                              3. Deploy-M365Config.ps1 -Mode Apply     
                                 - Start-DscConfiguration -----------> [Write changes]
                                 - Post-apply verification             
```

---

## 1. Target Tenant Prerequisites

### 1.1 Licensing Requirements

The target tenant must have the same (or higher) license tier as the source for each workload you deploy. Key license dependencies:

| Workload | Minimum License | Notes |
|----------|----------------|-------|
| AAD Conditional Access | Entra ID P1 | P2 for risk-based policies |
| Sensitivity Labels | M365 E3 or E5 | E5 for auto-labeling |
| DLP Policies | M365 E3/E5 or Compliance add-on | |
| Intune Policies | Intune Plan 1 (included in E3+) | |
| Defender for O365 | Defender for O365 Plan 1/2 | Safe Links, Safe Attachments |
| Teams Policies | Teams license (included in E3+) | |
| Exchange Online | Exchange Online Plan 1/2 | Included in E3+ |
| SharePoint Online | SharePoint Plan 1/2 | Included in E3+ |

If the source tenant uses E5 features but the target has E3, resources requiring E5 will fail. Use `ExcludeFromDeployment` in `DeploySettings.psd1` to skip them.

### 1.2 Domains

Custom domains referenced in the source configuration must be verified and added in the target tenant BEFORE deployment. This includes:

- Primary domain (e.g., `contoso.com`)
- Email routing domains
- Accepted domains in Exchange Online

The `onmicrosoft.com` domain is automatically remapped by `Prepare-TargetConfig.ps1` using the `SourceDomain` / `TargetDomain` settings. Custom domain mappings go in the `DomainMappings` hashtable.

### 1.3 Windows Server with PowerShell 5.1

M365DSC's `Start-DscConfiguration` and `Test-DscConfiguration` require Windows PowerShell 5.1 (the LCM — Local Configuration Manager — does not run on PowerShell 7). The deployment agent must be:

- Windows Server 2019 or 2022 (or Windows 10/11)
- PowerShell 5.1 (built into Windows) AND PowerShell 7 (for pipeline `pwsh` tasks)
- .NET Framework 4.8+
- WinRM enabled (for LCM)
- Git installed

Azure DevOps `windows-latest` hosted agents meet all these requirements out of the box. For self-hosted agents, see **[docs/SelfHostedAgentSetup.md](SelfHostedAgentSetup.md)** for complete step-by-step provisioning including OS preparation, M365DSC module installation, DSC LCM configuration, dual-agent parallel setup, and certificate management.

---

## 2. Entra ID App Registration (Target Tenant)

You need a dedicated app registration in the target tenant with the correct API permissions for each workload you deploy. This is the most critical step.

### 2.1 Create the App Registration

```powershell
# Connect to the TARGET tenant
Connect-MgGraph -TenantId "TARGET-TENANT-ID" -Scopes "Application.ReadWrite.All"

# Create the app
$app = New-MgApplication -DisplayName "M365DSC-Deployment" -SignInAudience "AzureADMyOrg"
Write-Host "Application ID: $($app.AppId)"
Write-Host "Object ID: $($app.Id)"
```

### 2.2 Create a Self-Signed Certificate

```powershell
# Generate certificate (valid 2 years)
$cert = New-SelfSignedCertificate `
    -Subject "CN=M365DSC-Deployment" `
    -CertStoreLocation "Cert:\CurrentUser\My" `
    -KeyExportPolicy Exportable `
    -KeySpec Signature `
    -KeyLength 2048 `
    -KeyAlgorithm RSA `
    -HashAlgorithm SHA256 `
    -NotAfter (Get-Date).AddYears(2)

Write-Host "Thumbprint: $($cert.Thumbprint)"

# Export the public key (.cer) for upload to Entra ID
$cerPath = ".\M365DSC-Deployment.cer"
Export-Certificate -Cert $cert -FilePath $cerPath
Write-Host "Public cert exported to: $cerPath"

# Export the private key (.pfx) for the deployment agent
$pfxPath = ".\M365DSC-Deployment.pfx"
$pfxPass = Read-Host -Prompt "Enter PFX password" -AsSecureString
Export-PfxCertificate -Cert $cert -FilePath $pfxPath -Password $pfxPass
Write-Host "PFX exported to: $pfxPath"
```

### 2.3 Upload Certificate to the App Registration

```powershell
# Upload the .cer to the app
$certData = [System.Convert]::ToBase64String(
    (Get-Content $cerPath -Encoding Byte)
)

Update-MgApplication -ApplicationId $app.Id -KeyCredentials @(
    @{
        Type  = "AsymmetricX509Cert"
        Usage = "Verify"
        Key   = [System.Convert]::FromBase64String($certData)
    }
)
```

Or upload via Entra ID Portal: **App registrations** > **M365DSC-Deployment** > **Certificates & secrets** > **Upload certificate**.

### 2.4 Install Certificate on Deployment Agent

On the Azure DevOps agent (or your local machine):

```powershell
# Import the PFX
$pfxPass = Read-Host "PFX password" -AsSecureString
Import-PfxCertificate -FilePath ".\M365DSC-Deployment.pfx" `
    -CertStoreLocation Cert:\LocalMachine\My `
    -Password $pfxPass

# Verify
Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Subject -like "*M365DSC*" }
```

For Azure DevOps hosted agents, upload the PFX to **Pipelines > Library > Secure Files** and use the `InstallAppleCertificate@2` or `DownloadSecureFile@1` task to install it at pipeline runtime.

---

## 3. API Permissions Matrix

Grant these Application (not Delegated) permissions to the app registration. The exact set depends on which workloads you deploy.

### 3.1 Set 1 — Identity & Security (AAD, SC)

| API | Permission | Type | Description |
|-----|-----------|------|-------------|
| Microsoft Graph | `Directory.ReadWrite.All` | Application | Manage directory objects (groups, roles, policies) |
| Microsoft Graph | `Policy.ReadWrite.ConditionalAccess` | Application | Conditional Access policies |
| Microsoft Graph | `Policy.ReadWrite.AuthenticationMethod` | Application | Authentication method policies |
| Microsoft Graph | `RoleManagement.ReadWrite.Directory` | Application | Role definitions and assignments |
| Microsoft Graph | `EntitlementManagement.ReadWrite.All` | Application | Access packages |
| Microsoft Graph | `Group.ReadWrite.All` | Application | Group lifecycle, naming, settings |
| Microsoft Graph | `Application.ReadWrite.All` | Application | Named locations, token policies |
| Office 365 Exchange Online | `Exchange.ManageAsApp` | Application | Needed if SC resources touch Exchange |
| Security & Compliance | Full access via Exchange role | See below | DLP, sensitivity labels, retention |

**Security & Compliance permissions** require assigning the app to the **Compliance Administrator** or **Security Administrator** role in Entra ID, plus granting access via the Security & Compliance PowerShell:

```powershell
# In Exchange Online PowerShell (target tenant)
New-ServicePrincipal -AppId "TARGET-APP-ID" -ObjectId "TARGET-SP-OBJECT-ID"

# Then grant compliance role
Add-RoleGroupMember -Identity "Compliance Administrator" -Member "TARGET-APP-ID"
```

### 3.2 Set 2 — Workloads & Collaboration (EXO, SPO, Teams, Intune)

| API | Permission | Type | Description |
|-----|-----------|------|-------------|
| Microsoft Graph | `Organization.ReadWrite.All` | Application | O365 org settings |
| Microsoft Graph | `DeviceManagementConfiguration.ReadWrite.All` | Application | Intune policies |
| Microsoft Graph | `DeviceManagementManagedDevices.ReadWrite.All` | Application | Device compliance |
| Microsoft Graph | `InformationProtectionPolicy.ReadWrite.All` | Application | Info protection |
| Office 365 Exchange Online | `Exchange.ManageAsApp` | Application | All EXO resources |
| SharePoint | `Sites.FullControl.All` | Application | SPO settings, sites |
| Microsoft Teams | Administered via Graph | | Teams policies managed via Graph |

**Exchange Online: App must hold an Exchange admin role:**

```powershell
# Connect to Exchange Online as admin
Connect-ExchangeOnline -Organization "targettenant.onmicrosoft.com"

# Register the app as service principal in Exchange
New-ServicePrincipal -AppId "TARGET-APP-ID" -ObjectId "TARGET-SP-OBJECT-ID"

# Grant Exchange Administrator role
Add-RoleGroupMember -Identity "Organization Management" -Member "M365DSC-Deployment"
# Or for read/write without full admin:
Add-RoleGroupMember -Identity "Recipient Management" -Member "M365DSC-Deployment"
```

**SharePoint: Grant tenant-level admin:**

```powershell
# Via Microsoft Graph or Entra ID Portal
# Assign the app to "SharePoint Administrator" directory role
```

### 3.3 Admin Consent

After adding all permissions, grant admin consent:

**Entra ID Portal:** App registrations > M365DSC-Deployment > API permissions > **Grant admin consent for [Tenant]**

Or via PowerShell:

```powershell
# Grant admin consent for all pending permissions
$sp = Get-MgServicePrincipal -Filter "appId eq 'TARGET-APP-ID'"
# Consent is granted per-resource, or use the Portal button
```

### 3.4 Quick Permission Setup with M365DSC

M365DSC has a built-in cmdlet to configure the exact permissions needed:

```powershell
# This is the EASIEST approach - let M365DSC configure its own permissions
Import-Module Microsoft365DSC

# For all workloads (most common):
Update-M365DSCAllowedGraphScopes `
    -ResourceNameList @("AADConditionalAccessPolicy", "EXOTransportRule", "SPOTenantSettings", "TeamsMessagingPolicy") `
    -Type "Update" `
    -Environment "Global" `
    -TenantId "TARGET-TENANT-ID" `
    -ApplicationId "TARGET-APP-ID" `
    -CertificateThumbprint "THUMBPRINT"
```

This interactively prompts for admin consent for exactly the permissions each resource needs.

---

## 4. Installation Steps on Deployment Machine

### 4.1 Install Microsoft365DSC Module

```powershell
# Ensure PowerShell 5.1 (not 7)
$PSVersionTable.PSVersion  # Should be 5.1.x

# Install from PSGallery
Set-PSRepository -Name PSGallery -InstallationPolicy Trusted
Install-Module -Name Microsoft365DSC -Scope AllUsers -Force -AllowClobber

# Install all dependency modules
Import-Module Microsoft365DSC
Update-M365DSCDependencies -Scope AllUsers

# Verify
Get-Module Microsoft365DSC -ListAvailable | Select-Object Version
```

### 4.2 Version Alignment

**The same M365DSC version must be used for both export and deployment.** If the source was exported with M365DSC 1.24.1017.1, install that exact version on the deployment machine:

```powershell
Install-Module -Name Microsoft365DSC -RequiredVersion "1.24.1017.1" -Scope AllUsers -Force
Update-M365DSCDependencies -Scope AllUsers
```

Check the export pipeline's artifact metadata (`ExportSummary-Set*.json`) for the version used.

### 4.3 WinRM Configuration

DSC requires WinRM to be running:

```powershell
# Check WinRM status
Get-Service WinRM

# Enable if needed (elevated prompt)
Enable-PSRemoting -Force
winrm quickconfig
```

### 4.4 Test Connectivity

Verify the app can authenticate to the target tenant:

```powershell
# Test Graph connection
Connect-MgGraph -TenantId "TARGET-TENANT-ID" `
    -ClientId "TARGET-APP-ID" `
    -CertificateThumbprint "THUMBPRINT"

Get-MgOrganization | Select-Object DisplayName, Id
Disconnect-MgGraph

# Test Exchange Online
Connect-ExchangeOnline -AppId "TARGET-APP-ID" `
    -CertificateThumbprint "THUMBPRINT" `
    -Organization "targettenant.onmicrosoft.com"

Get-AcceptedDomain
Disconnect-ExchangeOnline -Confirm:$false
```

---

## 5. Deployment Walkthrough

### 5.1 Manual Deployment (Local)

```powershell
# Step 1: Prepare the exported config for target tenant
# All credentials passed as parameters — nothing written to disk
.\scripts\Prepare-TargetConfig.ps1 `
    -SourceConfigPath ".\artifacts\M365Config-Set1.ps1" `
    -OutputPath ".\deploy\M365Config-Set1-Target.ps1" `
    -SourceTenantId "SOURCE-TENANT-GUID" `
    -TargetTenantId "TARGET-TENANT-GUID" `
    -SourceApplicationId "SOURCE-APP-ID" `
    -TargetApplicationId "TARGET-APP-ID" `
    -SourceCertificateThumbprint "SOURCE-THUMBPRINT" `
    -TargetCertificateThumbprint "TARGET-THUMBPRINT" `
    -SourceDomain "source.onmicrosoft.com" `
    -TargetDomain "target.onmicrosoft.com"

# Optional: add custom domain mappings and extra exclusions
.\scripts\Prepare-TargetConfig.ps1 `
    -SourceConfigPath ".\artifacts\M365Config-Set1.ps1" `
    -OutputPath ".\deploy\M365Config-Set1-Target.ps1" `
    -SourceTenantId "SOURCE-TENANT-GUID" `
    -TargetTenantId "TARGET-TENANT-GUID" `
    -SourceApplicationId "SOURCE-APP-ID" `
    -TargetApplicationId "TARGET-APP-ID" `
    -SourceDomain "source.onmicrosoft.com" `
    -TargetDomain "target.onmicrosoft.com" `
    -DomainMappingsJson '{"contoso.com":"fabrikam.com"}' `
    -ExcludeFromDeploymentJson '["AADGroup","EXOSharedMailbox"]'

# Step 2: Plan (dry run) - see what would change
.\scripts\Deploy-M365Config.ps1 `
    -ConfigPath ".\deploy\M365Config-Set1-Target.ps1" `
    -Mode Plan `
    -OutputPath ".\deploy\plan-output" `
    -ApplicationId "TARGET-APP-ID" `
    -TenantId "TARGET-TENANT-GUID" `
    -CertificateThumbprint "TARGET-THUMBPRINT"

# Step 3: Review the drift report
Get-Content ".\deploy\plan-output\logs\drift_report.json" | ConvertFrom-Json | Format-List

# Step 4: Apply (push changes) - only after reviewing Plan output
.\scripts\Deploy-M365Config.ps1 `
    -ConfigPath ".\deploy\M365Config-Set1-Target.ps1" `
    -Mode Apply `
    -OutputPath ".\deploy\apply-output" `
    -ApplicationId "TARGET-APP-ID" `
    -TenantId "TARGET-TENANT-GUID" `
    -CertificateThumbprint "TARGET-THUMBPRINT" `
    -Force
```

### 5.2 Pipeline Deployment (Azure DevOps)

1. **Create Variable Groups** (credentials stay in Variable Groups, never written to disk):
   - `M365DSC-Source-Credentials`: SourceTenantId, SourceApplicationId, SourceCertificateThumbprint, SourceDomain, TargetDomain
   - `M365DSC-Target-Credentials`: TargetApplicationId, TargetTenantId, TargetCertificateThumbprint

2. **Create Environment with approval gate:**
   - Pipelines > Environments > New: `M365-Target-Production`
   - Add approval check: require at least one reviewer before Apply stage runs

3. **Create the deployment pipeline:**
   - New pipeline from `azure-pipelines-deploy.yml`
   - Set `exportPipelineId` variable to the definition ID of your export pipeline

4. **Run with Plan mode first:**
   - Trigger the pipeline with `deployMode = Plan`
   - Review the drift report in the Plan stage artifacts
   - If satisfied, re-run with `deployMode = Apply`

---

## 6. What Gets Deployed and What Does Not

### Resources That Deploy Well Across Tenants

| Category | Examples | Notes |
|----------|----------|-------|
| Security policies | Conditional Access, DLP, Sensitivity Labels | Core use case for cross-tenant deployment |
| Exchange policies | Transport Rules, Anti-phishing, Safe Links | Org-level policies transfer cleanly |
| Teams policies | Meeting, Messaging, Calling policies | Policy definitions are portable |
| SharePoint settings | Sharing, Access Control, Browser Idle | Tenant-level settings |
| Intune policies | Compliance, Configuration profiles | Policy definitions are portable |
| Compliance | Retention policies, Compliance tags | Label definitions transfer well |

### Resources That Are EXCLUDED Automatically

These are excluded by `Prepare-TargetConfig.ps1` because they are inherently tenant-specific:

| Resource | Reason |
|----------|--------|
| `AADServicePrincipal` | App registrations are unique per tenant |
| `AADApplication` | App registrations are tenant-bound |
| `AADTokenLifetimePolicy` | Often linked to specific apps |
| `O365OrgCustomizationSetting` | Triggers org customization, usually already enabled |

### Resources Requiring Manual Review Before Deployment

| Resource | Issue | Action |
|----------|-------|--------|
| `AADGroup` | Members, owners reference source tenant users | Exclude or manually fix membership |
| `EXOAcceptedDomain` | Domains must exist in target first | Add domains before deployment |
| `EXODistributionGroup` | Members reference source mailboxes | Exclude or manually fix |
| `SPOSite` | URLs contain source tenant domain | Exclude or remap URLs |
| `EXOSharedMailbox` | Mailbox-specific, has user references | Exclude in most cases |
| `AADNamedLocationPolicy` | May reference IP ranges specific to source | Review IP ranges |
| `AADConditionalAccessPolicy` | May reference groups/users by GUID | Remap GUIDs to target equivalents |

---

## 7. Safety Considerations

### Always Plan Before Apply

Never run Apply mode without first reviewing a Plan output. The Plan mode shows exactly which resources are not in desired state and would be modified.

### Conditional Access Policies

Conditional Access deployments can lock out users if misconfigured. Best practice: deploy CA policies in **Report-only** mode first, then switch to **Enabled** after validation. Use the `Filters` setting in the export config to filter by state.

### Rollback

M365DSC does not have native rollback. Before Apply:

1. **Export the target tenant** first using the same framework. This gives you a baseline to revert to.
2. Save the pre-deployment export as a tagged pipeline artifact.
3. If Apply causes issues, prepare the pre-deployment export and Apply it back.

### Test in a Dev Tenant First

If your organization has a dev/test M365 tenant, always deploy there first before touching production. The full flow:

```
Source Prod --> Export --> Deploy to Dev --> Validate --> Deploy to Prod
```

### Incremental Deployment

For initial deployment to a new tenant, consider deploying one workload set at a time rather than everything at once. Run Set 1 (Identity & Security) first, verify, then run Set 2 (Workloads & Collaboration).

---

## 8. Troubleshooting

### MOF Compilation Fails

- **Cause:** The exported PS1 references resources not available in the installed M365DSC version.
- **Fix:** Ensure the same M365DSC version is installed. Run `Update-M365DSCDependencies`.

### "Access Denied" During Test or Apply

- **Cause:** Missing API permissions on the target tenant app registration.
- **Fix:** Use `Update-M365DSCAllowedGraphScopes` with the specific resource names that failed, or check the permissions matrix in Section 3.

### "The term 'EXO...' is not recognized"

- **Cause:** Exchange Online PowerShell module not installed or the app does not have Exchange admin role.
- **Fix:** Run `Update-M365DSCDependencies`. Verify Exchange service principal and role membership.

### Resources Show as "Not in Desired State" After Apply

- **Cause:** Some resources take time to propagate (especially Exchange and SharePoint). Also, some resources require additional prerequisites (e.g., domains, licenses).
- **Fix:** Wait 5-10 minutes and re-run Verify mode. Check if the resource has unmet dependencies.

### Domain Replacement Missed Some References

- **Cause:** Custom domains embedded in resource properties (e.g., email addresses, URLs) were not covered by the `DomainMappings` setting.
- **Fix:** Add all custom domain pairs to `DomainMappings` in `DeploySettings.psd1`. Review the `.preparation.json` metadata for replacement counts.

### Certificate Authentication Fails

- **Cause:** Certificate not installed in the correct store, or the public key not uploaded to the app registration.
- **Fix:** Verify with:
  ```powershell
  Get-ChildItem Cert:\LocalMachine\My | Where-Object { $_.Thumbprint -eq "YOUR-THUMBPRINT" }
  ```
  Ensure the certificate is in `LocalMachine\My` (not `CurrentUser\My`) for service account scenarios.

---

## 9. File Reference

| File | Purpose |
|------|---------|
| `scripts/Prepare-TargetConfig.ps1` | AST-based config rewriting for target tenant (parameter-driven) |
| `scripts/Deploy-M365Config.ps1` | Compiles MOF, tests, and applies to target |
| `scripts/Convert-DscToYaml.ps1` | DSCParser-based YAML conversion (per-resource-type output) |
| `config/RequiredModules.psd1` | Dependency lock file (pinned module versions) |
| `config/DeploySettings.psd1.template` | Reference template for local deployment values |
| `azure-pipelines-deploy.yml` | Azure DevOps deployment pipeline |
| `docs/DeploymentGuide.md` | This document |
| `docs/SelfHostedAgentSetup.md` | Self-hosted agent provisioning guide |
| `docs/ParallelExecution.md` | Dual-agent parallel execution guide |
