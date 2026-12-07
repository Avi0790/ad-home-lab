# Stand-in for the ActiveDirectory module so the scripts can be tested on any machine.
# Every command here is replaced with a Pester Mock in the tests; these bodies never run.
function Get-ADDomain { param($Identity) throw 'stub' }
function Get-ADUser { param($Identity, $Filter, $Properties, $SearchBase) throw 'stub' }
function New-ADUser {
    param($Name, $GivenName, $Surname, $DisplayName, $SamAccountName, $UserPrincipalName, $Department,
          $Path, $AccountPassword, $Enabled, $ChangePasswordAtLogon, $Title, $Manager)
    throw 'stub'
}
function Set-ADUser { param($Identity, $Description, $ChangePasswordAtLogon, $Replace) throw 'stub' }
function Get-ADGroup { param($Identity, $Filter) throw 'stub' }
function Add-ADGroupMember { param($Identity, $Members) throw 'stub' }
function Remove-ADGroupMember { param($Identity, $Members, [switch]$Confirm) throw 'stub' }
function Set-ADAccountPassword { param($Identity, [switch]$Reset, $NewPassword) throw 'stub' }
function Disable-ADAccount { param($Identity) throw 'stub' }
function Unlock-ADAccount { param($Identity) throw 'stub' }
function Move-ADObject { param($Identity, $TargetPath) throw 'stub' }
