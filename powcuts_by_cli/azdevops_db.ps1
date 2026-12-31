# ---------------------------------------------------------------------------
# Azure DevOps data-plane wrapper layer.
#
# Every `az boards ...` invocation in the azure-powcuts codebase routes through one
# of the wrappers in this file so higher-level functions in the azdevops_*.ps1
# family stay decoupled from `az` argument shapes, JSON deserialization, and
# stderr handling. Future caching, retry, or alternative transport changes are
# a one-file edit.
#
# Conventions:
#   - Every wrapper returns the canonical { Json, Error, ExitCode } envelope
#     produced by Invoke-AzDevOpsAzJson, leaving ConvertFrom-Json to the
#     caller. This matches the existing helper shape and keeps wrappers thin.
#   - Session/admin calls (az login, az account show, az extension *,
#     az devops configure) are NOT wrapped here - they live in
#     azdevops_auth.ps1 alongside az-Connect-AzDevOps.
#   - Invoke-AzDevOpsRestJson is an opt-in second transport that returns the
#     same envelope from the Azure DevOps REST API using a Personal Access
#     Token (see the "REST transport" section below). The read wrappers pick
#     it when Get-AzDevOpsTransport returns 'Rest' and reshape the response to
#     what `az` prints, so callers and cache files are transport-agnostic.
#     The write wrappers pick it the same way and send JSON Patch requests.
#
# Diagnostic echoes:
#   - Every call through Invoke-AzDevOpsAzJson echoes the assembled `az`
#     command line before invoking and the elapsed-time / exit-code summary
#     after the call returns. WIQL queries additionally echo the WIQL string
#     as its own labeled line via Invoke-AzDevOpsBoardsQuery so the SQL-ish
#     text isn't buried inside the `--wiql` arg of the command echo.
#   - All echoes go through Write-Host (host stream only) so the canonical
#     { Json, Error, ExitCode } envelope is unaffected for callers that
#     consume the function's return value.
# ---------------------------------------------------------------------------


function Write-AzDevOpsQueryEcho {
    # Private helper - emits a single status line for query echoes (the WIQL
    # string, the assembled `az` command, and the post-call elapsed/exit
    # summary). Lifts the indent and arrow glyph into one place so the
    # visual style stays consistent across callers and a future tweak
    # (different glyph, different indent, different default color) is a
    # one-line edit. Uses an unapproved-verb-free name (Write-* is approved)
    # but is treated as private to azdevops_db.ps1 / azdevops_*.ps1 family.
    param(
        [Parameter(Mandatory)] [string] $Message,
        [string] $Color = 'DarkCyan'
    )

    $indent    = '  '
    $arrowChar = "$([char]0x21B3)"   # downwards arrow with tip rightwards
    $line      = "$indent$arrowChar $Message"

    Write-Host $line -ForegroundColor $Color
}


