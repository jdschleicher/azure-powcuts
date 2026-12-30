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

# Org and project names are handed to `az`, which on Windows is az.cmd - so
# cmd.exe re-parses them. Both patterns below keep shell metacharacters out.
# An org name is letters, digits and hyphens. A project name may not contain
# the characters Azure DevOps itself forbids, a control character, or the
# cmd.exe escape characters; nor may it start like an option.
$script:AzDevOpsSetupOrgNamePattern          = '^[A-Za-z0-9][A-Za-z0-9-]*$'
$script:AzDevOpsSetupProjectForbiddenPattern = '[\p{Cc}\\/:~&%;@''"?<>|#$*{},+=\[\]^`]'
$script:AzDevOpsSetupProjectBadStartPattern  = '^[-.]'
$script:AzDevOpsSetupControlCharPattern      = '\p{Cc}'

$script:AzDevOpsSetupActionAdded     = 'Added'
$script:AzDevOpsSetupActionReplaced  = 'Replaced'
$script:AzDevOpsSetupActionMoved     = 'Moved'
$script:AzDevOpsSetupActionMalformed = 'Malformed'

# az reports these when the sign-in itself is the problem; `az login` fixes
# them, so they get that hint instead of "check the URL".
$script:AzDevOpsSetupReauthPattern   = 'AADSTS\d+|interaction_required|invalid_grant|az login'
$script:AzDevOpsSetupUserAccountType = 'user'
$script:AzDevOpsSetupGuestUpnMarker  = '#EXT#'
$script:AzDevOpsSetupEmailPattern    = '^[^@\s]+@[^@\s]+$'

$script:AzDevOpsSetupGridModule       = 'Microsoft.PowerShell.ConsoleGuiTools'
$script:AzDevOpsSetupUrlExample       = 'https://dev.azure.com/myorg/My%20Project'
$script:AzDevOpsSetupQuitPattern      = '^(q|quit)$'
$script:AzDevOpsSetupClearTeamKeyword = 'none'


# ---------------------------------------------------------------------------
# Pure helpers — no I/O, covered by tests/azdevops_setup.Tests.ps1
# ---------------------------------------------------------------------------

