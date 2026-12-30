# ============================================================================
# Azure DevOps — White-glove setup
# ============================================================================
# One command that takes a machine from `git clone` to a working, synced
# terminal: installs what's missing, derives org + project from a pasted
# Azure DevOps URL, picks area / iteration from the project's real lists,
# writes a managed block into the PowerShell profile, sets the az devops
# defaults, runs the first sync, and verifies the result.
#
# User-facing function:
#   az-Initialize-AzurePowcuts   - the guided setup. Safe to re-run: every
#                                  prompt is pre-filled from the last run and
#                                  the profile block is rewritten in place.
#
# Also reachable before the suite is in $profile via `pwsh ./setup.ps1` at the
# repo root, which dot-sources the suite and calls the function above.
#
# What it changes, and when:
#   - Prerequisite installs (Azure CLI, azure-devops extension, az login,
#     ConsoleGuiTools) each ask first.
#   - Nothing else is touched until the single "Write this block ...?"
#     confirmation. Only then are the profile (after a timestamped backup) and
#     `az devops configure --defaults` updated.
#   - Azure DevOps itself is only read.
#
# Nothing in this file runs at shell startup beyond the constant assignments
# below.
#
# Loaded by azure_powcuts_home.ps1. See azdevops_auth.ps1 for the step-result
# shape (New-AzDevOpsStepResult) the Confirm-/Read- steps here return.
# ============================================================================

$script:AzDevOpsSetupBlockStart = '# >>> azure-powcuts >>>'
$script:AzDevOpsSetupBlockEnd   = '# <<< azure-powcuts <<<'
$script:AzDevOpsSetupBlockNote  = '# Managed by az-Initialize-AzurePowcuts. Re-run it to change these values; edits inside this block are overwritten.'
$script:AzDevOpsSetupHomeFile   = 'azure_powcuts_home.ps1'

# Written to the profile block in this order. AZ_DEVOPS_ORG / AZ_PROJECT are
# the same flat vars az-Use-AzDevOpsProject hydrates.
$script:AzDevOpsSetupEnvNames = @(
    'AZ_DEVOPS_ORG'
    'AZ_PROJECT'
    'AZ_USER_EMAIL'
    'AZ_AREA'
    'AZ_ITERATION'
    'AZ_TEAM'
)

# PowerShell's tokenizer treats the typographic single quotes as string
# delimiters too, so all five must be doubled inside a single-quoted literal.
$script:AzDevOpsSetupQuoteCharClass = '[\u0027\u2018\u2019\u201A\u201B]'

$script:AzDevOpsSetupGridModule       = 'Microsoft.PowerShell.ConsoleGuiTools'
$script:AzDevOpsSetupUrlExample       = 'https://dev.azure.com/myorg/My%20Project'
$script:AzDevOpsSetupQuitPattern      = '^(q|quit)$'
$script:AzDevOpsSetupClearTeamKeyword = 'none'


# ---------------------------------------------------------------------------
# Pure helpers — no I/O, covered by tests/azdevops_setup.Tests.ps1
# ---------------------------------------------------------------------------

function ConvertFrom-AzDevOpsProjectUrl {
    # Derives the org URL and project name from anything a user is likely to
    # paste: a bare project URL, a board / work-item / repo link under it, or
    # the legacy <org>.visualstudio.com form. Returns
    # { Org; OrgName; Project } - Project is '' when the URL stops at the org -
    # or $null when the text isn't an Azure DevOps Services URL.
    param([string] $Url)

    if (-not $Url -or -not $Url.Trim()) {
        return $null
    }

    $modernHost          = 'dev.azure.com'
    $legacyHostSuffix    = '.visualstudio.com'
    $legacyCollection    = 'DefaultCollection'
    $reservedSegmentMark = '_'
    $schemePattern       = '^[a-zA-Z][a-zA-Z0-9+.-]*://'

    $candidate = $Url.Trim().Trim('"', "'")
    if ($candidate -notmatch $schemePattern) {
        $candidate = "https://$candidate"
    }

    $uri = $null
    $isUri = [uri]::TryCreate($candidate, [UriKind]::Absolute, [ref]$uri)
    if (-not $isUri) {
        return $null
    }

    if ($uri.Scheme -ne 'https' -and $uri.Scheme -ne 'http') {
        return $null
    }

    $segments = @(
        $uri.AbsolutePath -split '/' |
            Where-Object { $_ } |
            ForEach-Object { [uri]::UnescapeDataString($_) }
    )

    $hostName = $uri.Host.ToLowerInvariant()
    $orgName  = $null
    $orgUrl   = $null

    if ($hostName -eq $modernHost) {
        if ($segments.Count -lt 1) {
            return $null
        }

        $orgName  = $segments[0]
        $orgUrl   = "https://$modernHost/$orgName"
        $segments = @($segments | Select-Object -Skip 1)
    } elseif ($hostName.EndsWith($legacyHostSuffix)) {
        $orgName = $hostName.Substring(0, $hostName.Length - $legacyHostSuffix.Length)

        # Sub-hosts such as <org>.vsrm.visualstudio.com are service endpoints,
        # not the org's home URL.
        if (-not $orgName -or $orgName.Contains('.')) {
            return $null
        }

        $orgUrl = "https://$orgName$legacyHostSuffix"

        if ($segments.Count -gt 0 -and $segments[0] -eq $legacyCollection) {
            $segments = @($segments | Select-Object -Skip 1)
        }
    } else {
        return $null
    }

    # Segments such as _workitems / _settings are Azure DevOps routes, so a
    # URL whose first path segment is one of those names no project.
    $project = ''
    if ($segments.Count -gt 0 -and -not $segments[0].StartsWith($reservedSegmentMark)) {
        $project = $segments[0]
    }

    $parsed = [PSCustomObject]@{
        Org     = $orgUrl
        OrgName = $orgName
        Project = $project
    }
    return $parsed
}


