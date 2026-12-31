# ============================================================================
# REST transport core and token handling (issue #4)
# ============================================================================
# Invoke-WebRequest is mocked throughout - no test touches the network.
#
# Run ad hoc:
#   Invoke-Pester -Output Detailed <path-to-this-file>

Describe 'Azure DevOps REST transport' {

    BeforeAll {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        $cliDir   = Join-Path $repoRoot 'powcuts_by_cli'

        . (Join-Path $cliDir 'pow_common.ps1')
        . (Join-Path $cliDir 'azdevops_db.ps1')

        $script:CliDir          = $cliDir
        $script:TestToken       = 'pat-secret-value-1234567890'
        $script:TestTokenBase64 = [Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes(":$($script:TestToken)"))
        $script:TestOrg         = 'https://dev.azure.com/contoso'
        $script:TestProject     = 'Project ABC'

        $script:SavedEnv = @{
            AZ_DEVOPS_TRANSPORT  = $env:AZ_DEVOPS_TRANSPORT
            AZURE_DEVOPS_EXT_PAT = $env:AZURE_DEVOPS_EXT_PAT
            AZ_DEVOPS_ORG        = $env:AZ_DEVOPS_ORG
            AZ_PROJECT           = $env:AZ_PROJECT
            BASHCUTS_NO_SPINNER  = $env:BASHCUTS_NO_SPINNER
        }

        function New-TestHttpFailure {
            param(
                [Parameter(Mandatory)] [System.Net.HttpStatusCode] $Status,
                [string] $Message = 'request failed'
            )

            $response  = [System.Net.Http.HttpResponseMessage]::new($Status)
            $exception = [Microsoft.PowerShell.Commands.HttpResponseException]::new($Message, $response)
            return $exception
        }

        function New-TestResponse {
            param(
                [int] $StatusCode = 200,
                [string] $Content = '{"count":1,"value":[{"id":42}]}',
                [string] $ContentType = 'application/json; charset=utf-8'
            )

            $response = [PSCustomObject]@{
                StatusCode = $StatusCode
                Content    = $Content
                Headers    = @{ 'Content-Type' = $ContentType }
            }
            return $response
        }

        function Get-TestHostText {
            $text = $script:HostLines -join "`n"
            return $text
        }

        function Get-TestCacheSnapshot {
            $cacheDirs = @(
                (Join-Path $HOME '.bashcuts-az-devops-app')
                (Join-Path $HOME '.bashcuts-az-resources-app')
            )

            $snapshot = $cacheDirs |
                Where-Object { Test-Path -LiteralPath $_ } |
                ForEach-Object { Get-ChildItem -LiteralPath $_ -Recurse -File } |
                ForEach-Object { "$($_.FullName)|$($_.LastWriteTimeUtc.Ticks)|$($_.Length)" }

            return @($snapshot)
        }
    }

    AfterAll {
        foreach ($name in $script:SavedEnv.Keys) {
            [Environment]::SetEnvironmentVariable($name, $script:SavedEnv[$name])
        }
    }

    BeforeEach {
        $env:AZ_DEVOPS_TRANSPORT  = 'rest'
        $env:AZURE_DEVOPS_EXT_PAT = $script:TestToken
        $env:AZ_DEVOPS_ORG        = $script:TestOrg
        $env:AZ_PROJECT           = $script:TestProject
        $env:BASHCUTS_NO_SPINNER  = '1'

        $script:HostLines = New-Object System.Collections.Generic.List[string]

        Mock Write-Host {
            $script:HostLines.Add("$Object")
        }

        Mock Invoke-WebRequest {
            New-TestResponse
        }
    }

    Context 'Get-AzDevOpsTransport' {

        It 'defaults to Cli when the setting is unset' {
            $env:AZ_DEVOPS_TRANSPORT = $null

            Get-AzDevOpsTransport | Should -Be 'Cli'
        }

        It 'returns Rest for "<Value>"' -ForEach @(
            @{ Value = 'rest' }
            @{ Value = 'REST' }
            @{ Value = ' Rest ' }
        ) {
            $env:AZ_DEVOPS_TRANSPORT = $Value

            Get-AzDevOpsTransport | Should -Be 'Rest'
        }

        It 'falls back to Cli for an unrecognized value' {
            $env:AZ_DEVOPS_TRANSPORT = 'graphql'

            Get-AzDevOpsTransport | Should -Be 'Cli'
        }
    }

    Context 'helpers shared with the az transport' {

        It 'prints the summary line with the status label' {
            Write-AzDevOpsQuerySummary -Headline 'az boards query' -Elapsed ([timespan]::FromSeconds(1.25)) -StatusLabel 'exit=0' -Succeeded $true

            (Get-TestHostText) | Should -Match 'az boards query \(1\.[23]s, exit=0\)'
        }

        It 'keeps az output lines intact in the envelope' {
            $lines = @('[', '{"id":1}', ']')

            $envelope = New-AzDevOpsResultEnvelope -Json $lines -ErrorText '' -ExitCode 0

            $envelope.PSObject.Properties.Name | Should -Be @('Json', 'Error', 'ExitCode')
            ($envelope.Json | ConvertFrom-Json).id | Should -Be 1
        }
    }

    Context 'settings are read in one place' {

        It 'names <Literal> exactly once in code across powcuts_by_cli' -ForEach @(
            @{ Literal = 'AZ_DEVOPS_TRANSPORT' }
            @{ Literal = 'AZURE_DEVOPS_EXT_PAT' }
        ) {
            $codeHits = Get-ChildItem -Path $script:CliDir -Filter '*.ps1' |
                Select-String -Pattern $Literal -SimpleMatch |
                Where-Object { $_.Line -notmatch '^\s*#' }

            @($codeHits).Count | Should -Be 1
        }
    }

    Context 'refusals make no request and do not throw' {

        It 'refuses when the transport setting is unset' {
            $env:AZ_DEVOPS_TRANSPORT = $null

            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/1'

            $result.ExitCode | Should -Not -Be 0
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'prints a hint naming the variable when the token is missing' {
            $env:AZURE_DEVOPS_EXT_PAT = $null

            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/1'

            $result.ExitCode | Should -Not -Be 0
            $result.Error | Should -Match 'AZURE_DEVOPS_EXT_PAT'
            (Get-TestHostText) | Should -Match 'AZURE_DEVOPS_EXT_PAT'
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'refuses when no organization is known' {
            $env:AZ_DEVOPS_ORG = $null

            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/1'

            $result.ExitCode | Should -Not -Be 0
            $result.Error | Should -Match 'AZ_DEVOPS_ORG'
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'refuses to send the token to the organization "<Org>"' -ForEach @(
            @{ Org = 'http://dev.azure.com/contoso' }
            @{ Org = 'dev.azure.com/contoso' }
            @{ Org = 'contoso' }
            @{ Org = 'file:///tmp/contoso' }
            @{ Org = 'https://someone:other-secret@dev.azure.com/contoso' }
            @{ Org = 'https://dev.azure.com/contoso/../other' }
            @{ Org = 'https://dev.azure.com/contoso/./x' }
            @{ Org = 'https://dev.azure.com/contoso#' }
            @{ Org = 'https://dev.azure.com/contoso?x=1' }
        ) {
            $env:AZ_DEVOPS_ORG = $Org

            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/1'

            $result.ExitCode | Should -Not -Be 0
            $result.Error | Should -Match 'https'
            (Get-TestHostText) | Should -Not -Match 'other-secret'
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'refuses the path "<Path>"' -ForEach @(
            @{ Path = '../../otherorg/otherproj/_apis/wit/workitems/1' }
            @{ Path = '_apis/wit/../../../otherorg/_apis/projects' }
            @{ Path = '_apis/wit/workitems/1#fragment' }
        ) {
            $result = Invoke-AzDevOpsRestJson -Method GET -Path $Path

            $result.ExitCode | Should -Not -Be 0
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'refuses a project-scoped call when no project is known' {
            $env:AZ_PROJECT = $null

            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/1'

            $result.ExitCode | Should -Not -Be 0
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }
    }

    Context 'a successful call' {

        It 'returns the canonical envelope with the raw body' {
            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/42'

            $result.ExitCode | Should -Be 0
            $result.Error | Should -Be ''
            ($result.Json | ConvertFrom-Json).value[0].id | Should -Be 42
            $result.PSObject.Properties.Name | Should -Be @('Json', 'Error', 'ExitCode')
        }

        It 'builds a project-scoped URL with the pinned api-version' {
            $null = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/42'

            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
                $Uri -eq 'https://dev.azure.com/contoso/Project%20ABC/_apis/wit/workitems/42?api-version=7.1'
            }
        }

        It 'appends api-version to a path that already has a query string' {
            $null = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems?ids=1,2'

            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
                "$Uri".EndsWith('_apis/wit/workitems?ids=1,2&api-version=7.1')
            }
        }

        It 'leaves a path that already names an api-version alone' {
            $null = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/x?api-version=7.1-preview.3'

            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
                "$Uri".EndsWith('_apis/wit/x?api-version=7.1-preview.3')
            }
        }

        It 'uses -ApiVersion when given' {
            $null = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/x' -ApiVersion '7.2-preview.1'

            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
                "$Uri".EndsWith('_apis/wit/x?api-version=7.2-preview.1')
            }
        }

        It 'sets a request timeout and strips quotes pasted around the token' {
            $env:AZURE_DEVOPS_EXT_PAT = "'$($script:TestToken)'"

            $null = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/42'

            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
                $TimeoutSec -gt 0 -and $Headers.Authorization -eq "Basic $($script:TestTokenBase64)"
            }
        }

        It 'drops the project segment with -OrganizationScoped' {
            $env:AZ_PROJECT = $null

            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/projects' -OrganizationScoped

            $result.ExitCode | Should -Be 0
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
                $Uri -eq 'https://dev.azure.com/contoso/_apis/projects?api-version=7.1'
            }
        }

        It 'sends the token as Basic auth with an empty user name' {
            $null = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/42'

            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
                $Headers.Authorization -eq "Basic $($script:TestTokenBase64)"
            }
        }

        It 'sends the body as UTF-8 bytes with the content type for a write' {
            $nonAsciiTitle = "Caf$([char]0x00E9) $([char]0x65E5)$([char]0x672C)"
            $patch         = '[{"op":"add","path":"/fields/System.Title","value":"' + $nonAsciiTitle + '"}]'

            $null = Invoke-AzDevOpsRestJson -Method PATCH -Path '_apis/wit/workitems/42' -Body $patch -ContentType 'application/json-patch+json'

            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
                $Method -eq 'PATCH' -and
                $Body -is [byte[]] -and
                [System.Text.Encoding]::UTF8.GetString($Body) -eq $patch -and
                $ContentType -eq 'application/json-patch+json'
            }
        }

        It 'echoes the method and URL' {
            $null = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/42'

            (Get-TestHostText) | Should -Match 'GET https://dev\.azure\.com/contoso/Project%20ABC/_apis/wit/workitems/42'
        }
    }

    Context 'failed calls' {

        It 'adds a token hint for HTTP <Code>' -ForEach @(
            @{ Code = 401; Expect = 'rejected' }
            @{ Code = 403; Expect = 'not permitted' }
        ) {
            Mock Invoke-WebRequest {
                New-TestResponse -StatusCode $Code -Content '{"message":"TF400813: not authorized."}'
            }

            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/42'

            $result.ExitCode | Should -Not -Be 0
            $result.Json | Should -BeNullOrEmpty
            $result.Error | Should -Match "HTTP $Code"
            $result.Error | Should -Match $Expect
            $result.Error | Should -Match 'AZURE_DEVOPS_EXT_PAT'
            $result.Error | Should -Match 'TF400813'
            (Get-TestHostText) | Should -Match $Expect
        }

        It 'reads the status off a thrown HTTP error (Windows PowerShell 5.1 path)' {
            Mock Invoke-WebRequest {
                throw (New-TestHttpFailure -Status ([System.Net.HttpStatusCode]::Unauthorized))
            }

            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/42'

            $result.ExitCode | Should -Not -Be 0
            $result.Error | Should -Match 'HTTP 401'
            $result.Error | Should -Match 'rejected'
        }

        It 'treats a sign-in page (<Name>) as a token failure' -ForEach @(
            @{ Name = 'HTTP 203'; Code = 203; Type = 'text/html; charset=utf-8'; Content = '<html>Sign In</html>' }
            @{ Name = 'HTTP 200 html'; Code = 200; Type = 'text/html; charset=utf-8'; Content = '<html>Sign In</html>' }
            @{ Name = 'HTTP 200 markup, no content type'; Code = 200; Type = ''; Content = '  <!DOCTYPE html><html></html>' }
        ) {
            Mock Invoke-WebRequest {
                New-TestResponse -StatusCode $Code -Content $Content -ContentType $Type
            }

            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/42'

            $result.ExitCode | Should -Not -Be 0
            $result.Json | Should -BeNullOrEmpty
            $result.Error | Should -Match 'sign-in page'
        }

        It 'accepts an empty 204 response' {
            Mock Invoke-WebRequest {
                New-TestResponse -StatusCode 204 -Content '' -ContentType ''
            }

            $result = Invoke-AzDevOpsRestJson -Method DELETE -Path '_apis/wit/workitems/42'

            $result.ExitCode | Should -Be 0
        }

        It 'surfaces the server message from a JSON error body' {
            Mock Invoke-WebRequest {
                New-TestResponse -StatusCode 400 -Content '{"message":"TF51005: The query references a field that does not exist."}'
            }

            $result = Invoke-AzDevOpsRestJson -Method POST -Path '_apis/wit/wiql' -Body '{"query":"x"}'

            $result.ExitCode | Should -Not -Be 0
            $result.Error | Should -Match 'HTTP 400'
            $result.Error | Should -Match 'TF51005'
        }

        It 'cuts a long non-JSON error body down to one short line' {
            Mock Invoke-WebRequest {
                $page = '<html>' + ("<p>not found</p>`n" * 400) + '</html>'
                New-TestResponse -StatusCode 404 -Content $page -ContentType 'text/html'
            }

            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/42'

            $result.ExitCode | Should -Not -Be 0
            $result.Error | Should -Match 'HTTP 404'
            $result.Error | Should -Match 'check the organization URL'
            $result.Error.Length | Should -BeLessThan 600
            $result.Error | Should -Not -Match "`n"
        }

        It 'reports a network failure as "No response" without throwing' {
            Mock Invoke-WebRequest {
                throw [System.Net.Http.HttpRequestException]::new('No such host is known.')
            }

            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/42'

            $result.ExitCode | Should -Not -Be 0
            $result.Error | Should -Match 'No response'
            $result.Error | Should -Match 'No such host'
            (Get-TestHostText) | Should -Match 'No response'
        }
    }

    Context 'organization and project resolution' {

        It 'falls back to the active project map entry when the env vars are unset' {
            $env:AZ_DEVOPS_ORG = $null
            $env:AZ_PROJECT    = $null

            function Get-AzDevOpsActiveProjectConfig {
                @{ Org = 'https://dev.azure.com/fromMap'; Project = 'Map Proj' }
            }

            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/x'

            $result.ExitCode | Should -Be 0
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
                $Uri -eq 'https://dev.azure.com/fromMap/Map%20Proj/_apis/x?api-version=7.1'
            }
        }

        It 'prefers the env vars over the project map' {
            function Get-AzDevOpsActiveProjectConfig {
                @{ Org = 'https://dev.azure.com/fromMap'; Project = 'Map Proj' }
            }

            $null = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/x'

            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
                $Uri -eq 'https://dev.azure.com/contoso/Project%20ABC/_apis/x?api-version=7.1'
            }
        }
    }

    Context 'spinner' {

        BeforeEach {
            Mock Start-CommonConsoleSpinner {
                'fake-spinner'
            }

            Mock Stop-CommonConsoleSpinner { }
        }

        It 'wraps the request in the shared spinner when it is enabled' {
            Mock Test-CommonSpinnerEnabled {
                $true
            }

            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/x?ids=1'

            $result.ExitCode | Should -Be 0
            Should -Invoke Start-CommonConsoleSpinner -Times 1 -Exactly -ParameterFilter {
                $Message -eq 'GET _apis/x'
            }
            Should -Invoke Stop-CommonConsoleSpinner -Times 1 -Exactly
        }

        It 'starts no spinner when BASHCUTS_NO_SPINNER is set' {
            $env:BASHCUTS_NO_SPINNER = '1'

            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/x'

            $result.ExitCode | Should -Be 0
            Should -Invoke Start-CommonConsoleSpinner -Times 0 -Exactly
        }
    }

    Context 'nothing in the REST section writes to disk or runs at load' {

        BeforeAll {
            $dbPath      = Join-Path $script:CliDir 'azdevops_db.ps1'
            $tokens      = $null
            $parseErrors = $null

            $script:DbAst = [System.Management.Automation.Language.Parser]::ParseFile($dbPath, [ref]$tokens, [ref]$parseErrors)
        }

        It 'calls no file-writing command from a REST function' {
            $writeCommandPattern = '^(Set-Content|Add-Content|Out-File|New-Item|Export-.+|Tee-Object|Start-Transcript)$'
            $restFunctionPattern = 'AzDevOpsRest|AzDevOpsTransport'

            $restFunctions = $script:DbAst.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -match $restFunctionPattern
                }, $true)

            $writeCalls = foreach ($restFunction in $restFunctions) {
                $restFunction.FindAll({
                        param($node)
                        $node -is [System.Management.Automation.Language.CommandAst] -and "$($node.GetCommandName())" -match $writeCommandPattern
                    }, $true)
            }

            @($restFunctions).Count | Should -BeGreaterThan 10
            @($writeCalls).Count | Should -Be 0
            ($restFunctions.Extent.Text -join "`n") | Should -Not -Match '\[System\.IO\.File\]'
        }

        It 'has only function definitions and assignments at the top level' {
            $topLevelStatements = $script:DbAst.EndBlock.Statements

            $unexpected = $topLevelStatements | Where-Object {
                $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $_ -isnot [System.Management.Automation.Language.AssignmentStatementAst]
            }

            @($unexpected).Count | Should -Be 0
        }
    }

    Context 'the token never leaks' {

        It 'keeps the token out of the echo and the envelope on success' {
            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/42'

            $visible = (Get-TestHostText) + "`n" + ($result | ConvertTo-Json -Depth 5)

            $visible | Should -Not -Match ([regex]::Escape($script:TestToken))
            $visible | Should -Not -Match ([regex]::Escape($script:TestTokenBase64))
        }

        It 'masks the token when an error message reflects it' {
            Mock Invoke-WebRequest {
                throw [System.Net.Http.HttpRequestException]::new("bad header Basic $($script:TestTokenBase64) for $($script:TestToken)")
            }

            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/42'

            $visible = (Get-TestHostText) + "`n" + $result.Error

            $visible | Should -Not -Match ([regex]::Escape($script:TestToken))
            $visible | Should -Not -Match ([regex]::Escape($script:TestTokenBase64))
            $result.Error | Should -Match '\*\*\*'
        }

        It 'asks PowerShell 7 not to record HTTP errors' -Skip:($PSVersionTable.PSVersion.Major -lt 7) {
            $null = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/42'

            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
                $SkipHttpErrorCheck -eq $true
            }
        }

        It 'leaves no error record behind when the request throws' {
            Mock Invoke-WebRequest {
                throw [System.Net.Http.HttpRequestException]::new("failed with Basic $($script:TestTokenBase64)")
            }

            $global:Error.Clear()

            $null = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/42'

            $recorded = $global:Error | Out-String
            $recorded | Should -Not -Match ([regex]::Escape($script:TestTokenBase64))
            $recorded | Should -Not -Match ([regex]::Escape($script:TestToken))
        }

        It 'writes nothing to the cache folders on a <Name> response' -ForEach @(
            @{ Name = 'successful'; Code = 200; Type = 'application/json' }
            @{ Name = 'rejected (401)'; Code = 401; Type = 'application/json' }
            @{ Name = 'sign-in page'; Code = 203; Type = 'text/html' }
        ) {
            Mock Invoke-WebRequest {
                New-TestResponse -StatusCode $Code -ContentType $Type
            }

            $snapshotBefore = Get-TestCacheSnapshot

            $null = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/42'

            $snapshotAfter = Get-TestCacheSnapshot

            $snapshotAfter | Should -Be $snapshotBefore
        }
    }
}