function Test-AzDevOpsSetupUrlNames {
    # Private. $true when the org and project names decoded from a pasted URL
    # are safe to hand to `az` as arguments. A crafted link such as
    # .../org/Proj%26calc decodes to a name containing a shell metacharacter,
    # which cmd.exe would act on when it launches az.cmd. An empty project is
    # fine - it means the URL stopped at the org.
    param(
        [string] $OrgName,
        [string] $Project
    )

    if ($OrgName -notmatch $script:AzDevOpsSetupOrgNamePattern) {
        return $false
    }

    if (-not $Project) {
        return $true
    }

    $hasForbiddenChar = $Project -match $script:AzDevOpsSetupProjectForbiddenPattern
    $hasBadStart      = $Project -match $script:AzDevOpsSetupProjectBadStartPattern

    $safe = -not ($hasForbiddenChar -or $hasBadStart)
    return $safe
}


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

    $namesAreSafe = Test-AzDevOpsSetupUrlNames -OrgName $orgName -Project $project
    if (-not $namesAreSafe) {
        return $null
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
    # written into $profile, whatever quotes the value contains. Control
    # characters are dropped: a line break inside a value could otherwise put
    # text that looks like the block's end marker on a line of its own.
    param([string] $Value)

    $singleLine = $Value -replace $script:AzDevOpsSetupControlCharPattern, ''
    $doubled    = $singleLine -replace $script:AzDevOpsSetupQuoteCharClass, '$0$0'
    $literal    = "'$doubled'"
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


function Get-AzDevOpsSetupDotSourcePrefix {
    # Private. Regex prefix matching a line up to and including a dot-source
    # operator: at the start of the line, or after an opening brace / paren /
    # semicolon so a guarded one-liner - if (Test-Path $p) { . $p } - counts
    # too. A '#' before the operator means it is commented out.
    $prefix = '(?m)^(?<indent>[ \t]*)(?:[^\r\n#]*?[{;(][ \t]*)?\.[ \t]+'
    return $prefix
}


function Get-AzDevOpsSetupStrayLines {
    # Finds dot-sources of the suite's entry point that sit OUTSIDE the managed
    # block - a hand-written install line that would load the suite a second
    # time. Returns { Index; LineNumber; Text } rows in file order; Index is
    # the offset of the line's first non-blank character.
    param([string] $Text)

    $strays = New-Object System.Collections.Generic.List[object]
    if (-not $Text) {
        return $strays
    }

    $prefix   = Get-AzDevOpsSetupDotSourcePrefix
    $homeFile = [regex]::Escape($script:AzDevOpsSetupHomeFile)
    $pattern  = "$prefix[^\r\n]*$homeFile[^\r\n]*"

    $blockMatch = Get-AzDevOpsSetupBlockMatch -Text $Text

    foreach ($match in [regex]::Matches($Text, $pattern)) {
        $insideBlock = $null -ne $blockMatch -and
            $match.Index -ge $blockMatch.Index -and
            $match.Index -lt ($blockMatch.Index + $blockMatch.Length)

        if ($insideBlock) {
            continue
        }

        $lineStart  = $match.Index + $match.Groups['indent'].Length
        $lineNumber = ($Text.Substring(0, $match.Index) -split "\n").Count

        $strays.Add([PSCustomObject]@{
            Index      = $lineStart
            LineNumber = $lineNumber
            Text       = $match.Value.Trim()
        })
    }

    return $strays
}


function New-AzDevOpsSetupProfileUpdate {
    # Private. The { Text; Action; StrayCount } result of a profile rewrite.
    param(
        [AllowEmptyString()] [string] $Text,
        [Parameter(Mandatory)] [string] $Action,
        [int] $StrayCount = 0
    )

    $update = [PSCustomObject]@{
        Text       = $Text
        Action     = $Action
        StrayCount = $StrayCount
    }
    return $update
}


function Disable-AzDevOpsSetupStrayLines {
    # Private. Comments out every hand-written load line outside the block.
    # Returns { Text; Count }.
    param([AllowEmptyString()] [string] $Text)

    $commentPrefix = '# (disabled by az-Initialize-AzurePowcuts - now loaded from the azure-powcuts block) '

    $strays  = @(Get-AzDevOpsSetupStrayLines -Text $Text)
    $working = $Text

    # Back to front so earlier offsets stay valid as text is inserted.
    for ($i = $strays.Count - 1; $i -ge 0; $i--) {
        $working = $working.Insert($strays[$i].Index, $commentPrefix)
    }

    $disabled = [PSCustomObject]@{
        Text  = $working
        Count = $strays.Count
    }
    return $disabled
}


function Add-AzDevOpsSetupBlockAtEnd {
    # Private. Appends the block after the existing text, separated from it by
    # one blank line, without altering a byte of what is already there.
    param(
        [AllowEmptyString()] [string] $Text,
        [Parameter(Mandatory)] [string] $BlockText,
        [Parameter(Mandatory)] [string] $Newline
    )

    if ($Text.Length -eq 0) {
        $onlyBlock = "$BlockText$Newline"
        return $onlyBlock
    }

    $separator = if ($Text -match '\n[ \t]*\r?\n$') {
        ''
    } elseif ($Text.EndsWith("`n")) {
        $Newline
    } else {
        "$Newline$Newline"
    }

    $appended = "$Text$separator$BlockText$Newline"
    return $appended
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

    $newline    = Get-AzDevOpsSetupNewline -Text $working
    $blockText  = $BlockLines -join $newline
    $strayCount = 0

    if ($DisableStray) {
        $disabled   = Disable-AzDevOpsSetupStrayLines -Text $working
        $working    = $disabled.Text
        $strayCount = $disabled.Count
    }

    $blockMatch = Get-AzDevOpsSetupBlockMatch -Text $working

    if ($null -eq $blockMatch) {
        $hasLoneMarker = $working.Contains($script:AzDevOpsSetupBlockStart) -or
            $working.Contains($script:AzDevOpsSetupBlockEnd)

        if ($hasLoneMarker) {
            $malformed = New-AzDevOpsSetupProfileUpdate -Text $Text -Action $script:AzDevOpsSetupActionMalformed
            return $malformed
        }

        $addedText = Add-AzDevOpsSetupBlockAtEnd -Text $working -BlockText $blockText -Newline $newline
        $added     = New-AzDevOpsSetupProfileUpdate -Text $addedText -Action $script:AzDevOpsSetupActionAdded -StrayCount $strayCount
        return $added
    }

    $before = $working.Substring(0, $blockMatch.Index)
    $after  = $working.Substring($blockMatch.Index + $blockMatch.Length)

    $prefix          = Get-AzDevOpsSetupDotSourcePrefix
    $homeFile        = [regex]::Escape($script:AzDevOpsSetupHomeFile)
    $bashcutsPattern = "$prefix(?![^\r\n]*$homeFile)[^\r\n]*bashcuts"
    $bashcutsAfter   = $after -match $bashcutsPattern

    if (-not $bashcutsAfter) {
        $replaced = New-AzDevOpsSetupProfileUpdate -Text "$before$blockText$after" -Action $script:AzDevOpsSetupActionReplaced -StrayCount $strayCount
        return $replaced
    }

    $afterWithoutLeadingNewline = $after -replace '^\r?\n', ''
    $withoutBlock = "$before$afterWithoutLeadingNewline"

    $movedText = Add-AzDevOpsSetupBlockAtEnd -Text $withoutBlock -BlockText $blockText -Newline $newline
    $moved     = New-AzDevOpsSetupProfileUpdate -Text $movedText -Action $script:AzDevOpsSetupActionMoved -StrayCount $strayCount
    return $moved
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
    # or $null when there was no file to back up. Throws when the folder, the
    # backup, or the write fails - the profile is never overwritten without its
    # backup in place, and the caller never reports a write that didn't happen.
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Text,
        [Parameter(Mandatory)] [System.Text.Encoding] $Encoding
    )

    $backupSuffixFormat = 'yyyyMMdd-HHmmss'
    $backupPath = $null

    $folder = Split-Path -Parent $Path
    if ($folder -and -not (Test-Path -LiteralPath $folder)) {
        New-Item -ItemType Directory -Path $folder -Force -ErrorAction Stop | Out-Null
    }

    if (Test-Path -LiteralPath $Path) {
        $stamp      = (Get-Date).ToString($backupSuffixFormat)
        $backupPath = "$Path.azure-powcuts-backup-$stamp"
        Copy-Item -LiteralPath $Path -Destination $backupPath -Force -ErrorAction Stop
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
    $tree   = ConvertFrom-AzDevOpsAzJsonResult -Result $result
    return $tree
}


function Read-AzDevOpsSetupTypedPath {
    # Private. Fallback for when the area / iteration list can't be read: a
    # typed path, pre-filled with the last choice or else the project root.
    param(
        [Parameter(Mandatory)] [ValidateSet('Iteration', 'Area')] [string] $Kind,
        [string] $Previous,
        [Parameter(Mandatory)] [hashtable] $State
    )

    $kindLabel = $Kind.ToLower()
    Write-Host "  !   Couldn't read the $kindLabel list - type the $kindLabel path instead." -ForegroundColor Yellow

    $default = if ($Previous) {
        $Previous
    } else {
        $State.Project
    }

    $typed = Read-AzDevOpsValueOrDefault -Prompt "$Kind path" -Default $default
    return $typed
}


function Get-AzDevOpsSetupClassificationRoot {
    # Private. The project-root path of an area / iteration tree - itself a
    # valid area ("whole project") and iteration ("no sprint") - falling back
    # to the project name when the tree root doesn't carry it.
    param(
        [Parameter(Mandatory)] $Tree,
        [Parameter(Mandatory)] [ValidateSet('Iteration', 'Area')] [string] $Kind,
        [Parameter(Mandatory)] [hashtable] $State
    )

    $root = Get-AzDevOpsClassificationProjectName -Tree $Tree -Kind $Kind
    if (-not $root) {
        $root = $State.Project
    }

    return $root
}


# ---------------------------------------------------------------------------
# Steps. Each prints its own status and returns New-AzDevOpsStepResult.
# ---------------------------------------------------------------------------

function Install-AzDevOpsSetupGridTools {
    # Private. Offers and performs the ConsoleGuiTools install. Every outcome
    # is acceptable to setup, so this returns nothing - it only reports.
    param([Parameter(Mandatory)] [hashtable] $State)

    $moduleName = $script:AzDevOpsSetupGridModule

    Write-Host "  --  $moduleName not installed (pickers fall back to numbered menus)" -ForegroundColor DarkYellow

    if (-not (Read-AzDevOpsYesNo -Prompt 'Install it for the current user now?')) {
        Write-Host "      Later: Install-Module $moduleName -Scope CurrentUser"
        return
    }

    try {
        Install-Module -Name $moduleName -Scope CurrentUser -ErrorAction Stop
    }
    catch {
        Write-Host "  !   Install failed: $($_.Exception.Message)" -ForegroundColor Yellow
        Write-Host "      Continuing with numbered menus."
        return
    }

    if (Test-ConsoleGridAvailable) {
        Write-Host "  OK  $moduleName installed" -ForegroundColor Green
        $State.Summary.Add("Installed $moduleName")
    }
}


function Confirm-AzDevOpsSetupGridTools {
    # Optional step: the grid pickers are nicer, but every picker has a
    # numbered-menu fallback, so declining or failing here never blocks setup.
    param([Parameter(Mandatory)] [hashtable] $State)

    if (Test-ConsoleGridAvailable) {
        Write-Host "  OK  $($script:AzDevOpsSetupGridModule) available (grid pickers)" -ForegroundColor Green
    } else {
        Install-AzDevOpsSetupGridTools -State $State
    }

    $stepResult = New-AzDevOpsStepResult -Ok $true
    return $stepResult
}


function Write-AzDevOpsSetupAzFailure {
    # Private. Explains a failed az call during setup. A sign-in problem
    # (expired or revoked token, MFA / Conditional Access, wrong tenant) gets
    # the `az login` hint; anything else gets the caller's own hint.
    param(
        [Parameter(Mandatory)] $Result,
        [Parameter(Mandatory)] [string] $Summary,
        [Parameter(Mandatory)] [string] $OtherwiseHint
    )

    $firstLine = Get-AzDevOpsFirstStderrLine -Stderr $Result.Error

    Write-Host "  !   $Summary" -ForegroundColor Yellow
    if ($firstLine) {
        Write-Host "      $firstLine" -ForegroundColor Yellow
    }

    if ($Result.Error -match $script:AzDevOpsSetupReauthPattern) {
        Write-Host "      Your az sign-in needs refreshing. Run 'az login --allow-no-subscriptions' (add --tenant <tenant> if this org is in another directory), then enter the URL again."
        return
    }

    Write-Host "      $OtherwiseHint"
}


function Read-AzDevOpsSetupProjectPick {
    # Private. When the pasted URL stops at the org, lists the org's projects
    # and lets the user choose one. Returns '' when the list can't be read.
    param([Parameter(Mandatory)] [string] $Organization)

    $result = Get-AzDevOpsProjectList -Organization $Organization
    $parsed = ConvertFrom-AzDevOpsAzJsonResult -Result $result

    if ($null -eq $parsed) {
        Write-AzDevOpsSetupAzFailure -Result $result -Summary "Couldn't list projects in $Organization" -OtherwiseHint 'Check the org name, and that the account you signed in with belongs to it.'
        return ''
    }

    $names = @($parsed.value | ForEach-Object { [string]$_.name } | Sort-Object)
    if ($names.Count -eq 0) {
        Write-Host "  !   No projects visible to you in $Organization" -ForegroundColor Yellow
        return ''
    }

    $picked = Read-AzDevOpsNumberedPick -Title "Projects in $Organization" -Choices $names
    return $picked
}


function Resolve-AzDevOpsSetupProjectName {
    # Private. Proves the project exists and the signed-in account can open
    # it. Returns the project's name as Azure DevOps spells it, or '' (after
    # explaining why) when it can't be opened.
    param(
        [Parameter(Mandatory)] [string] $Organization,
        [Parameter(Mandatory)] [string] $Project
    )

    $info   = Get-AzDevOpsProjectInfo -Organization $Organization -Project $Project
    $record = ConvertFrom-AzDevOpsAzJsonResult -Result $info

    if ($info.ExitCode -ne 0) {
        Write-AzDevOpsSetupAzFailure -Result $info -Summary "Couldn't open project '$Project' in $Organization" -OtherwiseHint 'Check the URL, and that the account you signed in with has access to this project.'
        return ''
    }

    if ($record -and $record.name) {
        $canonicalName = [string]$record.name
        return $canonicalName
    }

    return $Project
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
            $quit = New-AzDevOpsStepResult -Ok $false -FailMessage 'no project URL given'
            return $quit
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

        $canonicalName = Resolve-AzDevOpsSetupProjectName -Organization $parsed.Org -Project $project
        if (-not $canonicalName) {
            continue
        }

        $State.Org     = $parsed.Org
        $State.Project = $canonicalName

        Write-Host "  OK  organization = $($State.Org)" -ForegroundColor Green
        Write-Host "  OK  project      = $($State.Project)" -ForegroundColor Green

        $found = New-AzDevOpsStepResult -Ok $true
        return $found
    }
}