function ConvertTo-AzDevOpsProjectUrl {
    # Inverse of ConvertFrom-AzDevOpsProjectUrl, used to pre-fill the URL
    # prompt on a re-run. Returns '' when there is no org to build from.
    param(
        [string] $Org,
        [string] $Project
    )

    if (-not $Org) {
        return ''
    }

    $base = $Org.TrimEnd('/')
    if (-not $Project) {
        return $base
    }

    $escapedProject = [uri]::EscapeDataString($Project)
    $url = "$base/$escapedProject"
    return $url
}


function ConvertTo-AzDevOpsSetupLiteral {
    # Renders a value as a single-quoted PowerShell literal that survives being
    # written into $profile, whatever quotes the value contains.
    param([string] $Value)

    $doubled = $Value -replace $script:AzDevOpsSetupQuoteCharClass, '$0$0'
    $literal = "'$doubled'"
    return $literal
}


function Format-AzDevOpsSetupBlock {
    # Builds the managed profile block as lines. The env vars come BEFORE the
    # dot-source because the suite's startup hooks (background sync, digest)
    # run while it loads and read them. Empty settings are left out.
    param(
        [Parameter(Mandatory)] [string] $HomePath,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Settings
    )

    $names = @($script:AzDevOpsSetupEnvNames | Where-Object { $Settings[$_] })

    $nameWidth = 0
    foreach ($name in $names) {
        if ($name.Length -gt $nameWidth) {
            $nameWidth = $name.Length
        }
    }

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add($script:AzDevOpsSetupBlockStart)
    $lines.Add($script:AzDevOpsSetupBlockNote)

    foreach ($name in $names) {
        $literal    = ConvertTo-AzDevOpsSetupLiteral -Value ([string]$Settings[$name])
        $paddedName = $name.PadRight($nameWidth)
        $lines.Add("`$env:$paddedName = $literal")
    }

    $homeLiteral = ConvertTo-AzDevOpsSetupLiteral -Value $HomePath
    $lines.Add(". $homeLiteral")
    $lines.Add($script:AzDevOpsSetupBlockEnd)

    return $lines
}


function Get-AzDevOpsSetupBlockMatch {
    # Private. The regex Match for the managed block (start marker line through
    # end marker line, excluding the newline after it), or $null.
    param([string] $Text)

    if (-not $Text) {
        return $null
    }

    $start   = [regex]::Escape($script:AzDevOpsSetupBlockStart)
    $end     = [regex]::Escape($script:AzDevOpsSetupBlockEnd)
    $pattern = "(?ms)^[ \t]*$start[ \t]*\r?\n.*?^[ \t]*$end[ \t]*(?=\r?\n|\z)"

    $match = [regex]::Match($Text, $pattern)
    if (-not $match.Success) {
        return $null
    }

    return $match
}


function Get-AzDevOpsSetupBlockSettings {
    # Reads the `$env:NAME = '...'` values back out of an existing managed
    # block so a re-run can pre-fill its prompts even in a -NoProfile session.
    # Returns an empty hashtable when there is no block.
    param([string] $Text)

    $settings = @{}

    $blockMatch = Get-AzDevOpsSetupBlockMatch -Text $Text
    if ($null -eq $blockMatch) {
        return $settings
    }

    $quoteClass      = $script:AzDevOpsSetupQuoteCharClass
    $linePattern     = "^\s*\`$env:([A-Za-z_][A-Za-z0-9_]*)\s*=\s*$quoteClass(.*)$quoteClass\s*$"
    $doubledPattern  = "($quoteClass)\1"
    $undoubledResult = '$1'

    foreach ($line in ($blockMatch.Value -split "\r?\n")) {
        if ($line -match $linePattern) {
            $name  = $Matches[1]
            $value = $Matches[2] -replace $doubledPattern, $undoubledResult
            $settings[$name] = $value
        }
    }

    return $settings
}


function Get-AzDevOpsSetupNewline {
    # Private. The newline style already used by the profile text, so the block
    # doesn't introduce mixed line endings.
    param([string] $Text)

    $crlf = "`r`n"
    $lf   = "`n"

    if ($Text -and $Text.Contains($crlf)) {
        return $crlf
    }

    if ($Text -and $Text.Contains($lf)) {
        return $lf
    }

    $platformNewline = [Environment]::NewLine
    return $platformNewline
}


function Get-AzDevOpsSetupStrayLines {
    # Finds dot-sources of the suite's entry point that sit OUTSIDE the managed
    # block - a hand-written install line that would load the suite a second
    # time. Returns { Index; LineNumber; Text } rows in file order; Index is
    # the offset of the dot itself.
    param([string] $Text)

    $strays = New-Object System.Collections.Generic.List[object]
    if (-not $Text) {
        return $strays
    }

    $homeFile = [regex]::Escape($script:AzDevOpsSetupHomeFile)
    $pattern  = "(?m)^(?<indent>[ \t]*)\.[ \t]+[^\r\n]*$homeFile[^\r\n]*"

    $blockMatch = Get-AzDevOpsSetupBlockMatch -Text $Text

    foreach ($match in [regex]::Matches($Text, $pattern)) {
        $insideBlock = $null -ne $blockMatch -and
            $match.Index -ge $blockMatch.Index -and
            $match.Index -lt ($blockMatch.Index + $blockMatch.Length)

        if ($insideBlock) {
            continue
        }

        $dotIndex   = $match.Index + $match.Groups['indent'].Length
        $lineNumber = ($Text.Substring(0, $match.Index) -split "\n").Count

        $strays.Add([PSCustomObject]@{
            Index      = $dotIndex
            LineNumber = $lineNumber
            Text       = $match.Value.Trim()
        })
    }

    return $strays
}


