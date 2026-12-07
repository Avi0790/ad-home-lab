BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' 'scripts' 'LabTools.psm1') -Force
    $script:none = { param($name) $false }
}

Describe 'Get-LabUsername' {
    It 'uses first initial plus last name, lower case' {
        Get-LabUsername -FirstName 'Priya' -LastName 'Patel' -Exists $none | Should -Be 'ppatel'
    }
    It 'drops punctuation and spaces' {
        Get-LabUsername -FirstName 'Sean' -LastName "O'Neil-Smith" -Exists $none | Should -Be 'soneilsmith'
    }
    It 'adds 2, 3, ... when the name already exists in AD' {
        $taken = { param($name) $name -in 'jlee', 'jlee2' }
        Get-LabUsername -FirstName 'Jamie' -LastName 'Lee' -Exists $taken | Should -Be 'jlee3'
    }
    It 'remembers names handed out earlier in the same run (so -WhatIf previews jlee2)' {
        $reserved = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        Get-LabUsername -FirstName 'Jordan' -LastName 'Lee' -Exists $none -Reserved $reserved | Should -Be 'jlee'
        Get-LabUsername -FirstName 'Jamie' -LastName 'Lee' -Exists $none -Reserved $reserved | Should -Be 'jlee2'
    }
    It 'keeps room for a suffix within the 20-character limit' {
        $name = Get-LabUsername -FirstName 'Alexandria' -LastName 'Montgomery-Wellington' -Exists $none
        $name | Should -Be 'amontgomerywelling'
        $name.Length | Should -Be 18
    }
    It 'rejects names with no letters or digits' {
        { Get-LabUsername -FirstName '!!' -LastName 'Lee' -Exists $none } | Should -Throw
    }
}

Describe 'Test-LabProtectedAccount' {
    BeforeAll {
        $script:base = 'DC=lab,DC=khadka,DC=local'
        function New-TestUser($sam, $ou = "OU=HR,OU=Users,OU=Lab,$base", $groups = @(), $adminCount = $null) {
            [pscustomobject]@{ SamAccountName = $sam; DistinguishedName = "CN=$sam,$ou"; MemberOf = $groups; AdminCount = $adminCount }
        }
    }
    It 'allows a normal lab user' {
        Test-LabProtectedAccount -User (New-TestUser 'ppatel' -groups @("CN=GG_HR,OU=Groups,OU=Lab,$base")) | Should -BeNullOrEmpty
    }
    It 'blocks built-in and lab admin accounts' {
        foreach ($sam in 'Administrator', 'krbtgt', 'labadmin') {
            Test-LabProtectedAccount -User (New-TestUser $sam) | Should -Match 'admin'
        }
    }
    It 'blocks members of admin groups' {
        Test-LabProtectedAccount -User (New-TestUser 'it1' -groups @("CN=Domain Admins,CN=Users,$base")) | Should -Match 'Domain Admins'
    }
    It 'blocks accounts that were ever in a protected group (adminCount = 1)' {
        Test-LabProtectedAccount -User (New-TestUser 'old' -adminCount 1) | Should -Match 'adminCount'
    }
    It 'blocks accounts outside the Lab OU' {
        Test-LabProtectedAccount -User (New-TestUser 'svc' -ou "CN=Users,$base") | Should -Match 'outside the Lab OU'
    }
}

Describe 'Get-LabRandomPassword' {
    It 'returns a 36-character SecureString that meets complexity rules' {
        $pw = Get-LabRandomPassword
        $pw | Should -BeOfType [securestring]
        $plain = [System.Net.NetworkCredential]::new('', $pw).Password
        $plain.Length | Should -Be 36
        $plain | Should -MatchExactly '[A-Z]'
        $plain | Should -MatchExactly '[a-z]'
        $plain | Should -Match '\d'
        $plain | Should -Match '[^A-Za-z0-9]'
    }
    It 'is different every time' {
        $a = [System.Net.NetworkCredential]::new('', (Get-LabRandomPassword)).Password
        $b = [System.Net.NetworkCredential]::new('', (Get-LabRandomPassword)).Password
        $a | Should -Not -Be $b
    }
}

Describe 'Merge-GpoExtensionName' {
    It 'adds new extensions, merges tools under the same extension, and sorts by GUID' {
        $current = '[{35378EAC-683F-11D2-A89A-00C04FBBCFA2}{D02B1F72-3407-48AE-BA88-E8213C6761F1}]'
        $add = '{00000000-0000-0000-0000-000000000000}{79F92669-4224-476C-9C5C-6EFB4D87DF4A}',
               '{17D89FEC-5C44-4972-B12D-241CAEF74509}{79F92669-4224-476C-9C5C-6EFB4D87DF4A}'
        Merge-GpoExtensionName -Current $current -Add $add | Should -Be (
            '[{00000000-0000-0000-0000-000000000000}{79F92669-4224-476C-9C5C-6EFB4D87DF4A}]' +
            '[{17D89FEC-5C44-4972-B12D-241CAEF74509}{79F92669-4224-476C-9C5C-6EFB4D87DF4A}]' +
            '[{35378EAC-683F-11D2-A89A-00C04FBBCFA2}{D02B1F72-3407-48AE-BA88-E8213C6761F1}]')
    }
    It 'does not duplicate entries when run twice' {
        $add = '{00000000-0000-0000-0000-000000000000}{2EA1A81B-48E5-45E9-8BB7-A6E3AC170006}'
        $once = Merge-GpoExtensionName -Current '' -Add $add
        Merge-GpoExtensionName -Current $once -Add $add | Should -Be $once
    }
    It 'combines several tools under one extension in order' {
        $current = '[{00000000-0000-0000-0000-000000000000}{D02B1F72-3407-48AE-BA88-E8213C6761F1}]'
        Merge-GpoExtensionName -Current $current -Add '{00000000-0000-0000-0000-000000000000}{79f92669-4224-476c-9c5c-6efb4d87df4a}' |
            Should -Be '[{00000000-0000-0000-0000-000000000000}{79F92669-4224-476C-9C5C-6EFB4D87DF4A}{D02B1F72-3407-48AE-BA88-E8213C6761F1}]'
    }
}

Describe 'Merge-IniValue' {
    It 'replaces existing keys and adds missing ones only inside the named section' {
        $lines = '[Unicode]', 'Unicode=yes', '[System Access]', 'MinimumPasswordLength = 7', 'PasswordComplexity = 1',
                 '[Kerberos Policy]', 'MaxTicketAge = 10'
        $out = Merge-IniValue -Lines $lines -Section 'System Access' -Values ([ordered]@{ MinimumPasswordLength = 12; LockoutBadCount = 5 })
        $out | Should -Contain 'MinimumPasswordLength = 12'
        $out | Should -Not -Contain 'MinimumPasswordLength = 7'
        $out | Should -Contain 'LockoutBadCount = 5'
        $out | Should -Contain 'MaxTicketAge = 10'
        [array]::IndexOf($out, 'LockoutBadCount = 5') | Should -BeLessThan ([array]::IndexOf($out, '[Kerberos Policy]'))
    }
    It 'creates the section if it is missing' {
        $out = Merge-IniValue -Lines @('[Unicode]') -Section 'System Access' -Values @{ LockoutDuration = 15 }
        $out | Should -Be @('[Unicode]', '[System Access]', 'LockoutDuration = 15')
    }
}