function Get-AzDevOpsSetupAccountEmail {
    # Private. The signed-in az account's name, but only when it is a person's
    # address. A service principal reports its client id here, a managed
    # identity reports 'systemAssignedIdentity', and a guest reports an
    # '#EXT#' name - none of which Azure DevOps knows the user by, so those
    # return '' and the prompt is left empty for the user to fill in.
    $account = az account show --output json 2>$null | ConvertFrom-Json
    if (-not $account -or -not $account.user) {
        return ''
    }

    $name     = [string]$account.user.name
    $isPerson = $account.user.type -eq $script:AzDevOpsSetupUserAccountType
    $isGuest  = $name.Contains($script:AzDevOpsSetupGuestUpnMarker)

    if (-not $isPerson -or $isGuest -or $name -notmatch $script:AzDevOpsSetupEmailPattern) {
        return ''
    }

    return $name
}


function Read-AzDevOpsSetupEmail {
    # Private. AZ_USER_EMAIL, pre-filled from the last run or else from the
    # signed-in az account. Re-prompts on something that isn't an address;
    # an empty answer is allowed (the variable is optional) but called out.
    param([Parameter(Mandatory)] [hashtable] $State)

    $default = Get-AzDevOpsSetupPrevious -State $State -Name 'AZ_USER_EMAIL'
    if (-not $default) {
        $default = Get-AzDevOpsSetupAccountEmail
    }

    if (-not $default) {
        Write-Host "    No email to suggest from your az sign-in - type the address Azure DevOps knows you by." -ForegroundColor DarkGray
    } else {
        Write-Host "    Check this is the address Azure DevOps knows you by; it can differ from your az sign-in." -ForegroundColor DarkGray
    }

    while ($true) {
        $email = Read-AzDevOpsValueOrDefault -Prompt 'Your Azure DevOps email' -Default $default

        if (-not $email) {
            Write-Host "  --  AZ_USER_EMAIL left unset - the mentions view will be less accurate. Re-run setup to add it." -ForegroundColor DarkYellow
            return ''
        }

        if ($email -match $script:AzDevOpsSetupEmailPattern) {
            return $email
        }

        Write-Host "      '$email' doesn't look like an email address." -ForegroundColor Yellow
    }
}


