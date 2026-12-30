# ============================================================================
# azure-powcuts entry point
# ============================================================================
# Dot-source this file from $profile. When bashcuts is also installed, load
# bashcuts FIRST: azdevops_views.ps1 adds its section to the Outlook day view
# at load time, and only if Register-OutlookDaySection already exists.

# Load order matters: pow_common first, localhost_viewer before both viewers.
$azurePowcutsFiles = @(
    'pow_common.ps1'
    'azdevops_db.ps1'
    'azdevops_auth.ps1'
    'azdevops_paths.ps1'
    'azdevops_sync.ps1'
    'azdevops_views.ps1'
    'azdevops_workitems.ps1'
    'azdevops_find.ps1'
    'azdevops_classification.ps1'
    'azdevops_create_pickers.ps1'
    'azdevops_create.ps1'
    'azdevops_draft.ps1'
    'pow_timer.ps1'
    'azdevops_team.ps1'
    'azdevops_unplanned.ps1'
    'azdevops_schema.ps1'
    'azdevops_openers.ps1'
    'azdevops_projects.ps1'
    'azdevops_setup.ps1'
    'azdevops_help.ps1'
    'localhost_viewer.ps1'
    'azresources_data.ps1'
    'azresources_views.ps1'
    'azresources_viewer.ps1'
    'daily_viewer.ps1'
)

foreach ($azurePowcutsFile in $azurePowcutsFiles) {
    $azurePowcutsPath = Join-Path $PSScriptRoot "powcuts_by_cli/$azurePowcutsFile"

    if (Test-Path -LiteralPath $azurePowcutsPath) {
        . $azurePowcutsPath
    } else {
        Write-Host "azure-powcuts: missing $azurePowcutsFile" -ForegroundColor Yellow
    }
}

Remove-Variable -Name azurePowcutsFiles, azurePowcutsFile, azurePowcutsPath -ErrorAction SilentlyContinue

# On shell open: silently refresh the Azure DevOps cache in the background when
# it's stale. Invoked here (after every azdevops_*.ps1 file is dot-sourced) so
# Get-AzDevOpsActiveProjectSlug is defined and the staleness check targets the
# active project's cache. Wrapped so a failure can never break profile load.
if (Get-Command Start-AzDevOpsBackgroundSync -ErrorAction SilentlyContinue) {
    try {
        Start-AzDevOpsBackgroundSync
    }
    catch {
        # swallow — the on-open refresh is best-effort and must not break the shell
    }
}

# On shell open: print a compact Azure DevOps activity digest (new comments,
# new items this week, open commented stories) from the cache. Non-blocking,
# cache-only, and a silent no-op when the cache is absent. Set
# $env:AZ_DEVOPS_NO_DIGEST to opt out. The wrapper swallows its own errors so a
# digest failure can never break profile load.
if (Get-Command Invoke-AzDevOpsStartupDigest -ErrorAction SilentlyContinue) {
    Invoke-AzDevOpsStartupDigest
}
