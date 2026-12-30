# ============================================================================
# az-Initialize-AzurePowcuts — pure helpers
# ============================================================================
# Covers the two pieces of setup that can damage a machine if they are wrong:
# reading org + project out of a pasted URL, and rewriting the user's profile.
# Everything here is text-in / text-out (plus temp files for the save path), so
# no az call is made and no real profile is touched.
#
#   Invoke-Pester -Output Detailed ./tests/azdevops_setup.Tests.ps1

BeforeAll {
    $setupFile = Join-Path (Split-Path -Parent $PSScriptRoot) 'powcuts_by_cli/azdevops_setup.ps1'
    . $setupFile

    $script:HomePath = '/git/azure-powcuts/azure_powcuts_home.ps1'

    function New-TestBlock {
        param(
            [System.Collections.IDictionary] $Settings = @{ AZ_AREA = 'Proj\Team' },
            [string] $HomePath = $script:HomePath
        )

        $block = Format-AzDevOpsSetupBlock -HomePath $HomePath -Settings $Settings
        return $block
    }

    function Get-BlockCount {
        param([string] $Text)

        $marker = [regex]::Escape('# >>> azure-powcuts >>>')
        $count  = [regex]::Matches($Text, $marker).Count
        return $count
    }
}


Describe 'ConvertFrom-AzDevOpsProjectUrl' {

    It 'reads org and project from <Url>' -ForEach @(
        @{ Url = 'https://dev.azure.com/myorg/MyProject';                          Org = 'https://dev.azure.com/myorg';      Project = 'MyProject' }
        @{ Url = 'https://dev.azure.com/myorg/My%20Project';                       Org = 'https://dev.azure.com/myorg';      Project = 'My Project' }
        @{ Url = 'https://dev.azure.com/myorg/My Project';                         Org = 'https://dev.azure.com/myorg';      Project = 'My Project' }
        @{ Url = '  https://dev.azure.com/myorg/MyProject/  ';                     Org = 'https://dev.azure.com/myorg';      Project = 'MyProject' }
        @{ Url = 'dev.azure.com/myorg/MyProject';                                  Org = 'https://dev.azure.com/myorg';      Project = 'MyProject' }
        @{ Url = 'https://dev.azure.com/myorg/My%20Project/_workitems/edit/1234';  Org = 'https://dev.azure.com/myorg';      Project = 'My Project' }
        @{ Url = 'https://dev.azure.com/myorg/MyProject/_boards/board/t/Team%20A/Stories?x=1#frag'; Org = 'https://dev.azure.com/myorg'; Project = 'MyProject' }
        @{ Url = 'https://myorg@dev.azure.com/myorg/MyProject/_git/repo';          Org = 'https://dev.azure.com/myorg';      Project = 'MyProject' }
        @{ Url = 'https://myorg.visualstudio.com/MyProject';                       Org = 'https://myorg.visualstudio.com';   Project = 'MyProject' }
        @{ Url = 'https://myorg.visualstudio.com/DefaultCollection/My%20Project/_backlogs'; Org = 'https://myorg.visualstudio.com'; Project = 'My Project' }
        @{ Url = '"https://dev.azure.com/myorg/MyProject"';                        Org = 'https://dev.azure.com/myorg';      Project = 'MyProject' }
    ) {
        $parsed = ConvertFrom-AzDevOpsProjectUrl -Url $Url

        $parsed.Org     | Should -Be $Org
        $parsed.Project | Should -Be $Project
    }

    It 'returns an empty project when the URL stops at the org: <Url>' -ForEach @(
        @{ Url = 'https://dev.azure.com/myorg' }
        @{ Url = 'https://dev.azure.com/myorg/' }
        @{ Url = 'https://dev.azure.com/myorg/_settings/projects' }
        @{ Url = 'https://myorg.visualstudio.com' }
    ) {
        $parsed = ConvertFrom-AzDevOpsProjectUrl -Url $Url

        $parsed         | Should -Not -BeNullOrEmpty
        $parsed.Project | Should -Be ''
    }

    It 'rejects <Url>' -ForEach @(
        @{ Url = '' }
        @{ Url = '   ' }
        @{ Url = 'not a url' }
        @{ Url = 'https://dev.azure.com' }
        @{ Url = 'https://github.com/myorg/MyProject' }
        @{ Url = 'https://myorg.vsrm.visualstudio.com/MyProject' }
        @{ Url = 'https://tfs.example.com/tfs/DefaultCollection/MyProject' }
        @{ Url = 'ftp://dev.azure.com/myorg/MyProject' }
        @{ Url = 'https://dev.azure.com/myorg/Proj%26calc' }
        @{ Url = 'https://dev.azure.com/myorg/Proj%7Ccalc' }
        @{ Url = 'https://dev.azure.com/myorg/a%22b' }
        @{ Url = 'https://dev.azure.com/myorg/a%0Ab' }
        @{ Url = 'https://dev.azure.com/myorg/a%25PATH%25' }
        @{ Url = 'https://dev.azure.com/myorg/a%5Eb' }
        @{ Url = 'https://dev.azure.com/myorg/--help' }
        @{ Url = 'https://dev.azure.com/my%26org/MyProject' }
        @{ Url = 'https://dev.azure.com/-org/MyProject' }
        @{ Url = 'https://dev.azure.com/my%20org/MyProject' }
    ) {
        $parsed = ConvertFrom-AzDevOpsProjectUrl -Url $Url

        $parsed | Should -BeNullOrEmpty
    }

    It 'round-trips through ConvertTo-AzDevOpsProjectUrl' {
        $url    = ConvertTo-AzDevOpsProjectUrl -Org 'https://dev.azure.com/myorg' -Project 'Über Project (v2) - A_b.c'
        $parsed = ConvertFrom-AzDevOpsProjectUrl -Url $url

        $parsed.Org     | Should -Be 'https://dev.azure.com/myorg'
        $parsed.Project | Should -Be 'Über Project (v2) - A_b.c'
    }
}