function Format-AzDevOpsCommandDisplay {
    # Private helper - renders an `az` ArgList into a human-readable single
    # line for echo output. Args containing whitespace or quotes get wrapped
    # in double quotes (with embedded quotes escaped); plain args stay
    # unquoted. Appends `--output json` to match what Invoke-AzDevOpsAzJson
    # actually runs so a copy-pasted line reproduces the call faithfully.
    param([Parameter(Mandatory)] [string[]] $ArgList)

    $displayParts = @()
    foreach ($a in $ArgList) {
        $needsQuote = $a -match '\s|"'
        if ($needsQuote) {
            $escaped = $a -replace '"', '\"'
            $displayParts += "`"$escaped`""
        } else {
            $displayParts += $a
        }
    }

    $command = "az $($displayParts -join ' ') --output json"
    return $command
}


function Get-AzDevOpsCommandHeadline {
    # Private helper - extracts a short subcommand-only headline from an `az`
    # ArgList by joining tokens up to (but not including) the first `--flag`
    # arg. Used for the post-call elapsed/exit summary line so the trailing
    # echo stays compact (e.g. `az boards query (0.8s, exit=0)`) instead of
    # repeating the full command which is already on the line above.
    param([Parameter(Mandatory)] [string[]] $ArgList)

    $parts = @('az')
    foreach ($a in $ArgList) {
        if ($a -like '--*') {
            break
        }
        $parts += $a
    }

    $headline = $parts -join ' '
    return $headline
}


function Get-AzDevOpsConfiguredDefaults {
    # Reads the current `az devops configure --defaults` values (org URL and
    # project name). Returns [PSCustomObject]@{ Org = '...'; Project = '...' }
    # with empty strings when not configured. Results are cached per-session so
    # the az invocation runs at most once per PowerShell session.
    #
    # In REST mode there is no `az` to ask: the org and project come from the
    # env vars / active project map entry instead, and are not cached so a
    # project switch is picked up immediately.
    #
    # An org URL the REST transport would refuse (plain http, or carrying
    # user:password@) is blanked, so it is never echoed or built into a link.
    if (Test-AzDevOpsRestTransport) {
        $restScope = Get-AzDevOpsRestScope

        $isOrgUsable = Test-AzDevOpsRestOrgUrl -Org $restScope.Org
        if (-not $isOrgUsable) {
            $restScope.Org = ''
        }

        return $restScope
    }

    if ($null -ne $global:AzDevOpsCachedConfiguredDefaults) {
        return $global:AzDevOpsCachedConfiguredDefaults
    }

    $lines = az devops configure --list 2>$null
    $org     = ''
    $project = ''

    if ($LASTEXITCODE -eq 0 -and $lines) {
        $orgLine     = @($lines) | Where-Object { $_ -match '^\s*organization\s*=' } | Select-Object -First 1
        $projectLine = @($lines) | Where-Object { $_ -match '^\s*project\s*='      } | Select-Object -First 1

        if ($orgLine) {
            $org = ($orgLine -split '=', 2)[1].Trim()
        }

        if ($projectLine) {
            $project = ($projectLine -split '=', 2)[1].Trim()
        }
    }

    $result = [PSCustomObject]@{ Org = $org; Project = $project }
    $global:AzDevOpsCachedConfiguredDefaults = $result
    return $result
}


function Set-AzDevOpsConfiguredDefaults {
    # Writes the org URL and project name to `az devops configure --defaults`
    # and drops the per-session cache Get-AzDevOpsConfiguredDefaults keeps, so
    # the next read sees the new values. Returns { Ok; Output } - Output is
    # az's own message, for the caller to show when Ok is $false.
    param(
        [Parameter(Mandatory)] [string] $Organization,
        [Parameter(Mandatory)] [string] $Project
    )

    $configureOutput = az devops configure --defaults "organization=$Organization" "project=$Project" 2>&1
    $ok = $LASTEXITCODE -eq 0

    if ($ok) {
        $global:AzDevOpsCachedConfiguredDefaults = $null
    }

    $result = [PSCustomObject]@{
        Ok     = $ok
        Output = "$configureOutput"
    }
    return $result
}


function ConvertTo-AzDevOpsNativeArgList {
    # Escapes embedded double quotes in each native-command argument so values
    # survive the hand-off to the az CLI intact. PowerShell does not escape an
    # embedded " when marshaling an argument array to a native process on
    # Windows PowerShell 5.1, nor when the target is a batch wrapper like
    # az.cmd under PowerShell 7.x - the quote terminates the argument early and
    # a Title such as  Add "dark mode" toggle  reaches az mangled.
    #
    # Per the Win32 CommandLineToArgvW rules each literal " becomes \" and any
    # run of backslashes immediately preceding a quote is doubled, so the
    # python process az.cmd launches reconstructs the original text. Outer
    # quoting (for values containing spaces) is left to PowerShell's Legacy
    # marshaling, which Invoke-AzDevOpsAzJson pins. Private helper - unapproved
    # verb is fine since it isn't user-facing.
    param([Parameter(Mandatory)] [string[]] $ArgList)

    $quoteEscapePattern = '(\\*)"'
    $quoteEscapeReplace = '${1}${1}\"'

    $escaped = @(foreach ($arg in $ArgList) {
        $value = [string]$arg

        if ($value -notmatch '"') {
            $value
        } else {
            $value -replace $quoteEscapePattern, $quoteEscapeReplace
        }
    })

    return $escaped
}


function Write-AzDevOpsQuerySummary {
    # Private helper - the post-call summary line shared by both transports,
    # e.g. `az boards query (0.8s, exit=0)` or `GET _apis/projects (0.3s,
    # http=200)`, green on success and red on failure.
    param(
        [Parameter(Mandatory)] [string] $Headline,
        [Parameter(Mandatory)] [timespan] $Elapsed,
        [Parameter(Mandatory)] [string] $StatusLabel,
        [Parameter(Mandatory)] [bool] $Succeeded
    )

    $elapsedText = '{0:N1}s' -f $Elapsed.TotalSeconds
    $summary     = "$Headline ($elapsedText, $StatusLabel)"

    $summaryColor = if ($Succeeded) {
        'DarkGreen'
    } else {
        'Red'
    }

    Write-AzDevOpsQueryEcho -Message $summary -Color $summaryColor
}


function New-AzDevOpsResultEnvelope {
    # Private helper - the canonical { Json, Error, ExitCode } envelope every
    # data-plane wrapper returns. $Json is passed through untouched (string,
    # string[] of az output lines, or $null).
    param(
        $Json,
        [AllowEmptyString()] [string] $ErrorText,
        [Parameter(Mandatory)] [int] $ExitCode
    )

    $envelope = [PSCustomObject]@{
        Json     = $Json
        Error    = $ErrorText
        ExitCode = $ExitCode
    }

    return $envelope
}


function Invoke-AzDevOpsAzJson {
    # Generic wrapper around `az ... --output json` that captures stdout JSON
    # and stderr text separately. The canonical JSON+error path used by every
    # other data-plane wrapper in this file. Emits diagnostic before/after
    # echoes so every query is visible in the terminal alongside its elapsed
    # time and exit code.
    #
    # Org and project scoping rely on `az devops configure --defaults` set in
    # the user's Microsoft profile (via az-Connect-AzDevOps or manually). No
    # flags are auto-injected here; callers that need explicit scoping pass
    # --organization / --project themselves.
    param(
        [Parameter(Mandatory)] [string[]] $ArgList
    )

    $commandDisplay = Format-AzDevOpsCommandDisplay -ArgList $ArgList
    Write-AzDevOpsQueryEcho -Message $commandDisplay -Color 'DarkCyan'

    $invokeArgs = ConvertTo-AzDevOpsNativeArgList -ArgList $ArgList

    # Pin Legacy native-arg marshaling so the manual " -> \" escaping in
    # ConvertTo-AzDevOpsNativeArgList is the only escaping applied. Under
    # PowerShell 7.3+ Standard mode PS would re-escape our backslashes and
    # double-mangle the value; Legacy leaves them untouched and just adds outer
    # quotes for values containing spaces. The variable does not exist on
    # Windows PowerShell 5.1 (already Legacy), where this is a harmless local.
    $PSNativeCommandArgumentPassing = 'Legacy'

    $headline = Get-AzDevOpsCommandHeadline -ArgList $ArgList

    $stderrFile = [System.IO.Path]::GetTempFileName()
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        # Wrap the native az call in the shared console spinner so every query
        # routed through here shows a "working" indicator while it's in flight.
        # GetNewClosure() captures $invokeArgs, $stderrFile, and the Legacy
        # $PSNativeCommandArgumentPassing pin so they survive the hand-off into
        # Invoke-WithSpinner's own scope; $LASTEXITCODE is the global az sets,
        # so it's still readable after the spinner stops (no native command
        # runs between the call and the read).
        $azCall = {
            $output = & az @invokeArgs --output json 2>$stderrFile
            return $output
        }.GetNewClosure()

        $json = Invoke-WithSpinner -ScriptBlock $azCall -Message $headline
        $exit = $LASTEXITCODE

        $stderr = if (Test-Path -LiteralPath $stderrFile) {
            (Get-Content -LiteralPath $stderrFile -Raw)
        } else {
            ''
        }
    } finally {
        Remove-Item -LiteralPath $stderrFile -ErrorAction SilentlyContinue
    }
    $sw.Stop()

    $succeeded = $exit -eq 0
    Write-AzDevOpsQuerySummary -Headline $headline -Elapsed $sw.Elapsed -StatusLabel "exit=$exit" -Succeeded $succeeded

    if ($null -eq $stderr) {
        $stderr = ''
    }

    $envelope = New-AzDevOpsResultEnvelope -Json $json -ErrorText $stderr -ExitCode $exit

    return $envelope
}


# ---------------------------------------------------------------------------
# REST transport (opt-in).
#
# Invoke-AzDevOpsRestJson is the token-authenticated twin of
# Invoke-AzDevOpsAzJson: it calls the Azure DevOps REST API directly and
# returns the same { Json, Error, ExitCode } envelope, so a wrapper can pick a
# transport without its callers noticing. It is used only when
# $env:AZ_DEVOPS_TRANSPORT is 'rest'; otherwise it refuses and makes no call.
#
# Token rules: the Personal Access Token is read from the environment on each
# call, held in a local for the length of that call, and never echoed, cached,
# or written to disk. It is sent only to an https organization URL. Every
# string that leaves this section (echo lines and the Error field) passes
# through Hide-AzDevOpsRestSecret first.
# ---------------------------------------------------------------------------

$script:AzDevOpsTransportEnvVar      = 'AZ_DEVOPS_TRANSPORT'
$script:AzDevOpsRestTokenEnvVar      = 'AZURE_DEVOPS_EXT_PAT'   # the variable `az` itself honors
$script:AzDevOpsOrgEnvVar            = 'AZ_DEVOPS_ORG'
$script:AzDevOpsProjectEnvVar        = 'AZ_PROJECT'
$script:AzDevOpsTransportCli         = 'Cli'
$script:AzDevOpsTransportRest        = 'Rest'
$script:AzDevOpsRestApiVersion       = '7.1'
$script:AzDevOpsRestRequiredScheme   = 'https'
$script:AzDevOpsRestBasicScheme      = 'Basic'
$script:AzDevOpsRestSecretMask       = '***'
$script:AzDevOpsRestSuccessExit      = 0
$script:AzDevOpsRestFailureExit      = 1
$script:AzDevOpsRestStatusNoResponse = 0     # no HTTP response arrived (DNS, refused, timeout)
$script:AzDevOpsRestStatusOkMin      = 200
$script:AzDevOpsRestStatusOkMax      = 299
$script:AzDevOpsRestStatusSignInPage = 203   # Azure DevOps answers a bad token with its HTML sign-in page
$script:AzDevOpsRestTimeoutSeconds   = 60
$script:AzDevOpsRestErrorTextLimit   = 300   # cap for a non-JSON error body (an HTML page) copied into Error
$script:AzDevOpsRestApiVersionKey    = 'api-version'
$script:AzDevOpsRestProjectPlaceholder  = '{project}'       # swapped for the escaped project name in an org-scoped path
$script:AzDevOpsRestServiceCore         = 'Core'
$script:AzDevOpsRestServiceIdentity     = 'Identity'
$script:AzDevOpsRestCloudHost           = 'dev.azure.com'
$script:AzDevOpsRestLegacyHostSuffix    = '.visualstudio.com'
$script:AzDevOpsRestIdentityPrefix      = 'vssps'           # the identity service's host label
$script:AzDevOpsRestIdentityApiVersion  = '7.1-preview.1'
$script:AzDevOpsRestIdentitySearchFilter = 'searchFilter=General'   # matches name, email, and alias
$script:AzDevOpsRestWorkItemBatchSize   = 200               # the workitemsbatch endpoint's per-request ceiling
$script:AzDevOpsRestListPageSize        = 100               # rows per page of a team or member list
$script:AzDevOpsRestListMaxPages        = 50                # stop paging here even if every page came back full
$script:AzDevOpsRestJsonDepth           = 30                # past the deepest work item / team payload, so nothing is truncated to a type name
$script:AzDevOpsRestEmptyArrayJson      = '[]'
$script:AzDevOpsRestValueProperty       = 'value'           # the array a REST list response wraps its rows in
$script:AzDevOpsRestScopeWorkItems      = 'Work Items (Read)'
$script:AzDevOpsRestScopeProjectTeam    = 'Project and Team (Read)'
$script:AzDevOpsRestScopeIdentity       = 'Identity (Read)'
$script:AzDevOpsRestScopeWorkItemsWrite = 'Work Items (Read & write)'

# Problem codes from Get-AzDevOpsRestScopeProblem.
$script:AzDevOpsRestScopeNoOrg      = 'NoOrg'
$script:AzDevOpsRestScopeBadOrg     = 'BadOrg'
$script:AzDevOpsRestScopeNoProject  = 'NoProject'
$script:AzDevOpsRestScopeBadProject = 'BadProject'

$script:AzDevOpsOrgUrlExample = 'https://dev.azure.com/myorg'
$script:AzDevOpsRestWorkItemsPath       = '_apis/wit/workitems'
$script:AzDevOpsRestPatchContentType    = 'application/json-patch+json'
$script:AzDevOpsRestPatchAddOperation   = 'add'
$script:AzDevOpsRestFieldPathPrefix     = '/fields/'
$script:AzDevOpsRestRelationAppendPath  = '/relations/-'   # JSON Patch: append to the relations array

# The friendly relation names `az boards work-item relation add` takes, mapped
# to the link type reference names the REST API wants. az resolves a name
# against the org's live link types; this table covers the stock ones, and a
# reference name passes through for anything else (custom link types).
$script:AzDevOpsRestRelationRefNames = [ordered]@{
    'parent'       = 'System.LinkTypes.Hierarchy-Reverse'
    'child'        = 'System.LinkTypes.Hierarchy-Forward'
    'related'      = 'System.LinkTypes.Related'
    'successor'    = 'System.LinkTypes.Dependency-Forward'
    'predecessor'  = 'System.LinkTypes.Dependency-Reverse'
    'duplicate'    = 'System.LinkTypes.Duplicate-Forward'
    'duplicate of' = 'System.LinkTypes.Duplicate-Reverse'
    'tested by'    = 'Microsoft.VSTS.Common.TestedBy-Forward'
    'tests'        = 'Microsoft.VSTS.Common.TestedBy-Reverse'
    'affects'      = 'Microsoft.VSTS.Common.Affects-Forward'
    'affected by'  = 'Microsoft.VSTS.Common.Affects-Reverse'
}


function Get-AzDevOpsTransport {
    # The only place the transport setting is read. Returns 'Rest' when
    # $env:AZ_DEVOPS_TRANSPORT is 'rest' (any casing) and 'Cli' for anything
    # else, so an unset or mistyped value keeps the default `az` path.
    $setting = [Environment]::GetEnvironmentVariable($script:AzDevOpsTransportEnvVar)

    if ($setting -and $setting.Trim() -ieq $script:AzDevOpsTransportRest) {
        return $script:AzDevOpsTransportRest
    }

    return $script:AzDevOpsTransportCli
}


function Test-AzDevOpsRestTransport {
    $transport = Get-AzDevOpsTransport
    $isRest    = $transport -eq $script:AzDevOpsTransportRest

    return $isRest
}


function Get-AzDevOpsRestToken {
    # The only place the token is read. Returns '' when it is not set.
    $token = [Environment]::GetEnvironmentVariable($script:AzDevOpsRestTokenEnvVar)

    if (-not $token) {
        return ''
    }

    # A value pasted with its quotes ('"abc"') would otherwise be sent as part
    # of the credential and rejected.
    $quoteChars = @('"', "'")
    $trimmed    = $token.Trim().Trim($quoteChars)

    return $trimmed
}


function Get-AzDevOpsRestScope {
    # Org URL and project name for REST calls. Reads the env vars the project
    # switcher hydrates, then falls back to the active project map entry - never
    # `az devops configure`, which REST mode cannot assume is installed.
    $org     = "$([Environment]::GetEnvironmentVariable($script:AzDevOpsOrgEnvVar))"
    $project = "$([Environment]::GetEnvironmentVariable($script:AzDevOpsProjectEnvVar))"

    $needsFallback = (-not $org) -or (-not $project)
    $config        = $null

    if ($needsFallback -and (Get-Command Get-AzDevOpsActiveProjectConfig -ErrorAction SilentlyContinue)) {
        $config = Get-AzDevOpsActiveProjectConfig
    }

    if ($config) {
        if (-not $org) {
            $org = [string]$config['Org']
        }

        if (-not $project) {
            $project = [string]$config['Project']
        }
    }

    $result = [PSCustomObject]@{
        Org     = $org.Trim()
        Project = $project.Trim()
    }

    return $result
}


function Resolve-AzDevOpsRestScope {
    # Get-AzDevOpsRestScope with an explicit -Organization / -Project winning
    # over the session values, for callers that address a project other than
    # the active one (the setup flow reads lists before it saves its choice).
    param(
        [string] $Organization,
        [string] $Project
    )

    $scope = Get-AzDevOpsRestScope

    if ($Organization) {
        $scope.Org = $Organization.Trim()
    }

    if ($Project) {
        $scope.Project = $Project.Trim()
    }

    return $scope
}


function Get-AzDevOpsRestIdentityOrgUrl {
    # The identity service lives on its own host. Maps the two hosted URL
    # shapes - https://dev.azure.com/<org> and https://<org>.visualstudio.com -
    # to their vssps twin and returns '' for anything else, so the token is
    # only ever sent to a host derived from a known Azure DevOps Services name.
    param([AllowEmptyString()] [string] $Org)

    $isOrgUsable = Test-AzDevOpsRestOrgUrl -Org $Org
    if (-not $isOrgUsable) {
        return ''
    }

    $parsed         = [uri]$Org
    $orgHost        = $parsed.Host
    $scheme         = $script:AzDevOpsRestRequiredScheme
    $identityPrefix = $script:AzDevOpsRestIdentityPrefix
    $legacySuffix   = $script:AzDevOpsRestLegacyHostSuffix
    $orgPath        = $parsed.AbsolutePath.TrimEnd('/')

    if ($orgHost -ieq $script:AzDevOpsRestCloudHost) {
        $cloudUrl = "${scheme}://$identityPrefix.$orgHost$orgPath"
        return $cloudUrl
    }

    if (-not $orgHost.EndsWith($legacySuffix, [System.StringComparison]::OrdinalIgnoreCase)) {
        return ''
    }

    $accountName = $orgHost.Substring(0, $orgHost.Length - $legacySuffix.Length)
    $isAccount   = $accountName -and (-not $accountName.Contains('.'))
    if (-not $isAccount) {
        return ''
    }

    $legacyUrl = "${scheme}://$accountName.$identityPrefix$legacySuffix$orgPath"
    return $legacyUrl
}


function Test-AzDevOpsRestOrgUrl {
    # True only for an absolute https URL with no embedded credentials. The
    # token goes out in a Basic auth header, so a plain-http, scheme-less, or
    # malformed organization URL must never be called - and a URL carrying
    # user:password@ (the shape of a copied git remote) must never be echoed.
    # A '?', a '#', or a '.' / '..' segment is refused too: each would send the
    # request somewhere other than the organization the echo line shows.
    param([AllowEmptyString()] [string] $Org)

    if (-not (Test-AzDevOpsRestPath -Path $Org)) {
        return $false
    }

    $queryMarker = '?'
    if ($Org.Contains($queryMarker)) {
        return $false
    }

    $parsed   = $null
    $isParsed = [uri]::TryCreate($Org, [System.UriKind]::Absolute, [ref]$parsed)

    if (-not $isParsed) {
        return $false
    }

    $isHttps        = $parsed.Scheme -eq $script:AzDevOpsRestRequiredScheme
    $hasCredentials = [bool]$parsed.UserInfo
    $isUsable       = $isHttps -and (-not $hasCredentials)

    return $isUsable
}


function Test-AzDevOpsRestPath {
    # True when $Path is safe to append to <org>/<project>/. A '..' segment
    # would climb out of that prefix into another org or project on the same
    # host (and a '.' segment silently collapses into its neighbour), and a '#' would silently drop the rest of the URL, api-version
    # included. Callers must EscapeDataString any id or name they interpolate.
    param([Parameter(Mandatory)] [string] $Path)

    $dotSegments    = @('.', '..')
    $fragmentMarker = '#'
    $segmentPattern = '[/\\?&]'

    if ($Path.Contains($fragmentMarker)) {
        return $false
    }

    $segments   = $Path -split $segmentPattern
    $climbing   = @($segments | Where-Object { $dotSegments -contains $_ })
    $isClimbing = $climbing.Count -gt 0
    $isUsable   = -not $isClimbing

    return $isUsable
}


function ConvertTo-AzDevOpsRestBasicCredential {
    # Azure DevOps accepts a Personal Access Token as HTTP Basic auth with an
    # empty user name: base64(":<token>").
    param([Parameter(Mandatory)] [string] $Token)

    $emptyUserPrefix = ':'
    $credentialBytes = [System.Text.Encoding]::ASCII.GetBytes("$emptyUserPrefix$Token")
    $encoded         = [Convert]::ToBase64String($credentialBytes)

    return $encoded
}


function New-AzDevOpsRestAuthHeader {
    param([Parameter(Mandatory)] [string] $Token)

    $credential = ConvertTo-AzDevOpsRestBasicCredential -Token $Token

    $headers = @{
        Authorization = "$($script:AzDevOpsRestBasicScheme) $credential"
        Accept        = 'application/json'
    }

    return $headers
}


function Hide-AzDevOpsRestSecret {
    # Masks the token - raw, URL-encoded, and in its Basic-auth encoding -
    # anywhere it appears in $Text. Applied to every echo line and error string
    # in case a server or exception message reflects the request. Best effort:
    # it covers the forms this code produces, not every possible re-encoding.
    param(
        [AllowEmptyString()] [string] $Text,
        [AllowEmptyString()] [string] $Token
    )

    if (-not $Text -or -not $Token) {
        return $Text
    }

    $secretForms = @(
        $Token
        [uri]::EscapeDataString($Token)
        (ConvertTo-AzDevOpsRestBasicCredential -Token $Token)
    )

    $masked = $Text
    foreach ($secretForm in $secretForms) {
        $masked = $masked.Replace($secretForm, $script:AzDevOpsRestSecretMask)
    }

    return $masked
}


function Join-AzDevOpsRestUrl {
    # Builds <org>/<project>/<path>?api-version=<v>. $Path is relative
    # ('_apis/wit/wiql') and may already carry a query string; one that
    # already names an api-version is left as is. An empty $Project yields an
    # org-level URL (<org>/_apis/projects).
    param(
        [Parameter(Mandatory)] [string] $Org,
        [AllowEmptyString()] [string] $Project,
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $ApiVersion
    )

    $segments = New-Object System.Collections.Generic.List[string]
    $segments.Add($Org.TrimEnd('/'))

    if ($Project) {
        $segments.Add([uri]::EscapeDataString($Project))
    }

    $segments.Add($Path.TrimStart('/'))

    $base = $segments -join '/'

    $querySeparator = if ($base.Contains('?')) {
        '&'
    } else {
        '?'
    }

    $versionKey = $script:AzDevOpsRestApiVersionKey
    if ($base -match "[?&]$versionKey=") {
        return $base
    }

    $url = "$base${querySeparator}$versionKey=$ApiVersion"

    return $url
}


function Resolve-AzDevOpsRestTarget {
    # Where one call goes, worked out once so the values that are checked are
    # the values that are sent: Org (the service's base URL - '' when the
    # identity host cannot be derived), ProjectSegment ('' for an org-scoped
    # call), and Path with '{project}' swapped for the escaped project name.
    param(
        [Parameter(Mandatory)] $Scope,
        [Parameter(Mandatory)] [string] $Path,
        [bool] $OrganizationScoped,
        [string] $Service = $script:AzDevOpsRestServiceCore
    )

    $org = if ($Service -eq $script:AzDevOpsRestServiceIdentity) {
        Get-AzDevOpsRestIdentityOrgUrl -Org $Scope.Org
    } else {
        $Scope.Org
    }

    $projectSegment = if ($OrganizationScoped) {
        ''
    } else {
        $Scope.Project
    }

    $escapedProject = [uri]::EscapeDataString($Scope.Project)
    $resolvedPath   = $Path.Replace($script:AzDevOpsRestProjectPlaceholder, $escapedProject)

    $target = [PSCustomObject]@{
        Org            = $org
        ProjectSegment = $projectSegment
        Path           = $resolvedPath
    }

    return $target
}


function Get-AzDevOpsRestScopeProblem {
    # The first thing wrong with a REST scope ({ Org; Project }), as one of the
    # $script:AzDevOpsRestScope* problem codes, or '' when it is usable. Shared
    # by the transport's refusal and the setup step so they cannot disagree.
    param(
        [Parameter(Mandatory)] $Scope,
        [bool] $NeedsProject = $true
    )

    if (-not $Scope.Org) {
        return $script:AzDevOpsRestScopeNoOrg
    }

    $isOrgUsable = Test-AzDevOpsRestOrgUrl -Org $Scope.Org
    if (-not $isOrgUsable) {
        return $script:AzDevOpsRestScopeBadOrg
    }

    if (-not $NeedsProject) {
        return ''
    }

    if (-not $Scope.Project) {
        return $script:AzDevOpsRestScopeNoProject
    }

    # EscapeDataString leaves dots alone, so a project of '..' would climb out
    # of the organization whether it rides in the path or as its own segment.
    $dotSegments = @('.', '..')
    if ($dotSegments -contains $Scope.Project) {
        return $script:AzDevOpsRestScopeBadProject
    }

    return ''
}


function Get-AzDevOpsRestRefusalMessage {
    # Returns the one-line hint for the first precondition that fails, or ''
    # when the call may go ahead. Checked in order: transport on, token set,
    # organization known and https, project known and not a dot segment (unless
    # org-scoped and not named in the path), service host derivable, resolved
    # path stays inside the org/project prefix. $Target is the resolved
    # destination from Resolve-AzDevOpsRestTarget - the same one that is sent.
    param(
        [Parameter(Mandatory)] [string] $Transport,
        [AllowEmptyString()] [string] $Token,
        [Parameter(Mandatory)] $Scope,
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] $Target,
        [bool] $OrganizationScoped
    )

    $transportVariable = $script:AzDevOpsTransportEnvVar
    $tokenVariable     = $script:AzDevOpsRestTokenEnvVar
    $orgVariable       = $script:AzDevOpsOrgEnvVar
    $projectVariable   = $script:AzDevOpsProjectEnvVar

    if ($Transport -ne $script:AzDevOpsTransportRest) {
        return "REST transport is off - set `$env:$transportVariable = 'rest' to use it."
    }

    if (-not $Token) {
        return "No token - set `$env:$tokenVariable to an Azure DevOps Personal Access Token."
    }

    $orgExample   = $script:AzDevOpsOrgUrlExample
    $namesProject = $Path.Contains($script:AzDevOpsRestProjectPlaceholder)
    $needsProject = (-not $OrganizationScoped) -or $namesProject
    $scopeProblem = Get-AzDevOpsRestScopeProblem -Scope $Scope -NeedsProject $needsProject

    switch ($scopeProblem) {
        $script:AzDevOpsRestScopeNoOrg {
            return "No organization - set `$env:$orgVariable (for example $orgExample) or run az-Use-AzDevOpsProject."
        }

        $script:AzDevOpsRestScopeBadOrg {
            return "The organization in `$env:$orgVariable must be a full https URL with no embedded credentials, like $orgExample - the token is only sent over https."
        }

        $script:AzDevOpsRestScopeNoProject {
            return "No project - set `$env:$projectVariable or run az-Use-AzDevOpsProject."
        }

        $script:AzDevOpsRestScopeBadProject {
            return "The project in `$env:$projectVariable cannot be '$($Scope.Project)'."
        }
    }

    if (-not $Target.Org) {
        return "Identity search over REST works with Azure DevOps Services only - the organization must be on dev.azure.com or <name>.visualstudio.com, and '$($Scope.Org)' is neither."
    }

    $isPathUsable = Test-AzDevOpsRestPath -Path $Target.Path
    if (-not $isPathUsable) {
        return "Refusing REST path '$Path' - it must not contain '.' or '..' segments or '#'."
    }

    return ''
}


function Test-AzDevOpsRestSuccessStatus {
    param([int] $StatusCode)

    $isSuccess = ($StatusCode -ge $script:AzDevOpsRestStatusOkMin) -and ($StatusCode -le $script:AzDevOpsRestStatusOkMax)

    return $isSuccess
}


function Test-AzDevOpsRestSignInPage {
    # Azure DevOps answers a bad or expired token with its HTML sign-in page
    # under a 2xx status (203, or 200 at the end of a redirect) instead of a
    # 401. True when a 2xx response is that page and not API JSON.
    param([Parameter(Mandatory)] $Outcome)

    $isSuccessStatus = Test-AzDevOpsRestSuccessStatus -StatusCode $Outcome.StatusCode
    if (-not $isSuccessStatus) {
        return $false
    }

    if ($Outcome.StatusCode -eq $script:AzDevOpsRestStatusSignInPage) {
        return $true
    }

    $jsonContentTypePattern = 'json'
    $markupStartChar        = '<'

    $hasNonJsonContentType = $Outcome.ContentType -and ($Outcome.ContentType -notmatch $jsonContentTypePattern)
    $bodyLooksLikeMarkup   = "$($Outcome.Body)".TrimStart().StartsWith($markupStartChar)

    $isSignInPage = [bool]($hasNonJsonContentType -or $bodyLooksLikeMarkup)

    return $isSignInPage
}


function Get-AzDevOpsRestStatusHint {
    # One-line, user-facing explanation for the responses a bad token
    # produces. Returns '' when no extra hint applies.
    param(
        [int] $StatusCode,
        [bool] $IsSignInPage
    )

    $statusUnauthorized = 401
    $statusForbidden    = 403
    $statusNotFound     = 404
    $tokenVariable      = $script:AzDevOpsRestTokenEnvVar
    $orgVariable        = $script:AzDevOpsOrgEnvVar
    $projectVariable    = $script:AzDevOpsProjectEnvVar

    if ($IsSignInPage) {
        return "Azure DevOps answered with its sign-in page - the token in `$env:$tokenVariable is invalid, expired, or missing a scope this call needs."
    }

    switch ($StatusCode) {
        $statusUnauthorized {
            return "The token in `$env:$tokenVariable was rejected - it may be expired, revoked, for a different organization, or missing a scope this call needs."
        }

        $statusForbidden {
            return "The token in `$env:$tokenVariable was accepted but its account is not permitted to do this (project permission, token scope, or an organization access policy)."
        }

        $statusNotFound {
            return "Not found - check the organization URL in `$env:$orgVariable and the project name in `$env:$projectVariable. A project the token's account cannot see answers this way too."
        }

        default {
            return ''
        }
    }
}


function New-AzDevOpsRestFailure {
    # Builds the failure envelope for a call that was refused before any
    # request was sent, and prints the reason as a one-line hint.
    param([Parameter(Mandatory)] [string] $Message)

    Write-AzDevOpsQueryEcho -Message $Message -Color 'Yellow'

    $failure = New-AzDevOpsResultEnvelope -Json $null -ErrorText $Message -ExitCode $script:AzDevOpsRestFailureExit

    return $failure
}


function Get-AzDevOpsRestErrorMessage {
    # Azure DevOps error bodies are JSON with a top-level `message`. Returns
    # that message when present; otherwise the raw text on one line, cut to
    # AzDevOpsRestErrorTextLimit so an HTML error page cannot flood the
    # terminal.
    param([AllowEmptyString()] [string] $Text)

    if (-not $Text) {
        return ''
    }

    $parsed = $null
    try {
        $parsed = $Text | ConvertFrom-Json -ErrorAction Stop
    } catch {
        $parsed = $null
    }

    if ($parsed -and $parsed.PSObject.Properties['message'] -and $parsed.message) {
        $message = [string]$parsed.message

        return $message
    }

    $truncationMark = '...'
    $limit          = $script:AzDevOpsRestErrorTextLimit
    $singleLine     = ($Text -replace '\s+', ' ').Trim()

    if ($singleLine.Length -gt $limit) {
        $singleLine = $singleLine.Substring(0, $limit) + $truncationMark
    }

    return $singleLine
}


function Get-AzDevOpsRestStatusLabel {
    # 'HTTP 404', or 'No response' when the request never got an answer.
    param([int] $StatusCode)

    if ($StatusCode -eq $script:AzDevOpsRestStatusNoResponse) {
        return 'No response'
    }

    return "HTTP $StatusCode"
}


function Format-AzDevOpsRestErrorText {
    # Assembles the Error field for a failed call: status, the token hint when
    # one applies, and the server's own message - with the token masked.
    param(
        [int] $StatusCode,
        [AllowEmptyString()] [string] $StatusHint,
        [AllowEmptyString()] [string] $ServerText,
        [AllowEmptyString()] [string] $Token
    )

    $partSeparator = ' - '

    $statusPart = Get-AzDevOpsRestStatusLabel -StatusCode $StatusCode

    $errorParts = New-Object System.Collections.Generic.List[string]
    $errorParts.Add($statusPart)

    if ($StatusHint) {
        $errorParts.Add($StatusHint)
    }

    $serverMessage = Get-AzDevOpsRestErrorMessage -Text $ServerText
    if ($serverMessage) {
        $errorParts.Add($serverMessage)
    }

    $joinedError = $errorParts -join $partSeparator
    $errorText   = Hide-AzDevOpsRestSecret -Text $joinedError -Token $Token

    return $errorText
}


function Send-AzDevOpsRestRequest {
    # Sends one request and flattens the outcome to { StatusCode; ContentType;
    # Body; ErrorText } without throwing. StatusCode stays at the no-response
    # value when nothing came back at all.
    #
    # Token hygiene: a failed Invoke-WebRequest leaves an ErrorRecord in the
    # global $Error whose request still carries the Authorization header, so
    # `Get-Error` or a transcript would expose the token. PowerShell 7 avoids
    # the record entirely with -SkipHttpErrorCheck; for Windows PowerShell 5.1
    # and for network failures the record is removed in the catch.
    param([Parameter(Mandatory)] [hashtable] $RequestParams)

    $contentTypeHeader         = 'Content-Type'
    $skipHttpErrorCheckMinimum = 7

    $statusCode  = $script:AzDevOpsRestStatusNoResponse
    $contentType = ''
    $body        = ''
    $errorText   = ''

    $webParams = @{} + $RequestParams
    $webParams['TimeoutSec']      = $script:AzDevOpsRestTimeoutSeconds
    $webParams['UseBasicParsing'] = $true
    $webParams['ErrorAction']     = 'Stop'

    if ($PSVersionTable.PSVersion.Major -ge $skipHttpErrorCheckMinimum) {
        $webParams['SkipHttpErrorCheck'] = $true
    }

    try {
        $response    = Invoke-WebRequest @webParams
        $statusCode  = [int]$response.StatusCode
        $body        = [string]$response.Content
        $contentType = "$($response.Headers[$contentTypeHeader])"
    } catch {
        $failedResponse = $null
        if ($_.Exception.PSObject.Properties['Response']) {
            $failedResponse = $_.Exception.Response
        }

        if ($null -ne $failedResponse) {
            $statusCode = [int]$failedResponse.StatusCode
        }

        $errorText = if ($_.ErrorDetails -and $_.ErrorDetails.Message) {
            [string]$_.ErrorDetails.Message
        } else {
            [string]$_.Exception.Message
        }

        $newestErrorIndex = 0
        $hasRecorded      = $global:Error.Count -gt 0
        if ($hasRecorded -and [object]::ReferenceEquals($global:Error[$newestErrorIndex].Exception, $_.Exception)) {
            $global:Error.RemoveAt($newestErrorIndex)
        }
    }

    $isSuccessStatus = Test-AzDevOpsRestSuccessStatus -StatusCode $statusCode
    $isHttpFailure   = ($statusCode -ne $script:AzDevOpsRestStatusNoResponse) -and (-not $isSuccessStatus)

    if ($isHttpFailure -and (-not $errorText)) {
        $errorText = $body
    }

    $outcome = [PSCustomObject]@{
        StatusCode  = $statusCode
        ContentType = $contentType
        Body        = $body
        ErrorText   = $errorText
    }

    return $outcome
}


function Invoke-AzDevOpsRestJson {
    # REST twin of Invoke-AzDevOpsAzJson. Sends $Method to
    # <org>/<project>/<Path> with the Personal Access Token and returns the
    # canonical { Json, Error, ExitCode } envelope: Json is the raw response
    # body, ExitCode is 0 for a 2xx JSON response and non-zero otherwise.
    #
    # Refuses - with a one-line hint, no request, and no exception - when a
    # precondition fails (see Get-AzDevOpsRestRefusalMessage).
    #
    # -OrganizationScoped drops the project segment for org-level resources
    # (e.g. '_apis/projects'). Writes pass -ContentType
    # 'application/json-patch+json' with a JSON Patch -Body. -ApiVersion
    # overrides the pinned version for preview-only endpoints.
    #
    # -Path is appended as given: EscapeDataString any id or name interpolated
    # into it. A path with a '..' segment or a '#' is refused.
    #
    # An org-scoped path that needs the project inside it writes '{project}'
    # (e.g. '_apis/projects/{project}/teams'); it is swapped for the escaped
    # project name. -Organization / -Project override the session scope.
    # -Service Identity sends the call to the organization's vssps host.
    # -RequiredScope names the token scope the call needs; it is added to the
    # hint when the token is rejected.
    param(
        [Parameter(Mandatory)] [ValidateSet('GET', 'POST', 'PATCH', 'PUT', 'DELETE')] [string] $Method,
        [Parameter(Mandatory)] [string] $Path,
        [string] $Body,
        [string] $ContentType = 'application/json',
        [string] $ApiVersion = $script:AzDevOpsRestApiVersion,
        [switch] $OrganizationScoped,
        [string] $Organization,
        [string] $Project,
        [ValidateSet('Core', 'Identity')] [string] $Service = $script:AzDevOpsRestServiceCore,
        [string] $RequiredScope
    )

    $transport = Get-AzDevOpsTransport
    $token     = Get-AzDevOpsRestToken
    $scope     = Resolve-AzDevOpsRestScope -Organization $Organization -Project $Project
    $target    = Resolve-AzDevOpsRestTarget -Scope $scope -Path $Path -OrganizationScoped $OrganizationScoped.IsPresent -Service $Service

    $refusal = Get-AzDevOpsRestRefusalMessage -Transport $transport -Token $token -Scope $scope -Path $Path -Target $target -OrganizationScoped $OrganizationScoped.IsPresent
    if ($refusal) {
        $failure = New-AzDevOpsRestFailure -Message $refusal

        return $failure
    }

    $url      = Join-AzDevOpsRestUrl -Org $target.Org -Project $target.ProjectSegment -Path $target.Path -ApiVersion $ApiVersion
    $headline = "$Method $($target.Path.Split('?')[0])"

    $commandDisplay = Hide-AzDevOpsRestSecret -Text "$Method $url" -Token $token
    Write-AzDevOpsQueryEcho -Message $commandDisplay -Color 'DarkCyan'

    $requestParams = @{
        Uri     = $url
        Method  = $Method
        Headers = New-AzDevOpsRestAuthHeader -Token $token
    }

    # Sent as UTF-8 bytes: given a string, Windows PowerShell 5.1 and
    # PowerShell 7.0-7.3 encode the body as ISO-8859-1 and corrupt non-ASCII
    # titles and comments.
    if ($Body) {
        $requestParams['Body']        = [System.Text.Encoding]::UTF8.GetBytes($Body)
        $requestParams['ContentType'] = $ContentType
    }

    # Not a closure: Invoke-WithSpinner invokes the block further down this
    # call stack, so $requestParams resolves through dynamic scope, and
    # Send-AzDevOpsRestRequest / Invoke-WebRequest stay visible to Pester mocks
    # (GetNewClosure would rebind the block to a module that hides them).
    $restCall = {
        $sent = Send-AzDevOpsRestRequest -RequestParams $requestParams
        return $sent
    }

    $sw      = [System.Diagnostics.Stopwatch]::StartNew()
    $outcome = Invoke-WithSpinner -ScriptBlock $restCall -Message $headline
    $sw.Stop()

    $statusCode      = $outcome.StatusCode
    $isSuccessStatus = Test-AzDevOpsRestSuccessStatus -StatusCode $statusCode
    $isSignInPage    = Test-AzDevOpsRestSignInPage -Outcome $outcome
    $succeeded       = $isSuccessStatus -and (-not $isSignInPage)

    $statusLabel = Get-AzDevOpsRestStatusLabel -StatusCode $statusCode
    Write-AzDevOpsQuerySummary -Headline $headline -Elapsed $sw.Elapsed -StatusLabel $statusLabel -Succeeded $succeeded

    if ($succeeded) {
        $envelope = New-AzDevOpsResultEnvelope -Json $outcome.Body -ErrorText '' -ExitCode $script:AzDevOpsRestSuccessExit

        return $envelope
    }

    $statusHint = Get-AzDevOpsRestStatusHint -StatusCode $statusCode -IsSignInPage $isSignInPage
    if ($statusHint -and $RequiredScope) {
        $statusHint = "$statusHint This call needs the '$RequiredScope' token scope."
    }

    if ($statusHint) {
        Write-AzDevOpsQueryEcho -Message $statusHint -Color 'Yellow'
    }

    $errorText = Format-AzDevOpsRestErrorText -StatusCode $statusCode -StatusHint $statusHint -ServerText $outcome.ErrorText -Token $token
    $envelope  = New-AzDevOpsResultEnvelope -Json $null -ErrorText $errorText -ExitCode $script:AzDevOpsRestFailureExit

    return $envelope
}


# ---------------------------------------------------------------------------
# REST read paths.
#
# Each read wrapper below asks Test-AzDevOpsRestTransport and, in REST mode,
# hands off to an Invoke-/Get-...Rest twin that returns the envelope with Json
# shaped like the matching `az` output: a bare array where az prints one (WIQL
# rows, teams, team members) and the untouched REST body where az already
# passes it through. Cache files are therefore the same in either mode.
# ---------------------------------------------------------------------------

function ConvertTo-AzDevOpsRestArrayJson {
    # Serializes $Items as a JSON array - '[]' for none and '[{...}]' for one,
    # the shapes ConvertTo-Json would otherwise collapse to '' and '{...}'.
    #
    # The rows were parsed with ConvertFrom-Json, which on PowerShell 7 turns
    # ISO date strings into DateTime: 'Z' dates (what Azure DevOps sends) come
    # back out unchanged, but a text field that happens to hold an offset
    # timestamp ('...T10:00:00+02:00') is rewritten to its UTC equivalent.
    param([AllowNull()] [AllowEmptyCollection()] [object[]] $Items)

    $present = New-Object System.Collections.Generic.List[object]

    foreach ($item in $Items) {
        if ($null -ne $item) {
            $present.Add($item)
        }
    }

    if ($present.Count -eq 0) {
        return $script:AzDevOpsRestEmptyArrayJson
    }

    $json = ConvertTo-Json -InputObject $present.ToArray() -Depth $script:AzDevOpsRestJsonDepth -Compress

    return $json
}


function New-AzDevOpsRestArrayEnvelope {
    # Success envelope whose Json is $Items as a JSON array.
    param([AllowNull()] [AllowEmptyCollection()] [object[]] $Items)

    $arrayJson = ConvertTo-AzDevOpsRestArrayJson -Items $Items
    $envelope  = New-AzDevOpsResultEnvelope -Json $arrayJson -ErrorText '' -ExitCode $script:AzDevOpsRestSuccessExit

    return $envelope
}


function Read-AzDevOpsRestResult {
    # Parses a REST envelope. Returns { Parsed; Failure }: Failure is the
    # envelope itself when the call failed, a parse-failure envelope when the
    # body is not JSON (or lacks -RequiredProperty), and $null otherwise - so
    # a caller needs one `if ($read.Failure) { return $read.Failure }`.
    param(
        [Parameter(Mandatory)] $Result,
        [Parameter(Mandatory)] [string] $What,
        [string] $RequiredProperty
    )

    $parsed  = $null
    $failure = $null

    if ($Result.ExitCode -ne $script:AzDevOpsRestSuccessExit) {
        $failure = $Result
    } else {
        $parsed = ConvertFrom-AzDevOpsAzJsonResult -Result $Result

        $isObject    = $parsed -is [System.Management.Automation.PSCustomObject]
        $hasRequired = (-not $RequiredProperty) -or ($isObject -and $parsed.PSObject.Properties[$RequiredProperty])

        if ((-not $isObject) -or (-not $hasRequired)) {
            $parsed  = $null
            $failure = New-AzDevOpsRestParseFailure -What $What
        }
    }

    $read = [PSCustomObject]@{
        Parsed  = $parsed
        Failure = $failure
    }

    return $read
}


function New-AzDevOpsRestParseFailure {
    # Failure envelope for a 2xx response whose body is not the JSON we expect.
    param([Parameter(Mandatory)] [string] $What)

    $failure = New-AzDevOpsRestFailure -Message "Could not read the $What response from Azure DevOps."

    return $failure
}


function Get-AzDevOpsRestTeamResource {
    # GET _apis/projects/{project}/teams<Suffix>, a page at a time until a
    # short page, returned as the bare array `az devops team list` /
    # `list-member` print. az stops at its first 100 rows; this keeps going so
    # a large project's roster is not cut short.
    param(
        [AllowEmptyString()] [string] $Suffix,
        [Parameter(Mandatory)] [string] $What
    )

    $pageSize  = $script:AzDevOpsRestListPageSize
    $teamsPath = "_apis/projects/$($script:AzDevOpsRestProjectPlaceholder)/teams$Suffix"

    $maxPages   = $script:AzDevOpsRestListMaxPages
    $rows       = New-Object System.Collections.Generic.List[object]
    $skip       = 0
    $pageCount  = 0
    $isLastPage = $false

    while ((-not $isLastPage) -and ($pageCount -lt $maxPages)) {
        $pagePath   = "$teamsPath`?`$top=$pageSize&`$skip=$skip"
        $pageResult = Invoke-AzDevOpsRestJson -Method GET -Path $pagePath -OrganizationScoped -RequiredScope $script:AzDevOpsRestScopeProjectTeam

        $read = Read-AzDevOpsRestResult -Result $pageResult -What $What -RequiredProperty $script:AzDevOpsRestValueProperty
        if ($read.Failure) {
            return $read.Failure
        }

        $page = @($read.Parsed.value)

        foreach ($row in $page) {
            $rows.Add($row)
        }

        $isLastPage = $page.Count -lt $pageSize
        $skip      += $pageSize
        $pageCount++
    }

    $envelope = New-AzDevOpsRestArrayEnvelope -Items $rows

    return $envelope
}


function Get-AzDevOpsRestQueryIdList {
    # Work-item ids from a parsed WIQL response, in query order with repeats
    # dropped: workItems[] for a flat query, the link targets for a
    # WorkItemLinks query (what `az boards query` fetches for each).
    param([Parameter(Mandatory)] $Parsed)

    $ids  = New-Object System.Collections.Generic.List[int]
    $seen = New-Object System.Collections.Generic.HashSet[int]

    $refs = New-Object System.Collections.Generic.List[object]

    $hasWorkItems = $Parsed.PSObject.Properties['workItems'] -and $Parsed.workItems
    $hasRelations = $Parsed.PSObject.Properties['workItemRelations'] -and $Parsed.workItemRelations

    if ($hasWorkItems) {
        foreach ($workItem in $Parsed.workItems) {
            $refs.Add($workItem)
        }
    } elseif ($hasRelations) {
        foreach ($relation in $Parsed.workItemRelations) {
            $refs.Add($relation.target)
        }
    }

    foreach ($ref in $refs) {
        if ($null -eq $ref) {
            continue
        }

        $id = [int]$ref.id
        if ($seen.Add($id)) {
            $ids.Add($id)
        }
    }

    return , $ids
}


function Get-AzDevOpsRestQueryFieldList {
    # The WIQL SELECT columns as field reference names - the fields the batch
    # fetch asks for, so each row carries what `az boards query` returns.
    param([Parameter(Mandatory)] $Parsed)

    $fields = New-Object System.Collections.Generic.List[string]

    if ($Parsed.PSObject.Properties['columns']) {
        foreach ($column in $Parsed.columns) {
            if ($column.referenceName) {
                $fields.Add([string]$column.referenceName)
            }
        }
    }

    return , $fields
}


function Get-AzDevOpsRestWorkItemBatch {
    # One workitemsbatch call for up to AzDevOpsRestWorkItemBatchSize ids.
    # errorPolicy Omit makes an id that vanished since the WIQL ran (deleted,
    # or moved out of reach) come back as null instead of failing the batch.
    param(
        [Parameter(Mandatory)] [int[]] $Ids,
        [AllowEmptyCollection()] [string[]] $Fields
    )

    $batchPath       = '_apis/wit/workitemsbatch'
    $omitErrorPolicy = 'Omit'

    $request = [ordered]@{
        ids         = $Ids
        errorPolicy = $omitErrorPolicy
    }

    if ($Fields) {
        $request['fields'] = $Fields
    }

    $body   = ConvertTo-Json -InputObject $request -Compress
    $result = Invoke-AzDevOpsRestJson -Method POST -Path $batchPath -Body $body -OrganizationScoped -RequiredScope $script:AzDevOpsRestScopeWorkItems

    return $result
}


function Get-AzDevOpsRestWorkItemRows {
    # Fetches $Ids a batch at a time and returns the array envelope of their
    # work items in $Ids order, or the first failing envelope.
    param(
        [AllowEmptyCollection()] [int[]] $Ids,
        [AllowEmptyCollection()] [string[]] $Fields
    )

    $rowsWhat  = 'work item batch'
    $batchSize = $script:AzDevOpsRestWorkItemBatchSize
    $rows      = New-Object System.Collections.Generic.List[object]

    for ($offset = 0; $offset -lt $Ids.Count; $offset += $batchSize) {
        $lastIndex = [Math]::Min($offset + $batchSize, $Ids.Count) - 1
        $batchIds  = $Ids[$offset..$lastIndex]

        $batchResult = Get-AzDevOpsRestWorkItemBatch -Ids $batchIds -Fields $Fields

        $read = Read-AzDevOpsRestResult -Result $batchResult -What $rowsWhat -RequiredProperty $script:AzDevOpsRestValueProperty
        if ($read.Failure) {
            return $read.Failure
        }

        foreach ($row in @($read.Parsed.value)) {
            if ($null -ne $row) {
                $rows.Add($row)
            }
        }
    }

    $envelope = New-AzDevOpsRestArrayEnvelope -Items $rows

    return $envelope
}


function Invoke-AzDevOpsBoardsQueryRest {
    # REST twin of `az boards query`: POSTs the WIQL (project-scoped, so
    # @project resolves), then fetches the matching work items in batches and
    # returns them as the [{ id, fields, ... }] array az prints.
    param([Parameter(Mandatory)] [string] $Wiql)

    $wiqlPath = '_apis/wit/wiql'
    $wiqlWhat = 'WIQL query'

    $wiqlBody   = ConvertTo-Json -InputObject @{ query = $Wiql } -Compress
    $wiqlResult = Invoke-AzDevOpsRestJson -Method POST -Path $wiqlPath -Body $wiqlBody -RequiredScope $script:AzDevOpsRestScopeWorkItems

    $read = Read-AzDevOpsRestResult -Result $wiqlResult -What $wiqlWhat
    if ($read.Failure) {
        return $read.Failure
    }

    $ids    = Get-AzDevOpsRestQueryIdList -Parsed $read.Parsed
    $fields = Get-AzDevOpsRestQueryFieldList -Parsed $read.Parsed

    $envelope = Get-AzDevOpsRestWorkItemRows -Ids $ids -Fields $fields

    return $envelope
}


function Invoke-AzDevOpsBoardsQuery {
    # Runs a WIQL query via `az boards query --wiql <Wiql>` (or the REST twin
    # in REST mode). Returns the canonical { Json, Error, ExitCode } envelope.
    # Echoes the WIQL string to the terminal before delegating so the query is
    # visible as its own labeled line, separate from the `--wiql` arg embedded
    # in the command echo emitted by Invoke-AzDevOpsAzJson.
    param([Parameter(Mandatory)] [string] $Wiql)

    Write-AzDevOpsQueryEcho -Message "WIQL: $Wiql" -Color 'DarkCyan'

    if (Test-AzDevOpsRestTransport) {
        $restResult = Invoke-AzDevOpsBoardsQueryRest -Wiql $Wiql
        return $restResult
    }

    $result = Invoke-AzDevOpsAzJson -ArgList @('boards', 'query', '--wiql', $Wiql)
    return $result
}


function Get-AzDevOpsClassificationList {
    # `az boards <iteration|area> project list --depth <N>` wrapper. Replaces
    # the prior Iteration/Area twin pair so callers express the kind via -Kind
    # rather than choosing between two near-identical functions (CLAUDE.md
    # extract-repeated-branches rule for parallel function pairs).
    #
    # -Organization / -Project scope the call explicitly instead of relying on
    # the configured defaults - used by az-Initialize-AzurePowcuts, which reads
    # the lists before it changes those defaults.
    param(
        [Parameter(Mandatory)] [ValidateSet('Iteration', 'Area')] [string] $Kind,
        [int] $Depth = 5,
        [string] $Organization,
        [string] $Project
    )

    if (Test-AzDevOpsRestTransport) {
        # The REST node tree is the same object az prints: { name, path,
        # children: [...] } from the structure group's root.
        $structureGroup = "${Kind}s"
        $restPath       = "_apis/wit/classificationnodes/$structureGroup`?`$depth=$Depth"

        $restResult = Invoke-AzDevOpsRestJson -Method GET -Path $restPath -Organization $Organization -Project $Project -RequiredScope $script:AzDevOpsRestScopeWorkItems
        return $restResult
    }

    $subcommand = $Kind.ToLower()
    $argList = @('boards', $subcommand, 'project', 'list', '--depth', "$Depth")

    if ($Organization) {
        $argList += @('--organization', $Organization)
    }

    if ($Project) {
        $argList += @('--project', $Project)
    }

    $result = Invoke-AzDevOpsAzJson -ArgList $argList
    return $result
}


function Get-AzDevOpsProjectInfo {
    # `az devops project show` wrapper. Explicitly scoped, so it works before
    # any defaults are configured; a non-zero ExitCode means the project does
    # not exist in that org or the signed-in account cannot open it.
    param(
        [Parameter(Mandatory)] [string] $Organization,
        [Parameter(Mandatory)] [string] $Project
    )

    $result = Invoke-AzDevOpsAzJson -ArgList @('devops', 'project', 'show', '--project', $Project, '--organization', $Organization)
    return $result
}


function Get-AzDevOpsProjectList {
    # `az devops project list` wrapper - the projects in the org that the
    # signed-in account can see. The names are under .value[].name. az returns
    # only 100 by default, so ask for a page large enough for a big org.
    param([Parameter(Mandatory)] [string] $Organization)

    $pageSize = '500'

    $result = Invoke-AzDevOpsAzJson -ArgList @('devops', 'project', 'list', '--organization', $Organization, '--top', $pageSize)
    return $result
}


function ConvertFrom-AzDevOpsAzJsonResult {
    # Parses the Json of an Invoke-AzDevOpsAzJson envelope. Returns $null when
    # the call failed (non-zero ExitCode) or its output isn't valid JSON, so a
    # caller needs one null check instead of an exit-code test plus a
    # try/catch around ConvertFrom-Json.
    param([Parameter(Mandatory)] $Result)

    if ($Result.ExitCode -ne 0) {
        return $null
    }

    try {
        $parsed = $Result.Json | ConvertFrom-Json
        return $parsed
    }
    catch {
        return $null
    }
}


# Azure DevOps field reference name (e.g. 'Custom.Team'). Shared by
# Assert-AzDevOpsFieldTokens and the create-failure menu's ad-hoc field prompt
# so a name the menu accepts is never one the --fields guard then rejects.
$script:AzDevOpsFieldRefNamePattern = '[A-Za-z][A-Za-z0-9_.]*'


function Assert-AzDevOpsFieldTokens {
    # Guards the variadic `--fields` slot shared by New-AzDevOpsWorkItem and
    # Set-AzDevOpsWorkItemField: every entry must be a 'Ref.Name=value'
    # assignment so a stray `--`-prefixed token can't escape the slot and be
    # reinterpreted by az's argparse as a new flag. The value (after the first
    # '=') is intentionally unconstrained. Throws on the first malformed token.
    # Private helper (unapproved verb is fine - not user-facing).
    param([string[]] $Fields)

    $assignmentPattern = "^$($script:AzDevOpsFieldRefNamePattern)="

    foreach ($f in $Fields) {
        if ($f -notmatch $assignmentPattern) {
            throw "Invalid field assignment '$f' (expected 'Field.Name=value')."
        }
    }
}


# ---------------------------------------------------------------------------
# REST write paths.
#
# The write wrappers below ask Test-AzDevOpsRestTransport and, in REST mode,
# send a JSON Patch document (an array of { op, path, value }) through
# Invoke-AzDevOpsRestJson. Every write answers with the full work item, which
# is what `az boards work-item create / update` print, so the envelope passes
# through untouched. `relation add` returns the work item too, but its `rel`
# values are reference names where az prints friendly ones. The echo line
# shows the method and URL only, never the patch body.
# ---------------------------------------------------------------------------

function New-AzDevOpsRestFieldOperation {
    # One JSON Patch 'add' for a field. The value goes as a string, as az's
    # --fields sends it; Azure DevOps converts it for numeric and date fields.
    param(
        [Parameter(Mandatory)] [string] $RefName,
        [AllowEmptyString()] [string] $Value
    )

    $operation = [ordered]@{
        op    = $script:AzDevOpsRestPatchAddOperation
        path  = "$($script:AzDevOpsRestFieldPathPrefix)$RefName"
        value = $Value
    }

    return $operation
}


function Add-AzDevOpsRestFieldTokenOperations {
    # Appends one field operation per 'Ref.Name=value' token to $Operations.
    # Tokens are split on the first '=' only, so a value may contain '='.
    # Callers run Assert-AzDevOpsFieldTokens first, so every token has one.
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]] $Operations,
        [string[]] $Fields
    )

    $assignmentMarker = '='
    $maxParts         = 2

    foreach ($token in $Fields) {
        $parts     = $token.Split($assignmentMarker, $maxParts)
        $operation = New-AzDevOpsRestFieldOperation -RefName $parts[0] -Value $parts[1]

        $Operations.Add($operation)
    }
}


