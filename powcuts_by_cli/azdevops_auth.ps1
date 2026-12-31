# ============================================================================
# Azure DevOps Work-Item Shortcuts
# ============================================================================
#
# Foundation file for Azure DevOps work-item navigation shortcuts.
#
# User-facing functions:
#   az-Connect-AzDevOps            - interactive first-run auth + setup helper
#                                    (run once on a fresh machine, or any time
#                                    auth feels stale)
#   az-Test-AzDevOpsAuth           - silent yes/no auth assertion intended for
#                                    callers in later AzDevOps commands;
#                                    returns $true / $false
#   az-Open-HierarchyWiqls - open each ~/.bashcuts-az-devops-app/config/
#                                    queries/{epics,features,user-stories}.wiql
#                                    in the default editor (seeds the defaults
#                                    on first run)
#
# Step functions invoked by az-Connect-AzDevOps (also exposed for direct use,
# e.g. to debug a single failing step). Each returns a [PSCustomObject]
# with Ok (bool) and FailMessage (string or $null) properties, and prints
# its own status. Get-AzDevOpsConnectSteps picks the list by transport.
#
# With the az CLI (the default):
#   az-Confirm-AzDevOpsCli              - CLI on PATH + version echo; offers install
#   az-Confirm-AzDevOpsExtension        - azure-devops extension; offers install
#   az-Confirm-AzDevOpsEnvVars          - optional $profile env vars
#   az-Confirm-AzDevOpsProjectMap       - opt-in multi-project map
#   az-Confirm-AzDevOpsLogin            - az login session; offers login
#   az-Set-AzDevOpsDefaults             - az devops configure --defaults
#   az-Confirm-AzDevOpsQueryFiles       - seed ~/.bashcuts-az-devops-app/config WIQL files
#   az-Confirm-AzDevOpsSmokeQuery       - "assigned to me" smoke query
#
# In token mode ($env:AZ_DEVOPS_TRANSPORT = 'rest') the CLI, extension, login,
# and defaults steps are replaced by:
#   az-Confirm-AzDevOpsToken            - a Personal Access Token is set
#   az-Confirm-AzDevOpsOrgProject       - organization URL and project resolve
#
# Diagnostic helpers (az-Test-AzDevOpsAuth is silent except for one hint line
# in token mode when no token is set):
#   Test-AzDevOpsAuthLive            - silent: transport present + smoke query answers
#   Invoke-AzDevOpsSmokeProbe        - the smoke query, returning { Count; Error }
#   Test-AzDevOpsCliPresent          - is the `az` CLI on PATH?
#   Test-AzDevOpsExtensionInstalled  - is the `azure-devops` extension installed?
#   Get-AzDevOpsMissingEnvVars       - returns array of required env vars not set
#   Test-AzDevOpsLoggedIn            - does `az account show` succeed?
#   Invoke-AzDevOpsSmokeQuery        - runs WIQL "items assigned to me",
#                                       returns count or $null on failure
#
# Required setup (run once):
#   az devops configure --defaults organization=https://dev.azure.com/myorg project="My Project"
#   (or run az-Connect-AzDevOps which walks you through this interactively)
#
# Optional $profile environment variables:
#
#   $env:AZ_USER_EMAIL = 'user@example.com'              # your AAD email (mentions WIQL)
#   $env:AZ_AREA       = 'My Project\My Team'            # default area path (hierarchy WIQL)
#   $env:AZ_ITERATION  = 'My Project\Sprint 42'          # default iteration (work item creation)
#
# Prereqs:
#   - Azure CLI        : https://aka.ms/installazurecli
#   - azure-devops ext : az extension add --name azure-devops
#
# First-run:
#   PS> az-Initialize-AzurePowcuts   (azdevops_setup.ps1 - does the whole setup)
#   PS> az-Connect-AzDevOps          (check only)
#
# ----------------------------------------------------------------------------
# Verb coverage matrix (az-Get- / az-Show- / az-Find- across nouns)
#
# Verb contracts:
#   az-Get-*   - returns [PSCustomObject] rows for the pipeline; may also open
#                Show-AzDevOpsRows -PassThru so the same call doubles as an
#                interactive grid (Assigned / Mentions).
#   az-Show-*  - writes a human-readable view (tree / board / table); no
#                pipeline data.
#   az-Find-*  - interactive drill-down via Out-ConsoleGridView; emits the
#                picked value(s) on the pipeline. Prints an install hint and
#                returns when Microsoft.PowerShell.ConsoleGuiTools is missing.
#
# Coverage:
#                          Get-                  Show-                Find-
#   Project                Projects              Project              Project
#   Work Item (hierarchy)  --                    Tree, Board          WorkItem, Text
#   Work Item (assigned)   Assigned [pickable]   --                   --
#   Work Item (mentions)   Mentions [pickable]   --                   --
#   Area                   Areas                 Areas                Area
#   Iteration              Iterations            Iterations           Iteration
#   Cache                  CacheStatus           --                   --
#   Schema                 Schema                --                   --
#
# Deliberately-empty cells:
#   Assigned / Mentions Show-: az-Get-* already grid-renders; Show- would dupe.
#   Cache / Schema Show- / Find-: no tree to drill, no pick semantics.
#   Hierarchy Get-: Tree and Board cover the listing surface; Find- emits IDs.
# ============================================================================


