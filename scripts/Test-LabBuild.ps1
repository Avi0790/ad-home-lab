<#
.SYNOPSIS
    Checks that the lab was built correctly and prints a PASS/FAIL list.

.DESCRIPTION
    Run on DC01 after the build. Each check matches a step in the README, so a FAIL tells
    you which phase to look at. Returns the results as objects too, and exits with code 1
    if anything failed (useful when the build is automated).

.EXAMPLE
    .\Test-LabBuild.ps1
#>
#Requires -Modules ActiveDirectory
[CmdletBinding()]
param(
    [string[]]$Departments = @('IT', 'HR', 'Finance', 'Operations'),
    [string]  $Client      = 'CLIENT01'
)

$ErrorActionPreference = 'Stop'
$domain = Get-ADDomain
$labOU  = "OU=Lab,$($domain.DistinguishedName)"
$results = [System.Collections.Generic.List[object]]::new()

function Test-Step([string]$Phase, [string]$Check, [scriptblock]$Test) {
    try {
        $detail = & $Test
        $ok = [bool]$detail
        if ($detail -is [bool]) { $detail = '' }
    } catch {
        $ok = $false
        $detail = $_.Exception.Message
    }
    $results.Add([pscustomobject]@{ Phase = $Phase; Check = $Check; Result = if ($ok) { 'PASS' } else { 'FAIL' }; Detail = "$detail" })
}

Test-Step 2 "Domain $($domain.DNSRoot) exists" { $domain.DNSRoot }
Test-Step 2 'DNS resolves the domain' { (Resolve-DnsName $domain.DNSRoot -ErrorAction Stop | Select-Object -First 1).IPAddress }
Test-Step 2 'DNS forwarder resolves internet names' { (Resolve-DnsName 'microsoft.com' -ErrorAction Stop | Select-Object -First 1).Name }
foreach ($ou in 'Users', 'Computers', 'Groups', 'Disabled Users') {
    Test-Step 2 "OU Lab\$ou" { [bool](Get-ADOrganizationalUnit -Identity "OU=$ou,$labOU") }
}
foreach ($d in $Departments) {
    Test-Step 2 "OU Lab\Users\$d" { [bool](Get-ADOrganizationalUnit -Identity "OU=$d,OU=Users,$labOU") }
}
foreach ($d in $Departments) {
    Test-Step 2 "Group GG_$d" { [bool](Get-ADGroup -Identity "GG_$d") }
    Test-Step 2 "Share \\$env:COMPUTERNAME\$d grants GG_$d" { (Get-SmbShareAccess -Name $d | Where-Object AccountName -like "*GG_$d").AccessRight }
}
Test-Step 2 'New computers land in Lab\Computers' { (Get-ADDomain).ComputersContainer -eq "OU=Computers,$labOU" }

Test-Step 3 "$Client is joined and in Lab\Computers" {
    $c = Get-ADComputer -Identity $Client
    if ($c.DistinguishedName -like "*,OU=Computers,$labOU") { $c.DistinguishedName } else { throw "Found at $($c.DistinguishedName)" }
}

$users = @(Get-ADUser -SearchBase "OU=Users,$labOU" -Filter * -Properties Department, MemberOf)
Test-Step 4 'Onboarded users exist' { if ($users.Count) { "$($users.Count) users" } else { $false } }
Test-Step 4 'Every user is in their department group' {
    $missing = $users | Where-Object { -not ($_.MemberOf -match "^CN=GG_$($_.Department),") }
    if ($missing) { throw "Missing group: $($missing.SamAccountName -join ', ')" } else { 'all users' }
}

$policy = Get-ADDefaultDomainPasswordPolicy
Test-Step 5 'Password policy: 12+ characters, complexity on' { $policy.MinPasswordLength -ge 12 -and $policy.ComplexityEnabled }
Test-Step 5 'Lockout after 5 bad attempts' { $policy.LockoutThreshold -eq 5 }
if (Get-Module -ListAvailable GroupPolicy) {
    Import-Module GroupPolicy
    $links = @{}
    foreach ($target in @("OU=Computers,$labOU") + ($Departments | ForEach-Object { "OU=$_,OU=Users,$labOU" })) {
        $links[$target] = @((Get-GPInheritance -Target $target).GpoLinks.DisplayName)
    }
    Test-Step 5 "'Lab RDP Access' linked to Lab\Computers" { $links["OU=Computers,$labOU"] -contains 'Lab RDP Access' }
    Test-Step 5 "'Workstation Security Baseline' linked to Lab\Computers" { $links["OU=Computers,$labOU"] -contains 'Workstation Security Baseline' }
    foreach ($d in $Departments) {
        Test-Step 5 "Drive map GPO linked to Lab\Users\$d" { @($links["OU=$d,OU=Users,$labOU"] -like 'Map * Drive - *').Count -gt 0 }
    }
}

$results | Format-Table Phase, Result, Check, Detail -AutoSize -Wrap
$failed = @($results | Where-Object Result -eq 'FAIL').Count
if ($failed) {
    Write-Host "$failed check(s) failed." -ForegroundColor Red
} else {
    Write-Host "All $($results.Count) checks passed." -ForegroundColor Green
}
$results
if ($failed) { exit 1 }