function ConvertTo-AzDevOpsRestPatchJson {
    # Serializes $Operations as a JSON Patch document - always an array, even
    # for a single operation.
    param([Parameter(Mandatory)] [object[]] $Operations)

    $patchDepth = 5
    $json       = ConvertTo-Json -InputObject $Operations -Depth $patchDepth -Compress

    return $json
}


function Send-AzDevOpsRestWorkItemPatch {
    # PATCHes $Operations onto an existing work item and returns the envelope;
    # Json is the updated work item.
    param(
        [Parameter(Mandatory)] [int] $Id,
        [Parameter(Mandatory)] [object[]] $Operations
    )

    $path = "$($script:AzDevOpsRestWorkItemsPath)/$Id"
    $body = ConvertTo-AzDevOpsRestPatchJson -Operations $Operations

    $result = Invoke-AzDevOpsRestJson -Method PATCH -Path $path -Body $body -ContentType $script:AzDevOpsRestPatchContentType -OrganizationScoped -RequiredScope $script:AzDevOpsRestScopeWorkItemsWrite

    return $result
}


function New-AzDevOpsWorkItemRest {
    # REST twin of `az boards work-item create`: POSTs a JSON Patch document to
    # _apis/wit/workitems/$<type> in the project. The named parameters map to
    # their System.* fields; -Fields tokens are added after them.
    param(
        [Parameter(Mandatory)] [string] $Type,
        [Parameter(Mandatory)] [string] $Title,
        [string]   $Description,
        [string]   $AssignedTo,
        [string]   $Project,
        [string]   $Area,
        [string]   $Iteration,
        [string[]] $Fields
    )

    $typeMarker = '$'

    $namedFields = [ordered]@{
        'System.Title'         = $Title
        'System.Description'   = $Description
        'System.AssignedTo'    = $AssignedTo
        'System.AreaPath'      = $Area
        'System.IterationPath' = $Iteration
    }

    $operations = New-Object System.Collections.Generic.List[object]

    foreach ($kv in $namedFields.GetEnumerator()) {
        if ($kv.Value) {
            $operation = New-AzDevOpsRestFieldOperation -RefName $kv.Key -Value $kv.Value
            $operations.Add($operation)
        }
    }

    Add-AzDevOpsRestFieldTokenOperations -Operations $operations -Fields $Fields

    $escapedType = [uri]::EscapeDataString($Type)
    $path        = "$($script:AzDevOpsRestWorkItemsPath)/$typeMarker$escapedType"
    $body        = ConvertTo-AzDevOpsRestPatchJson -Operations $operations

    $result = Invoke-AzDevOpsRestJson -Method POST -Path $path -Body $body -ContentType $script:AzDevOpsRestPatchContentType -Project $Project -RequiredScope $script:AzDevOpsRestScopeWorkItemsWrite

    return $result
}