function Read-AzDevOpsSetupArea {
    # Private. AZ_AREA picked from the project's real area tree. The project
    # root is offered too - it is a valid area path that the tree flattener
    # leaves out.
    param([Parameter(Mandatory)] [hashtable] $State)

    $previous = Get-AzDevOpsSetupPrevious -State $State -Name 'AZ_AREA'
    $tree     = Get-AzDevOpsSetupClassificationTree -Kind 'Area' -State $State

    if ($null -eq $tree) {
        $typed = Read-AzDevOpsSetupTypedPath -Kind 'Area' -Previous $previous -State $State
        return $typed
    }

    $rootArea   = Get-AzDevOpsSetupClassificationRoot -Tree $tree -Kind 'Area' -State $State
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
        $typed = Read-AzDevOpsSetupTypedPath -Kind 'Iteration' -Previous $previous -State $State
        return $typed
    }

    $rootIteration = Get-AzDevOpsSetupClassificationRoot -Tree $tree -Kind 'Iteration' -State $State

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
    if ($State.Email) {
        Write-Host "  OK  AZ_USER_EMAIL = $($State.Email)" -ForegroundColor Green
    }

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


function Read-AzDevOpsSetupStrayDecision {
    # Private. Tells the user about hand-written load lines outside the block
    # and asks whether to comment them out. $false when there are none.
    param([object[]] $Strays)

    if ($null -eq $Strays -or $Strays.Count -eq 0) {
        return $false
    }

    Write-Host "  !   This profile already loads azure-powcuts outside the managed block:" -ForegroundColor Yellow

    foreach ($stray in $Strays) {
        Write-Host "        line $($stray.LineNumber): $($stray.Text)" -ForegroundColor Yellow
    }

    Write-Host "      Left as-is, the suite would load twice (startup sync and digest run twice)."

    $disable = Read-AzDevOpsYesNo -Prompt 'Comment out those line(s)?'
    return $disable
}


