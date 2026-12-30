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
#     Token (see the "REST transport" section below). No wrapper uses it yet.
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

    $elapsed = '{0:N1}s' -f $sw.Elapsed.TotalSeconds

    $summary      = "$headline ($elapsed, exit=$exit)"
    $summaryColor = if ($exit -eq 0) {
        'DarkGreen'
    } else {
        'Red'
    }

    Write-AzDevOpsQueryEcho -Message $summary -Color $summaryColor

    if ($null -eq $stderr) {
        $stderr = ''
    }

    return [PSCustomObject]@{
        Json     = $json
        Error    = $stderr
        ExitCode = $exit
    }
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
# or written to disk. Every string that leaves this section (echo lines and
# the Error field) passes through Hide-AzDevOpsRestSecret first.
# ---------------------------------------------------------------------------

$script:AzDevOpsTransportEnvVar = 'AZ_DEVOPS_TRANSPORT'
$script:AzDevOpsRestTokenEnvVar = 'AZURE_DEVOPS_EXT_PAT'   # the variable `az` itself honors
$script:AzDevOpsTransportCli    = 'Cli'
$script:AzDevOpsTransportRest   = 'Rest'
$script:AzDevOpsRestApiVersion  = '7.1'
$script:AzDevOpsRestSecretMask  = '***'
$script:AzDevOpsRestFailureExit = 1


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


function Get-AzDevOpsRestToken {
    # The only place the token is read. Returns '' when it is not set.
    $token = [Environment]::GetEnvironmentVariable($script:AzDevOpsRestTokenEnvVar)

    if (-not $token) {
        return ''
    }

    $trimmed = $token.Trim()
    return $trimmed
}


function Get-AzDevOpsRestScope {
    # Org URL and project name for REST calls. Reads the env vars the project
    # switcher hydrates, then falls back to the active project map entry - never
    # `az devops configure`, which REST mode cannot assume is installed.
    $org     = "$env:AZ_DEVOPS_ORG"
    $project = "$env:AZ_PROJECT"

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
        Org     = $org.Trim().TrimEnd('/')
        Project = $project.Trim()
    }
    return $result
}


function New-AzDevOpsRestAuthHeader {
    # Azure DevOps accepts a Personal Access Token as HTTP Basic auth with an
    # empty user name: base64(":<token>").
    param([Parameter(Mandatory)] [string] $Token)

    $emptyUserPrefix = ':'
    $credentialBytes = [System.Text.Encoding]::ASCII.GetBytes("$emptyUserPrefix$Token")
    $encoded         = [Convert]::ToBase64String($credentialBytes)

    $headers = @{
        Authorization = "Basic $encoded"
        Accept        = 'application/json'
    }
    return $headers
}


function Hide-AzDevOpsRestSecret {
    # Masks the token, and its Basic-auth encoding, anywhere they appear in
    # $Text. Applied to every echo line and error string as a last line of
    # defense in case a server or exception message reflects the request.
    param(
        [AllowEmptyString()] [string] $Text,
        [AllowEmptyString()] [string] $Token
    )

    if (-not $Text -or -not $Token) {
        return $Text
    }

    $headers = New-AzDevOpsRestAuthHeader -Token $Token
    $encoded = $headers.Authorization -replace '^Basic ', ''

    $masked = $Text.Replace($Token, $script:AzDevOpsRestSecretMask)
    $masked = $masked.Replace($encoded, $script:AzDevOpsRestSecretMask)
    return $masked
}


function Join-AzDevOpsRestUrl {
    # Builds <org>/<project>/<path>?api-version=<v>. $Path is relative
    # ('_apis/wit/wiql') and may already carry a query string. An empty
    # $Project yields an org-level URL (<org>/_apis/projects).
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

    $url = "$base${querySeparator}api-version=$ApiVersion"
    return $url
}