function Update-AzDevOpsSetupProfileText {
    # Returns the profile text with the managed block applied, changing nothing
    # outside it:
    #   - block already present            -> replaced in place      (Replaced)
    #   - block present, bashcuts loaded
    #     somewhere after it               -> moved to the end       (Moved)
    #   - no block                         -> appended at the end    (Added)
    #   - a marker without its pair        -> text returned as-is    (Malformed)
    # The end of the file is always after any bashcuts dot-source, which is the
    # load order azdevops_views.ps1 needs. -DisableStray additionally comments
    # out hand-written dot-sources of the suite outside the block.
    param(
        [string] $Text,
        [Parameter(Mandatory)] [string[]] $BlockLines,
        [switch] $DisableStray
    )

    $working = if ($null -eq $Text) {
        ''
    } else {
        $Text
    }

    $newline   = Get-AzDevOpsSetupNewline -Text $working
    $blockText = $BlockLines -join $newline

    $commentPrefix = '# (disabled by az-Initialize-AzurePowcuts - now loaded from the azure-powcuts block) '
    $strayCount    = 0

    if ($DisableStray) {
        $strays     = @(Get-AzDevOpsSetupStrayLines -Text $working)
        $strayCount = $strays.Count

        # Back to front so earlier offsets stay valid as text is inserted.
        for ($i = $strays.Count - 1; $i -ge 0; $i--) {
            $working = $working.Insert($strays[$i].Index, $commentPrefix)
        }
    }

    $blockMatch = Get-AzDevOpsSetupBlockMatch -Text $working

    if ($null -eq $blockMatch) {
        $hasLoneMarker = $working.Contains($script:AzDevOpsSetupBlockStart) -or
            $working.Contains($script:AzDevOpsSetupBlockEnd)

        if ($hasLoneMarker) {
            $malformed = [PSCustomObject]@{
                Text       = $Text
                Action     = 'Malformed'
                StrayCount = 0
            }
            return $malformed
        }
    }

    $action = 'Added'

    if ($null -ne $blockMatch) {
        $before = $working.Substring(0, $blockMatch.Index)
        $after  = $working.Substring($blockMatch.Index + $blockMatch.Length)

        $homeFile        = [regex]::Escape($script:AzDevOpsSetupHomeFile)
        $bashcutsPattern = "(?m)^[ \t]*\.[ \t]+(?![^\r\n]*$homeFile)[^\r\n]*bashcuts"
        $bashcutsAfter   = $after -match $bashcutsPattern

        if (-not $bashcutsAfter) {
            $replaced = [PSCustomObject]@{
                Text       = "$before$blockText$after"
                Action     = 'Replaced'
                StrayCount = $strayCount
            }
            return $replaced
        }

        $afterWithoutLeadingNewline = $after -replace '^\r?\n', ''
        $working = "$before$afterWithoutLeadingNewline"
        $action  = 'Moved'
    }

    if ($working.Length -eq 0) {
        $appended = "$blockText$newline"
    } else {
        $separator = if ($working -match '\n[ \t]*\r?\n$') {
            ''
        } elseif ($working.EndsWith("`n")) {
            $newline
        } else {
            "$newline$newline"
        }

        $appended = "$working$separator$blockText$newline"
    }

    $result = [PSCustomObject]@{
        Text       = $appended
        Action     = $action
        StrayCount = $strayCount
    }
    return $result
}


function Get-AzDevOpsSetupParseErrorCount {
    # Private. Number of PowerShell syntax errors in a block of profile text.
    param([string] $Text)

    if (-not $Text) {
        return 0
    }

    $tokens      = $null
    $parseErrors = $null
    [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$parseErrors) | Out-Null

    $count = @($parseErrors).Count
    return $count
}


# ---------------------------------------------------------------------------
# Profile file I/O
# ---------------------------------------------------------------------------

function Get-AzDevOpsSetupFileEncoding {
    # Private. The encoding to read and re-write a profile with, detected from
    # its byte-order mark so the bytes outside the block are preserved. A
    # missing file, or one with no BOM, is UTF-8 without a BOM.
    param([Parameter(Mandatory)] [string] $Path)

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

    if (-not (Test-Path -LiteralPath $Path)) {
        return $utf8NoBom
    }

    $bomUtf8First     = 0xEF
    $bomUtf8Second    = 0xBB
    $bomUtf8Third     = 0xBF
    $bomUtf16LowByte  = 0xFF
    $bomUtf16HighByte = 0xFE

    $bytes = [System.IO.File]::ReadAllBytes($Path)

    $isUtf8Bom = $bytes.Length -ge 3 -and
        $bytes[0] -eq $bomUtf8First -and
        $bytes[1] -eq $bomUtf8Second -and
        $bytes[2] -eq $bomUtf8Third

    if ($isUtf8Bom) {
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        return $utf8Bom
    }

    if ($bytes.Length -ge 2 -and $bytes[0] -eq $bomUtf16LowByte -and $bytes[1] -eq $bomUtf16HighByte) {
        $utf16LittleEndian = [System.Text.Encoding]::Unicode
        return $utf16LittleEndian
    }

    if ($bytes.Length -ge 2 -and $bytes[0] -eq $bomUtf16HighByte -and $bytes[1] -eq $bomUtf16LowByte) {
        $utf16BigEndian = [System.Text.Encoding]::BigEndianUnicode
        return $utf16BigEndian
    }

    return $utf8NoBom
}


function Read-AzDevOpsSetupProfileText {
    # Private. The profile's current text, or '' when the file doesn't exist.
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [System.Text.Encoding] $Encoding
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        return ''
    }

    $text = [System.IO.File]::ReadAllText($Path, $Encoding)
    return $text
}


