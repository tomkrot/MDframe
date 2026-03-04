# M365DSC Export & Deployment Framework

A production-grade framework for exporting Microsoft 365 tenant configurations using Microsoft365DSC, with Azure DevOps pipeline integration, parallel export support, per-resource timing, delta change tracking, and cross-tenant deployment.

---

## Overview

This framework provides two pipelines:

**Export Pipeline** (`azure-pipelines.yml`) — captures your tenant's M365 configuration daily:
1. Export M365 tenant configuration using dynamic workload discovery with per-resource timing
2. Compile the exported PowerShell configuration to MOF format
3. Convert MOF files to human-readable YAML with syntax validation
4. Compare current export against previous baseline (delta report)
5. Store all outputs as versioned artifacts in Azure DevOps

**Deployment Pipeline** (`azure-pipelines-deploy.yml`) — applies captured configuration to a different tenant:
1. Download exported artifacts from the export pipeline
2. Rewrite all credential and domain references for the target tenant
3. Plan: compile to MOF and run `Test-DscConfiguration` (dry run showing what would change)
4. Apply: push configuration via `Start-DscConfiguration` with post-apply verification

## Architecture

```
                        EXPORT PIPELINE
 =======================================================================
  STAGE 1: Export (parallel)            STAGE 2: Consolidate
 -----------------------------------------------------------------------

  JOB 1 - Identity & Security          After both jobs finish:
  (Workloads: AAD, SC)
  +---------------------------+         +---------------------------+
  | Install Deps              |         | Download Set 1 artifacts  |
  | Clean DSC Aliases         |         | Download Set 2 artifacts  |
  | Export w/ retry + timing  |         | Merge timing summaries    |
  | Compile -> MOF            |         | Download previous run     |
  | Convert -> YAML + validate|         | Generate Delta Report     |
  | Publish artifacts         |         | Publish consolidated +    |
  +---------------------------+         |   delta artifacts         |
                                        +---------------------------+
  JOB 2 - Workloads & Collab
  (Workloads: EXO, SPO, OD,
   Teams, Intune, O365, PP)
  +---------------------------+
  | (same flow as Job 1)      |
  +---------------------------+


                      DEPLOYMENT PIPELINE
 =======================================================================
  STAGE 1: Prepare      STAGE 2: Plan       STAGE 3: Apply
 -----------------------------------------------------------------------
  Download exported      Compile MOF          (Approval gate)
  artifacts              Test-DscConfig       Start-DscConfig
  Rewrite credentials    Drift report         Post-apply verify
  Exclude tenant-specific                     Publish results
  Publish prepared
```

## Directory Structure

```
M365DSC-ExportFramework/
+-- README.md                              # This file
+-- azure-pipelines.yml                    # Export pipeline (parallel jobs + delta)
+-- azure-pipelines-deploy.yml             # Deployment pipeline (Plan + Apply)
+-- .gitignore
+-- config/
|   +-- ExportSettings-Set1.psd1           # Workloads: AAD, SC
|   +-- ExportSettings-Set2.psd1           # Workloads: EXO, SPO, Teams, Intune, etc.
|   +-- DeploySettings.psd1.template       # Template for cross-tenant deployment
+-- scripts/
|   +-- Install-Dependencies.ps1           # M365DSC module installation
|   +-- Export-M365Config.ps1              # Per-resource export with timing + retry
|   +-- Compile-MofFile.ps1               # PS1 -> MOF compilation
|   +-- Convert-MofToYaml.ps1             # MOF -> YAML conversion + validation
|   +-- New-DeltaReport.ps1               # Delta report via New-M365DSCDeltaReport
|   +-- Prepare-TargetConfig.ps1          # Rewrite config for target tenant
|   +-- Deploy-M365Config.ps1             # Compile, test, and apply to target
+-- docs/
|   +-- SelfHostedAgentSetup.md           # Agent provisioning guide (start here)
|   +-- DeploymentGuide.md               # Cross-tenant deployment guide
|   +-- ParallelExecution.md             # Dual-agent parallel execution guide
```

---

## Quick Start

### Option A: Microsoft-Hosted Agent (Simplest)

Works out of the box with `windows-latest`. No machine provisioning needed, but you pay per pipeline minute and cannot install persistent certificates.

1. Push this framework to your Azure DevOps repo
2. Create Variable Group `M365DSC-Credentials` with: `ApplicationId`, `TenantId`, `CertificateThumbprint`
3. Create the pipeline from `azure-pipelines.yml`
4. Run it

### Option B: Self-Hosted Agent (Recommended for Production)

Persistent certificates, faster runs (no module re-install), and true parallel export with two agents.