function Get-AzDevOpsRestStatusHint {
    # One-line, user-facing explanation for the HTTP statuses a bad token
    # produces. Returns '' for statuses that need no extra hint.
    param([int] $StatusCode)

    $statusUnauthorized = 401
    $statusForbidden    = 403
    $statusSignInPage   = 203   # Azure DevOps answers a bad token with its HTML sign-in page
    $tokenVariable      = $script:AzDevOpsRestTokenEnvVar

    switch ($StatusCode) {
        $statusUnauthorized {
            return "The token in `$env:$tokenVariable was rejected - it may be expired, revoked, or for a different organization."
        }

        $statusSignInPage {
            return "Azure DevOps answered with its sign-in page - the token in `$env:$tokenVariable is invalid or expired."
        }

        $statusForbidden {
            return "The token in `$env:$tokenVariable lacks a scope this call needs (for example Work Items read & write)."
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

    $failure = [PSCustomObject]@{
        Json     = $null
        Error    = $Message
        ExitCode = $script:AzDevOpsRestFailureExit
    }
    return $failure
}


function Get-AzDevOpsRestErrorMessage {
    # Azure DevOps error bodies are JSON with a top-level `message`. Returns
    # that message when present, otherwise the raw text unchanged.
    param([AllowEmptyString()] [string] $Text)

    if (-not $Text) {
        return ''
    }

    try {
        $parsed = $Text | ConvertFrom-Json -ErrorAction Stop
    } catch {
        return $Text
    }

    if ($parsed -and $parsed.PSObject.Properties['message'] -and $parsed.message) {
        $message = [string]$parsed.message
        return $message
    }

    return $Text
}


function Send-AzDevOpsRestRequest {
    # Sends one request and flattens the outcome to { StatusCode; Body;
    # ErrorText } without throwing. A non-2xx response surfaces as an exception
    # carrying the response (on both PowerShell 7 and Windows PowerShell 5.1),
    # so the status is read back off it; StatusCode stays 0 when no response
    # arrived at all (DNS failure, refused connection, timeout).
    param([Parameter(Mandatory)] [hashtable] $RequestParams)

    $statusCode = 0
    $body       = ''
    $errorText  = ''

    try {
        $response   = Invoke-WebRequest @RequestParams -UseBasicParsing -ErrorAction Stop
        $statusCode = [int]$response.StatusCode
        $body       = [string]$response.Content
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
    }

    $outcome = [PSCustomObject]@{
        StatusCode = $statusCode
        Body       = $body
        ErrorText  = $errorText
    }
    return $outcome
}


function Invoke-AzDevOpsRestJson {
    # REST twin of Invoke-AzDevOpsAzJson. Sends $Method to
    # <org>/<project>/<Path> with the Personal Access Token and returns the
    # canonical { Json, Error, ExitCode } envelope: Json is the raw response
    # body, ExitCode is 0 for a 2xx response and non-zero otherwise.
    #
    # Refuses - with a one-line hint, no request, and no exception - when the
    # transport is not 'Rest', the token is unset, or no organization is known.
    #
    # -OrganizationScoped drops the project segment for org-level resources
    # (e.g. '_apis/projects'). Writes pass -ContentType
    # 'application/json-patch+json' with a JSON Patch -Body.
    param(
        [Parameter(Mandatory)] [ValidateSet('GET', 'POST', 'PATCH', 'PUT', 'DELETE')] [string] $Method,
        [Parameter(Mandatory)] [string] $Path,
        [string] $Body,
        [string] $ContentType = 'application/json',
        [switch] $OrganizationScoped
    )

    $transport = Get-AzDevOpsTransport
    if ($transport -ne $script:AzDevOpsTransportRest) {
        $failure = New-AzDevOpsRestFailure -Message "REST transport is off - set `$env:$($script:AzDevOpsTransportEnvVar) = 'rest' to use it."
        return $failure
    }

    $token = Get-AzDevOpsRestToken
    if (-not $token) {
        $failure = New-AzDevOpsRestFailure -Message "No token - set `$env:$($script:AzDevOpsRestTokenEnvVar) to an Azure DevOps Personal Access Token."
        return $failure
    }

    $scope = Get-AzDevOpsRestScope
    if (-not $scope.Org) {
        $failure = New-AzDevOpsRestFailure -Message "No organization - set `$env:AZ_DEVOPS_ORG (for example https://dev.azure.com/myorg) or run az-Use-AzDevOpsProject."
        return $failure
    }

    $project = if ($OrganizationScoped) {
        ''
    } else {
        $scope.Project
    }

    if (-not $OrganizationScoped -and -not $project) {
        $failure = New-AzDevOpsRestFailure -Message "No project - set `$env:AZ_PROJECT or run az-Use-AzDevOpsProject."
        return $failure
    }

    $url      = Join-AzDevOpsRestUrl -Org $scope.Org -Project $project -Path $Path -ApiVersion $script:AzDevOpsRestApiVersion
    $headline = "$Method $($Path.Split('?')[0])"

    $commandDisplay = Hide-AzDevOpsRestSecret -Text "$Method $url" -Token $token
    Write-AzDevOpsQueryEcho -Message $commandDisplay -Color 'DarkCyan'

    $requestParams = @{
        Uri     = $url
        Method  = $Method
        Headers = New-AzDevOpsRestAuthHeader -Token $token
    }

    if ($Body) {
        $requestParams['Body']        = $Body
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
    $statusOkMin     = 200
    $statusOkMax     = 299
    $statusHint      = Get-AzDevOpsRestStatusHint -StatusCode $statusCode
    $isSuccessStatus = ($statusCode -ge $statusOkMin) -and ($statusCode -le $statusOkMax)
    $succeeded       = $isSuccessStatus -and (-not $statusHint)

    $exit = if ($succeeded) {
        0
    } else {
        $script:AzDevOpsRestFailureExit
    }

    $elapsed      = '{0:N1}s' -f $sw.Elapsed.TotalSeconds
    $summary      = "$headline ($elapsed, http=$statusCode)"
    $summaryColor = if ($succeeded) {
        'DarkGreen'
    } else {
        'Red'
    }

    Write-AzDevOpsQueryEcho -Message $summary -Color $summaryColor

    $json      = $null
    $errorText = ''

    if ($succeeded) {
        $json = $outcome.Body
    } else {
        $serverMessage = Get-AzDevOpsRestErrorMessage -Text $outcome.ErrorText

        $errorParts = New-Object System.Collections.Generic.List[string]
        $errorParts.Add("HTTP $statusCode")

        if ($statusHint) {
            $errorParts.Add($statusHint)
            Write-AzDevOpsQueryEcho -Message $statusHint -Color 'Yellow'
        }

        if ($serverMessage) {
            $errorParts.Add($serverMessage)
        }

        $joinedError = $errorParts -join ' - '
        $errorText   = Hide-AzDevOpsRestSecret -Text $joinedError -Token $token
    }

    return [PSCustomObject]@{
        Json     = $json
        Error    = $errorText
        ExitCode = $exit
    }
}


function Invoke-AzDevOpsBoardsQuery {
    # Runs a WIQL query via `az boards query --wiql <Wiql>`. Returns the
    # canonical { Json, Error, ExitCode } envelope. Echoes the WIQL string
    # to the terminal before delegating so the query is visible as its own
    # labeled line, separate from the `--wiql` arg embedded in the command
    # echo emitted by Invoke-AzDevOpsAzJson.
    param([Parameter(Mandatory)] [string] $Wiql)

    Write-AzDevOpsQueryEcho -Message "WIQL: $Wiql" -Color 'DarkCyan'

    $result = Invoke-AzDevOpsAzJson -ArgList @('boards', 'query', '--wiql', $Wiql)
    return $result
}


function Get-AzDevOpsClassificationList {
    # `az boards <iteration|area> project list --depth <N>` wrapper. Replaces
    # the prior Iteration/Area twin pair so callers express the kind via -Kind
    # rather than choosing between two near-identical functions (CLAUDE.md
    # extract-repeated-branches rule for parallel function pairs).
    param(
        [Parameter(Mandatory)] [ValidateSet('Iteration', 'Area')] [string] $Kind,
        [int] $Depth = 5
    )

    $subcommand = $Kind.ToLower()
    $result = Invoke-AzDevOpsAzJson -ArgList @('boards', $subcommand, 'project', 'list', '--depth', "$Depth")
    return $result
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


function New-AzDevOpsWorkItem {
    # `az boards work-item create` wrapper. Title and Type are required; every
    # other parameter is optional so callers can populate only what they have.
    # Pass field overrides as -Fields @('Microsoft.VSTS.Common.Priority=2', ...).
    # Returns the canonical { Json, Error, ExitCode } envelope; the caller
    # ConvertFrom-Json's the created work-item shape.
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
    # command so the user can see exactly what was posted.
    param(
        [Parameter(Mandatory)] [int]    $Id,
        [Parameter(Mandatory)] [string] $Body
    )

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

    $apiVersion = '7.1-preview.1'

    $result = Invoke-AzDevOpsAzJson -ArgList @(
        'devops', 'invoke',
        '--area',             'ims',
        '--resource',         'Identities',
        '--query-parameters', 'searchFilter=General', "filterValue=$Query",
        '--api-version',      $apiVersion
    )
    return $result
}


function Get-AzDevOpsTeamList {
    # `az devops team list` wrapper. Lists the teams in the configured default
    # project (or the explicit default below). Returns the canonical envelope;
    # the parsed JSON is an array of { id, name, description, ... }. Used by the
    # team-roster sync to let the user pick which team to tag from.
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