# ---------------------------------------------------------------------------
# Silent diagnostic helpers (no I/O; safe for az-Test-AzDevOpsAuth callers)
# ---------------------------------------------------------------------------

function Test-AzDevOpsCliPresent {
    return [bool](Get-Command az -ErrorAction SilentlyContinue)
}


function Test-AzDevOpsTransportPresent {
    # The local, no-network precondition for talking to Azure DevOps at all:
    # the `az` CLI on PATH, or - in REST mode - a token in the environment.
    if (Test-AzDevOpsRestTransport) {
        $token    = Get-AzDevOpsRestToken
        $hasToken = [bool]$token
        return $hasToken
    }

    $hasCli = Test-AzDevOpsCliPresent
    return $hasCli
}


function Get-AzDevOpsAuthFixHint {
    # What to tell the user when the auth gate fails, per transport.
    if (Test-AzDevOpsRestTransport) {
        $tokenVariable   = $script:AzDevOpsRestTokenEnvVar
        $orgVariable     = $script:AzDevOpsOrgEnvVar
        $projectVariable = $script:AzDevOpsProjectEnvVar

        $readScope     = $script:AzDevOpsRestScopeWorkItems
        $writeScope    = $script:AzDevOpsRestScopeWorkItemsWrite
        $teamScope     = $script:AzDevOpsRestScopeProjectTeam
        $identityScope = $script:AzDevOpsRestScopeIdentity
        $scopeHint     = "$readScope to view and sync work items; $writeScope to create, update, comment, or link; $teamScope and $identityScope for the team roster and @-mentions"

        return "Check `$env:$tokenVariable (a valid token - $scopeHint), `$env:$orgVariable, and `$env:$projectVariable."
    }

    return 'Run az-Connect-AzDevOps.'
}


function Get-AzDevOpsTransportMissingReason {
    # Why Test-AzDevOpsTransportPresent said no, per transport.
    if (Test-AzDevOpsRestTransport) {
        return 'no REST token is set'
    }

    return 'az CLI not found on PATH'
}


function Test-AzDevOpsExtensionInstalled {
    $name = az extension list --query "[?name=='azure-devops'].name" -o tsv 2>$null
    return ($LASTEXITCODE -eq 0 -and $name -eq 'azure-devops')
}


function Test-AzDevOpsLoggedIn {
    $null = az account show 2>$null
    return ($LASTEXITCODE -eq 0)
}


$script:AzDevOpsSmokeWiql = 'Select [System.Id] From WorkItems Where [System.AssignedTo] = @Me'


function Invoke-AzDevOpsSmokeProbe {
    # Runs the "assigned to me" smoke query on the active transport. Returns
    # { Count; Error }: Count is $null on failure, and Error then carries the
    # transport's message (already masked in REST mode) so a setup step can
    # show why.
    $result = Invoke-AzDevOpsBoardsQuery -Wiql $script:AzDevOpsSmokeWiql

    $probe = [PSCustomObject]@{
        Count = $null
        Error = "$($result.Error)"
    }

    if ($result.ExitCode -ne 0) {
        return $probe
    }

    try {
        $items       = $result.Json | ConvertFrom-Json
        $probe.Count = @($items).Count
    }
    catch {
        $probe.Error = 'The smoke query returned something that is not JSON.'
    }

    return $probe
}


function Invoke-AzDevOpsSmokeQuery {
    # The number of work items assigned to you, or $null when the query fails.
    $probe = Invoke-AzDevOpsSmokeProbe
    return $probe.Count
}


# In-session auth memo. Assert-AzDevOpsAuthOrAbort is the prologue for every
# az-Sync / schema command, where az-Test-AzDevOpsAuth proves auth with a live
# `az boards query` @Me smoke test - a network round-trip on the start of those
# commands. The az-New-AzDevOps* creators call the gate with -SkipLiveProbe, so
# they never fire that smoke query (the create call that follows is their own
# auth check). Once auth is proven we record the time and short-circuit the
# re-check for AzDevOpsAuthMemoTtlMinutes. Success only: failures are never
# memoized, so fixing auth and retrying re-checks instantly. Bounded by a TTL
# (not session-forever) so a token that expires mid-session is re-verified
# within the window rather than masked until a new shell.
$script:AzDevOpsAuthOkAt = $null
$script:AzDevOpsAuthMemoTtlMinutes = 10