function Save-AzDevOpsSetupProfile {
    # Writes the new profile text, creating the folder when needed and copying
    # any existing file to a timestamped backup first. Returns the backup path,
    # or $null when there was no file to back up.
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Text,
        [Parameter(Mandatory)] [System.Text.Encoding] $Encoding
    )

    $backupSuffixFormat = 'yyyyMMdd-HHmmss'
    $backupPath = $null

    $folder = Split-Path -Parent $Path
    if ($folder -and -not (Test-Path -LiteralPath $folder)) {
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
    }

    if (Test-Path -LiteralPath $Path) {
        $stamp      = (Get-Date).ToString($backupSuffixFormat)
        $backupPath = "$Path.azure-powcuts-backup-$stamp"
        Copy-Item -LiteralPath $Path -Destination $backupPath -Force
    }

    [System.IO.File]::WriteAllText($Path, $Text, $Encoding)

    return $backupPath
}


function Get-AzDevOpsSetupOtherProfileHits {
    # Private. Other profile scripts beside the target (per-host profiles such
    # as the VS Code one) that already dot-source the suite. Loading it from
    # two profiles runs the startup sync and digest twice.
    param([Parameter(Mandatory)] [string] $ProfilePath)

    $hits = New-Object System.Collections.Generic.List[string]

    $folder = Split-Path -Parent $ProfilePath
    if (-not $folder -or -not (Test-Path -LiteralPath $folder)) {
        return $hits
    }

    $profileFilter = '*profile.ps1'
    $targetName    = Split-Path -Leaf $ProfilePath
    $candidates    = @(Get-ChildItem -LiteralPath $folder -Filter $profileFilter -File -ErrorAction SilentlyContinue)

    foreach ($candidate in $candidates) {
        if ($candidate.Name -eq $targetName) {
            continue
        }

        $encoding = Get-AzDevOpsSetupFileEncoding -Path $candidate.FullName
        $text     = Read-AzDevOpsSetupProfileText -Path $candidate.FullName -Encoding $encoding
        $strays   = @(Get-AzDevOpsSetupStrayLines -Text $text)

        if ($strays.Count -gt 0) {
            $hits.Add($candidate.FullName)
        }
    }

    return $hits
}


# ---------------------------------------------------------------------------
# Small interactive helpers
# ---------------------------------------------------------------------------