function Write-AzDevOpsSetupPreview {
    # Private. Shows where the block is going, what will happen to the file,
    # and the exact block - everything the confirmation that follows covers.
    param(
        [Parameter(Mandatory)] [string] $ProfilePath,
        [Parameter(Mandatory)] [string[]] $BlockLines,
        [Parameter(Mandatory)] [bool] $ProfileChanged
    )

    $profileExists = Test-Path -LiteralPath $ProfilePath

    Write-Host ""
    Write-Host "    Profile: $ProfilePath" -ForegroundColor Cyan

    if (-not $profileExists) {
        Write-Host "    (does not exist yet - it will be created)" -ForegroundColor DarkGray
    } elseif ($ProfileChanged) {
        Write-Host "    (a timestamped backup is saved beside it first)" -ForegroundColor DarkGray
    } else {
        Write-Host "    (already up to date - the file will not be rewritten)" -ForegroundColor DarkGray
    }

    Write-Host ""

    foreach ($line in $BlockLines) {
        Write-Host "      $line" -ForegroundColor White
    }

    Write-Host ""
}


function Write-AzDevOpsSetupProfileChange {
    # Private. Saves the rewritten profile and records what happened for the
    # closing summary. Returns $false - after saying why - when the backup or
    # the write fails, so nothing is reported as written that wasn't.
    param(
        [Parameter(Mandatory)] [hashtable] $State,
        [Parameter(Mandatory)] $Update,
        [Parameter(Mandatory)] [System.Text.Encoding] $Encoding
    )

    $profilePath = $State.ProfilePath
    $actionLabel = $Update.Action.ToLower()

    try {
        $backupPath = Save-AzDevOpsSetupProfile -Path $profilePath -Text $Update.Text -Encoding $Encoding
    }
    catch {
        Write-Host "  X   Couldn't write ${profilePath}: $($_.Exception.Message)" -ForegroundColor Red
        return $false
    }

    Write-Host "  OK  Profile block written ($actionLabel)" -ForegroundColor Green
    $State.Summary.Add("Profile block $actionLabel in $profilePath")

    if ($backupPath) {
        Write-Host "  OK  Backup: $backupPath" -ForegroundColor Green
        $State.Summary.Add("Profile backup at $backupPath")
    }

    if ($Update.StrayCount -gt 0) {
        $State.Summary.Add("Commented out $($Update.StrayCount) older azure-powcuts load line(s) in the profile")
    }

    return $true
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

    $disableStray = Read-AzDevOpsSetupStrayDecision -Strays $strays
    $update       = Update-AzDevOpsSetupProfileText -Text $existing -BlockLines $blockLines -DisableStray:$disableStray

    if ($update.Action -eq $script:AzDevOpsSetupActionMalformed) {
        Write-Host "  X   $profilePath has an azure-powcuts marker line without its pair." -ForegroundColor Red
        Write-Host "      Remove the leftover '$($script:AzDevOpsSetupBlockStart)' / '$($script:AzDevOpsSetupBlockEnd)' line, then re-run."

        $malformed = New-AzDevOpsStepResult -Ok $false -FailMessage 'profile block markers are unbalanced'
        return $malformed
    }

    $errorsBefore = Get-AzDevOpsSetupParseErrorCount -Text $existing
    $errorsAfter  = Get-AzDevOpsSetupParseErrorCount -Text $update.Text

    if ($errorsAfter -gt $errorsBefore) {
        Write-Host "  X   The updated profile would not parse, so nothing was written." -ForegroundColor Red

        if ($disableStray) {
            Write-Host "      Commenting out the older load line is what broke it. Re-run and answer no to that question, then remove the line by hand."
        }

        $unparseable = New-AzDevOpsStepResult -Ok $false -FailMessage 'generated profile failed its syntax check'
        return $unparseable
    }

    $profileChanged = $update.Text -cne $existing
    Write-AzDevOpsSetupPreview -ProfilePath $profilePath -BlockLines $blockLines -ProfileChanged $profileChanged

    $question = "Write this block to your profile and set the az devops defaults to '$($State.Project)'?"
    if (-not (Read-AzDevOpsYesNo -Prompt $question)) {
        Write-Host "    Nothing was changed."

        $declined = New-AzDevOpsStepResult -Ok $false -FailMessage 'profile write declined'
        return $declined
    }

    if ($profileChanged) {
        $written = Write-AzDevOpsSetupProfileChange -State $State -Update $update -Encoding $encoding

        if (-not $written) {
            $writeFailed = New-AzDevOpsStepResult -Ok $false -FailMessage 'profile could not be written (nothing else was changed)'
            return $writeFailed
        }
    } else {
        Write-Host "  OK  Profile block already up to date" -ForegroundColor Green
    }

    $configured = Set-AzDevOpsConfiguredDefaults -Organization $State.Org -Project $State.Project
    if (-not $configured.Ok) {
        Write-Host "  X   az devops configure failed: $($configured.Output)" -ForegroundColor Red

        $configureFailed = New-AzDevOpsStepResult -Ok $false -FailMessage 'az devops configure failed (the profile block is already written)'
        return $configureFailed
    }

    Write-Host "  OK  az devops defaults set" -ForegroundColor Green
    $State.Summary.Add("az devops defaults: $($State.Org) / $($State.Project)")

    Set-AzDevOpsSetupSessionEnv -Settings $settings
    Clear-AzDevOpsClassificationMemo
    Clear-AzDevOpsAuthMemo

    $saved = New-AzDevOpsStepResult -Ok $true
    return $saved
}