function Clear-AzDevOpsAuthMemo {
    # Private. Forgets the proven-auth timestamp so the next gate re-runs the
    # live smoke test. Called on connect and on project switch.
    $script:AzDevOpsAuthOkAt = $null
}


function Set-AzDevOpsAuthOk {
    # Private. Records "auth proven now" so subsequent gates short-circuit.
    $script:AzDevOpsAuthOkAt = Get-Date
}


function Test-AzDevOpsAuthMemoValid {
    # Private. True when auth was proven within the TTL window.
    if ($null -eq $script:AzDevOpsAuthOkAt) {
        return $false
    }

    $age = (Get-Date) - $script:AzDevOpsAuthOkAt
    $valid = $age.TotalMinutes -lt $script:AzDevOpsAuthMemoTtlMinutes
    return $valid
}


function Get-AzDevOpsTokenMissingHint {
    # Printed by az-Test-AzDevOpsAuth and the connect flow's token step when
    # no token is set. (The abort gate words its own line.)
    $tokenVariable = $script:AzDevOpsRestTokenEnvVar
    $hint          = "No token set - put an Azure DevOps Personal Access Token in `$env:$tokenVariable (see 'Token mode' in the README)."

    return $hint
}


function Test-AzDevOpsAuthLive {
    # Silent: the transport is there (az CLI, or a token in REST mode) and the
    # smoke query answers. The gate calls this so it can print its own line.
    if (-not (Test-AzDevOpsTransportPresent)) {
        return $false
    }

    $count = Invoke-AzDevOpsSmokeQuery
    if ($null -eq $count) {
        return $false
    }

    return $true
}


function az-Test-AzDevOpsAuth {
    # Boolean diagnostic. Silent, with one exception: in REST mode with no
    # token it says so, since the bare $false would otherwise look like a
    # failed sign-in.
    $isRestWithoutToken = (Test-AzDevOpsRestTransport) -and (-not (Test-AzDevOpsTransportPresent))
    if ($isRestWithoutToken) {
        $hint = Get-AzDevOpsTokenMissingHint
        Write-Host $hint -ForegroundColor Yellow
        return $false
    }

    $isAuthenticated = Test-AzDevOpsAuthLive
    return $isAuthenticated
}


function Assert-AzDevOpsAuthOrAbort {
    # Standard auth-test-and-abort prologue used by every command that calls
    # az on the user's behalf (az-Sync-AzDevOpsCache, az-New-AzDevOpsUserStory,
    # az-Initialize-AzDevOpsSchema, az-Test-AzDevOpsSchema). Returns $true when
    # auth is good. On failure, prints one "<command> aborted - <why>. <fix>"
    # line - the transport is missing (no az CLI, or no token in REST mode), or
    # the smoke query failed - and returns $false so callers
    # `if (-not (Assert-...)) { return }`.
    #
    # -SkipLiveProbe suppresses the live `az boards query` @Me smoke test for
    # write commands (the az-New-AzDevOps* creators) where the create call that
    # immediately follows is itself the authoritative auth check - a separate
    # upfront probe is a redundant network round-trip there. With the switch
    # the gate only confirms the transport is there - the az CLI on PATH, or a
    # token in REST mode (a local lookup either way, no az process and no
    # request) - and trusts the create to surface any auth error via its own
    # STEP FAILED path. Read/sync commands omit the switch and keep failing
    # fast.
    param(
        [Parameter(Mandatory)] [string] $CommandName,
        [switch] $SkipLiveProbe
    )

    # No transport (no az CLI, or no token in REST mode) is a local fact: say
    # which, and make no request. Checked before the memo, so a token removed
    # since auth was last proven stops the command here instead of failing
    # once per call further in.
    if (-not (Test-AzDevOpsTransportPresent)) {
        Clear-AzDevOpsAuthMemo

        $missing = Get-AzDevOpsTransportMissingReason
        $fixHint = Get-AzDevOpsAuthFixHint
        Write-Host "$CommandName aborted - $missing. $fixHint" -ForegroundColor Red
        return $false
    }

    if (Test-AzDevOpsAuthMemoValid) {
        return $true
    }

    if ($SkipLiveProbe) {
        return $true
    }

    if (Test-AzDevOpsAuthLive) {
        Set-AzDevOpsAuthOk
        return $true
    }

    Clear-AzDevOpsAuthMemo
    $fixHint = Get-AzDevOpsAuthFixHint
    Write-Host "$CommandName aborted - az-Test-AzDevOpsAuth returned false. $fixHint" -ForegroundColor Red
    return $false
}


# ---------------------------------------------------------------------------
# Step functions invoked by az-Connect-AzDevOps. Each owns its print + I/O for
# one step and returns a [PSCustomObject] with Ok (bool) and FailMessage
# (string or $null) properties.
# ---------------------------------------------------------------------------