function Read-AzDevOpsSetupNumberedPick {
    # Private. Numbered Read-Host menu over a list of strings; returns the
    # picked string. Empty input returns $Default when one is supplied.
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


function Get-AzDevOpsSetupPrevious {
    # Private. The value a prompt should be pre-filled with: what the last run
    # wrote to the profile block, else the live session's env var.
    param(
        [Parameter(Mandatory)] [hashtable] $State,
        [Parameter(Mandatory)] [string] $Name
    )

    if ($State.Previous.ContainsKey($Name) -and $State.Previous[$Name]) {
        $fromBlock = [string]$State.Previous[$Name]
        return $fromBlock
    }

    $fromEnv = [Environment]::GetEnvironmentVariable($Name)
    if ($fromEnv) {
        return $fromEnv
    }

    return ''
}


function Get-AzDevOpsSetupClassificationTree {
    # Private. Live area / iteration tree for the project being set up. Scoped
    # explicitly because the az devops defaults aren't changed until the user
    # confirms the profile write. Returns $null when the call fails.
    param(
        [Parameter(Mandatory)] [ValidateSet('Iteration', 'Area')] [string] $Kind,
        [Parameter(Mandatory)] [hashtable] $State
    )

    $result = Get-AzDevOpsClassificationList -Kind $Kind -Organization $State.Org -Project $State.Project
    if ($result.ExitCode -ne 0) {
        return $null
    }

    try {
        $tree = $result.Json | ConvertFrom-Json
        return $tree
    }
    catch {
        return $null
    }
}


# ---------------------------------------------------------------------------
# Steps. Each prints its own status and returns New-AzDevOpsStepResult.
# ---------------------------------------------------------------------------

function Confirm-AzDevOpsSetupGridTools {
    # Optional step: the grid pickers are nicer, but every picker has a
    # numbered-menu fallback, so declining or failing here never blocks setup.
    param([Parameter(Mandatory)] [hashtable] $State)

    $moduleName = $script:AzDevOpsSetupGridModule

    if (Test-ConsoleGridAvailable) {
        Write-Host "  OK  $moduleName available (grid pickers)" -ForegroundColor Green
        $stepResult = New-AzDevOpsStepResult -Ok $true
        return $stepResult
    }

    Write-Host "  --  $moduleName not installed (pickers fall back to numbered menus)" -ForegroundColor DarkYellow

    if (-not (Read-AzDevOpsYesNo -Prompt 'Install it for the current user now?')) {
        Write-Host "      Later: Install-Module $moduleName -Scope CurrentUser"
        $stepResult = New-AzDevOpsStepResult -Ok $true
        return $stepResult
    }

    try {
        Install-Module -Name $moduleName -Scope CurrentUser -ErrorAction Stop
    }
    catch {
        Write-Host "  !   Install failed: $($_.Exception.Message)" -ForegroundColor Yellow
        Write-Host "      Continuing with numbered menus."
        $stepResult = New-AzDevOpsStepResult -Ok $true
        return $stepResult
    }

    if (Test-ConsoleGridAvailable) {
        Write-Host "  OK  $moduleName installed" -ForegroundColor Green
        $State.Summary.Add("Installed $moduleName")
    }

    $stepResult = New-AzDevOpsStepResult -Ok $true
    return $stepResult
}


function Read-AzDevOpsSetupProjectPick {
    # Private. When the pasted URL stops at the org, lists the org's projects
    # and lets the user choose one. Returns '' when the list can't be read.
    param([Parameter(Mandatory)] [string] $Organization)

    $result = Get-AzDevOpsProjectList -Organization $Organization
    if ($result.ExitCode -ne 0) {
        $firstLine = Get-AzDevOpsFirstStderrLine -Stderr $result.Error
        Write-Host "  !   Couldn't list projects in ${Organization}: $firstLine" -ForegroundColor Yellow
        return ''
    }

    $names = @()
    try {
        $parsed = $result.Json | ConvertFrom-Json
        $names  = @($parsed.value | ForEach-Object { [string]$_.name } | Sort-Object)
    }
    catch {
        $names = @()
    }

    if ($names.Count -eq 0) {
        Write-Host "  !   No projects visible to you in $Organization" -ForegroundColor Yellow
        return ''
    }

    $picked = Read-AzDevOpsSetupNumberedPick -Title "Projects in $Organization" -Choices $names
    return $picked
}


function Read-AzDevOpsSetupProject {
    # Asks for the project URL, derives org + project, and proves both exist
    # (and that the signed-in account can open them) before moving on.
    param([Parameter(Mandatory)] [hashtable] $State)

    $previousOrg     = Get-AzDevOpsSetupPrevious -State $State -Name 'AZ_DEVOPS_ORG'
    $previousProject = Get-AzDevOpsSetupPrevious -State $State -Name 'AZ_PROJECT'
    $defaultUrl      = ConvertTo-AzDevOpsProjectUrl -Org $previousOrg -Project $previousProject

    $pendingUrl = $State.ProjectUrl

    Write-Host "    Paste your Azure DevOps project URL - the address bar from any board or work item works." -ForegroundColor DarkGray
    Write-Host "    Example: $($script:AzDevOpsSetupUrlExample)   (q to quit)" -ForegroundColor DarkGray

    while ($true) {
        $entered = if ($pendingUrl) {
            $pendingUrl
        } else {
            Read-AzDevOpsValueOrDefault -Prompt 'Project URL' -Default $defaultUrl
        }
        $pendingUrl = $null

        if ($entered -match $script:AzDevOpsSetupQuitPattern) {
            $stepResult = New-AzDevOpsStepResult -Ok $false -FailMessage 'no project URL given'
            return $stepResult
        }

        $parsed = ConvertFrom-AzDevOpsProjectUrl -Url $entered
        if ($null -eq $parsed) {
            Write-Host "  !   That doesn't look like an Azure DevOps URL. Expected something like $($script:AzDevOpsSetupUrlExample)" -ForegroundColor Yellow
            continue
        }

        $project = $parsed.Project
        if (-not $project) {
            $project = Read-AzDevOpsSetupProjectPick -Organization $parsed.Org
        }

        if (-not $project) {
            continue
        }

        $info = Get-AzDevOpsProjectInfo -Organization $parsed.Org -Project $project
        if ($info.ExitCode -ne 0) {
            $firstLine = Get-AzDevOpsFirstStderrLine -Stderr $info.Error
            Write-Host "  !   Couldn't open project '$project' in $($parsed.Org)" -ForegroundColor Yellow
            Write-Host "      $firstLine" -ForegroundColor Yellow
            Write-Host "      Check the URL, and that the account you signed in with has access to this project."
            continue
        }

        $canonicalName = $project
        try {
            $projectRecord = $info.Json | ConvertFrom-Json
            if ($projectRecord.name) {
                $canonicalName = [string]$projectRecord.name
            }
        }
        catch {
            $canonicalName = $project
        }

        $State.Org     = $parsed.Org
        $State.Project = $canonicalName

        Write-Host "  OK  organization = $($State.Org)" -ForegroundColor Green
        Write-Host "  OK  project      = $($State.Project)" -ForegroundColor Green
        $stepResult = New-AzDevOpsStepResult -Ok $true
        return $stepResult
    }
}


function Read-AzDevOpsSetupEmail {
    # Private. AZ_USER_EMAIL, pre-filled from the last run or else from the
    # signed-in az account.
    param([Parameter(Mandatory)] [hashtable] $State)

    $default = Get-AzDevOpsSetupPrevious -State $State -Name 'AZ_USER_EMAIL'

    if (-not $default) {
        $account = az account show --output json 2>$null | ConvertFrom-Json
        if ($account -and $account.user -and $account.user.name) {
            $default = [string]$account.user.name
        }
    }

    $email = Read-AzDevOpsValueOrDefault -Prompt 'Your Azure DevOps email' -Default $default
    return $email
}


function Read-AzDevOpsSetupArea {
    # Private. AZ_AREA picked from the project's real area tree. The project
    # root is offered too - it is a valid area path that the tree flattener
    # leaves out.
    param([Parameter(Mandatory)] [hashtable] $State)

    $previous = Get-AzDevOpsSetupPrevious -State $State -Name 'AZ_AREA'
    $tree     = Get-AzDevOpsSetupClassificationTree -Kind 'Area' -State $State

    if ($null -eq $tree) {
        Write-Host "  !   Couldn't read the area list - type the area path instead." -ForegroundColor Yellow

        $typedDefault = if ($previous) {
            $previous
        } else {
            $State.Project
        }

        $typed = Read-AzDevOpsValueOrDefault -Prompt 'Area path' -Default $typedDefault
        return $typed
    }

    $rootArea = Get-AzDevOpsClassificationProjectName -Tree $tree -Kind 'Area'
    if (-not $rootArea) {
        $rootArea = $State.Project
    }

    $childAreas = ConvertTo-AzDevOpsClassificationPaths -Root $tree -Kind 'Area'
    $choices    = @($rootArea) + @($childAreas)

    $default = if ($previous -and $choices -contains $previous) {
        $previous
    } else {
        $rootArea
    }

    $picked = Read-AzDevOpsClassificationPick -Kind 'Area' -Paths $choices -Default $default
    return $picked
}


function Read-AzDevOpsSetupIteration {
    # Private. AZ_ITERATION picked from the project's real sprint list. With no
    # earlier choice to keep, the current sprint is the default, else the
    # project root ("no sprint").
    param([Parameter(Mandatory)] [hashtable] $State)

    $previous = Get-AzDevOpsSetupPrevious -State $State -Name 'AZ_ITERATION'
    $tree     = Get-AzDevOpsSetupClassificationTree -Kind 'Iteration' -State $State

    if ($null -eq $tree) {
        Write-Host "  !   Couldn't read the iteration list - type the iteration path instead." -ForegroundColor Yellow

        $typedDefault = if ($previous) {
            $previous
        } else {
            $State.Project
        }

        $typed = Read-AzDevOpsValueOrDefault -Prompt 'Iteration path' -Default $typedDefault
        return $typed
    }

    $rootIteration = Get-AzDevOpsClassificationProjectName -Tree $tree -Kind 'Iteration'
    if (-not $rootIteration) {
        $rootIteration = $State.Project
    }

    $rows     = ConvertFrom-AzDevOpsClassificationTree -Tree $tree -Kind 'Iteration'
    $pickRows = @(ConvertTo-AzDevOpsIterationPickRows -Rows $rows -ProjectRoot $rootIteration)
    $paths    = @($pickRows | ForEach-Object { [string]$_.Path })

    $currentSprint = $pickRows |
        Where-Object { $_.State -eq $script:AzDevOpsIterationStateCurrent } |
        Select-Object -First 1

    $default = if ($previous -and $paths -contains $previous) {
        $previous
    } elseif ($currentSprint) {
        [string]$currentSprint.Path
    } else {
        $rootIteration
    }

    $picked = Read-AzDevOpsClassificationPick -Kind 'Iteration' -IterationRows $pickRows -Default $default
    return $picked
}


function Read-AzDevOpsSetupTeam {
    # Private. Optional AZ_TEAM. Enter keeps the current value (or skips when
    # there is none); the clear keyword removes an existing one.
    param([Parameter(Mandatory)] [hashtable] $State)

    $previous     = Get-AzDevOpsSetupPrevious -State $State -Name 'AZ_TEAM'
    $clearKeyword = $script:AzDevOpsSetupClearTeamKeyword

    $prompt = if ($previous) {
        "Extra teammates to @-mention, ';'-separated emails ('$clearKeyword' to clear)"
    } else {
        "Extra teammates to @-mention, ';'-separated emails (optional - Enter to skip)"
    }

    $team = Read-AzDevOpsValueOrDefault -Prompt $prompt -Default $previous

    if ($team -eq $clearKeyword) {
        return ''
    }

    return $team
}


function Read-AzDevOpsSetupInputs {
    # Collects every remaining value the profile block holds.
    param([Parameter(Mandatory)] [hashtable] $State)

    $State.Email = Read-AzDevOpsSetupEmail -State $State

    Write-Host ""
    Write-Host "    Default area - scopes the tree, board, and hierarchy sync." -ForegroundColor DarkGray
    $State.Area = Read-AzDevOpsSetupArea -State $State

    Write-Host ""
    Write-Host "    Default iteration - pre-selected when you create work items." -ForegroundColor DarkGray
    $State.Iteration = Read-AzDevOpsSetupIteration -State $State

    Write-Host ""
    $State.Team = Read-AzDevOpsSetupTeam -State $State

    Write-Host ""
    Write-Host "  OK  AZ_USER_EMAIL = $($State.Email)" -ForegroundColor Green
    Write-Host "  OK  AZ_AREA       = $($State.Area)" -ForegroundColor Green
    Write-Host "  OK  AZ_ITERATION  = $($State.Iteration)" -ForegroundColor Green

    if ($State.Team) {
        Write-Host "  OK  AZ_TEAM       = $($State.Team)" -ForegroundColor Green
    }

    $stepResult = New-AzDevOpsStepResult -Ok $true
    return $stepResult
}


function Get-AzDevOpsSetupSettings {
    # Private. The collected values keyed by env var name, in block order.
    param([Parameter(Mandatory)] [hashtable] $State)

    $settings = [ordered]@{
        AZ_DEVOPS_ORG = $State.Org
        AZ_PROJECT    = $State.Project
        AZ_USER_EMAIL = $State.Email
        AZ_AREA       = $State.Area
        AZ_ITERATION  = $State.Iteration
        AZ_TEAM       = $State.Team
    }
    return $settings
}


function Set-AzDevOpsSetupSessionEnv {
    # Private. Applies the collected values to the current session so the sync
    # and verification that follow - and the rest of this terminal - see them
    # without a restart. An emptied value (a cleared AZ_TEAM) is removed.
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Settings)

    foreach ($name in $script:AzDevOpsSetupEnvNames) {
        $value = [string]$Settings[$name]

        if ($value) {
            Set-Item -Path "Env:$name" -Value $value
        } else {
            Remove-Item -Path "Env:$name" -ErrorAction SilentlyContinue
        }
    }
}