function Get-AzDevOpsSetupFailedDatasetNames {
    # Private. Names of the datasets the sync just recorded as failed.
    # az-Sync-AzDevOpsCache writes last-sync.json even when some fail, so the
    # file existing is not proof the cache is complete.
    param([Parameter(Mandatory)] [string] $LastSyncPath)

    try {
        $lastSync = Get-Content -LiteralPath $LastSyncPath -Raw | ConvertFrom-Json
    }
    catch {
        return @()
    }

    $errored = @(Get-AzDevOpsErroredDatasets -CacheAge $lastSync)
    $names   = @($errored | ForEach-Object { $_.Name })
    return $names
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

        $notSynced = New-AzDevOpsStepResult -Ok $false -FailMessage 'first cache sync did not complete (run az-Sync-AzDevOpsCache to retry)'
        return $notSynced
    }

    $failedNames = @(Get-AzDevOpsSetupFailedDatasetNames -LastSyncPath $paths.LastSync)

    if ($failedNames.Count -gt 0) {
        $failedList = $failedNames -join ', '
        Write-Host "  !   Partial sync - these datasets failed: $failedList" -ForegroundColor Yellow
        Write-Host "      The rest is usable. Run az-Sync-AzDevOpsCache to retry; details are in $($paths.Log)"
        $State.Summary.Add("Cache partly synced to $($paths.Dir) (failed: $failedList)")
    } else {
        Write-Host "  OK  Cache synced" -ForegroundColor Green
        $State.Summary.Add("Cache synced to $($paths.Dir)")
    }

    $synced = New-AzDevOpsStepResult -Ok $true
    return $synced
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

        Write-Host "  Remove the $($script:AzDevOpsSetupHomeFile) line from each; the block in $($State.ProfilePath) covers every host."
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

    # The profile is read and written through .NET file APIs, which resolve a
    # relative path against the process directory (not the PowerShell
    # location) and don't expand '~'. Make it absolute once, up front.
    $ProfilePath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ProfilePath)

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
        @{ Name = 'Azure CLI'; Action = { az-Confirm-AzDevOpsCli } },
        @{ Name = 'azure-devops extension'; Action = { az-Confirm-AzDevOpsExtension } },
        @{ Name = 'Azure login session'; Action = { az-Confirm-AzDevOpsLogin } },
        @{ Name = 'Grid pickers (optional)'; Action = { Confirm-AzDevOpsSetupGridTools -State $state } },
        @{ Name = 'Your Azure DevOps project'; Action = { Read-AzDevOpsSetupProject -State $state } },
        @{ Name = 'Email, area, iteration, team'; Action = { Read-AzDevOpsSetupInputs -State $state } },
        @{ Name = 'PowerShell profile + az devops defaults'; Action = { Save-AzDevOpsSetupConfiguration -State $state } },
        @{ Name = 'Query files + first cache sync'; Action = { Invoke-AzDevOpsSetupFirstSync -State $state } },
        @{ Name = 'Verify with az-Connect-AzDevOps'; Action = { Confirm-AzDevOpsSetupConnection -State $state } }
    )

    for ($i = 0; $i -lt $steps.Count; $i++) {
        $step       = $steps[$i]
        $stepNumber = $i + 1

        Write-Host ""
        Write-Host "Setup step $stepNumber of $($steps.Count) - $($step.Name)" -ForegroundColor White

        $result = & $step.Action
        if (-not $result.Ok) {
            Write-Host ""
            Write-Host "SETUP NOT FINISHED - stopped at step $stepNumber ($($step.Name)): $($result.FailMessage)" -ForegroundColor Red
            Write-Host "Earlier steps are kept. Run az-Initialize-AzurePowcuts (or pwsh ./setup.ps1) to pick up from here."
            return
        }
    }

    Write-AzDevOpsSetupSummary -State $state
}