Describe 'Format-AzDevOpsSetupBlock' {

    It 'puts the env vars before the dot-source, inside the markers' {
        $settings = [ordered]@{
            AZ_DEVOPS_ORG = 'https://dev.azure.com/myorg'
            AZ_PROJECT    = 'My Project'
            AZ_USER_EMAIL = 'me@example.com'
            AZ_AREA       = 'My Project\Team'
            AZ_ITERATION  = 'My Project\Sprint 1'
            AZ_TEAM       = 'a@example.com;b@example.com'
        }

        $block = New-TestBlock -Settings $settings

        $block[0]  | Should -Be '# >>> azure-powcuts >>>'
        $block[-1] | Should -Be '# <<< azure-powcuts <<<'
        $block[-2] | Should -Be ". '$($script:HomePath)'"

        $envLines = @($block | Where-Object { $_ -like '$env:*' })
        $envLines.Count | Should -Be 6
        $envLines[3]    | Should -Be "`$env:AZ_AREA       = 'My Project\Team'"
    }

    It 'leaves out settings with no value' {
        $block = New-TestBlock -Settings @{ AZ_AREA = 'Proj'; AZ_TEAM = ''; AZ_ITERATION = $null }

        ($block -join "`n") | Should -Not -Match 'AZ_TEAM'
        ($block -join "`n") | Should -Not -Match 'AZ_ITERATION'
    }

    It 'writes a value containing <Name> so the profile still parses and round-trips' -ForEach @(
        @{ Name = 'a straight single quote';   Value = "O'Brien's Project\Team" }
        @{ Name = 'typographic single quotes'; Value = "O$([char]0x2019)Brien $([char]0x2018)x$([char]0x201A)$([char]0x201B)" }
        @{ Name = 'a dollar sign and backtick'; Value = 'Cost$Center`Team' }
        @{ Name = 'double quotes';             Value = 'The "Big" Project' }
        @{ Name = 'a subexpression';           Value = '$(Remove-Item x); Team' }
    ) {
        $block = New-TestBlock -Settings @{ AZ_AREA = $Value } -HomePath "/git/it's here/azure_powcuts_home.ps1"
        $text  = $block -join "`n"

        Get-AzDevOpsSetupParseErrorCount -Text $text | Should -Be 0

        $readBack = Get-AzDevOpsSetupBlockSettings -Text $text
        $readBack['AZ_AREA'] | Should -BeExactly $Value

        # Evaluate only the assignment line: proves the literal yields the
        # original text and that nothing inside it executes.
        $assignment = $block | Where-Object { $_ -like '$env:AZ_AREA*' }
        $literal    = ($assignment -split '=', 2)[1].Trim()
        $evaluated  = [scriptblock]::Create($literal).Invoke()[0]
        $evaluated | Should -BeExactly $Value
    }
}