function Save-AzDevOpsSetupConfiguration {
    # The one step that changes the machine: previews the profile block, asks
    # once, then writes the profile (backup first), sets the az devops
    # defaults, and applies the values to this session. Declining leaves
    # everything exactly as it was.
    param([Parameter(Mandatory)] [hashtable] $State)

    $profilePath = $State.ProfilePath
    $settings    = Get-AzDevOpsSetupSettings -State $State
    $blockLines  = Format-AzDevOpsSetupBlock -HomePath $State.HomePath -Settings $settings

    $encoding = Get-AzDevOpsSetupFileEncoding -Path $profilePath
    $existing = Read-AzDevOpsSetupProfileText -Path $profilePath -Encoding $encoding
    $strays   = @(Get-AzDevOpsSetupStrayLines -Text $existing)

    $disableStray = $false
    if ($strays.Count -gt 0) {
        Write-Host "  !   This profile already loads azure-powcuts outside the managed block:" -ForegroundColor Yellow
        foreach ($stray in $strays) {
            Write-Host "        line $($stray.LineNumber): $($stray.Text)" -ForegroundColor Yellow
        }
        Write-Host "      Left as-is, the suite would load twice (startup sync and digest run twice)."

        $disableStray = Read-AzDevOpsYesNo -Prompt 'Comment out those line(s)?'
    }

    $update = Update-AzDevOpsSetupProfileText -Text $existing -BlockLines $blockLines -DisableStray:$disableStray

    if ($update.Action -eq 'Malformed') {
        Write-Host "  X   $profilePath has an azure-powcuts marker line without its pair." -ForegroundColor Red
        Write-Host "      Remove the leftover '$($script:AzDevOpsSetupBlockStart)' / '$($script:AzDevOpsSetupBlockEnd)' line, then re-run."
        $stepResult = New-AzDevOpsStepResult -Ok $false -FailMessage 'profile block markers are unbalanced'
        return $stepResult
    }

    $errorsBefore = Get-AzDevOpsSetupParseErrorCount -Text $existing
    $errorsAfter  = Get-AzDevOpsSetupParseErrorCount -Text $update.Text
    if ($errorsAfter -gt $errorsBefore) {
        Write-Host "  X   The updated profile would not parse, so nothing was written." -ForegroundColor Red
        $stepResult = New-AzDevOpsStepResult -Ok $false -FailMessage 'generated profile failed its syntax check'
        return $stepResult
    }

    $profileExists  = Test-Path -LiteralPath $profilePath
    $profileChanged = $update.Text -cne $existing

    Write-Host ""
    Write-Host "    Profile: $profilePath" -ForegroundColor Cyan
    if (-not $profileExists) {
        Write-Host "    (does not exist yet - it will be created)" -ForegroundColor DarkGray
    } elseif ($profileChanged) {
        Write-Host "    (a timestamped backup is saved beside it first)" -ForegroundColor DarkGray
    } else {
        Write-Host "    (already up to date - the file will not be rewritten)" -ForegroundColor DarkGray
    }

    Write-Host ""
    foreach ($line in $blockLines) {
        Write-Host "      $line" -ForegroundColor White
    }
    Write-Host ""

    $question = "Write this block to your profile and set the az devops defaults to '$($State.Project)'?"
    if (-not (Read-AzDevOpsYesNo -Prompt $question)) {
        Write-Host "    Nothing was changed."
        $stepResult = New-AzDevOpsStepResult -Ok $false -FailMessage 'profile write declined'
        return $stepResult
    }

    if ($profileChanged) {
        $backupPath = Save-AzDevOpsSetupProfile -Path $profilePath -Text $update.Text -Encoding $encoding

        Write-Host "  OK  Profile block written ($($update.Action.ToLower()))" -ForegroundColor Green
        $State.Summary.Add("Profile block $($update.Action.ToLower()) in $profilePath")

        if ($backupPath) {
            Write-Host "  OK  Backup: $backupPath" -ForegroundColor Green
            $State.Summary.Add("Profile backup at $backupPath")
        }

        if ($update.StrayCount -gt 0) {
            $State.Summary.Add("Commented out $($update.StrayCount) older azure-powcuts load line(s) in the profile")
        }
    } else {
        Write-Host "  OK  Profile block already up to date" -ForegroundColor Green
    }

    $configured = Set-AzDevOpsConfiguredDefaults -Org $State.Org -Project $State.Project
    if (-not $configured.Ok) {
        Write-Host "  X   az devops configure failed: $($configured.Output)" -ForegroundColor Red
        $stepResult = New-AzDevOpsStepResult -Ok $false -FailMessage 'az devops configure failed (the profile block is already written)'
        return $stepResult
    }

    Write-Host "  OK  az devops defaults set" -ForegroundColor Green
    $State.Summary.Add("az devops defaults: $($State.Org) / $($State.Project)")

    Set-AzDevOpsSetupSessionEnv -Settings $settings
    Clear-AzDevOpsClassificationMemo
    Clear-AzDevOpsAuthMemo

    $stepResult = New-AzDevOpsStepResult -Ok $true
    return $stepResult
}


