# Runs the onboarding, offboarding and password-reset scripts against a fake Active Directory.
Describe 'Help-desk scripts' {
    BeforeAll {
        $stubs = Join-Path $PSScriptRoot 'stubs'
        if (($env:PSModulePath -split [IO.Path]::PathSeparator) -notcontains $stubs) {
            $env:PSModulePath = $stubs + [IO.Path]::PathSeparator + $env:PSModulePath
        }
        # On a real Windows Server the genuine module may exist; the tests always use the stand-in.
        Import-Module (Join-Path $stubs 'ActiveDirectory') -Force
        $script:scripts = Join-Path $PSScriptRoot '..' 'scripts'
        $script:csv = Join-Path $PSScriptRoot '..' 'data' 'new-hires.csv'
        $script:domainDN = 'DC=lab,DC=khadka,DC=local'
        $script:temp = ConvertTo-SecureString 'Temp-Passw0rd!' -AsPlainText -Force
    }

    BeforeEach {
        Mock Get-ADDomain { [pscustomobject]@{ DistinguishedName = $domainDN; DNSRoot = 'lab.khadka.local'; NetBIOSName = 'KHADKALAB' } }
        Mock Write-Host {}
    }

    Describe 'New-LabUser.ps1 (onboarding)' {
        BeforeEach {
            $script:created = [System.Collections.Generic.List[object]]::new()
            Mock Get-ADUser { $null } -ParameterFilter { $Filter }   # nobody exists yet
            Mock New-ADUser { $created.Add([pscustomobject]$PSBoundParameters) }
            Mock Add-ADGroupMember {}
        }

        It 'creates the valid rows, numbers the duplicate, and rejects the bad department' {
            $out = & (Join-Path $scripts 'New-LabUser.ps1') -CsvPath $csv -TemporaryPassword $temp -LogDir $TestDrive 6>$null 3>$null
            $created.SamAccountName | Should -Be @('mthompson', 'crivera', 'ppatel', 'jlee', 'jlee2', 'ebrooks', 'snguyen')
            ($created | Where-Object SamAccountName -eq 'jlee2').Name | Should -Be 'Jamie Lee 2'
            ($created | Where-Object SamAccountName -eq 'ppatel').Path | Should -Be "OU=HR,OU=Users,OU=Lab,$domainDN"
            ($created | Where-Object SamAccountName -eq 'ppatel').UserPrincipalName | Should -Be 'ppatel@lab.khadka.local'
            $created.ChangePasswordAtLogon | Sort-Object -Unique | Should -Be $true
            Should -Invoke Add-ADGroupMember -Times 1 -ParameterFilter { $Identity -eq 'GG_HR' -and $Members -eq 'ppatel' }
            Should -Invoke Add-ADGroupMember -Times 7
        }

        It 'logs every row, including the failure and its reason' {
            & (Join-Path $scripts 'New-LabUser.ps1') -CsvPath $csv -TemporaryPassword $temp -LogDir $TestDrive 6>$null 3>$null | Out-Null
            $log = Import-Csv (Get-ChildItem $TestDrive -Filter 'onboard-*.csv' | Select-Object -First 1).FullName
            $log.Count | Should -Be 8
            ($log | Where-Object Status -eq 'Created').Count | Should -Be 7
            $bad = $log | Where-Object Status -eq 'Failed'
            $bad.Name | Should -Be 'Marcus Bell'
            $bad.Message | Should -Match "Unknown department 'Marketing'"
        }

        It 'skips names already taken in AD' {
            Mock Get-ADUser { [pscustomobject]@{ SamAccountName = 'ppatel' } } -ParameterFilter { $Filter -eq "SamAccountName -eq 'ppatel'" }
            & (Join-Path $scripts 'New-LabUser.ps1') -CsvPath $csv -TemporaryPassword $temp -LogDir $TestDrive 6>$null 3>$null | Out-Null
            $created.SamAccountName | Should -Contain 'ppatel2'
        }

        It '-WhatIf changes nothing but previews the right usernames' {
            & (Join-Path $scripts 'New-LabUser.ps1') -CsvPath $csv -TemporaryPassword $temp -LogDir $TestDrive -WhatIf 6>$null 3>$null | Out-Null
            Should -Invoke New-ADUser -Times 0
            Should -Invoke Add-ADGroupMember -Times 0
            $log = Import-Csv (Get-ChildItem $TestDrive -Filter 'onboard-*.csv' | Sort-Object LastWriteTime | Select-Object -Last 1).FullName
            ($log | Where-Object Status -eq 'WhatIf').Username | Should -Contain 'jlee2'
        }
    }

    Describe 'Remove-LabUser.ps1 (offboarding)' {
        BeforeEach {
            $script:guid = [guid]::NewGuid()
            Mock Get-ADUser {
                [pscustomobject]@{
                    SamAccountName = 'jlee2'; Name = 'Jamie Lee 2'; ObjectGUID = $guid; AdminCount = $null
                    DistinguishedName = "CN=Jamie Lee 2,OU=Finance,OU=Users,OU=Lab,$domainDN"
                    MemberOf = @("CN=GG_Finance,OU=Groups,OU=Lab,$domainDN")
                }
            } -ParameterFilter { $Identity -eq 'jlee2' }
            Mock Get-ADUser {
                [pscustomobject]@{
                    SamAccountName = 'labadmin'; Name = 'labadmin'; ObjectGUID = [guid]::NewGuid(); AdminCount = 1
                    DistinguishedName = "CN=labadmin,CN=Users,$domainDN"; MemberOf = @("CN=Domain Admins,CN=Users,$domainDN")
                }
            } -ParameterFilter { $Identity -eq 'labadmin' }
            Mock Get-ADGroup { [pscustomobject]@{ Name = ($Identity -split ',')[0] -replace '^CN=' } }
            Mock Remove-ADGroupMember {}
            Mock Set-ADAccountPassword {}
            Mock Disable-ADAccount {}
            Mock Set-ADUser {}
            Mock Move-ADObject {}
        }

        It 'removes groups, scrambles the password, disables, stamps the ticket and moves the account' {
            & (Join-Path $scripts 'Remove-LabUser.ps1') -Username jlee2 -Ticket RITM0010023 -LogDir $TestDrive 3>$null | Out-Null
            Should -Invoke Remove-ADGroupMember -Times 1 -ParameterFilter { $Identity -like 'CN=GG_Finance*' }
            Should -Invoke Set-ADAccountPassword -Times 1 -ParameterFilter { $Reset -and $NewPassword -is [securestring] }
            Should -Invoke Disable-ADAccount -Times 1
            Should -Invoke Set-ADUser -Times 1 -ParameterFilter { $Description -match 'RITM0010023' }
            Should -Invoke Move-ADObject -Times 1 -ParameterFilter { $TargetPath -eq "OU=Disabled Users,OU=Lab,$domainDN" }
            $log = Import-Csv (Get-ChildItem $TestDrive -Filter 'offboard-*.csv').FullName
            $log.Status | Should -Be 'Offboarded'
            $log.RemovedGroups | Should -Be 'GG_Finance'
        }

        It 'refuses to offboard an admin account and logs why' {
            & (Join-Path $scripts 'Remove-LabUser.ps1') -Username labadmin -Ticket RITM1 -LogDir $TestDrive 3>$null | Out-Null
            Should -Invoke Disable-ADAccount -Times 0
            Should -Invoke Set-ADAccountPassword -Times 0
            $log = Import-Csv (Get-ChildItem $TestDrive -Filter 'offboard-*.csv' | Sort-Object LastWriteTime | Select-Object -Last 1).FullName
            $log.Status | Should -Be 'Failed'
            $log.Message | Should -Match 'Refusing to offboard'
        }

        It 'keeps going when one of several usernames fails' {
            & (Join-Path $scripts 'Remove-LabUser.ps1') -Username labadmin, jlee2 -Ticket RITM2 -LogDir $TestDrive 3>$null | Out-Null
            Should -Invoke Disable-ADAccount -Times 1
        }

        It '-WhatIf changes nothing' {
            & (Join-Path $scripts 'Remove-LabUser.ps1') -Username jlee2 -Ticket RITM3 -LogDir $TestDrive -WhatIf 3>$null | Out-Null
            Should -Invoke Remove-ADGroupMember -Times 0
            Should -Invoke Disable-ADAccount -Times 0
            Should -Invoke Move-ADObject -Times 0
        }
    }

    Describe 'Reset-LabUserPassword.ps1 (locked-out user)' {
        BeforeEach {
            $script:user = [pscustomobject]@{
                SamAccountName = 'ebrooks'; Name = 'Ethan Brooks'; Enabled = $true; LockedOut = $true; BadLogonCount = 5
                LastBadPasswordAttempt = (Get-Date); PasswordLastSet = (Get-Date).AddDays(-3); AdminCount = $null
                DistinguishedName = "CN=Ethan Brooks,OU=Operations,OU=Users,OU=Lab,$domainDN"; MemberOf = @()
            }
            Mock Get-ADUser { $user }
            Mock Unlock-ADAccount {}
            Mock Set-ADAccountPassword {}
            Mock Set-ADUser {}
        }

        It 'unlocks, resets, forces a change at next logon and notes the ticket' {
            & (Join-Path $scripts 'Reset-LabUserPassword.ps1') -Username ebrooks -Ticket INC0010045 -NewPassword $temp | Out-Null
            Should -Invoke Unlock-ADAccount -Times 1
            Should -Invoke Set-ADAccountPassword -Times 1 -ParameterFilter { $Reset }
            Should -Invoke Set-ADUser -Times 1 -ParameterFilter { $ChangePasswordAtLogon -eq $true }
            Should -Invoke Set-ADUser -Times 1 -ParameterFilter { $Replace.info -match 'INC0010045' }
        }

        It 'does not unlock an account that is not locked' {
            $user.LockedOut = $false
            & (Join-Path $scripts 'Reset-LabUserPassword.ps1') -Username ebrooks -NewPassword $temp | Out-Null
            Should -Invoke Unlock-ADAccount -Times 0
            Should -Invoke Set-ADAccountPassword -Times 1
        }

        It 'refuses a disabled (offboarded) account' {
            $user.Enabled = $false
            & (Join-Path $scripts 'Reset-LabUserPassword.ps1') -Username ebrooks -NewPassword $temp 3>$null | Out-Null
            Should -Invoke Set-ADAccountPassword -Times 0
        }

        It 'refuses an admin account' {
            $user.MemberOf = @("CN=Domain Admins,CN=Users,$domainDN")
            & (Join-Path $scripts 'Reset-LabUserPassword.ps1') -Username ebrooks -NewPassword $temp 3>$null | Out-Null
            Should -Invoke Set-ADAccountPassword -Times 0
        }
    }
}
