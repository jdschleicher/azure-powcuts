# ============================================================================
# REST read paths (issue #5)
# ============================================================================
# The read wrappers in azdevops_db.ps1 must return, in REST mode, the same
# envelope and JSON shape `az` gives them in CLI mode. Invoke-WebRequest is
# mocked throughout - no test touches the network.
#
# Run ad hoc:
#   Invoke-Pester -Output Detailed <path-to-this-file>

Describe 'Azure DevOps REST read paths' {

    BeforeAll {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        $cliDir   = Join-Path $repoRoot 'powcuts_by_cli'

        . (Join-Path $cliDir 'pow_common.ps1')
        . (Join-Path $cliDir 'azdevops_db.ps1')
        . (Join-Path $cliDir 'azdevops_auth.ps1')

        $script:TestToken   = 'pat-secret-value-1234567890'
        $script:TestOrg     = 'https://dev.azure.com/contoso'
        $script:TestProject = 'Project ABC'

        $script:SavedEnv = @{
            AZ_DEVOPS_TRANSPORT  = $env:AZ_DEVOPS_TRANSPORT
            AZURE_DEVOPS_EXT_PAT = $env:AZURE_DEVOPS_EXT_PAT
            AZ_DEVOPS_ORG        = $env:AZ_DEVOPS_ORG
            AZ_PROJECT           = $env:AZ_PROJECT
            BASHCUTS_NO_SPINNER  = $env:BASHCUTS_NO_SPINNER
        }

        function New-TestResponse {
            param(
                [int] $StatusCode = 200,
                [string] $Content = '{}'
            )

            $response = [PSCustomObject]@{
                StatusCode = $StatusCode
                Content    = $Content
                Headers    = @{ 'Content-Type' = 'application/json; charset=utf-8' }
            }
            return $response
        }

        function Add-TestRequest {
            param($Uri, $Method, $Body)

            $script:Requests.Add([PSCustomObject]@{ Uri = $Uri.OriginalString; Method = "$Method"; Body = $Body })
        }

        function Get-TestRequestBodyText {
            param($Request)

            $text = [System.Text.Encoding]::UTF8.GetString($Request.Body)
            return $text
        }

        function New-TestWorkItemJson {
            param([int] $Id)

            $json = '{"id":' + $Id + ',"rev":3,"fields":{"System.Id":' + $Id + ',"System.Title":"Item ' + $Id + '","System.AssignedTo":{"displayName":"Ada","uniqueName":"ada@contoso.com"}},"url":"https://dev.azure.com/contoso/_apis/wit/workItems/' + $Id + '"}'
            return $json
        }

        # Answers the WIQL call with $Ids and each batch call with one work
        # item per requested id; records every request in $script:Requests.
        function Set-TestQueryMock {
            param(
                [int[]] $Ids,
                [string] $Columns = '[{"referenceName":"System.Id"},{"referenceName":"System.Title"},{"referenceName":"System.AssignedTo"}]'
            )

            $refs = $Ids | ForEach-Object { '{"id":' + $_ + ',"url":"u"}' }

            $script:WiqlResponse = '{"queryType":"flat","columns":' + $Columns + ',"workItems":[' + ($refs -join ',') + ']}'

            Mock Invoke-WebRequest {
                Add-TestRequest -Uri $Uri -Method $Method -Body $Body

                if ("$Uri" -like '*/_apis/wit/wiql*') {
                    return New-TestResponse -Content $script:WiqlResponse
                }

                $requested = (Get-TestRequestBodyText -Request @{ Body = $Body } | ConvertFrom-Json).ids
                $items     = $requested | ForEach-Object { New-TestWorkItemJson -Id $_ }
                $content   = '{"count":' + @($requested).Count + ',"value":[' + ($items -join ',') + ']}'

                return New-TestResponse -Content $content
            }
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

        $script:Requests  = New-Object System.Collections.Generic.List[object]
        $script:HostLines = New-Object System.Collections.Generic.List[string]

        Mock Write-Host {
            $script:HostLines.Add("$Object")
        }

        Mock Invoke-AzDevOpsAzJson {
            throw 'az must not be called in REST mode'
        }

        Mock Invoke-WebRequest {
            Add-TestRequest -Uri $Uri -Method $Method -Body $Body
            New-TestResponse
        }
    }

    Context 'Invoke-AzDevOpsBoardsQuery' {

        It 'posts the WIQL to the project and returns the rows as the array az prints' {
            Set-TestQueryMock -Ids 11, 12

            $wiql   = 'Select [System.Id], [System.Title], [System.AssignedTo] From WorkItems Where [System.AssignedTo] = @Me'
            $result = Invoke-AzDevOpsBoardsQuery -Wiql $wiql

            $result.ExitCode | Should -Be 0
            $result.Error | Should -BeNullOrEmpty

            $rows = @($result.Json | ConvertFrom-Json)
            $rows.Count | Should -Be 2
            $rows[0].id | Should -Be 11
            $rows[0].fields.'System.Id' | Should -Be 11
            $rows[1].fields.'System.Title' | Should -Be 'Item 12'
            $rows[1].fields.'System.AssignedTo'.uniqueName | Should -Be 'ada@contoso.com'

            $script:Requests[0].Method | Should -Be 'POST'
            $script:Requests[0].Uri | Should -Be 'https://dev.azure.com/contoso/Project%20ABC/_apis/wit/wiql?api-version=7.1'
            (Get-TestRequestBodyText -Request $script:Requests[0] | ConvertFrom-Json).query | Should -Be $wiql
        }

        It 'asks the batch endpoint for the SELECT columns' {
            Set-TestQueryMock -Ids 11

            $null = Invoke-AzDevOpsBoardsQuery -Wiql 'Select [System.Id] From WorkItems'

            $script:Requests[1].Uri | Should -Be 'https://dev.azure.com/contoso/_apis/wit/workitemsbatch?api-version=7.1'

            $batch = Get-TestRequestBodyText -Request $script:Requests[1] | ConvertFrom-Json
            @($batch.ids) | Should -Be @(11)
            @($batch.fields) | Should -Be @('System.Id', 'System.Title', 'System.AssignedTo')
            $batch.errorPolicy | Should -Be 'Omit'
        }

        It 'keeps a single row as a one-element JSON array' {
            Set-TestQueryMock -Ids 11

            $result = Invoke-AzDevOpsBoardsQuery -Wiql 'Select [System.Id] From WorkItems'

            $result.Json.TrimStart() | Should -Match '^\['
            @($result.Json | ConvertFrom-Json).Count | Should -Be 1
        }

        It 'returns an empty array and skips the batch call when nothing matches' {
            Set-TestQueryMock -Ids @()

            $result = Invoke-AzDevOpsBoardsQuery -Wiql 'Select [System.Id] From WorkItems'

            $result.ExitCode | Should -Be 0
            $result.Json | Should -Be '[]'
            $script:Requests.Count | Should -Be 1
        }

        It 'fetches <Count> ids in <Batches> batches of at most 200, in query order' -ForEach @(
            @{ Count = 200; Batches = 1 }
            @{ Count = 201; Batches = 2 }
            @{ Count = 450; Batches = 3 }
        ) {
            $ids = 1..$Count
            Set-TestQueryMock -Ids $ids

            $result = Invoke-AzDevOpsBoardsQuery -Wiql 'Select [System.Id] From WorkItems'

            $batchRequests = @($script:Requests | Where-Object { $_.Uri -like '*workitemsbatch*' })
            $batchRequests.Count | Should -Be $Batches

            foreach ($request in $batchRequests) {
                $sent = (Get-TestRequestBodyText -Request $request | ConvertFrom-Json).ids
                @($sent).Count | Should -BeLessOrEqual 200
            }

            $rows = @($result.Json | ConvertFrom-Json)
            $rows.Count | Should -Be $Count
            $rows[0].id | Should -Be 1
            $rows[-1].id | Should -Be $Count
        }

        It 'drops an id the batch endpoint omitted' {
            Mock Invoke-WebRequest {
                if ("$Uri" -like '*/_apis/wit/wiql*') {
                    return New-TestResponse -Content '{"columns":[{"referenceName":"System.Id"}],"workItems":[{"id":1},{"id":2}]}'
                }

                return New-TestResponse -Content '{"count":2,"value":[{"id":1,"fields":{"System.Id":1}},null]}'
            }

            $result = Invoke-AzDevOpsBoardsQuery -Wiql 'Select [System.Id] From WorkItems'

            $rows = @($result.Json | ConvertFrom-Json)
            $rows.Count | Should -Be 1
            $rows[0].id | Should -Be 1
        }

        It 'fetches the link targets of a WorkItemLinks query once each' {
            Mock Invoke-WebRequest {
                Add-TestRequest -Uri $Uri -Method $Method -Body $Body

                if ("$Uri" -like '*/_apis/wit/wiql*') {
                    return New-TestResponse -Content '{"queryType":"tree","columns":[{"referenceName":"System.Id"}],"workItemRelations":[{"target":{"id":5}},{"source":{"id":5},"target":{"id":6}},{"source":{"id":5},"target":{"id":6}}]}'
                }

                return New-TestResponse -Content '{"count":2,"value":[{"id":5},{"id":6}]}'
            }

            $null = Invoke-AzDevOpsBoardsQuery -Wiql 'Select [System.Id] From WorkItemLinks'

            $sent = (Get-TestRequestBodyText -Request $script:Requests[1] | ConvertFrom-Json).ids
            @($sent) | Should -Be @(5, 6)
        }

        It 'returns the failure envelope when the WIQL call fails' {
            Mock Invoke-WebRequest {
                New-TestResponse -StatusCode 400 -Content '{"message":"TF51005: The query references a field that does not exist."}'
            }

            $result = Invoke-AzDevOpsBoardsQuery -Wiql 'Select [Nope] From WorkItems'

            $result.ExitCode | Should -Not -Be 0
            $result.Json | Should -BeNullOrEmpty
            $result.Error | Should -Match 'TF51005'
        }

        It 'fails the whole query when one batch fails' {
            $script:BatchCalls = 0

            Mock Invoke-WebRequest {
                if ("$Uri" -like '*/_apis/wit/wiql*') {
                    $refs = 1..250 | ForEach-Object { '{"id":' + $_ + '}' }
                    return New-TestResponse -Content ('{"columns":[],"workItems":[' + ($refs -join ',') + ']}')
                }

                $script:BatchCalls++
                if ($script:BatchCalls -eq 2) {
                    return New-TestResponse -StatusCode 500 -Content '{"message":"boom"}'
                }

                return New-TestResponse -Content '{"count":1,"value":[{"id":1}]}'
            }

            $result = Invoke-AzDevOpsBoardsQuery -Wiql 'Select [System.Id] From WorkItems'

            $result.ExitCode | Should -Not -Be 0
            $result.Json | Should -BeNullOrEmpty
        }

        It 'fails cleanly when the WIQL response is not JSON' {
            Mock Invoke-WebRequest {
                New-TestResponse -Content 'not json'
            }

            $result = Invoke-AzDevOpsBoardsQuery -Wiql 'Select [System.Id] From WorkItems'

            $result.ExitCode | Should -Not -Be 0
        }
    }

    Context 'Get-AzDevOpsWorkItem' {

        It 'expands the whole item when no fields are named' {
            $null = Get-AzDevOpsWorkItem -Id 42

            $script:Requests[0].Method | Should -Be 'GET'
            $script:Requests[0].Uri | Should -Be 'https://dev.azure.com/contoso/_apis/wit/workitems/42?$expand=all&api-version=7.1'
        }

        It 'narrows to the named fields' {
            $null = Get-AzDevOpsWorkItem -Id 42 -Fields 'System.IterationPath', 'System.State'

            $script:Requests[0].Uri | Should -Be 'https://dev.azure.com/contoso/_apis/wit/workitems/42?fields=System.IterationPath,System.State&api-version=7.1'
        }

        It 'passes the item body through untouched' {
            $script:PassBody = '{"id":42,"fields":{"System.IterationPath":"Project ABC\\Sprint 1"}}'
            Mock Invoke-WebRequest {
                New-TestResponse -Content $script:PassBody
            }

            $result = Get-AzDevOpsWorkItem -Id 42 -Fields 'System.IterationPath'

            $result.Json | Should -Be $script:PassBody
        }
    }

    Context 'Get-AzDevOpsWorkItemTypeDefinition' {

        It 'reads the escaped type from the project' {
            $null = Get-AzDevOpsWorkItemTypeDefinition -Type 'User Story'

            $script:Requests[0].Uri | Should -Be 'https://dev.azure.com/contoso/Project%20ABC/_apis/wit/workitemtypes/User%20Story?api-version=7.1'
        }
    }

    Context 'Get-AzDevOpsIdentity' {

        It 'searches the vssps host for a dev.azure.com organization' {
            $null = Get-AzDevOpsIdentity -Query 'ada@contoso.com'

            $script:Requests[0].Uri | Should -Be 'https://vssps.dev.azure.com/contoso/_apis/identities?searchFilter=General&filterValue=ada%40contoso.com&api-version=7.1-preview.1'
        }

        It 'maps a visualstudio.com organization to its vssps host' {
            $env:AZ_DEVOPS_ORG = 'https://contoso.visualstudio.com'

            $null = Get-AzDevOpsIdentity -Query 'Ada Lovelace'

            $script:Requests[0].Uri | Should -Be 'https://contoso.vssps.visualstudio.com/_apis/identities?searchFilter=General&filterValue=Ada%20Lovelace&api-version=7.1-preview.1'
        }

        It 'refuses "<Org>" without sending the token anywhere' -ForEach @(
            @{ Org = 'https://tfs.contoso.com/DefaultCollection' }
            @{ Org = 'https://dev.azure.com.evil.example/contoso' }
            @{ Org = 'https://evil.example/visualstudio.com' }
            @{ Org = 'https://a.b.visualstudio.com' }
        ) {
            $env:AZ_DEVOPS_ORG = $Org

            $result = Get-AzDevOpsIdentity -Query 'ada@contoso.com'

            $result.ExitCode | Should -Not -Be 0
            $result.Error | Should -Match 'Identity search over REST'
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'names the Identity scope when the token is rejected' {
            Mock Invoke-WebRequest {
                New-TestResponse -StatusCode 401 -Content '{"message":"denied"}'
            }

            $result = Get-AzDevOpsIdentity -Query 'ada'

            $result.Error | Should -Match 'Identity \(Read\)'
        }

        It 'keeps a query with URL characters inside the filter value' {
            $null = Get-AzDevOpsIdentity -Query 'a&b=c#d/../e'

            $script:Requests.Count | Should -Be 1
            $script:Requests[0].Uri | Should -Match 'filterValue=a%26b%3Dc%23d%2F\.\.%2Fe&api-version='
        }
    }

    Context 'Get-AzDevOpsTeamList' {

        It 'unwraps the team list to the bare array az prints' {
            Mock Invoke-WebRequest {
                Add-TestRequest -Uri $Uri -Method $Method -Body $Body
                New-TestResponse -Content '{"count":2,"value":[{"id":"t1","name":"Alpha","description":"a"},{"id":"t2","name":"Beta"}]}'
            }

            $result = Get-AzDevOpsTeamList

            $script:Requests[0].Uri | Should -Be 'https://dev.azure.com/contoso/_apis/projects/Project%20ABC/teams?$top=100&$skip=0&api-version=7.1'

            $teams = @($result.Json | ConvertFrom-Json)
            $teams.Count | Should -Be 2
            $teams[0].name | Should -Be 'Alpha'
            $teams[1].id | Should -Be 't2'
        }

        It 'keeps a single team as a one-element array' {
            Mock Invoke-WebRequest {
                New-TestResponse -Content '{"count":1,"value":[{"id":"t1","name":"Alpha"}]}'
            }

            $result = Get-AzDevOpsTeamList

            $result.Json.TrimStart() | Should -Match '^\['
        }

        It 'keeps paging until a short page, so a roster past 100 is not cut short' {
            Mock Invoke-WebRequest {
                Add-TestRequest -Uri $Uri -Method $Method -Body $Body

                $size = if ($Uri.OriginalString -like '*$skip=200*') {
                    30
                } else {
                    100
                }

                $teams = 1..$size | ForEach-Object { '{"id":"t","name":"Team"}' }
                New-TestResponse -Content ('{"count":' + $size + ',"value":[' + ($teams -join ',') + ']}')
            }

            $result = Get-AzDevOpsTeamList

            @($result.Json | ConvertFrom-Json).Count | Should -Be 230
            $script:Requests.Count | Should -Be 3
            $script:Requests[1].Uri | Should -Match '\$top=100&\$skip=100&'
        }

        It 'stops paging at the page cap when every page comes back full' {
            Mock Invoke-WebRequest {
                $teams = 1..100 | ForEach-Object { '{"id":"t"}' }
                New-TestResponse -Content ('{"count":100,"value":[' + ($teams -join ',') + ']}')
            }

            $null = Get-AzDevOpsTeamList

            Should -Invoke Invoke-WebRequest -Times 50 -Exactly
        }

        It 'fails when a 2xx body has no value array' {
            Mock Invoke-WebRequest {
                New-TestResponse -Content '{"unexpected":true}'
            }

            $result = Get-AzDevOpsTeamList

            $result.ExitCode | Should -Not -Be 0
        }

        It 'names the token scope the call needs when the token is rejected' {
            Mock Invoke-WebRequest {
                New-TestResponse -StatusCode 401 -Content '{"message":"denied"}'
            }

            $result = Get-AzDevOpsTeamList

            $result.Error | Should -Match 'Project and Team \(Read\)'
        }

        It 'refuses when no project is known' {
            $env:AZ_PROJECT = $null

            $result = Get-AzDevOpsTeamList

            $result.ExitCode | Should -Not -Be 0
            $result.Error | Should -Match 'No project'
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'passes a failure through' {
            Mock Invoke-WebRequest {
                New-TestResponse -StatusCode 404 -Content '{"message":"project not found"}'
            }

            $result = Get-AzDevOpsTeamList

            $result.ExitCode | Should -Not -Be 0
            $result.Error | Should -Match 'project not found'
        }
    }

    Context 'Get-AzDevOpsTeamMemberList' {

        It 'unwraps the members of the escaped team' {
            Mock Invoke-WebRequest {
                Add-TestRequest -Uri $Uri -Method $Method -Body $Body
                New-TestResponse -Content '{"count":1,"value":[{"identity":{"id":"guid-1","displayName":"Ada","uniqueName":"ada@contoso.com"},"isTeamAdmin":true}]}'
            }

            $result = Get-AzDevOpsTeamMemberList -Team 'Core Team/A'

            $script:Requests[0].Uri | Should -Be 'https://dev.azure.com/contoso/_apis/projects/Project%20ABC/teams/Core%20Team%2FA/members?$top=100&$skip=0&api-version=7.1'

            $members = @($result.Json | ConvertFrom-Json)
            $members.Count | Should -Be 1
            $members[0].identity.id | Should -Be 'guid-1'
            $members[0].isTeamAdmin | Should -BeTrue
        }
    }

    Context 'Get-AzDevOpsClassificationList' {

        It 'reads the <Kind> tree from <Group> at the asked depth' -ForEach @(
            @{ Kind = 'Iteration'; Group = 'Iterations' }
            @{ Kind = 'Area'; Group = 'Areas' }
        ) {
            $null = Get-AzDevOpsClassificationList -Kind $Kind -Depth 3

            $script:Requests[0].Uri | Should -Be "https://dev.azure.com/contoso/Project%20ABC/_apis/wit/classificationnodes/$Group`?`$depth=3&api-version=7.1"
        }

        It 'returns the root node object untouched' {
            $script:PassBody = '{"id":1,"name":"Project ABC","hasChildren":true,"children":[{"id":2,"name":"Sprint 1","path":"\\Project ABC\\Iteration\\Sprint 1"}]}'
            Mock Invoke-WebRequest {
                New-TestResponse -Content $script:PassBody
            }

            $result = Get-AzDevOpsClassificationList -Kind 'Iteration'

            $result.Json | Should -Be $script:PassBody
        }

        It 'lets -Organization and -Project override the session scope' {
            $null = Get-AzDevOpsClassificationList -Kind 'Area' -Organization 'https://dev.azure.com/fabrikam' -Project 'Other'

            $script:Requests[0].Uri | Should -Be 'https://dev.azure.com/fabrikam/Other/_apis/wit/classificationnodes/Areas?$depth=5&api-version=7.1'
        }

        It 'refuses a plain-http -Organization override' {
            $result = Get-AzDevOpsClassificationList -Kind 'Area' -Organization 'http://dev.azure.com/fabrikam' -Project 'Other'

            $result.ExitCode | Should -Not -Be 0
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }
    }

    Context 'Get-AzDevOpsConfiguredDefaults' {

        It 'blanks an organization URL that carries credentials' {
            $env:AZ_DEVOPS_ORG = 'https://user:hunter2@dev.azure.com/contoso'

            $defaults = Get-AzDevOpsConfiguredDefaults

            $defaults.Org | Should -BeNullOrEmpty
            $defaults.Project | Should -Be $script:TestProject
        }

        It 'returns the REST scope without calling az' {
            $global:AzDevOpsCachedConfiguredDefaults = [PSCustomObject]@{ Org = 'https://stale'; Project = 'Stale' }

            try {
                $defaults = Get-AzDevOpsConfiguredDefaults

                $defaults.Org | Should -Be $script:TestOrg
                $defaults.Project | Should -Be $script:TestProject
            } finally {
                $global:AzDevOpsCachedConfiguredDefaults = $null
            }
        }
    }

    Context 'dot segments cannot move a call out of the organization' {

        It 'refuses project "<Name>" in a placeholder path' -ForEach @(
            @{ Name = '..' }
            @{ Name = '.' }
        ) {
            $env:AZ_PROJECT = $Name

            $result = Get-AzDevOpsTeamList

            $result.ExitCode | Should -Not -Be 0
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'refuses project "<Name>" as the project segment' -ForEach @(
            @{ Name = '..' }
            @{ Name = '.' }
        ) {
            $env:AZ_PROJECT = $Name

            $result = Get-AzDevOpsWorkItemTypeDefinition -Type 'Bug'

            $result.ExitCode | Should -Not -Be 0
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'refuses a -Project override of ".."' {
            $result = Get-AzDevOpsClassificationList -Kind 'Area' -Organization 'https://dev.azure.com/fabrikam' -Project '..'

            $result.ExitCode | Should -Not -Be 0
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'refuses a team or type named "<Name>"' -ForEach @(
            @{ Name = '..' }
            @{ Name = '.' }
        ) {
            $teamResult = Get-AzDevOpsTeamMemberList -Team $Name
            $typeResult = Get-AzDevOpsWorkItemTypeDefinition -Type $Name

            $teamResult.ExitCode | Should -Not -Be 0
            $typeResult.ExitCode | Should -Not -Be 0
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }
    }

    Context 'the token stays out of everything a read returns or prints' {

        It 'is absent from the envelopes and the echo lines' {
            Set-TestQueryMock -Ids 1, 2

            $results = @(
                Invoke-AzDevOpsBoardsQuery -Wiql 'Select [System.Id] From WorkItems'
                Get-AzDevOpsWorkItem -Id 1
                Get-AzDevOpsTeamList
                Get-AzDevOpsIdentity -Query 'ada'
                Get-AzDevOpsClassificationList -Kind 'Area'
            )

            $encoded = [Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes(":$($script:TestToken)"))
            $visible = ($results | ForEach-Object { "$($_.Json)`n$($_.Error)" }) + $script:HostLines

            foreach ($text in $visible) {
                $text | Should -Not -Match ([regex]::Escape($script:TestToken))
                $text | Should -Not -Match ([regex]::Escape($encoded))
            }
        }
    }

    Context 'the auth gate' {

        BeforeEach {
            Clear-AzDevOpsAuthMemo
        }

        It 'passes in REST mode with a token and no az on PATH' {
            Mock Test-AzDevOpsCliPresent {
                $false
            }
            Set-TestQueryMock -Ids 1

            az-Test-AzDevOpsAuth | Should -BeTrue
        }

        It 'fails without a token and makes no request' {
            $env:AZURE_DEVOPS_EXT_PAT = $null

            az-Test-AzDevOpsAuth | Should -BeFalse
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'names the REST variables, not az-Connect-AzDevOps, when it aborts' {
            $env:AZURE_DEVOPS_EXT_PAT = $null

            Assert-AzDevOpsAuthOrAbort -CommandName 'az-Sync-AzDevOpsCache' | Should -BeFalse

            $printed = $script:HostLines -join "`n"
            $printed | Should -Match 'AZURE_DEVOPS_EXT_PAT'
            $printed | Should -Not -Match 'az-Connect-AzDevOps'
        }

        It 'opens the write gate on a token alone, with no az and no request' {
            Mock Test-AzDevOpsCliPresent {
                $false
            }

            Assert-AzDevOpsAuthOrAbort -CommandName 'az-New-AzDevOpsUserStory' -SkipLiveProbe | Should -BeTrue
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'keeps the write gate shut with no token and names the variable' {
            $env:AZURE_DEVOPS_EXT_PAT = $null

            Assert-AzDevOpsAuthOrAbort -CommandName 'az-New-AzDevOpsUserStory' -SkipLiveProbe | Should -BeFalse

            $printed = $script:HostLines -join "`n"
            $printed | Should -Match 'no REST token is set'
            $printed | Should -Match 'AZURE_DEVOPS_EXT_PAT'
        }
    }

    Context 'CLI mode is unchanged' {

        BeforeEach {
            $env:AZ_DEVOPS_TRANSPORT = $null
            $script:AzArgLists = New-Object System.Collections.Generic.List[object]

            Mock Invoke-AzDevOpsAzJson {
                $script:AzArgLists.Add($ArgList)
                New-AzDevOpsResultEnvelope -Json '[]' -ErrorText '' -ExitCode 0
            }

            Mock Get-AzDevOpsConfiguredDefaults {
                [PSCustomObject]@{ Org = $script:TestOrg; Project = $script:TestProject }
            }
        }

        It 'sends <Name> through az and makes no REST call' -ForEach @(
            @{ Name = 'the WIQL query';      Call = { Invoke-AzDevOpsBoardsQuery -Wiql 'Select [System.Id] From WorkItems' }; Expected = 'boards query --wiql Select [System.Id] From WorkItems' }
            @{ Name = 'work-item show';      Call = { Get-AzDevOpsWorkItem -Id 7 -Fields 'System.State' };                 Expected = 'boards work-item show --id 7 --fields System.State' }
            @{ Name = 'the type definition'; Call = { Get-AzDevOpsWorkItemTypeDefinition -Type 'Bug' };                    Expected = 'devops invoke --area wit --resource workitemtypes --route-parameters project=Project ABC type=Bug --api-version 7.1' }
            @{ Name = 'identity search';     Call = { Get-AzDevOpsIdentity -Query 'ada' };                                 Expected = 'devops invoke --area ims --resource Identities --query-parameters searchFilter=General filterValue=ada --api-version 7.1-preview.1' }
            @{ Name = 'team list';           Call = { Get-AzDevOpsTeamList };                                              Expected = 'devops team list --project Project ABC' }
            @{ Name = 'team members';        Call = { Get-AzDevOpsTeamMemberList -Team 'Core' };                           Expected = 'devops team list-member --team Core --project Project ABC' }
            @{ Name = 'classification';      Call = { Get-AzDevOpsClassificationList -Kind 'Iteration' };                  Expected = 'boards iteration project list --depth 5' }
        ) {
            $null = & $Call

            $script:AzArgLists.Count | Should -Be 1
            ($script:AzArgLists[0] -join ' ') | Should -Be $Expected
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'still requires the az CLI for the auth gate' {
            Mock Test-AzDevOpsCliPresent {
                $false
            }

            az-Test-AzDevOpsAuth | Should -BeFalse
        }
    }
}