function Invoke-AzDevOpsSetupFirstSync {
    # Seeds the query / template files and runs the cache sync in the
    # foreground, so setup ends with data the views can read straight away.
    param([Parameter(Mandatory)] [hashtable] $State)

    $seeded = az-Confirm-AzDevOpsQueryFiles
    if (-not $seeded.Ok) {
        return $seeded
    }

    $startedAt = Get-Date
    az-Sync-AzDevOpsCache

    $paths = Get-AzDevOpsCachePaths
    $syncRecorded = (Test-Path -LiteralPath $paths.LastSync) -and
        ((Get-Item -LiteralPath $paths.LastSync).LastWriteTime -ge $startedAt)

    if (-not $syncRecorded) {
        Write-Host "  X   The sync did not finish." -ForegroundColor Red
        $stepResult = New-AzDevOpsStepResult -Ok $false -FailMessage 'first cache sync did not complete (run az-Sync-AzDevOpsCache to retry)'
        return $stepResult
    }

    Write-Host "  OK  Cache synced" -ForegroundColor Green
    $State.Summary.Add("Cache synced to $($paths.Dir)")
    $stepResult = New-AzDevOpsStepResult -Ok $true
    return $stepResult
}


function Confirm-AzDevOpsSetupConnection {
    # Hands off to the existing az-Connect-AzDevOps check. It records proven
    # auth only when every one of its steps passes, so clearing that memo
    # first turns it into a pass / fail signal.
    param([Parameter(Mandatory)] [hashtable] $State)

    Clear-AzDevOpsAuthMemo
    az-Connect-AzDevOps

    if (-not (Test-AzDevOpsAuthMemoValid)) {
        $stepResult = New-AzDevOpsStepResult -Ok $false -FailMessage 'az-Connect-AzDevOps reported NOT READY (details above)'
        return $stepResult
    }

    $State.Summary.Add('az-Connect-AzDevOps verification passed')
    $stepResult = New-AzDevOpsStepResult -Ok $true
    return $stepResult
}