1. Follow **[docs/SelfHostedAgentSetup.md](docs/SelfHostedAgentSetup.md)** to provision a Windows Server with:
   - PowerShell 5.1 + 7, .NET 4.8+, WinRM, Git
   - Microsoft365DSC + all dependencies (pinned version)
   - DSC LCM configured in Push/ApplyAndMonitor mode
   - One or two Azure DevOps agent instances
   - Authentication certificates in `Cert:\LocalMachine\My`
2. Update `azure-pipelines.yml`: change `pool: vmImage: 'windows-latest'` to `pool: name: 'M365DSC-AgentPool'`
3. Create Variable Group `M365DSC-Credentials` with: `ApplicationId`, `TenantId`, `CertificateThumbprint`
4. Create the pipeline and run it

---

## Export Features

### Dynamic Component Discovery

Config files use `Workloads` instead of hardcoded component lists. As Microsoft adds new DSC resources, they are picked up automatically:

```powershell
# ExportSettings-Set1.psd1
Workloads = @('AAD', 'SC')
ExcludeComponents = @('AADUser', 'AADServicePrincipal')
```

### Adaptive Throttling with Retry

Each component is exported individually with configurable retry logic for transient failures (HTTP 429, 503, timeouts). `MaxProcesses` is reduced to 8 in parallel mode to avoid API "noisy neighbor" issues:

```powershell
MaxProcesses  = 8
RetryCount    = 2
RetryDelaySec = 30
```

### Per-Resource Timing

Every resource export is individually timed. The timing report (JSON) includes Top10Slowest, Top5Fastest, average duration, and is sorted slowest-first for bottleneck identification. Use this data to rebalance component distribution between Set1 and Set2.

### Delta Reports

The Consolidate stage downloads the previous successful run's artifacts and uses `New-M365DSCDeltaReport` to generate an HTML diff. Reviewers see exactly what changed since the last export without reading thousands of lines of YAML.

### Azure DevOps Native Logging

All errors and warnings use `##vso[task.logissue]` commands, making failures visible directly in the pipeline UI summary rather than buried in log files.

### YAML Validation

After MOF-to-YAML conversion, a validation step checks every output file using the `powershell-yaml` module (with structural fallback if unavailable). Invalid files are flagged with `##vso[task.logissue type=warning]`.

### Pipeline Artifacts

Each export run produces:

| Artifact | Contents |
|----------|----------|
| `M365-Set1-IdentitySecurity-{BuildNumber}` | Set 1 exported PS1, MOF, YAML, timing report |
| `M365-Set2-WorkloadsCollaboration-{BuildNumber}` | Set 2 exported PS1, MOF, YAML, timing report |
| `M365-ConsolidatedSummary-{BuildNumber}` | Merged timing, combined summary from both sets |
| `M365-DeltaReport-{BuildNumber}` | HTML delta report vs previous run |

---

## Cross-Tenant Deployment

Exported configurations can be deployed to a different tenant using the deployment workflow:

1. **Prepare** (`Prepare-TargetConfig.ps1`): Rewrites all TenantId, ApplicationId, CertificateThumbprint, and domain references to target tenant values. Excludes tenant-specific resources (app registrations, service principals). Supports custom domain mappings.

2. **Plan** (`Deploy-M365Config.ps1 -Mode Plan`): Compiles to MOF and runs `Test-DscConfiguration` to show exactly what would change — no modifications are made. Produces a JSON drift report.

3. **Apply** (`Deploy-M365Config.ps1 -Mode Apply`): Pushes configuration via `Start-DscConfiguration`, then re-tests to verify compliance.

The deployment pipeline (`azure-pipelines-deploy.yml`) uses an Azure DevOps Environment with approval gates so Apply never runs without human review.

For full setup instructions including the API permissions matrix, certificate setup, licensing requirements, and what deploys cleanly vs what needs manual review, see **[docs/DeploymentGuide.md](docs/DeploymentGuide.md)**.

### Quick Start (Local Deployment)

```powershell
# 1. Copy and fill in target tenant values
Copy-Item config/DeploySettings.psd1.template config/DeploySettings.psd1
# Edit DeploySettings.psd1 with your source and target tenant details

# 2. Prepare the exported config for target
.\scripts\Prepare-TargetConfig.ps1 `
    -SourceConfigPath ".\artifacts\M365Config-Set1.ps1" `
    -OutputPath ".\deploy\M365Config-Set1-Target.ps1" `
    -DeploySettingsPath ".\config\DeploySettings.psd1"

