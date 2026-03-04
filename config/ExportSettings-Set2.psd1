@{
    # ===========================================
    # SET 2: Workloads & Collaboration
    # ===========================================
    # Uses Workloads for dynamic component discovery.
    # Runs in parallel with Set 1.

    SetName = 'WorkloadsCollaboration'

    # Dynamic discovery: all resources matching these workload prefixes
    Workloads = @(
        'EXO'      # Exchange Online
        'SPO'      # SharePoint Online
        'OD'       # OneDrive
        'Teams'    # Microsoft Teams
        'Intune'   # Microsoft Intune
        'O365'     # Office 365 tenant-level settings
        'PP'       # Power Platform
        'Planner'  # Microsoft Planner
    )

    # Exclude high-volume, slow, or known-problematic resources
    ExcludeComponents = @(
        'SPOSite'              # Very high instance count, extremely slow
        'SPOPropertyBag'       # Low value, slow enumeration
        'EXOMailbox'           # Per-user resource, massive in large tenants
        'EXODistributionGroup' # Can be thousands, consider exporting separately
        'TeamsTeam'            # High volume in large orgs
        'TeamsChannel'         # Nested under Teams, very high volume
    )

    Filters = @{
        # EXOTransportRule = "State eq 'Enabled'"
    }

    # Reduced from 16 to 8 for parallel mode to avoid API throttling
    MaxProcesses = 8

    # Number of retry attempts per component on transient failure
    RetryCount    = 2
    RetryDelaySec = 30

    GenerateDeltaReport = $false
}