function New-AzDevOpsStepResult {
    param(
        [Parameter(Mandatory)] [bool] $Ok,
        $FailMessage = $null
    )
    return [PSCustomObject]@{ Ok = $Ok; FailMessage = $FailMessage }
}


function Read-AzDevOpsYesNo {
    # Y/n prompt used by Confirm-* steps that offer a remediation action.
    # Default-yes: returns $true on empty input or anything other than n/no,
    # $false on explicit refusal.
    #
    # -DefaultNo flips the default for prompts where declining is the safe
    # choice (e.g. the orphan path's "Create a new parent Feature now?"): the
    # hint becomes [y/N], empty input (Enter) means "no", and only an explicit
    # y/yes returns $true.
    param(
        [Parameter(Mandatory)] [string] $Prompt,
        [switch] $DefaultNo
    )

    if ($DefaultNo) {
        $resp = Read-Host "    $Prompt [y/N]"
        return ($resp -match '^(y|yes)$')
    }

    $resp = Read-Host "    $Prompt [Y/n]"
    return -not ($resp -match '^(n|no)$')
}


function Read-AzDevOpsValueOrDefault {
    # Free-text prompt with a pre-filled answer: shows the default in brackets
    # and returns it on Enter. Returns '' when the user enters nothing and
    # there is no default. The reply is trimmed.
    param(
        [Parameter(Mandatory)] [string] $Prompt,
        [string] $Default
    )

    $label = if ($Default) {
        "    $Prompt [$Default]"
    } else {
        "    $Prompt"
    }

    $resp = Read-Host $label
    if (-not $resp -or -not $resp.Trim()) {
        return $Default
    }

    $trimmed = $resp.Trim()
    return $trimmed
}


function Read-AzDevOpsNumberedPick {
    # Numbered Read-Host menu over a list of strings; returns the picked
    # string. Empty input returns $Default when one is supplied, otherwise the
    # prompt repeats until a number in range is entered.
    param(
        [Parameter(Mandatory)] [string] $Title,
        [Parameter(Mandatory)] [string[]] $Choices,
        [string] $Default
    )

    Write-Host ""
    Write-Host "    ${Title}:" -ForegroundColor Cyan

    for ($i = 0; $i -lt $Choices.Count; $i++) {
        Write-Host ("      {0}. {1}" -f ($i + 1), $Choices[$i])
    }

    $prompt = if ($Default) {
        "    Pick 1..$($Choices.Count) (Enter for '$Default')"
    } else {
        "    Pick 1..$($Choices.Count)"
    }

    $idx = 0
    while ($true) {
        $resp = Read-Host $prompt

        if (-not $resp -and $Default) {
            return $Default
        }

        if ([int]::TryParse($resp, [ref]$idx) -and $idx -ge 1 -and $idx -le $Choices.Count) {
            $picked = $Choices[$idx - 1]
            return $picked
        }

        Write-Host "      Please enter 1..$($Choices.Count)." -ForegroundColor Yellow
    }
}


function Get-AzDevOpsCliInstallPlan {
    # Private. How to get the Azure CLI onto this platform: the package manager
    # that can install it unattended (Tool is $null when there isn't one on
    # this machine), the arguments to pass it, and what to print otherwise.
    $windowsDocsUrl = 'https://aka.ms/installazurecli'
    $macDocsUrl     = 'https://aka.ms/installazurecli-mac'
    $linuxDocsUrl   = 'https://learn.microsoft.com/cli/azure/install-azure-cli-linux'

    if ($IsWindows) {
        $tool     = 'winget'
        $toolArgs = @('install', '--exact', '--id', 'Microsoft.AzureCLI')
        $manual   = 'winget install --exact --id Microsoft.AzureCLI'
        $docsUrl  = $windowsDocsUrl
    } elseif ($IsMacOS) {
        $tool     = 'brew'
        $toolArgs = @('install', 'azure-cli')
        $manual   = 'brew install azure-cli'
        $docsUrl  = $macDocsUrl
    } else {
        $tool     = $null
        $toolArgs = @()
        $manual   = 'curl -sL https://aka.ms/InstallAzureCLIDeb | sudo bash   # Debian / Ubuntu'
        $docsUrl  = $linuxDocsUrl
    }

    if ($tool -and -not (Get-Command $tool -ErrorAction SilentlyContinue)) {
        $tool = $null
    }

    $plan = [PSCustomObject]@{
        Tool     = $tool
        ToolArgs = $toolArgs
        Manual   = $manual
        DocsUrl  = $docsUrl
    }
    return $plan
}