# 3. Plan (dry run)
.\scripts\Deploy-M365Config.ps1 `
    -ConfigPath ".\deploy\M365Config-Set1-Target.ps1" `
    -Mode Plan -OutputPath ".\deploy\plan" `
    -ApplicationId "TARGET-APP-ID" `
    -TenantId "TARGET-TENANT-ID" `
    -CertificateThumbprint "TARGET-THUMBPRINT"

# 4. Review drift report
Get-Content .\deploy\plan\logs\drift_report.json | ConvertFrom-Json | Format-List

# 5. Apply (after reviewing plan output)
.\scripts\Deploy-M365Config.ps1 `
    -ConfigPath ".\deploy\M365Config-Set1-Target.ps1" `
    -Mode Apply -OutputPath ".\deploy\apply" `
    -ApplicationId "TARGET-APP-ID" `
    -TenantId "TARGET-TENANT-ID" `
    -CertificateThumbprint "TARGET-THUMBPRINT" -Force
```

---

## Prerequisites

### Entra ID App Registration

Both the source (export) and target (deploy) tenants need an app registration with:

1. Certificate-based authentication (recommended) or application secret
2. Application-type API permissions for each workload — see the permissions matrix in [docs/DeploymentGuide.md](docs/DeploymentGuide.md) Section 3
3. Admin consent granted for all permissions
4. For Exchange/Compliance workloads: service principal registered in Exchange Online with appropriate admin role

### Azure DevOps Setup

**For Export Pipeline:**

1. Create Variable Group `M365DSC-Credentials` with: `ApplicationId`, `TenantId`, `CertificateThumbprint`
2. Push the framework to your Azure DevOps repo
3. Create the pipeline from `azure-pipelines.yml`
4. Optionally configure the schedule (default: daily 2 AM UTC)

**For Deployment Pipeline:**

1. Create Variable Group `M365DSC-Source-Credentials` with: `SourceTenantId`, `SourceApplicationId`, `SourceCertificateThumbprint`, `SourceDomain`, `TargetDomain`
2. Create Variable Group `M365DSC-Target-Credentials` with: `TargetApplicationId`, `TargetTenantId`, `TargetCertificateThumbprint`
3. Create Environment `M365-Target-Production` with an approval gate
4. Create the pipeline from `azure-pipelines-deploy.yml`
5. Set the `exportPipelineId` variable to the definition ID of your export pipeline

### Self-Hosted Agent (if not using Microsoft-hosted)

See **[docs/SelfHostedAgentSetup.md](docs/SelfHostedAgentSetup.md)** for complete provisioning instructions covering:

- Machine sizing (4+ vCPU, 8+ GB RAM, Windows Server 2022)
- OS preparation (WinRM, PS 5.1 + 7, .NET 4.8+, Git, execution policy)
- M365DSC installation with version pinning and dependency resolution
- DSC LCM configuration (Push mode, ApplyAndMonitor)
- Agent pool creation and PAT generation
- Single and dual agent installation as Windows services
- Certificate import and private key permissions
- Ongoing maintenance (module updates, disk cleanup, certificate renewal)

---

## Customizing Component Sets

Edit the `.psd1` files in `config/` to adjust workloads. The `Workloads` array uses prefix matching against all available M365DSC resources:

```powershell
# Discover what resources exist for a workload prefix
Import-Module Microsoft365DSC
Get-M365DSCAllResources | Where-Object { $_ -like "AAD*" }
```

Use `ExcludeComponents` to skip high-volume or problematic resources. Ensure no component appears in both sets to avoid redundant API calls.

---

## Troubleshooting

**Authentication failures**: Verify the certificate is in `Cert:\LocalMachine\My`, the thumbprint matches the app registration, and admin consent is granted. Test with `Connect-MgGraph` directly.

**DSC alias conflicts**: The pipeline includes alias cleanup steps. If issues persist, check for conflicting DSC module versions with `Get-Module -ListAvailable | Where-Object Name -like '*DSC*'`.

**Export timeouts**: Reduce components in the affected set's config file, increase `timeoutInMinutes` in the pipeline YAML, or move slow resources to `ExcludeComponents`.

**API throttling (429 errors)**: Reduce `MaxProcesses` from 8 to 4. The retry logic handles transient 429s automatically, but sustained throttling means too many concurrent API calls.

**MOF compilation fails**: Ensure the same M365DSC version is used for export and deployment. Check `ExportSummary-Set*.json` for the version used.

**Single agent queuing**: If both export jobs queue rather than run in parallel, you need a second agent instance. See [docs/ParallelExecution.md](docs/ParallelExecution.md).

**WinRM errors during Apply**: Run `Enable-PSRemoting -Force` and verify `Get-DscLocalConfigurationManager` returns settings without errors.

---

## Documentation Index

| Document | Description |
|----------|-------------|
| [docs/SelfHostedAgentSetup.md](docs/SelfHostedAgentSetup.md) | Complete agent machine provisioning from scratch |
| [docs/DeploymentGuide.md](docs/DeploymentGuide.md) | Cross-tenant deployment: permissions, setup, walkthrough, safety |
| [docs/ParallelExecution.md](docs/ParallelExecution.md) | Dual-agent setup for parallel export jobs |

## License

MIT License
