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
            [PSCustomObject]@{
                StatusCode = 200
                Content    = '{"count":1,"value":[{"id":42}]}'
            }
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
            ($script:HostLines -join "`n") | Should -Match 'AZURE_DEVOPS_EXT_PAT'
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'refuses when no organization is known' {
            $env:AZ_DEVOPS_ORG = $null

            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/1'

            $result.ExitCode | Should -Not -Be 0
            $result.Error | Should -Match 'AZ_DEVOPS_ORG'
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

        It 'passes the body and content type for a write' {
            $patch = '[{"op":"add","path":"/fields/System.Title","value":"x"}]'

            $null = Invoke-AzDevOpsRestJson -Method PATCH -Path '_apis/wit/workitems/42' -Body $patch -ContentType 'application/json-patch+json'

            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
                $Method -eq 'PATCH' -and $Body -eq $patch -and $ContentType -eq 'application/json-patch+json'
            }
        }

        It 'echoes the method and URL' {
            $null = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/42'

            ($script:HostLines -join "`n") | Should -Match 'GET https://dev\.azure\.com/contoso/Project%20ABC/_apis/wit/workitems/42'
        }
    }

    Context 'failed calls' {

        It 'adds a token hint for HTTP <Code>' -ForEach @(
            @{ Code = 401; Status = [System.Net.HttpStatusCode]::Unauthorized; Expect = 'rejected' }
            @{ Code = 403; Status = [System.Net.HttpStatusCode]::Forbidden; Expect = 'scope' }
        ) {
            Mock Invoke-WebRequest {
                throw (New-TestHttpFailure -Status $Status)
            }

            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/42'

            $result.ExitCode | Should -Not -Be 0
            $result.Json | Should -BeNullOrEmpty
            $result.Error | Should -Match "HTTP $Code"
            $result.Error | Should -Match $Expect
            $result.Error | Should -Match 'AZURE_DEVOPS_EXT_PAT'
            ($script:HostLines -join "`n") | Should -Match $Expect
        }

        It 'treats the HTTP 203 sign-in page as a token failure' {
            Mock Invoke-WebRequest {
                [PSCustomObject]@{
                    StatusCode = 203
                    Content    = '<html>Sign In</html>'
                }
            }

            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/42'

            $result.ExitCode | Should -Not -Be 0
            $result.Json | Should -BeNullOrEmpty
            $result.Error | Should -Match 'sign-in page'
        }

        It 'surfaces the server message from a JSON error body' {
            Mock Invoke-WebRequest {
                $failure = New-TestHttpFailure -Status ([System.Net.HttpStatusCode]::BadRequest)
                $record  = [System.Management.Automation.ErrorRecord]::new($failure, 'WebCmdletWebResponseException', 'InvalidOperation', $null)
                $record.ErrorDetails = [System.Management.Automation.ErrorDetails]::new('{"message":"TF51005: The query references a field that does not exist."}')
                throw $record
            }

            $result = Invoke-AzDevOpsRestJson -Method POST -Path '_apis/wit/wiql' -Body '{"query":"x"}'

            $result.ExitCode | Should -Not -Be 0
            $result.Error | Should -Match 'HTTP 400'
            $result.Error | Should -Match 'TF51005'
        }

        It 'reports a network failure without throwing' {
            Mock Invoke-WebRequest {
                throw [System.Net.Http.HttpRequestException]::new('No such host is known.')
            }

            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/42'

            $result.ExitCode | Should -Not -Be 0
            $result.Error | Should -Match 'No such host'
        }
    }

    Context 'the token never leaks' {

        It 'keeps the token out of the echo and the envelope on success' {
            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/42'

            $visible = ($script:HostLines -join "`n") + "`n" + ($result | ConvertTo-Json -Depth 5)

            $visible | Should -Not -Match ([regex]::Escape($script:TestToken))
            $visible | Should -Not -Match ([regex]::Escape($script:TestTokenBase64))
        }

        It 'masks the token when an error message reflects it' {
            Mock Invoke-WebRequest {
                throw [System.Net.Http.HttpRequestException]::new("bad header Basic $($script:TestTokenBase64) for $($script:TestToken)")
            }

            $result = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/42'

            $visible = ($script:HostLines -join "`n") + "`n" + $result.Error

            $visible | Should -Not -Match ([regex]::Escape($script:TestToken))
            $visible | Should -Not -Match ([regex]::Escape($script:TestTokenBase64))
            $result.Error | Should -Match '\*\*\*'
        }

        It 'writes nothing to the cache folders' {
            $cacheDirs = @(
                (Join-Path $HOME '.bashcuts-az-devops-app')
                (Join-Path $HOME '.bashcuts-az-resources-app')
            )

            $snapshotBefore = $cacheDirs |
                Where-Object { Test-Path -LiteralPath $_ } |
                ForEach-Object { Get-ChildItem -LiteralPath $_ -Recurse -File } |
                ForEach-Object { "$($_.FullName)|$($_.LastWriteTimeUtc.Ticks)|$($_.Length)" }

            $null = Invoke-AzDevOpsRestJson -Method GET -Path '_apis/wit/workitems/42'

            $snapshotAfter = $cacheDirs |
                Where-Object { Test-Path -LiteralPath $_ } |
                ForEach-Object { Get-ChildItem -LiteralPath $_ -Recurse -File } |
                ForEach-Object { "$($_.FullName)|$($_.LastWriteTimeUtc.Ticks)|$($_.Length)" }

            @($snapshotAfter) | Should -Be @($snapshotBefore)
        }
    }
}