function Update-AzDevOpsSessionPath {
    # Private. A Windows installer adds `az` to the registry PATH, which a
    # running session never re-reads. Append whatever the machine + user PATH
    # has that this session lacks, so the freshly-installed CLI resolves
    # without a restart. Entries only this process has (a venv, profile
    # additions) are kept. No-op elsewhere - brew installs into a folder
    # already on PATH.
    $windowsPlatform = 'Windows'

    if ((Get-AzDevOpsPlatform) -ne $windowsPlatform) {
        return
    }

    $pathSeparator = [System.IO.Path]::PathSeparator
    $machinePath   = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $userPath      = [Environment]::GetEnvironmentVariable('Path', 'User')

    $sessionEntries  = @($env:Path -split $pathSeparator | Where-Object { $_ })
    $registryEntries = @("$machinePath$pathSeparator$userPath" -split $pathSeparator | Where-Object { $_ })
    $missingEntries  = @($registryEntries | Where-Object { $sessionEntries -notcontains $_ })

    if ($missingEntries.Count -gt 0) {
        $env:Path = ($sessionEntries + $missingEntries) -join $pathSeparator
    }
}


function az-Confirm-AzDevOpsCli {
    if (-not (Test-AzDevOpsCliPresent)) {
        $plan = Get-AzDevOpsCliInstallPlan
        $installAccepted = $false

        if ($plan.Tool) {
            Write-Host "  !  az CLI not on PATH" -ForegroundColor Yellow
            $installAccepted = Read-AzDevOpsYesNo -Prompt "Install the Azure CLI now with '$($plan.Manual)'?"
        }

        if ($installAccepted) {
            $toolArgs = $plan.ToolArgs
            & $plan.Tool @toolArgs | Out-Host
            Update-AzDevOpsSessionPath
        }

        if (-not (Test-AzDevOpsCliPresent)) {
            Write-Host "  X az CLI not on PATH" -ForegroundColor Red
            Write-Host "    Install via: $($plan.Manual)"
            Write-Host "    Or see: $($plan.DocsUrl)"

            if ($installAccepted) {
                Write-Host "    If the install just finished, open a new terminal and run this again."
            }

            $missing = New-AzDevOpsStepResult -Ok $false -FailMessage 'az CLI missing'
            return $missing
        }
    }

    $azVersion = (az version --output json 2>$null | ConvertFrom-Json).'azure-cli'
    Write-Host "  OK  az CLI present (v$azVersion)" -ForegroundColor Green

    $present = New-AzDevOpsStepResult -Ok $true
    return $present
}


function az-Confirm-AzDevOpsExtension {
    if (-not (Test-AzDevOpsExtensionInstalled)) {
        Write-Host "  !  azure-devops extension not installed" -ForegroundColor Yellow
        if (-not (Read-AzDevOpsYesNo -Prompt 'Install now?')) {
            Write-Host "    Hint: az extension add --name azure-devops"
            return New-AzDevOpsStepResult -Ok $false -FailMessage 'extension missing'
        }
        az extension add --name azure-devops 2>&1 | Out-Host
        if (-not (Test-AzDevOpsExtensionInstalled)) {
            return New-AzDevOpsStepResult -Ok $false -FailMessage 'extension install failed'
        }
    }
    Write-Host "  OK  azure-devops extension installed" -ForegroundColor Green
    return New-AzDevOpsStepResult -Ok $true
}


function az-Confirm-AzDevOpsEnvVars {
    # Org and project come from `az devops configure --defaults` (the user's
    # Microsoft profile). AZ_USER_EMAIL and AZ_AREA are optional but improve
    # the mentions WIQL and hierarchy query respectively.
    if ($env:AZ_USER_EMAIL) {
        Write-Host "  OK  AZ_USER_EMAIL = $env:AZ_USER_EMAIL" -ForegroundColor Green
    } else {
        Write-Host "  --  AZ_USER_EMAIL not set (mentions WIQL will use '@' fallback)" -ForegroundColor DarkYellow
        Write-Host "      Add to `$profile: `$env:AZ_USER_EMAIL = 'you@example.com'"
    }

    if ($env:AZ_AREA) {
        Write-Host "  OK  AZ_AREA = $env:AZ_AREA" -ForegroundColor Green
    } else {
        Write-Host "  --  AZ_AREA not set (hierarchy WIQL token {{AZ_AREA}} will need manual edit)" -ForegroundColor DarkYellow
        Write-Host "      Add to `$profile: `$env:AZ_AREA = 'My Project\My Team'"
    }

    return New-AzDevOpsStepResult -Ok $true
}