function Get-AzDevOpsRestRelationRefName {
    # Maps the friendly relation names `az boards work-item relation add`
    # accepts to the link type reference name the REST API wants. A value that
    # already looks like a reference name (it has a dot) passes through;
    # anything else returns ''.
    param([Parameter(Mandatory)] [string] $RelationType)

    $refNameMarker = '.'
    $friendlyName  = $RelationType.Trim()

    if ($script:AzDevOpsRestRelationRefNames.Contains($friendlyName)) {
        $known = $script:AzDevOpsRestRelationRefNames[$friendlyName]
        return $known
    }

    if ($friendlyName.Contains($refNameMarker)) {
        return $friendlyName
    }

    return ''
}


function Add-AzDevOpsWorkItemRelationRest {
    # REST twin of `az boards work-item relation add`: appends one relation
    # pointing at the target work item's API URL.
    param(
        [Parameter(Mandatory)] [int]    $Id,
        [Parameter(Mandatory)] [int]    $TargetId,
        [Parameter(Mandatory)] [string] $RelationType
    )

    $relationRefName = Get-AzDevOpsRestRelationRefName -RelationType $RelationType
    if (-not $relationRefName) {
        $knownNames = $script:AzDevOpsRestRelationRefNames.Keys -join ', '
        $failure    = New-AzDevOpsRestFailure -Message "Unknown relation type '$RelationType' - use one of: $knownNames; or a link type reference name such as System.LinkTypes.Related."
        return $failure
    }

    $scope     = Get-AzDevOpsRestScope
    $targetUrl = "$($scope.Org.TrimEnd('/'))/$($script:AzDevOpsRestWorkItemsPath)/$TargetId"

    $operation = [ordered]@{
        op    = $script:AzDevOpsRestPatchAddOperation
        path  = $script:AzDevOpsRestRelationAppendPath
        value = [ordered]@{
            rel = $relationRefName
            url = $targetUrl
        }
    }

    $result = Send-AzDevOpsRestWorkItemPatch -Id $Id -Operations @($operation)

    return $result
}