Describe 'ConvertTo-AzDevOpsSetupLiteral' {

    It 'drops line breaks and other control characters, so a value cannot forge a marker line' {
        $value   = "Proj`r`n# <<< azure-powcuts <<<`nRemove-Item x`t!"
        $literal = ConvertTo-AzDevOpsSetupLiteral -Value $value

        $literal | Should -Not -Match '[\r\n\t]'
        $literal | Should -BeExactly "'Proj# <<< azure-powcuts <<<Remove-Item x!'"

        $block  = New-TestBlock -Settings @{ AZ_AREA = $value }
        $first  = Update-AzDevOpsSetupProfileText -Text "Set-Alias g git`n" -BlockLines $block
        $second = Update-AzDevOpsSetupProfileText -Text $first.Text -BlockLines $block

        $second.Text | Should -BeExactly $first.Text
        Get-BlockCount -Text $second.Text | Should -Be 1
    }
}


Describe 'Update-AzDevOpsSetupProfileText' {

    It 'creates the block in an empty profile' {
        $block  = New-TestBlock
        $update = Update-AzDevOpsSetupProfileText -Text '' -BlockLines $block

        $update.Action | Should -Be 'Added'
        $update.Text   | Should -Match '^# >>> azure-powcuts >>>'
        Get-BlockCount -Text $update.Text | Should -Be 1
    }

    It 'appends after existing content without changing it (<Name>)' -ForEach @(
        @{ Name = 'LF, trailing newline';      Existing = "Set-Alias g git`n`$x = 1`n" }
        @{ Name = 'LF, no trailing newline';   Existing = "Set-Alias g git`n`$x = 1" }
        @{ Name = 'CRLF, trailing newline';    Existing = "Set-Alias g git`r`n`$x = 1`r`n" }
        @{ Name = 'CRLF, blank line at end';   Existing = "Set-Alias g git`r`n`r`n" }
    ) {
        $update = Update-AzDevOpsSetupProfileText -Text $Existing -BlockLines (New-TestBlock)

        $update.Action | Should -Be 'Added'
        $update.Text.StartsWith($Existing) | Should -BeTrue
        Get-AzDevOpsSetupParseErrorCount -Text $update.Text | Should -Be 0
    }

    It 'keeps the file''s CRLF line endings inside the block' {
        $update = Update-AzDevOpsSetupProfileText -Text "Set-Alias g git`r`n" -BlockLines (New-TestBlock)

        $update.Text | Should -Not -Match '(?<!\r)\n'
    }

    It 'replaces the block in place and leaves everything else byte-for-byte' {
        $before = "# top`r`nSet-Alias g git`r`n`r`n"
        $after  = "`r`n`r`n# bottom`r`nfunction f { 1 }`r`n"

        $first    = Update-AzDevOpsSetupProfileText -Text $before -BlockLines (New-TestBlock)
        $existing = $first.Text.TrimEnd("`r", "`n") + $after

        $newBlock = New-TestBlock -Settings @{ AZ_AREA = 'Other\Area'; AZ_TEAM = 'a@example.com' }
        $update   = Update-AzDevOpsSetupProfileText -Text $existing -BlockLines $newBlock

        $update.Action | Should -Be 'Replaced'
        $update.Text.StartsWith($before) | Should -BeTrue
        $update.Text.EndsWith($after)    | Should -BeTrue
        $update.Text | Should -Match 'Other\\Area'
        $update.Text | Should -Not -Match 'Proj\\Team'
        Get-BlockCount -Text $update.Text | Should -Be 1
    }

    It 'is idempotent: the same block twice yields identical text' {
        $block  = New-TestBlock
        $first  = Update-AzDevOpsSetupProfileText -Text "Set-Alias g git`n" -BlockLines $block
        $second = Update-AzDevOpsSetupProfileText -Text $first.Text -BlockLines $block
        $third  = Update-AzDevOpsSetupProfileText -Text $second.Text -BlockLines $block

        $second.Text | Should -BeExactly $first.Text
        $third.Text  | Should -BeExactly $first.Text
        Get-BlockCount -Text $third.Text | Should -Be 1
    }

    It 'places a new block after an existing bashcuts dot-source' {
        $existing = "# mine`n. 'C:\git\bashcuts\powcuts_home.ps1'`n"
        $update   = Update-AzDevOpsSetupProfileText -Text $existing -BlockLines (New-TestBlock)

        $bashcutsAt = $update.Text.IndexOf('bashcuts')
        $blockAt    = $update.Text.IndexOf('# >>> azure-powcuts >>>')

        $blockAt | Should -BeGreaterThan $bashcutsAt
    }

    It 'moves an existing block that sits before a bashcuts dot-source' {
        $block    = New-TestBlock
        $existing = ($block -join "`n") + "`n`n. 'C:\git\bashcuts\powcuts_home.ps1'`nSet-Alias g git`n"

        $update = Update-AzDevOpsSetupProfileText -Text $existing -BlockLines $block

        $update.Action | Should -Be 'Moved'
        Get-BlockCount -Text $update.Text | Should -Be 1
        $update.Text.IndexOf('# >>> azure-powcuts >>>') | Should -BeGreaterThan $update.Text.IndexOf('bashcuts')
        $update.Text | Should -Match 'Set-Alias g git'

        $again = Update-AzDevOpsSetupProfileText -Text $update.Text -BlockLines $block
        $again.Action | Should -Be 'Replaced'
        $again.Text   | Should -BeExactly $update.Text
    }

    It 'moves an existing block that sits before a guarded bashcuts one-liner' {
        $block    = New-TestBlock
        $existing = ($block -join "`n") + "`nif (Test-Path '/git/bashcuts/home.ps1') { . '/git/bashcuts/home.ps1' }`n"

        $update = Update-AzDevOpsSetupProfileText -Text $existing -BlockLines $block

        $update.Action | Should -Be 'Moved'
        Get-AzDevOpsSetupParseErrorCount -Text $update.Text | Should -Be 0
    }

    It 'does not treat an azure-powcuts clone under a bashcuts folder as bashcuts' {
        $block    = New-TestBlock
        $existing = ($block -join "`n") + "`n# . '/git/bashcuts-stuff/azure_powcuts_home.ps1'`n"

        $update = Update-AzDevOpsSetupProfileText -Text $existing -BlockLines $block

        $update.Action | Should -Be 'Replaced'
    }

    It 'refuses a profile with a marker that has no pair (<Name>)' -ForEach @(
        @{ Name = 'start only'; Existing = "Set-Alias g git`n# >>> azure-powcuts >>>`n`$env:AZ_AREA = 'x'`n" }
        @{ Name = 'end only';   Existing = "Set-Alias g git`n# <<< azure-powcuts <<<`n" }
    ) {
        $update = Update-AzDevOpsSetupProfileText -Text $Existing -BlockLines (New-TestBlock)

        $update.Action | Should -Be 'Malformed'
        $update.Text   | Should -BeExactly $Existing
    }
}


