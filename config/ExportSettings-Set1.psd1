@{
    # ===========================================
    # SET 1: Identity & Security
    # ===========================================
    # Uses Workloads for dynamic component discovery.
    # As Microsoft adds new DSC resources under AAD/SC prefixes,
    # they are picked up automatically.
    # Runs in parallel with Set 2.

    SetName = 'IdentitySecurity'

    # Dynamic discovery: all resources matching these workload prefixes
    Workloads = @(
        'AAD'   # Azure AD / Entra ID (Conditional Access, Groups, Roles, etc.)
        'SC'    # Security & Compliance (DLP, Sensitivity Labels, Retention, etc.)
    )

    # Exclude high-volume or noisy resources that slow down exports
    ExcludeComponents = @(
        'AADUser'                  # Extremely high instance count in most tenants
        'AADServicePrincipal'      # Can be thousands of entries, very slow
    )

    Filters = @{
        # AADConditionalAccessPolicy = "state eq 'enabled'"
    }

    # Reduced from 16 to 8 for parallel mode to avoid API throttling
    # Increase to 12-16 if running this set alone
    MaxProcesses = 8

    # Number of retry attempts per component on transient failure (429, 503, timeout)
    RetryCount    = 2
    RetryDelaySec = 30

    GenerateDeltaReport = $false
}