function New-AzDevOpsWorkItem {
    # `az boards work-item create` wrapper. Title and Type are required; every
    # other parameter is optional so callers can populate only what they have.
    # Pass field overrides as -Fields @('Microsoft.VSTS.Common.Priority=2', ...).
    # Returns the canonical { Json, Error, ExitCode } envelope; the caller
    # ConvertFrom-Json's the created work-item shape.
    #
    # -Open asks az to open the new item in the browser; it has no effect in
    # REST mode (no caller in the suite passes it).
    param(
        [Parameter(Mandatory)] [string]   $Type,
        [Parameter(Mandatory)] [string]   $Title,
        [string]   $Description,
        [string]   $AssignedTo,
        [string]   $Project,
        [string]   $Area,
        [string]   $Iteration,
        [string[]] $Fields,
        [switch]   $Open
    )

    Assert-AzDevOpsFieldTokens -Fields $Fields

    if (Test-AzDevOpsRestTransport) {
        $restResult = New-AzDevOpsWorkItemRest -Type $Type -Title $Title -Description $Description -AssignedTo $AssignedTo -Project $Project -Area $Area -Iteration $Iteration -Fields $Fields
        return $restResult
    }

    $argList = @(
        'boards', 'work-item', 'create',
        '--type',  $Type,
        '--title', $Title
    )

    # Route --description through a temp file via az's @<file> value-loading
    # convention so arbitrary HTML (double-quoted attributes, raw </>, multi-line
    # markup) never touches the command line. On Windows `az` is az.cmd, a batch
    # wrapper, so a --description value travels through cmd.exe: an embedded "
    # toggles quoting off and a following > becomes a redirection operator,
    # truncating the Description at the first attribute quote or angle bracket.
    # As file content the HTML bypasses cmd.exe entirely and survives intact.
    # Written UTF-8 WITHOUT BOM - PS 5.1's Set-Content -Encoding UTF8 emits a BOM
    # that az would read into the field - and deleted in the finally below.
    $descriptionFile = $null
    try {
        if ($Description) {
            $descriptionFile = [System.IO.Path]::GetTempFileName()
            $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
            [System.IO.File]::WriteAllText($descriptionFile, $Description, $utf8NoBom)

            $argList += @('--description', "@$descriptionFile")
        }

        $optionalFlags = [ordered]@{
            '--assigned-to' = $AssignedTo
            '--project'     = $Project
            '--area'        = $Area
            '--iteration'   = $Iteration
        }

        foreach ($kv in $optionalFlags.GetEnumerator()) {
            if ($kv.Value) {
                $argList += @($kv.Key, $kv.Value)
            }
        }

        if ($Fields -and $Fields.Count -gt 0) {
            $argList += '--fields'
            $argList += $Fields
        }

        if ($Open) {
            $argList += '--open'
        }

        $result = Invoke-AzDevOpsAzJson -ArgList $argList
    } finally {
        if ($descriptionFile) {
            Remove-Item -LiteralPath $descriptionFile -ErrorAction SilentlyContinue
        }
    }

    return $result
}


