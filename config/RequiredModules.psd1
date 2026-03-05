# ============================================================================
# M365DSC Framework — Dependency Lock File
# ============================================================================
# This manifest pins the exact versions of Microsoft365DSC and its critical
# sub-modules to ensure identical behavior between export and deployment
# environments.
#
# HOW TO UPDATE:
# 1. Install the desired M365DSC version on a test machine
# 2. Run: Get-Module Microsoft365DSC -ListAvailable | Select Version
# 3. Run: Get-M365DSCDependencies | Select ModuleName, RequiredVersion
# 4. Update the versions below
# 5. Test the full export + deployment cycle before committing
#
# The Install-Dependencies.ps1 script reads this file and installs these
# exact versions. Update-M365DSCDependencies is NOT called when this
# manifest is present — all versions are controlled here.
# ============================================================================

@{
    # --- Primary Module ---------------------------------------------------
    Microsoft365DSC = '1.25.205.1'

    # --- Microsoft Graph Modules ------------------------------------------
    'Microsoft.Graph.Authentication'          = '2.25.0'
    'Microsoft.Graph.Applications'            = '2.25.0'
    'Microsoft.Graph.Beta.DeviceManagement'   = '2.25.0'
    'Microsoft.Graph.Beta.Identity.DirectoryManagement' = '2.25.0'
    'Microsoft.Graph.Beta.Identity.Governance' = '2.25.0'
    'Microsoft.Graph.Beta.Identity.SignIns'   = '2.25.0'
    'Microsoft.Graph.Beta.Teams'              = '2.25.0'
    'Microsoft.Graph.DirectoryObjects'        = '2.25.0'
    'Microsoft.Graph.Groups'                  = '2.25.0'
    'Microsoft.Graph.Identity.DirectoryManagement' = '2.25.0'
    'Microsoft.Graph.Identity.Governance'     = '2.25.0'
    'Microsoft.Graph.Identity.SignIns'        = '2.25.0'
    'Microsoft.Graph.Planner'                 = '2.25.0'
    'Microsoft.Graph.Teams'                   = '2.25.0'
    'Microsoft.Graph.Users'                   = '2.25.0'

    # --- Workload Modules -------------------------------------------------
    'ExchangeOnlineManagement'                = '3.7.2'
    'MicrosoftTeams'                          = '6.7.0'
    'PnP.PowerShell'                          = '2.12.0'
    'Microsoft.PowerApps.Administration.PowerShell' = '2.0.200'

    # --- Security & Compliance --------------------------------------------
    'Az.Accounts'                             = '4.0.2'
    'Az.Resources'                            = '7.7.0'

    # --- Utility Modules --------------------------------------------------
    'DSCParser'                               = '2.0.0.21'
    'Microsoft.Online.SharePoint.PowerShell'  = '16.0.25409.12000'
    'MSCloudLoginAssistant'                   = '1.1.27'
    'ReverseDSC'                              = '2.0.0.21'
    'powershell-yaml'                         = '0.4.12'
}
