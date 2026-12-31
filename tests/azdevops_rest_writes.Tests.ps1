# ============================================================================
# REST write paths (issue #6)
# ============================================================================
# The write wrappers in azdevops_db.ps1 must send, in REST mode, a JSON Patch
# request that sets what the matching `az` command sets, and hand back the same
# envelope. Invoke-WebRequest is mocked throughout - no test touches the
# network and nothing is written to Azure DevOps.
#
# Run ad hoc:
#   Invoke-Pester -Output Detailed <path-to-this-file>

Describe 'Azure DevOps REST write paths' {

    BeforeAll {
        $repoRoot = Split-Path -Parent $PSScriptRoot
        $cliDir   = Join-Path $repoRoot 'powcuts_by_cli'

        . (Join-Path $cliDir 'pow_common.ps1')
        . (Join-Path $cliDir 'azdevops_db.ps1')
        . (Join-Path $cliDir 'azdevops_auth.ps1')

        $script:TestToken        = 'pat-secret-value-1234567890'
        $script:TestOrg          = 'https://dev.azure.com/contoso'
        $script:TestProject      = 'Project ABC'
        $script:PatchContentType = 'application/json-patch+json'
        $script:WorkItemJson     = '{"id":101,"rev":1,"fields":{"System.Title":"Fix login","System.State":"New"},"url":"https://dev.azure.com/contoso/_apis/wit/workItems/101"}'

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
                [string] $Content = $script:WorkItemJson
            )

            $response = [PSCustomObject]@{
                StatusCode = $StatusCode
                Content    = $Content
                Headers    = @{ 'Content-Type' = 'application/json; charset=utf-8' }
            }
            return $response
        }

        function Get-TestRequestText {
            # The body of the Nth recorded request, as sent.
            param([int] $Index = 0)

            $text = [System.Text.Encoding]::UTF8.GetString($script:Requests[$Index].Body)
            return $text
        }

        function Get-TestPatch {
            # The JSON Patch document of the Nth recorded request, parsed.
            param([int] $Index = 0)

            $text  = Get-TestRequestText -Index $Index
            $patch = @($text | ConvertFrom-Json)
            return $patch
        }

        function Get-TestPatchValue {
            # The value the patch sets at $Path, or $null when it has no such operation.
            param(
                [Parameter(Mandatory)] [object[]] $Patch,
                [Parameter(Mandatory)] [string] $Path
            )

            $operation = $Patch | Where-Object { $_.path -eq $Path } | Select-Object -First 1
            if ($null -eq $operation) {
                return $null
            }

            return $operation.value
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
            $script:Requests.Add([PSCustomObject]@{ Uri = $Uri.OriginalString; Method = "$Method"; Body = $Body; ContentType = "$ContentType" })
            New-TestResponse
        }
    }

    Context 'New-AzDevOpsWorkItem' {

        It 'posts a JSON Patch to the escaped type in the project' {
            $null = New-AzDevOpsWorkItem -Type 'User Story' -Title 'Fix login'

            $script:Requests.Count | Should -Be 1
            $script:Requests[0].Method | Should -Be 'POST'
            $script:Requests[0].Uri | Should -Be 'https://dev.azure.com/contoso/Project%20ABC/_apis/wit/workitems/$User%20Story?api-version=7.1'
            $script:Requests[0].ContentType | Should -Be $script:PatchContentType
        }

        It 'maps the named parameters to their System fields' {
            $null = New-AzDevOpsWorkItem -Type 'Task' -Title 'Fix login' -Description '<div class="x">a &amp; b</div>' -AssignedTo 'ada@contoso.com' -Area 'Project ABC\Team' -Iteration 'Project ABC\Sprint 1'

            $patch = Get-TestPatch

            $patch.Count | Should -Be 5
            ($patch | ForEach-Object { $_.op } | Sort-Object -Unique) | Should -Be 'add'
            Get-TestPatchValue -Patch $patch -Path '/fields/System.Title' | Should -Be 'Fix login'
            Get-TestPatchValue -Patch $patch -Path '/fields/System.Description' | Should -Be '<div class="x">a &amp; b</div>'
            Get-TestPatchValue -Patch $patch -Path '/fields/System.AssignedTo' | Should -Be 'ada@contoso.com'
            Get-TestPatchValue -Patch $patch -Path '/fields/System.AreaPath' | Should -Be 'Project ABC\Team'
            Get-TestPatchValue -Patch $patch -Path '/fields/System.IterationPath' | Should -Be 'Project ABC\Sprint 1'
        }

        It 'leaves out the optional fields that were not given' {
            $null = New-AzDevOpsWorkItem -Type 'Task' -Title 'Only a title'

            $patch = Get-TestPatch

            $patch.Count | Should -Be 1
            $patch[0].path | Should -Be '/fields/System.Title'
        }

        It 'adds each -Fields token, splitting on the first = only' {
            $fields = @(
                'Microsoft.VSTS.Common.Priority=2'
                'System.Tags=alpha; beta'
                'Custom.Formula=a=b=c'
                'Custom.Blank='
            )

            $null = New-AzDevOpsWorkItem -Type 'Task' -Title 'T' -Fields $fields

            $patch = Get-TestPatch

            Get-TestPatchValue -Patch $patch -Path '/fields/Microsoft.VSTS.Common.Priority' | Should -Be '2'
            Get-TestPatchValue -Patch $patch -Path '/fields/System.Tags' | Should -Be 'alpha; beta'
            Get-TestPatchValue -Patch $patch -Path '/fields/Custom.Formula' | Should -Be 'a=b=c'
            Get-TestPatchValue -Patch $patch -Path '/fields/Custom.Blank' | Should -Be ''
        }

        It 'sends non-ASCII and multi-line text intact' {
            $title = "Caf$([char]0x00E9) $([char]0x65E5)$([char]0x672C)"
            $body  = "line one`nline two"

            $null = New-AzDevOpsWorkItem -Type 'Task' -Title $title -Description $body

            $patch = Get-TestPatch

            Get-TestPatchValue -Patch $patch -Path '/fields/System.Title' | Should -Be $title
            Get-TestPatchValue -Patch $patch -Path '/fields/System.Description' | Should -Be $body
        }

        It 'creates in the -Project override' {
            $null = New-AzDevOpsWorkItem -Type 'Task' -Title 'T' -Project 'Other Project'

            $script:Requests[0].Uri | Should -Be 'https://dev.azure.com/contoso/Other%20Project/_apis/wit/workitems/$Task?api-version=7.1'
        }

        It 'returns the created work item untouched' {
            $result = New-AzDevOpsWorkItem -Type 'Task' -Title 'Fix login'

            $result.ExitCode | Should -Be 0
            $result.Json | Should -Be $script:WorkItemJson
            ($result.Json | ConvertFrom-Json).id | Should -Be 101
        }

        It 'throws on a malformed field token before sending anything' {
            { New-AzDevOpsWorkItem -Type 'Task' -Title 'T' -Fields '--open' } | Should -Throw

            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'reports the server message when the create is rejected' {
            Mock Invoke-WebRequest {
                New-TestResponse -StatusCode 400 -Content '{"message":"TF401320: Rule Error for field Team. Error code: Required, InvalidEmpty."}'
            }

            $result = New-AzDevOpsWorkItem -Type 'User Story' -Title 'T'

            $result.ExitCode | Should -Not -Be 0
            $result.Json | Should -BeNullOrEmpty
            $result.Error | Should -Match 'TF401320: Rule Error for field Team'
        }

        It 'names the write scope when the token is rejected' {
            Mock Invoke-WebRequest {
                New-TestResponse -StatusCode 401 -Content '{"message":"denied"}'
            }

            $result = New-AzDevOpsWorkItem -Type 'Task' -Title 'T'

            $result.Error | Should -Match 'Work Items \(Read & write\)'
        }

        It 'makes no request without a token' {
            $env:AZURE_DEVOPS_EXT_PAT = $null

            $result = New-AzDevOpsWorkItem -Type 'Task' -Title 'T'

            $result.ExitCode | Should -Not -Be 0
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }
    }

    Context 'Set-AzDevOpsWorkItemField' {

        It 'patches the fields onto the item' {
            $result = Set-AzDevOpsWorkItemField -Id 42 -Fields 'System.State=Closed', 'System.Description=<p>done</p>'

            $script:Requests[0].Method | Should -Be 'PATCH'
            $script:Requests[0].Uri | Should -Be 'https://dev.azure.com/contoso/_apis/wit/workitems/42?api-version=7.1'
            $script:Requests[0].ContentType | Should -Be $script:PatchContentType

            $patch = Get-TestPatch

            $patch.Count | Should -Be 2
            Get-TestPatchValue -Patch $patch -Path '/fields/System.State' | Should -Be 'Closed'
            Get-TestPatchValue -Patch $patch -Path '/fields/System.Description' | Should -Be '<p>done</p>'

            $result.Json | Should -Be $script:WorkItemJson
        }

        It 'sends a single field as a one-element patch array' {
            $null = Set-AzDevOpsWorkItemField -Id 42 -Fields 'System.State=Closed'

            $text = Get-TestRequestText

            $text.TrimStart() | Should -Match '^\['
        }
    }

    Context 'Add-AzDevOpsDiscussionComment' {

        It 'adds the body to System.History' {
            $body = '<div><a href="#" data-vss-mention="version:2.0,guid-1">@Ada</a> shipped it</div>'

            $result = Add-AzDevOpsDiscussionComment -Id 42 -Body $body

            $script:Requests[0].Method | Should -Be 'PATCH'
            $script:Requests[0].Uri | Should -Be 'https://dev.azure.com/contoso/_apis/wit/workitems/42?api-version=7.1'

            $patch = Get-TestPatch

            $patch.Count | Should -Be 1
            $patch[0].op | Should -Be 'add'
            $patch[0].path | Should -Be '/fields/System.History'
            $patch[0].value | Should -Be $body

            $result.ExitCode | Should -Be 0
        }
    }

    Context 'Add-AzDevOpsWorkItemRelation' {

        It 'links <RelationType> as <RefName>' -ForEach @(
            @{ RelationType = 'parent';      RefName = 'System.LinkTypes.Hierarchy-Reverse' }
            @{ RelationType = 'Parent';      RefName = 'System.LinkTypes.Hierarchy-Reverse' }
            @{ RelationType = 'child';       RefName = 'System.LinkTypes.Hierarchy-Forward' }
            @{ RelationType = 'related';     RefName = 'System.LinkTypes.Related' }
            @{ RelationType = 'successor';   RefName = 'System.LinkTypes.Dependency-Forward' }
            @{ RelationType = 'predecessor'; RefName = 'System.LinkTypes.Dependency-Reverse' }
            @{ RelationType = 'duplicate of'; RefName = 'System.LinkTypes.Duplicate-Reverse' }
            @{ RelationType = 'Tested By';   RefName = 'Microsoft.VSTS.Common.TestedBy-Forward' }
            @{ RelationType = 'Microsoft.VSTS.Common.Affects-Forward'; RefName = 'Microsoft.VSTS.Common.Affects-Forward' }
        ) {
            $null = Add-AzDevOpsWorkItemRelation -Id 101 -TargetId 7 -RelationType $RelationType

            $script:Requests[0].Method | Should -Be 'PATCH'
            $script:Requests[0].Uri | Should -Be 'https://dev.azure.com/contoso/_apis/wit/workitems/101?api-version=7.1'

            $patch = Get-TestPatch

            $patch.Count | Should -Be 1
            $patch[0].op | Should -Be 'add'
            $patch[0].path | Should -Be '/relations/-'
            $patch[0].value.rel | Should -Be $RefName
            $patch[0].value.url | Should -Be 'https://dev.azure.com/contoso/_apis/wit/workitems/7'
        }

        It 'refuses an unknown relation name without sending anything' {
            $result = Add-AzDevOpsWorkItemRelation -Id 101 -TargetId 7 -RelationType 'cousin'

            $result.ExitCode | Should -Not -Be 0
            $result.Error | Should -Match "Unknown relation type 'cousin'"
            $result.Error | Should -Match 'duplicate of'
            $result.Error | Should -Match 'reference name'
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'reports the server message when the link is rejected' {
            Mock Invoke-WebRequest {
                New-TestResponse -StatusCode 400 -Content '{"message":"TF201036: You cannot add a Child link between work items 7 and 101 because a work item can have only one Parent link."}'
            }

            $result = Add-AzDevOpsWorkItemRelation -Id 101 -TargetId 7 -RelationType 'parent'

            $result.ExitCode | Should -Not -Be 0
            $result.Error | Should -Match 'only one Parent link'
        }
    }

    Context 'the token stays out of everything a write returns or prints' {

        It 'is absent from the envelopes and the echo lines' {
            $results = @(
                New-AzDevOpsWorkItem -Type 'Task' -Title 'T' -Description 'd'
                Set-AzDevOpsWorkItemField -Id 1 -Fields 'System.State=Closed'
                Add-AzDevOpsDiscussionComment -Id 1 -Body 'hello'
                Add-AzDevOpsWorkItemRelation -Id 1 -TargetId 2 -RelationType 'parent'
            )

            $encoded = [Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes(":$($script:TestToken)"))
            $visible = ($results | ForEach-Object { "$($_.Json)`n$($_.Error)" }) + $script:HostLines

            foreach ($text in $visible) {
                $text | Should -Not -Match ([regex]::Escape($script:TestToken))
                $text | Should -Not -Match ([regex]::Escape($encoded))
            }
        }
    }

    Context 'CLI mode is unchanged' {

        BeforeEach {
            $env:AZ_DEVOPS_TRANSPORT = $null
            $script:AzArgLists = New-Object System.Collections.Generic.List[object]

            Mock Invoke-AzDevOpsAzJson {
                $script:AzArgLists.Add($ArgList)
                New-AzDevOpsResultEnvelope -Json '{}' -ErrorText '' -ExitCode 0
            }
        }

        It 'sends <Name> through az and makes no REST call' -ForEach @(
            @{ Name = 'create';       Call = { New-AzDevOpsWorkItem -Type 'Task' -Title 'T' -AssignedTo 'ada@contoso.com' -Area 'A' -Iteration 'I' -Fields 'Microsoft.VSTS.Common.Priority=2' }; Expected = 'boards work-item create --type Task --title T --assigned-to ada@contoso.com --area A --iteration I --fields Microsoft.VSTS.Common.Priority=2' }
            @{ Name = 'field update'; Call = { Set-AzDevOpsWorkItemField -Id 9 -Fields 'System.State=Closed' };                Expected = 'boards work-item update --id 9 --fields System.State=Closed' }
            @{ Name = 'discussion';   Call = { Add-AzDevOpsDiscussionComment -Id 9 -Body 'hello' };                            Expected = 'boards work-item update --id 9 --discussion hello' }
            @{ Name = 'relation add'; Call = { Add-AzDevOpsWorkItemRelation -Id 9 -TargetId 3 -RelationType 'parent' };        Expected = 'boards work-item relation add --id 9 --relation-type parent --target-id 3' }
        ) {
            $null = & $Call

            $script:AzArgLists.Count | Should -Be 1
            ($script:AzArgLists[0] -join ' ') | Should -Be $Expected
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }
    }
}