function az-Confirm-AzDevOpsProjectMap {
    # Validates `$global:AzDevOpsProjectMap` when it's defined; silently passes
    # when it isn't (multi-project mode is opt-in). When the map is defined but
    # `$global:AzDevOpsDefaultProject` is unset, prompts the user with a numbered
    # menu of project names and calls az-Use-AzDevOpsProject -Quiet on the
    # choice. When the active project is missing required keys (Org / Project),
    # returns Ok=$false with a clear FailMessage so the orchestrator bails.
    if (-not (Get-Command Test-AzDevOpsProjectMapDefined -ErrorAction SilentlyContinue)) {
        Write-Host "  -- Skipped (multi-project resolver layer not loaded)" -ForegroundColor DarkGray
        return New-AzDevOpsStepResult -Ok $true
    }

    if (-not (Test-AzDevOpsProjectMapDefined)) {
        Write-Host "  -- Skipped (`$global:AzDevOpsProjectMap not defined - single-project mode)" -ForegroundColor DarkGray
        return New-AzDevOpsStepResult -Ok $true
    }

    $activeName = Get-AzDevOpsActiveProjectName
    if (-not $activeName) {
        Write-Host "  !  `$global:AzDevOpsProjectMap defined but no active project chosen" -ForegroundColor Yellow

        $names      = @($global:AzDevOpsProjectMap.Keys | Sort-Object)
        $activeName = Read-AzDevOpsNumberedPick -Title 'Available projects' -Choices $names
        az-Use-AzDevOpsProject -Name $activeName -Quiet
    }

    $config = Get-AzDevOpsActiveProjectConfig
    if ($null -eq $config) {
        return New-AzDevOpsStepResult -Ok $false -FailMessage "active project '$activeName' missing from `$global:AzDevOpsProjectMap"
    }

    foreach ($requiredKey in @('Org', 'Project')) {
        if (-not $config.ContainsKey($requiredKey) -or -not $config[$requiredKey]) {
            return New-AzDevOpsStepResult -Ok $false -FailMessage "project '$activeName' missing required key '$requiredKey' in `$global:AzDevOpsProjectMap"
        }
    }

    Write-Host "  OK  Active project: $activeName" -ForegroundColor Green
    return New-AzDevOpsStepResult -Ok $true
}


function az-Confirm-AzDevOpsLogin {
    if (-not (Test-AzDevOpsLoggedIn)) {
        Write-Host "  !  No active az login session" -ForegroundColor Yellow
        if (-not (Read-AzDevOpsYesNo -Prompt "Run 'az login' now?")) {
            Write-Host "    Hint: az login --allow-no-subscriptions"
            return New-AzDevOpsStepResult -Ok $false -FailMessage 'not logged in'
        }

        # An account that only uses Azure DevOps often has no Azure
        # subscription; without this flag az login ends with no account at all.
        az login --allow-no-subscriptions | Out-Host
        if (-not (Test-AzDevOpsLoggedIn)) {
            return New-AzDevOpsStepResult -Ok $false -FailMessage 'az login failed'
        }
    }
    $account = az account show --output json 2>$null | ConvertFrom-Json
    Write-Host "  OK  Logged in as $($account.user.name) (sub: $($account.name))" -ForegroundColor Green
    return New-AzDevOpsStepResult -Ok $true
}