Describe 'Stray dot-source handling' {

    BeforeAll {
        $script:HandInstalled = "Set-Alias g git`n. 'C:\git\azure-powcuts\azure_powcuts_home.ps1'`n  . `$HOME/azure-powcuts/azure_powcuts_home.ps1`n"
    }

    It 'finds hand-written dot-sources with their line numbers' {
        $strays = @(Get-AzDevOpsSetupStrayLines -Text $script:HandInstalled)

        $strays.Count         | Should -Be 2
        $strays[0].LineNumber | Should -Be 2
        $strays[1].LineNumber | Should -Be 3
        $strays[1].Text       | Should -Be '. $HOME/azure-powcuts/azure_powcuts_home.ps1'
    }

    It 'handles a single stray line' {
        $single = "Set-Alias g git`n. 'C:\git\azure-powcuts\azure_powcuts_home.ps1'`n"
        $update = Update-AzDevOpsSetupProfileText -Text $single -BlockLines (New-TestBlock) -DisableStray

        $update.StrayCount | Should -Be 1
        @(Get-AzDevOpsSetupStrayLines -Text $update.Text).Count | Should -Be 0
    }

    It 'finds and disables a guarded one-liner' {
        $guarded = "`$p = '/git/azure-powcuts'`nif (Test-Path `$p) { . `$p/azure_powcuts_home.ps1 }`nSet-Alias g git`n"

        $strays = @(Get-AzDevOpsSetupStrayLines -Text $guarded)
        $strays.Count         | Should -Be 1
        $strays[0].LineNumber | Should -Be 2

        $update = Update-AzDevOpsSetupProfileText -Text $guarded -BlockLines (New-TestBlock) -DisableStray

        @(Get-AzDevOpsSetupStrayLines -Text $update.Text).Count | Should -Be 0
        Get-AzDevOpsSetupParseErrorCount -Text $update.Text      | Should -Be 0
        $update.Text | Should -Match '(?m)^Set-Alias g git$'
    }

    It 'ignores the dot-source inside the managed block, comments, and other files' {
        $block = New-TestBlock
        $text  = "# . 'C:\git\azure-powcuts\azure_powcuts_home.ps1'`n. 'C:\git\other\home.ps1'`n" + ($block -join "`n") + "`n"

        $strays = @(Get-AzDevOpsSetupStrayLines -Text $text)

        $strays.Count | Should -Be 0
    }

    It 'leaves stray lines alone unless asked' {
        $update = Update-AzDevOpsSetupProfileText -Text $script:HandInstalled -BlockLines (New-TestBlock)

        $update.StrayCount | Should -Be 0
        $update.Text.StartsWith($script:HandInstalled) | Should -BeTrue
    }

    It 'comments stray lines out with -DisableStray, leaving one live dot-source' {
        $update = Update-AzDevOpsSetupProfileText -Text $script:HandInstalled -BlockLines (New-TestBlock) -DisableStray

        $update.StrayCount | Should -Be 2
        @(Get-AzDevOpsSetupStrayLines -Text $update.Text).Count | Should -Be 0
        $update.Text | Should -Match '(?m)^Set-Alias g git$'
        Get-AzDevOpsSetupParseErrorCount -Text $update.Text | Should -Be 0

        $liveDotSources = [regex]::Matches($update.Text, '(?m)^[ \t]*\.[ \t]+.*azure_powcuts_home\.ps1')
        $liveDotSources.Count | Should -Be 1
    }
}


