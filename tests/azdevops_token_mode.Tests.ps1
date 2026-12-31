# ============================================================================
# Token mode in setup and diagnostics (issue #7)
# ============================================================================
# With $env:AZ_DEVOPS_TRANSPORT = 'rest', az-Connect-AzDevOps, the auth checks,
# and the project switcher must work from the token alone - no az CLI, no
# extension, no az login - and say plainly when the token is missing.
# Invoke-WebRequest is mocked throughout; no test touches the network.
#
# Run ad hoc:
#   Invoke-Pester -Output Detailed <path-to-this-file>

Describe 'Azure DevOps token mode: setup and diagnostics' {

    BeforeAll {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        $cliDir   = Join-Path $repoRoot 'powcuts_by_cli'

        . (Join-Path $cliDir 'pow_common.ps1')
        . (Join-Path $cliDir 'azdevops_db.ps1')
        . (Join-Path $cliDir 'azdevops_auth.ps1')
        . (Join-Path $cliDir 'azdevops_projects.ps1')

        $script:TestToken   = 'pat-secret-value-1234567890'
        $script:TestOrg     = 'https://dev.azure.com/contoso'
        $script:TestProject = 'Project ABC'

        $script:SavedEnv = @{
            AZ_DEVOPS_TRANSPORT  = $env:AZ_DEVOPS_TRANSPORT
            AZURE_DEVOPS_EXT_PAT = $env:AZURE_DEVOPS_EXT_PAT
            AZ_DEVOPS_ORG        = $env:AZ_DEVOPS_ORG
            AZ_PROJECT           = $env:AZ_PROJECT
            AZ_AREA              = $env:AZ_AREA
            AZ_ITERATION         = $env:AZ_ITERATION
            BASHCUTS_NO_SPINNER  = $env:BASHCUTS_NO_SPINNER
        }

        $script:SavedProjectMap = $global:AzDevOpsProjectMap

        function Get-TestHostText {
            $text = $script:HostLines -join "`n"
            return $text
        }

        function Set-TestQueryResponse {
            # Answers the WIQL smoke query with $StatusCode / $Content.
            param(
                [int] $StatusCode = 200,
                [string] $Content = '{"workItems":[]}'
            )

            $script:QueryStatus  = $StatusCode
            $script:QueryContent = $Content
        }

        function Set-TestQueryRejected {
            Set-TestQueryResponse -StatusCode 401 -Content '{"message":"denied"}'
        }
    }

    AfterAll {
        foreach ($name in $script:SavedEnv.Keys) {
            [Environment]::SetEnvironmentVariable($name, $script:SavedEnv[$name])
        }

        $global:AzDevOpsProjectMap = $script:SavedProjectMap
    }

    BeforeEach {
        $env:AZ_DEVOPS_TRANSPORT  = 'rest'
        $env:AZURE_DEVOPS_EXT_PAT = $script:TestToken
        $env:AZ_DEVOPS_ORG        = $script:TestOrg
        $env:AZ_PROJECT           = $script:TestProject
        $env:BASHCUTS_NO_SPINNER  = '1'

        $global:AzDevOpsProjectMap = $null

        $script:HostLines = New-Object System.Collections.Generic.List[string]
        $script:Requests  = New-Object System.Collections.Generic.List[string]

        Set-TestQueryResponse
        Clear-AzDevOpsAuthMemo

        Mock Write-Host {
            $script:HostLines.Add("$Object")
        }

        Mock Invoke-AzDevOpsAzJson {
            throw 'az must not be called in REST mode'
        }

        Mock Invoke-WebRequest {
            $script:Requests.Add("$Method $($Uri.OriginalString)")

            [PSCustomObject]@{
                StatusCode = $script:QueryStatus
                Content    = $script:QueryContent
                Headers    = @{ 'Content-Type' = 'application/json; charset=utf-8' }
            }
        }

        # The CLI-only steps must never run in REST mode; the file-seeding
        # step writes under the home folder, so it is stubbed.
        Mock az-Confirm-AzDevOpsCli {
            throw 'CLI step must not run in REST mode'
        }

        Mock az-Confirm-AzDevOpsExtension {
            throw 'extension step must not run in REST mode'
        }

        Mock az-Confirm-AzDevOpsLogin {
            throw 'login step must not run in REST mode'
        }

        Mock az-Confirm-AzDevOpsQueryFiles {
            New-AzDevOpsStepResult -Ok $true
        }

        Mock Test-AzDevOpsCliPresent {
            $false
        }
    }

    Context 'az-Connect-AzDevOps' {

        It 'runs the six token-mode steps and reports READY with no az' {
            az-Connect-AzDevOps

            $text = Get-TestHostText

            $text | Should -Match 'Step 1 of 6 - Personal Access Token'
            $text | Should -Match 'Step 3 of 6 - Project map'
            $text | Should -Match 'Step 4 of 6 - Organization and project'
            $text | Should -Match 'Step 6 of 6 - Smoke test'
            $text | Should -Match 'READY - Azure DevOps connection verified \(org=https://dev.azure.com/contoso project=Project ABC\)'
            $text | Should -Not -Match 'NOT READY'

            Should -Invoke az-Confirm-AzDevOpsQueryFiles -Times 1 -Exactly
            $script:Requests.Count | Should -Be 1
            $script:Requests[0] | Should -Match '^POST https://dev\.azure\.com/contoso/Project%20ABC/_apis/wit/wiql'
        }

        It 'never prints the token' {
            az-Connect-AzDevOps

            (Get-TestHostText) | Should -Not -Match ([regex]::Escape($script:TestToken))
        }

        It 'stops at step 1 with a hint and no request when no token is set' {
            $env:AZURE_DEVOPS_EXT_PAT = $null

            az-Connect-AzDevOps

            $text = Get-TestHostText

            $text | Should -Match 'No token set'
            $text | Should -Match 'AZURE_DEVOPS_EXT_PAT'
            $text | Should -Match 'NOT READY - blocked at step 1: no token set'
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'stops at step 4 when <Case>' -ForEach @(
            @{ Case = 'the organization is not set';    Org = '';                              Project = 'P';  Expected = 'organization not set' }
            @{ Case = 'the organization is plain http'; Org = 'http://dev.azure.com/contoso';  Project = 'P';  Expected = 'organization URL not usable' }
            @{ Case = 'the project is not set';         Org = 'https://dev.azure.com/contoso'; Project = '';   Expected = 'project not set' }
            @{ Case = 'the project is a dot segment';   Org = 'https://dev.azure.com/contoso'; Project = '..'; Expected = 'project name not usable' }
        ) {
            $env:AZ_DEVOPS_ORG = $Org
            $env:AZ_PROJECT    = $Project

            az-Connect-AzDevOps

            (Get-TestHostText) | Should -Match "NOT READY - blocked at step 4: $Expected"
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'never echoes an organization URL that carries credentials' {
            $env:AZ_DEVOPS_ORG = 'https://someone:other-secret@dev.azure.com/contoso'

            az-Connect-AzDevOps

            $text = Get-TestHostText

            $text | Should -Match 'organization URL not usable'
            $text | Should -Not -Match 'other-secret'
        }

        It 'takes the organization and project from the project map step when the env vars are unset' {
            $env:AZ_DEVOPS_ORG = $null
            $env:AZ_PROJECT    = $null

            # Stands in for the picker: choosing a project hydrates the env vars.
            Mock az-Confirm-AzDevOpsProjectMap {
                $env:AZ_DEVOPS_ORG = 'https://dev.azure.com/fabrikam'
                $env:AZ_PROJECT    = 'Picked'

                New-AzDevOpsStepResult -Ok $true
            }

            az-Connect-AzDevOps

            $text = Get-TestHostText

            $text | Should -Match 'organization = https://dev.azure.com/fabrikam'
            $text | Should -Match 'READY - Azure DevOps connection verified \(org=https://dev.azure.com/fabrikam project=Picked\)'
        }

        It 'points at the organization and project when the smoke query answers 404' {
            Set-TestQueryResponse -StatusCode 404 -Content '{"message":"TF200016: The following project does not exist: Project ABC."}'

            az-Connect-AzDevOps

            $text = Get-TestHostText

            $text | Should -Match 'TF200016'
            $text | Should -Match 'check the organization URL in \$env:AZ_DEVOPS_ORG and the project name in \$env:AZ_PROJECT'
        }

        It 'shows the server message and the scope hint when the smoke query is rejected' {
            Set-TestQueryRejected

            az-Connect-AzDevOps

            $text = Get-TestHostText

            $text | Should -Match 'Smoke query failed'
            $text | Should -Match 'Work Items \(Read\)'
            $text | Should -Match 'NOT READY - blocked at step 6: smoke query failed'
            $text | Should -Not -Match 'Try: az boards query'
            $text | Should -Not -Match ([regex]::Escape($script:TestToken))
        }

        It 'keeps the eight CLI steps when the transport is unset' {
            $env:AZ_DEVOPS_TRANSPORT = $null

            $steps = Get-AzDevOpsConnectSteps

            $names = $steps | ForEach-Object { $_.Name }

            $names | Should -Be @(
                'Azure CLI'
                'azure-devops extension'
                'Optional profile env vars (AZ_USER_EMAIL, AZ_AREA)'
                'Project map (multi-project)'
                'Azure login session'
                'Configure az devops defaults'
                'User-machine query + field-template files'
                'Smoke test (az boards query)'
            )
        }
    }

    Context 'az-Test-AzDevOpsAuth' {

        It 'is true and silent with a working token' {
            az-Test-AzDevOpsAuth | Should -BeTrue

            $script:HostLines | Where-Object { $_ -match 'token' } | Should -BeNullOrEmpty
        }

        It 'is false with one hint line and no request when no token is set' {
            $env:AZURE_DEVOPS_EXT_PAT = $null

            az-Test-AzDevOpsAuth | Should -BeFalse

            $hints = @($script:HostLines | Where-Object { $_ -match 'No token set' })

            $hints.Count | Should -Be 1
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'is false and silent when the token is rejected' {
            Set-TestQueryRejected

            az-Test-AzDevOpsAuth | Should -BeFalse

            $script:HostLines | Where-Object { $_ -match 'No token set' } | Should -BeNullOrEmpty
        }

        It 'stays silent in CLI mode with no az' {
            $env:AZ_DEVOPS_TRANSPORT = $null

            az-Test-AzDevOpsAuth | Should -BeFalse

            $script:HostLines.Count | Should -Be 0
        }
    }

    Context 'Assert-AzDevOpsAuthOrAbort' {

        It 'passes a read command on a working token' {
            Assert-AzDevOpsAuthOrAbort -CommandName 'az-Sync-AzDevOpsCache' | Should -BeTrue
        }

        It 'aborts a read command with one clear line and no request when no token is set' {
            $env:AZURE_DEVOPS_EXT_PAT = $null

            Assert-AzDevOpsAuthOrAbort -CommandName 'az-Sync-AzDevOpsCache' | Should -BeFalse

            $script:HostLines.Count | Should -Be 1
            $script:HostLines[0] | Should -Match 'az-Sync-AzDevOpsCache aborted - no REST token is set'
            $script:HostLines[0] | Should -Match 'AZURE_DEVOPS_EXT_PAT'
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'aborts with no request when the token is removed after auth was proven' {
            Assert-AzDevOpsAuthOrAbort -CommandName 'az-Sync-AzDevOpsCache' | Should -BeTrue

            $env:AZURE_DEVOPS_EXT_PAT = $null
            $script:Requests.Clear()

            Assert-AzDevOpsAuthOrAbort -CommandName 'az-Sync-AzDevOpsCache' | Should -BeFalse
            Assert-AzDevOpsAuthOrAbort -CommandName 'az-New-AzDevOpsUserStory' -SkipLiveProbe | Should -BeFalse

            (Get-TestHostText) | Should -Match 'az-Sync-AzDevOpsCache aborted - no REST token is set'
            $script:Requests.Count | Should -Be 0
        }

        It 'skips the smoke query while the auth memo is fresh' {
            Assert-AzDevOpsAuthOrAbort -CommandName 'az-Sync-AzDevOpsCache' | Should -BeTrue

            $script:Requests.Clear()

            Assert-AzDevOpsAuthOrAbort -CommandName 'az-Sync-AzDevOpsCache' | Should -BeTrue

            $script:Requests.Count | Should -Be 0
        }

        It 'aborts a read command when the token is rejected' {
            Set-TestQueryRejected

            Assert-AzDevOpsAuthOrAbort -CommandName 'az-Sync-AzDevOpsCache' | Should -BeFalse

            (Get-TestHostText) | Should -Match 'az-Sync-AzDevOpsCache aborted - az-Test-AzDevOpsAuth returned false'
        }
    }

    Context 'az-Set-AzDevOpsDefaults' {

        It 'reports the token-mode organization and project instead of az defaults' {
            $result = az-Set-AzDevOpsDefaults

            $text = Get-TestHostText

            $result.Ok | Should -BeTrue
            $text | Should -Match 'organization = https://dev.azure.com/contoso'
            $text | Should -Match 'project = Project ABC'
            $text | Should -Not -Match 'az devops configure'
        }
    }

    Context 'az-Use-AzDevOpsProject' {

        BeforeEach {
            $global:AzDevOpsProjectMap = @{
                'Other' = @{
                    Org     = 'https://dev.azure.com/fabrikam'
                    Project = 'Other Project'
                }
            }

            Mock Set-AzDevOpsConfiguredDefaults {
                throw 'az devops configure must not run in REST mode'
            }
        }

        It 'switches the env vars with no az warning in REST mode' {
            az-Use-AzDevOpsProject -Name 'Other'

            $env:AZ_DEVOPS_ORG | Should -Be 'https://dev.azure.com/fabrikam'
            $env:AZ_PROJECT | Should -Be 'Other Project'

            $text = Get-TestHostText

            $text | Should -Match "Switched to Azure DevOps project 'Other'"
            $text | Should -Not -Match 'az CLI not on PATH'
            $text | Should -Not -Match 'az devops configure'
        }

        It 'still warns about a missing az in CLI mode' {
            $env:AZ_DEVOPS_TRANSPORT = $null

            Mock Get-Command {
                $null
            } -ParameterFilter { $Name -eq 'az' }

            az-Use-AzDevOpsProject -Name 'Other'

            (Get-TestHostText) | Should -Match "az CLI not on PATH - 'az devops configure' skipped"
        }
    }
}