function Add-AzDevOpsWorkItemRelation {
    # `az boards work-item relation add` wrapper. RelationType is the literal
    # az string ('parent', 'child', 'related', etc.).
    param(
        [Parameter(Mandatory)] [int]    $Id,
        [Parameter(Mandatory)] [int]    $TargetId,
        [Parameter(Mandatory)] [string] $RelationType
    )

    if (Test-AzDevOpsRestTransport) {
        $restResult = Add-AzDevOpsWorkItemRelationRest -Id $Id -TargetId $TargetId -RelationType $RelationType
        return $restResult
    }

    $result = Invoke-AzDevOpsAzJson -ArgList @(
        'boards', 'work-item', 'relation', 'add',
        '--id',            "$Id",
        '--relation-type', $RelationType,
        '--target-id',     "$TargetId"
    )
    return $result
}


function Add-AzDevOpsDiscussionComment {
    # `az boards work-item update --id <id> --discussion <body>` wrapper. Adds
    # a comment to the Discussion / History thread of a work item. Returns the
    # canonical { Json, Error, ExitCode } envelope; the parsed JSON is the
    # updated work-item shape (same as `az boards work-item update`). The
    # always-on echo from Invoke-AzDevOpsAzJson surfaces the assembled az
    # command so the user can see exactly what was posted; in REST mode the
    # echo is the method and URL only.
    param(
        [Parameter(Mandatory)] [int]    $Id,
        [Parameter(Mandatory)] [string] $Body
    )

    if (Test-AzDevOpsRestTransport) {
        # A discussion comment is a write to System.History - what az's
        # --discussion does under the hood.
        $historyRefName = 'System.History'
        $operation      = New-AzDevOpsRestFieldOperation -RefName $historyRefName -Value $Body

        $restResult = Send-AzDevOpsRestWorkItemPatch -Id $Id -Operations @($operation)
        return $restResult
    }

    $result = Invoke-AzDevOpsAzJson -ArgList @(
        'boards', 'work-item', 'update',
        '--id',         "$Id",
        '--discussion', $Body
    )
    return $result
}