function Write-AzDevOpsSetupSummary {
    # Private. Closing report: what changed, anything to tidy up, what to try.
    param([Parameter(Mandatory)] [hashtable] $State)

    Write-Host ""
    Write-Host "SETUP COMPLETE - $($State.Org) / $($State.Project)" -ForegroundColor Green

    Write-Host ""
    Write-Host "What was done:" -ForegroundColor Cyan
    foreach ($entry in $State.Summary) {
        Write-Host "  - $entry"
    }

    $otherProfiles = @(Get-AzDevOpsSetupOtherProfileHits -ProfilePath $State.ProfilePath)
    if ($otherProfiles.Count -gt 0) {
        Write-Host ""
        Write-Host "Heads up - these profiles also load azure-powcuts, so it would load twice in those hosts:" -ForegroundColor Yellow
        foreach ($otherProfile in $otherProfiles) {
            Write-Host "  - $otherProfile" -ForegroundColor Yellow
        }
        Write-Host "  Remove the azure_powcuts_home.ps1 line from each; the block in $($State.ProfilePath) covers every host."
    }

    Write-Host ""
    Write-Host "Next:" -ForegroundColor Cyan
    Write-Host "  1. Open a new PowerShell terminal so the profile loads"
    Write-Host "  2. az-Show-Assigned     # your work items"
    Write-Host "  3. az-help              # browse every command"
    Write-Host ""
    Write-Host "Re-run az-Initialize-AzurePowcuts any time to change project, area, or iteration."
}


# ---------------------------------------------------------------------------
# az-Initialize-AzurePowcuts — orchestrator. Runs each step in order and stops
# at the first one that fails or is declined, naming it and how to resume.
# ---------------------------------------------------------------------------

function az-Initialize-AzurePowcuts {
    [CmdletBinding()]
    param(
        # Skips the URL prompt, e.g. az-Initialize-AzurePowcuts 'https://dev.azure.com/myorg/My%20Project'
        [Parameter(Position = 0)] [string] $ProjectUrl,

        # Defaults to the profile every PowerShell host loads.
        [string] $ProfilePath
    )

    if (-not $ProfilePath) {
        $ProfilePath = $PROFILE.CurrentUserAllHosts
    }

    $repoRoot = Split-Path -Parent $PSScriptRoot
    $homePath = Join-Path $repoRoot $script:AzDevOpsSetupHomeFile

    $encoding     = Get-AzDevOpsSetupFileEncoding -Path $ProfilePath
    $existingText = Read-AzDevOpsSetupProfileText -Path $ProfilePath -Encoding $encoding
    $previous     = Get-AzDevOpsSetupBlockSettings -Text $existingText

    $state = @{
        ProfilePath = $ProfilePath
        HomePath    = $homePath
        ProjectUrl  = $ProjectUrl
        Previous    = $previous
        Org         = ''
        Project     = ''
        Email       = ''
        Area        = ''
        Iteration   = ''
        Team        = ''
        Summary     = New-Object System.Collections.Generic.List[string]
    }

    Write-Host ""
    Write-Host "az-Initialize-AzurePowcuts" -ForegroundColor Cyan
    Write-Host "==========================" -ForegroundColor Cyan
    Write-Host "Sets up this machine for azure-powcuts. Each install asks first, and your"
    Write-Host "profile and az defaults are only changed after you approve the preview."

    $mapDefined = (Get-Command Test-AzDevOpsProjectMapDefined -ErrorAction SilentlyContinue) -and (Test-AzDevOpsProjectMapDefined)
    if ($mapDefined) {
        Write-Host ""
        Write-Host "Note: `$global:AzDevOpsProjectMap is defined. Setup configures one project's flat" -ForegroundColor Yellow
        Write-Host "`$env:AZ_* values; az-Use-AzDevOpsProject still overrides them when you switch." -ForegroundColor Yellow
    }

    # $steps is a closed internal array of step descriptors. Each Action is a
    # hardcoded scriptblock invoking a known function; nothing here accepts
    # untrusted input, so & $step.Action below has no injection surface.
    $steps = @(
        @{ Num = 1; Name = 'Azure CLI'; Action = { az-Confirm-AzDevOpsCli } },
        @{ Num = 2; Name = 'azure-devops extension'; Action = { az-Confirm-AzDevOpsExtension } },
        @{ Num = 3; Name = 'Azure login session'; Action = { az-Confirm-AzDevOpsLogin } },
        @{ Num = 4; Name = 'Grid pickers (optional)'; Action = { Confirm-AzDevOpsSetupGridTools -State $state } },
        @{ Num = 5; Name = 'Your Azure DevOps project'; Action = { Read-AzDevOpsSetupProject -State $state } },
        @{ Num = 6; Name = 'Email, area, iteration, team'; Action = { Read-AzDevOpsSetupInputs -State $state } },
        @{ Num = 7; Name = 'PowerShell profile + az devops defaults'; Action = { Save-AzDevOpsSetupConfiguration -State $state } },
        @{ Num = 8; Name = 'Query files + first cache sync'; Action = { Invoke-AzDevOpsSetupFirstSync -State $state } },
        @{ Num = 9; Name = 'Verify with az-Connect-AzDevOps'; Action = { Confirm-AzDevOpsSetupConnection -State $state } }
    )

    foreach ($step in $steps) {
        Write-Host ""
        Write-Host "Setup step $($step.Num) of $($steps.Count) - $($step.Name)" -ForegroundColor White

        $result = & $step.Action
        if (-not $result.Ok) {
            Write-Host ""
            Write-Host "SETUP NOT FINISHED - stopped at step $($step.Num) ($($step.Name)): $($result.FailMessage)" -ForegroundColor Red
            Write-Host "Earlier steps are kept. Run az-Initialize-AzurePowcuts (or pwsh ./setup.ps1) to pick up from here."
            return
        }
    }

    Write-AzDevOpsSetupSummary -State $state
}
