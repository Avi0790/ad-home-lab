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
            Mock Get-ADUser { $null } -ParameterFilter { $Filter }   # nobody exists yet
            Mock New-ADUser {}
            Mock Add-ADGroupMember {}
            $script:logDir = Join-Path $TestDrive ([guid]::NewGuid())
        }

        It 'creates the valid rows, numbers the duplicate, and rejects the bad department' {
            $out = & (Join-Path $scripts 'New-LabUser.ps1') -CsvPath $csv -TemporaryPassword $temp -LogDir $logDir 3>$null
            ($out | Where-Object Status -eq 'Created').Username | Should -Be @('mthompson', 'crivera', 'ppatel', 'jlee', 'jlee2', 'ebrooks', 'snguyen')
            Should -Invoke New-ADUser -Times 7 -Exactly
            Should -Invoke New-ADUser -Times 7 -Exactly -ParameterFilter { $ChangePasswordAtLogon -eq $true -and $Enabled -eq $true }
            Should -Invoke New-ADUser -Times 1 -Exactly -ParameterFilter { $SamAccountName -eq 'jlee2' -and $Name -eq 'Jamie Lee 2' }
            Should -Invoke New-ADUser -Times 1 -Exactly -ParameterFilter {
                $SamAccountName -eq 'ppatel' -and $Path -eq "OU=HR,OU=Users,OU=Lab,$domainDN" -and $UserPrincipalName -eq 'ppatel@lab.khadka.local'
            }
            Should -Invoke Add-ADGroupMember -Times 1 -Exactly -ParameterFilter { $Identity -eq 'GG_HR' -and $Members -eq 'ppatel' }
            Should -Invoke Add-ADGroupMember -Times 7 -Exactly
        }

        It 'logs every row, including the failure and its reason' {
            & (Join-Path $scripts 'New-LabUser.ps1') -CsvPath $csv -TemporaryPassword $temp -LogDir $logDir 3>$null | Out-Null
            $log = Import-Csv (Get-ChildItem $logDir -Filter 'onboard-*.csv').FullName
            $log.Count | Should -Be 8
            ($log | Where-Object Status -eq 'Created').Count | Should -Be 7
            $bad = $log | Where-Object Status -eq 'Failed'
            $bad.Name | Should -Be 'Marcus Bell'
            $bad.Message | Should -Match "Unknown department 'Marketing'"
        }

        It 'skips names already taken in AD' {
            Mock Get-ADUser { [pscustomobject]@{ SamAccountName = 'ppatel' } } -ParameterFilter { $Filter -eq "SamAccountName -eq 'ppatel'" }
            $out = & (Join-Path $scripts 'New-LabUser.ps1') -CsvPath $csv -TemporaryPassword $temp -LogDir $logDir 3>$null
            $out.Username | Should -Contain 'ppatel2'
            Should -Invoke New-ADUser -Times 1 -Exactly -ParameterFilter { $SamAccountName -eq 'ppatel2' }
        }

        It '-WhatIf changes nothing (not even a log file) but previews the right usernames' {
            $out = & (Join-Path $scripts 'New-LabUser.ps1') -CsvPath $csv -TemporaryPassword $temp -LogDir $logDir -WhatIf 3>$null
            Should -Invoke New-ADUser -Times 0
            Should -Invoke Add-ADGroupMember -Times 0
            ($out | Where-Object Status -eq 'WhatIf').Username | Should -Be @('mthompson', 'crivera', 'ppatel', 'jlee', 'jlee2', 'ebrooks', 'snguyen')
            Test-Path $logDir | Should -BeFalse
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
            $script:logDir = Join-Path $TestDrive ([guid]::NewGuid())
        }

        It 'removes groups, scrambles the password, disables, stamps the ticket and moves the account' {
            & (Join-Path $scripts 'Remove-LabUser.ps1') -Username jlee2 -Ticket RITM0010023 -LogDir $logDir 3>$null | Out-Null
            Should -Invoke Remove-ADGroupMember -Times 1 -ParameterFilter { $Identity -like 'CN=GG_Finance*' }
            Should -Invoke Set-ADAccountPassword -Times 1 -ParameterFilter { $Reset -and $NewPassword -is [securestring] }
            Should -Invoke Disable-ADAccount -Times 1
            Should -Invoke Set-ADUser -Times 1 -ParameterFilter { $Description -match 'RITM0010023' }
            Should -Invoke Move-ADObject -Times 1 -ParameterFilter { $TargetPath -eq "OU=Disabled Users,OU=Lab,$domainDN" }
            $log = Import-Csv (Get-ChildItem $logDir -Filter 'offboard-*.csv').FullName
            $log.Status | Should -Be 'Offboarded'
            $log.RemovedGroups | Should -Be 'GG_Finance'
        }

        It 'refuses to offboard an admin account and logs why' {
            & (Join-Path $scripts 'Remove-LabUser.ps1') -Username labadmin -Ticket RITM1 -LogDir $logDir 3>$null | Out-Null
            Should -Invoke Disable-ADAccount -Times 0
            Should -Invoke Set-ADAccountPassword -Times 0
            $log = Import-Csv (Get-ChildItem $logDir -Filter 'offboard-*.csv').FullName
            $log.Status | Should -Be 'Failed'
            $log.Message | Should -Match 'Refusing to offboard'
        }

        It 'keeps going when one of several usernames fails' {
            & (Join-Path $scripts 'Remove-LabUser.ps1') -Username labadmin, jlee2 -Ticket RITM2 -LogDir $logDir 3>$null | Out-Null
            Should -Invoke Disable-ADAccount -Times 1
        }

        It '-WhatIf changes nothing' {
            & (Join-Path $scripts 'Remove-LabUser.ps1') -Username jlee2 -Ticket RITM3 -LogDir $logDir -WhatIf 3>$null | Out-Null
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