function Set-AzDevOpsWorkItemField {
    # `az boards work-item update --id <id> --fields Field=value ...` wrapper.
    # Each entry of -Fields is a 'Ref.Name=value' assignment (e.g.
    # 'System.Description=...'). Field tokens are validated the same way
    # New-AzDevOpsWorkItem validates them so a stray '--'-prefixed value can't
    # escape the variadic --fields slot and be reinterpreted as a new flag.
    # Returns the canonical { Json, Error, ExitCode } envelope.
    param(
        [Parameter(Mandatory)] [int]      $Id,
        [Parameter(Mandatory)] [string[]] $Fields
    )

    Assert-AzDevOpsFieldTokens -Fields $Fields

    if (Test-AzDevOpsRestTransport) {
        $operations = New-Object System.Collections.Generic.List[object]
        Add-AzDevOpsRestFieldTokenOperations -Operations $operations -Fields $Fields

        $restResult = Send-AzDevOpsRestWorkItemPatch -Id $Id -Operations $operations
        return $restResult
    }

    $argList = @('boards', 'work-item', 'update', '--id', "$Id", '--fields') + $Fields

    $result = Invoke-AzDevOpsAzJson -ArgList $argList
    return $result
}


function Get-AzDevOpsWorkItem {
    # `az boards work-item show --id <id> [--fields a,b]` wrapper. -Fields narrows
    # the returned `fields` map to the listed ref names (e.g.
    # 'System.IterationPath'); omit it for the full item. Returns the canonical
    # { Json, Error, ExitCode } envelope.
    param(
        [Parameter(Mandatory)] [int] $Id,
        [string[]] $Fields
    )

    if (Test-AzDevOpsRestTransport) {
        # az expands everything (relations, links) unless --fields narrows the
        # item; the REST API refuses the two together, so mirror that choice.
        $expandAllQuery = '$expand=all'

        $restQuery = if ($Fields) {
            $escapedFields = $Fields | ForEach-Object { [uri]::EscapeDataString($_) }
            "fields=$($escapedFields -join ',')"
        } else {
            $expandAllQuery
        }

        $restPath   = "$($script:AzDevOpsRestWorkItemsPath)/$Id`?$restQuery"
        $restResult = Invoke-AzDevOpsRestJson -Method GET -Path $restPath -OrganizationScoped -RequiredScope $script:AzDevOpsRestScopeWorkItems
        return $restResult
    }

    $argList = @('boards', 'work-item', 'show', '--id', "$Id")

    if ($Fields) {
        $argList += @('--fields', ($Fields -join ','))
    }

    $result = Invoke-AzDevOpsAzJson -ArgList $argList
    return $result
}


