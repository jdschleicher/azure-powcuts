# ============================================================================
# azure-powcuts setup
# ============================================================================
# Run once after cloning, from any folder:
#
#   pwsh ./setup.ps1
#   pwsh ./setup.ps1 'https://dev.azure.com/myorg/My%20Project'
#
# Loads the suite from this clone and hands off to az-Initialize-AzurePowcuts
# (powcuts_by_cli/azdevops_setup.ps1), which installs what's missing, asks for
# your project URL, writes your PowerShell profile, and runs the first sync.
# Safe to re-run.

param(
    [Parameter(Position = 0)] [string] $ProjectUrl,
    [string] $ProfilePath
)

$minimumMajorVersion = 7

if ($PSVersionTable.PSVersion.Major -lt $minimumMajorVersion) {
    Write-Host "azure-powcuts needs PowerShell $minimumMajorVersion or later (this is $($PSVersionTable.PSVersion))." -ForegroundColor Red
    Write-Host "Install it from https://aka.ms/powershell, then run:  pwsh ./setup.ps1"
    exit 1
}

# Loading the suite normally kicks off the background sync and prints the
# activity digest. Neither belongs in the middle of setup, so both are switched
# off for the load and then put back exactly as they were.
$startupOptOutNames = @('AZ_DEVOPS_NO_AUTOSYNC', 'AZ_DEVOPS_NO_DIGEST')
$optOutOn           = '1'
$savedOptOuts       = @{}

foreach ($optOutName in $startupOptOutNames) {
    $savedOptOuts[$optOutName] = [Environment]::GetEnvironmentVariable($optOutName)
    Set-Item -Path "Env:$optOutName" -Value $optOutOn
}

try {
    . (Join-Path $PSScriptRoot 'azure_powcuts_home.ps1')
}
finally {
    foreach ($optOutName in $startupOptOutNames) {
        if ($null -eq $savedOptOuts[$optOutName]) {
            Remove-Item -Path "Env:$optOutName" -ErrorAction SilentlyContinue
        } else {
            Set-Item -Path "Env:$optOutName" -Value $savedOptOuts[$optOutName]
        }
    }
}

if (-not (Get-Command az-Initialize-AzurePowcuts -ErrorAction SilentlyContinue)) {
    Write-Host "azure-powcuts did not load from $PSScriptRoot - is the clone complete?" -ForegroundColor Red
    exit 1
}

$setupArgs = @{}

if ($ProjectUrl) {
    $setupArgs['ProjectUrl'] = $ProjectUrl
}

if ($ProfilePath) {
    $setupArgs['ProfilePath'] = $ProfilePath
}

az-Initialize-AzurePowcuts @setupArgs