Describe 'Get-AzDevOpsSetupBlockSettings' {

    It 'returns an empty table when there is no block' {
        $settings = Get-AzDevOpsSetupBlockSettings -Text "Set-Alias g git`n`$env:AZ_AREA = 'outside'`n"

        $settings.Count | Should -Be 0
    }

    It 'reads back every value the block holds, and nothing outside it' {
        $written = [ordered]@{
            AZ_DEVOPS_ORG = 'https://dev.azure.com/myorg'
            AZ_PROJECT    = 'My Project'
            AZ_USER_EMAIL = 'me@example.com'
            AZ_AREA       = 'My Project\Team'
            AZ_ITERATION  = 'My Project\Sprint 1'
        }
        $text = "`$env:AZ_TEAM = 'outside'`r`n" + ((New-TestBlock -Settings $written) -join "`r`n") + "`r`n"

        $settings = Get-AzDevOpsSetupBlockSettings -Text $text

        $settings.Count | Should -Be 5
        foreach ($name in $written.Keys) {
            $settings[$name] | Should -BeExactly $written[$name]
        }
    }
}


Describe 'Profile file round trip' {

    BeforeEach {
        $script:TempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("azpowcuts-setup-" + [guid]::NewGuid().ToString('N'))
        $script:Profile = Join-Path (Join-Path $script:TempDir 'nested') 'profile.ps1'
    }

    AfterEach {
        if (Test-Path -LiteralPath $script:TempDir) {
            Remove-Item -LiteralPath $script:TempDir -Recurse -Force
        }
    }

    It 'creates the folder and file when the profile does not exist, with no backup' {
        $encoding = Get-AzDevOpsSetupFileEncoding -Path $script:Profile
        $existing = Read-AzDevOpsSetupProfileText -Path $script:Profile -Encoding $encoding
        $update   = Update-AzDevOpsSetupProfileText -Text $existing -BlockLines (New-TestBlock)

        $backup = Save-AzDevOpsSetupProfile -Path $script:Profile -Text $update.Text -Encoding $encoding

        $backup | Should -BeNullOrEmpty
        Test-Path -LiteralPath $script:Profile | Should -BeTrue
        [System.IO.File]::ReadAllBytes($script:Profile)[0] | Should -Be ([byte][char]'#')
    }

    It 'backs up the previous file and preserves its bytes around the block (<Name>)' -ForEach @(
        @{ Name = 'UTF-8 no BOM';   Encoding = (New-Object System.Text.UTF8Encoding($false)) }
        @{ Name = 'UTF-8 with BOM'; Encoding = (New-Object System.Text.UTF8Encoding($true)) }
        @{ Name = 'UTF-16 LE';      Encoding = [System.Text.Encoding]::Unicode }
        @{ Name = 'UTF-16 BE';      Encoding = [System.Text.Encoding]::BigEndianUnicode }
    ) {
        $original = "# caf$([char]0xE9) profile`r`nSet-Alias g git`r`n"
        New-Item -ItemType Directory -Path (Split-Path -Parent $script:Profile) -Force | Out-Null
        [System.IO.File]::WriteAllText($script:Profile, $original, $Encoding)
        $originalBytes = [System.IO.File]::ReadAllBytes($script:Profile)

        $detected = Get-AzDevOpsSetupFileEncoding -Path $script:Profile
        $existing = Read-AzDevOpsSetupProfileText -Path $script:Profile -Encoding $detected
        $existing | Should -BeExactly $original

        $update = Update-AzDevOpsSetupProfileText -Text $existing -BlockLines (New-TestBlock)
        $backup = Save-AzDevOpsSetupProfile -Path $script:Profile -Text $update.Text -Encoding $detected

        [System.IO.File]::ReadAllBytes($backup) | Should -Be $originalBytes

        $writtenBytes = [System.IO.File]::ReadAllBytes($script:Profile)
        $writtenBytes[0..($originalBytes.Length - 1)] | Should -Be $originalBytes
    }

    It 'throws instead of reporting success when the profile cannot be written' {
        # A directory where the profile file should be makes the write fail.
        New-Item -ItemType Directory -Path $script:Profile -Force | Out-Null
        $encoding = New-Object System.Text.UTF8Encoding($false)

        { Save-AzDevOpsSetupProfile -Path $script:Profile -Text 'x' -Encoding $encoding } | Should -Throw
    }

    It 'reports other profile scripts in the folder that already load the suite' {
        $folder = Split-Path -Parent $script:Profile
        New-Item -ItemType Directory -Path $folder -Force | Out-Null

        $vsCodeProfile = Join-Path $folder 'Microsoft.VSCode_profile.ps1'
        $cleanProfile  = Join-Path $folder 'Microsoft.PowerShell_profile.ps1'
        Set-Content -LiteralPath $vsCodeProfile -Value ". '/git/azure-powcuts/azure_powcuts_home.ps1'"
        Set-Content -LiteralPath $cleanProfile -Value 'Set-Alias g git'
        Set-Content -LiteralPath $script:Profile -Value ". '/git/azure-powcuts/azure_powcuts_home.ps1'"

        $hits = @(Get-AzDevOpsSetupOtherProfileHits -ProfilePath $script:Profile)

        $hits.Count | Should -Be 1
        $hits[0]    | Should -Be $vsCodeProfile
    }
}