function Get-AzDevOpsWorkItemTypeDefinition {
    # `az devops invoke --area wit --resource workitemtypes` wrapper. Returns
    # the type's field-instance definitions inside the canonical envelope so
    # callers can walk fieldInstances[] without re-doing the az + parse dance.
    #
    # The azure-devops extension does NOT expose a `boards work-item-type`
    # subgroup, so we go through `az devops invoke` (REST passthrough) against
    # the WIT workitemtypes endpoint. Project scope rides in --route-parameters
    # (the az devops invoke REST path) rather than the top-level --project flag.
    param([Parameter(Mandatory)] [string] $Type)

    if (Test-AzDevOpsRestTransport) {
        $escapedType = [uri]::EscapeDataString($Type)
        $restPath    = "_apis/wit/workitemtypes/$escapedType"

        $restResult = Invoke-AzDevOpsRestJson -Method GET -Path $restPath -RequiredScope $script:AzDevOpsRestScopeWorkItems
        return $restResult
    }

    $apiVersion = '7.1'
    $defaults   = Get-AzDevOpsConfiguredDefaults
    $project    = $defaults.Project

    $result = Invoke-AzDevOpsAzJson -ArgList @(
        'devops', 'invoke',
        '--area',             'wit',
        '--resource',         'workitemtypes',
        '--route-parameters', "project=$project", "type=$Type",
        '--api-version',      $apiVersion
    )
    return $result
}


function Get-AzDevOpsIdentity {
    # `az devops invoke --area ims --resource Identities` wrapper. Resolves a
    # display name, email, or alias to the org's identity records via the
    # Identity Management Service search endpoint. Returns the canonical
    # envelope; the parsed JSON is { count, value: [ { id, providerDisplayName,
    # properties }, ... ] } where each value's `id` is the identity GUID
    # (TeamFoundationId) that the work-item discussion control expects inside a
    # data-vss-mention anchor.
    #
    # Like Get-AzDevOpsWorkItemTypeDefinition this routes through `az devops
    # invoke` (REST passthrough) because the azure-devops extension exposes no
    # first-class identity-search subcommand. searchFilter=General matches
    # against name, email, and alias, so one query handles either input shape.
    param([Parameter(Mandatory)] [string] $Query)

    $apiVersion   = $script:AzDevOpsRestIdentityApiVersion
    $searchFilter = $script:AzDevOpsRestIdentitySearchFilter

    if (Test-AzDevOpsRestTransport) {
        # The identity service has its own host (vssps) and its own token scope.
        $escapedQuery = [uri]::EscapeDataString($Query)
        $restPath     = "_apis/identities?$searchFilter&filterValue=$escapedQuery"

        $restResult = Invoke-AzDevOpsRestJson -Method GET -Path $restPath -OrganizationScoped -Service $script:AzDevOpsRestServiceIdentity -ApiVersion $apiVersion -RequiredScope $script:AzDevOpsRestScopeIdentity
        return $restResult
    }

    $result = Invoke-AzDevOpsAzJson -ArgList @(
        'devops', 'invoke',
        '--area',             'ims',
        '--resource',         'Identities',
        '--query-parameters', $searchFilter, "filterValue=$Query",
        '--api-version',      $apiVersion
    )
    return $result
}


function Get-AzDevOpsTeamList {
    # `az devops team list` wrapper. Lists the teams in the configured default
    # project (or the explicit default below). Returns the canonical envelope;
    # the parsed JSON is an array of { id, name, description, ... }. Used by the
    # team-roster sync to let the user pick which team to tag from.
    if (Test-AzDevOpsRestTransport) {
        $teamListWhat = 'team list'

        $restResult = Get-AzDevOpsRestTeamResource -Suffix '' -What $teamListWhat
        return $restResult
    }

    $defaults = Get-AzDevOpsConfiguredDefaults
    $project  = $defaults.Project

    $argList = @('devops', 'team', 'list')
    if ($project) {
        $argList += '--project'
        $argList += $project
    }

    $result = Invoke-AzDevOpsAzJson -ArgList $argList
    return $result
}


function Get-AzDevOpsTeamMemberList {
    # `az devops team list-member` wrapper. Lists the members of a team in the
    # configured default project. Returns the canonical envelope; the parsed
    # JSON is an array of { identity: { id, displayName, uniqueName, ... },
    # isTeamAdmin } - identity.id is the GUID a data-vss-mention anchor needs,
    # so team members resolve without a separate identities lookup.
    param([Parameter(Mandatory)] [string] $Team)

    if (Test-AzDevOpsRestTransport) {
        $memberListWhat = 'team member list'
        $escapedTeam    = [uri]::EscapeDataString($Team)

        $restResult = Get-AzDevOpsRestTeamResource -Suffix "/$escapedTeam/members" -What $memberListWhat
        return $restResult
    }

    $defaults = Get-AzDevOpsConfiguredDefaults
    $project  = $defaults.Project

    $argList = @('devops', 'team', 'list-member', '--team', $Team)
    if ($project) {
        $argList += '--project'
        $argList += $project
    }

    $result = Invoke-AzDevOpsAzJson -ArgList $argList
    return $result
}