function az-Set-AzDevOpsDefaults {
    # Shows the currently-configured az devops defaults (stored in the user's
    # Microsoft profile via `az devops configure --defaults`). Guides the user
    # to set them if either is missing; the smoke query in the next step will
    # surface auth/scope failures if defaults aren't pointing at a valid org.
    #
    # REST mode never reads `az devops configure`: the org and project come
    # from the env vars / project map, so this reports those instead.
    if (Test-AzDevOpsRestTransport) {
        $restStep = az-Confirm-AzDevOpsOrgProject
        return $restStep
    }

    $defaults = Get-AzDevOpsConfiguredDefaults

    if ($defaults.Org) {
        Write-Host "  OK  organization = $($defaults.Org)" -ForegroundColor Green
    } else {
        Write-Host "  !   organization not configured" -ForegroundColor Yellow
        Write-Host "      Run: az devops configure --defaults organization=https://dev.azure.com/myorg"
    }

    if ($defaults.Project) {
        Write-Host "  OK  project = $($defaults.Project)" -ForegroundColor Green
    } else {
        Write-Host "  !   project not configured" -ForegroundColor Yellow
        Write-Host "      Run: az devops configure --defaults project=`"My Project`""
    }

    return New-AzDevOpsStepResult -Ok $true
}


function az-Confirm-AzDevOpsQueryFiles {
    $init = Initialize-AzDevOpsQueryFiles

    $newlySeeded = @($init.Seeded | Where-Object { $_.Seeded })

    if ($newlySeeded.Count -gt 0) {
        foreach ($entry in $newlySeeded) {
            Write-Host "  OK  Wrote default $($entry.Name).wiql to $($entry.Path)" -ForegroundColor Green
        }
        Write-Host "      Edit these files to customize what az-Sync-AzDevOpsCache fetches." -ForegroundColor DarkGray
    } else {
        Write-Host "  OK  Query files at $($init.Paths.QueriesDir)" -ForegroundColor Green
    }

    $templateInit = Initialize-AzDevOpsFieldTemplates
    $newlyTemplated = @($templateInit.Seeded | Where-Object { $_.Seeded })

    if ($newlyTemplated.Count -gt 0) {
        foreach ($entry in $newlyTemplated) {
            Write-Host "  OK  Seeded $($entry.Name) at $($entry.Path)" -ForegroundColor Green
        }
        Write-Host "      Declare extra create-time fields in field-templates.json (az-Open-FieldTemplates)." -ForegroundColor DarkGray
    } else {
        Write-Host "  OK  Field-template config at $($templateInit.Paths.FieldTemplates)" -ForegroundColor Green
    }

    $bodyInit = Initialize-AzDevOpsBodyTemplates
    $newlyBodied = @($bodyInit.Seeded | Where-Object { $_.Seeded })

    if ($newlyBodied.Count -gt 0) {
        foreach ($entry in $newlyBodied) {
            Write-Host "  OK  Seeded $($entry.Name) at $($entry.Path)" -ForegroundColor Green
        }
        Write-Host "      Customize the User Story Description body in body-templates.json (az-Open-BodyTemplates)." -ForegroundColor DarkGray
    } else {
        Write-Host "  OK  Body-template config at $($bodyInit.Paths.BodyTemplates)" -ForegroundColor Green
    }

    $stepResult = New-AzDevOpsStepResult -Ok $true
    return $stepResult
}


function az-Open-HierarchyWiqls {
    # Opens all user-machine WIQL files (epics, features, user-stories,
    # assigned, mentions) in the OS default editor. Defensively seeds the
    # defaults via Initialize-AzDevOpsQueryFiles so a fresh machine that
    # skipped az-Connect-AzDevOps can still discover and customize the
    # queries in one step (no "file not found" detour).
    $init = Initialize-AzDevOpsQueryFiles

    foreach ($entry in $init.Seeded) {
        if ($entry.Seeded) {
            Write-Host "Wrote default $($entry.Name).wiql to $($entry.Path) - opening for editing" -ForegroundColor Green
        } else {
            Write-Host "Opening $($entry.Path)" -ForegroundColor DarkGray
        }

        Start-Process $entry.Path
    }
}


function Write-AzDevOpsStepFailure {
    # Prints a failed setup step - a red "X <headline>" line and an optional
    # indented hint - and returns the failed step result. FailMessage is what
    # the NOT READY verdict shows; it defaults to the headline.
    param(
        [Parameter(Mandatory)] [string] $Headline,
        [string] $Hint,
        [string] $FailMessage
    )

    Write-Host "  X $Headline" -ForegroundColor Red

    if ($Hint) {
        Write-Host "    $Hint"
    }

    $verdictText = if ($FailMessage) {
        $FailMessage
    } else {
        $Headline
    }

    $failed = New-AzDevOpsStepResult -Ok $false -FailMessage $verdictText
    return $failed
}


function az-Confirm-AzDevOpsToken {
    # REST mode step: a token is set. Only its presence is checked here (and
    # never its value printed); the smoke query proves it is valid.
    if (-not (Test-AzDevOpsTransportPresent)) {
        $hint    = Get-AzDevOpsTokenMissingHint
        $missing = Write-AzDevOpsStepFailure -Headline $hint -FailMessage 'no token set'
        return $missing
    }

    $tokenVariable = $script:AzDevOpsRestTokenEnvVar
    Write-Host "  OK  `$env:$tokenVariable is set" -ForegroundColor Green

    $present = New-AzDevOpsStepResult -Ok $true
    return $present
}


function az-Confirm-AzDevOpsOrgProject {
    # REST mode step: the organization URL and project the token will be sent
    # to. Both come from the env vars (or the active project map entry). The
    # organization is printed only once it has passed the transport's own
    # check, so a URL carrying credentials is never echoed.
    $orgVariable     = $script:AzDevOpsOrgEnvVar
    $projectVariable = $script:AzDevOpsProjectEnvVar
    $orgExample      = $script:AzDevOpsOrgUrlExample
    $scope           = Get-AzDevOpsRestScope
    $problem         = Get-AzDevOpsRestScopeProblem -Scope $scope

    switch ($problem) {
        $script:AzDevOpsRestScopeNoOrg {
            $noOrg = Write-AzDevOpsStepFailure -Headline 'organization not set' -Hint "Add to `$profile: `$env:$orgVariable = '$orgExample'"
            return $noOrg
        }

        $script:AzDevOpsRestScopeBadOrg {
            $badOrg = Write-AzDevOpsStepFailure -Headline 'organization URL not usable' -Hint "The organization (from `$env:$orgVariable or the active project map entry) must be a full https URL with no embedded credentials, like $orgExample"
            return $badOrg
        }
    }

    Write-Host "  OK  organization = $($scope.Org)" -ForegroundColor Green

    switch ($problem) {
        $script:AzDevOpsRestScopeNoProject {
            $noProject = Write-AzDevOpsStepFailure -Headline 'project not set' -Hint "Add to `$profile: `$env:$projectVariable = 'My Project'"
            return $noProject
        }

        $script:AzDevOpsRestScopeBadProject {
            $badProject = Write-AzDevOpsStepFailure -Headline 'project name not usable' -Hint "`$env:$projectVariable cannot be '$($scope.Project)'."
            return $badProject
        }
    }

    Write-Host "  OK  project = $($scope.Project)" -ForegroundColor Green

    $ready = New-AzDevOpsStepResult -Ok $true
    return $ready
}


function az-Confirm-AzDevOpsSmokeQuery {
    $probe = Invoke-AzDevOpsSmokeProbe

    if ($null -eq $probe.Count) {
        Write-Host "  X Smoke query failed" -ForegroundColor Red

        if (Test-AzDevOpsRestTransport) {
            $fixHint = Get-AzDevOpsAuthFixHint
            Write-Host "    $($probe.Error)"
            Write-Host "    $fixHint"
        } else {
            Write-Host "    Try: az boards query --wiql '$($script:AzDevOpsSmokeWiql)'"
        }

        $failed = New-AzDevOpsStepResult -Ok $false -FailMessage 'smoke query failed'
        return $failed
    }

    Write-Host "  OK  Smoke test passed ($($probe.Count) items assigned to you)" -ForegroundColor Green

    $passed = New-AzDevOpsStepResult -Ok $true
    return $passed
}


function Get-AzDevOpsConnectSteps {
    # The ordered step descriptors az-Connect-AzDevOps runs, per transport;
    # the caller numbers them by position. REST mode has no CLI, extension, or
    # login to check: it checks the token and where it will be sent instead.
    # The project map step comes before the organization check in both lists,
    # because picking a project there is what sets the org and project.
    # Each Action is a hardcoded scriptblock invoking a known function; nothing
    # here accepts untrusted input, so invoking it has no injection surface.
    $envVarsStep    = @{ Name = 'Optional profile env vars (AZ_USER_EMAIL, AZ_AREA)'; Action = { az-Confirm-AzDevOpsEnvVars } }
    $projectMapStep = @{ Name = 'Project map (multi-project)'; Action = { az-Confirm-AzDevOpsProjectMap } }
    $queryFilesStep = @{ Name = 'User-machine query + field-template files'; Action = { az-Confirm-AzDevOpsQueryFiles } }
    $smokeAction    = { az-Confirm-AzDevOpsSmokeQuery }

    if (Test-AzDevOpsRestTransport) {
        $restSteps = @(
            @{ Name = 'Personal Access Token'; Action = { az-Confirm-AzDevOpsToken } },
            $envVarsStep,
            $projectMapStep,
            @{ Name = 'Organization and project'; Action = { az-Confirm-AzDevOpsOrgProject } },
            $queryFilesStep,
            @{ Name = 'Smoke test (work item query over REST)'; Action = $smokeAction }
        )

        return $restSteps
    }

    $cliSteps = @(
        @{ Name = 'Azure CLI'; Action = { az-Confirm-AzDevOpsCli } },
        @{ Name = 'azure-devops extension'; Action = { az-Confirm-AzDevOpsExtension } },
        $envVarsStep,
        $projectMapStep,
        @{ Name = 'Azure login session'; Action = { az-Confirm-AzDevOpsLogin } },
        @{ Name = 'Configure az devops defaults'; Action = { az-Set-AzDevOpsDefaults } },
        $queryFilesStep,
        @{ Name = 'Smoke test (az boards query)'; Action = $smokeAction }
    )

    return $cliSteps
}


# ---------------------------------------------------------------------------
# az-Connect-AzDevOps — thin orchestrator that runs each step in order and
# bails on the first failure with a clear NOT READY verdict.
# ---------------------------------------------------------------------------

function az-Connect-AzDevOps {

    Write-Host ""
    Write-Host "az-Connect-AzDevOps" -ForegroundColor Cyan
    Write-Host "================" -ForegroundColor Cyan

    if (Test-AzDevOpsRestTransport) {
        Write-Host "Token mode (REST transport) - the Azure CLI is not used." -ForegroundColor DarkGray
    }

    $steps = Get-AzDevOpsConnectSteps

    $stepNumber = 0

    foreach ($step in $steps) {
        $stepNumber++

        Write-Host ""
        Write-Host "Step $stepNumber of $($steps.Count) - $($step.Name)" -ForegroundColor White
        $result = & $step.Action
        if (-not $result.Ok) {
            Write-Host ""
            Write-Host "NOT READY - blocked at step ${stepNumber}: $($result.FailMessage)" -ForegroundColor Red
            return
        }
    }

    Set-AzDevOpsAuthOk

    Write-Host ""
    $defaults = Get-AzDevOpsConfiguredDefaults
    Write-Host "READY - Azure DevOps connection verified (org=$($defaults.Org) project=$($defaults.Project))" -ForegroundColor Green
}

