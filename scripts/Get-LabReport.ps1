<#
.SYNOPSIS
    Account audit report: who has access, who is locked out, and what needs attention.

.DESCRIPTION
    Pulls every account under the Lab OU and writes a CSV (for Excel or Power BI) and an
    HTML page you can open in a browser. Flags the things a help desk or auditor looks for:

      - Locked out right now
      - Disabled accounts still in a department group (offboarding missed a step)
      - Enabled accounts that have never signed in, or haven't in -StaleDays days
      - Accounts still waiting for their first password change
      - Members of admin groups

.EXAMPLE
    .\Get-LabReport.ps1
    .\Get-LabReport.ps1 -StaleDays 30 -OutDir C:\Reports
#>
#Requires -Modules ActiveDirectory
[CmdletBinding()]
param(
    [int]   $StaleDays = 45,
    [string]$OutDir    = (Join-Path $PSScriptRoot '..\reports')
)

$ErrorActionPreference = 'Stop'
$domain = Get-ADDomain
$labOU  = "OU=Lab,$($domain.DistinguishedName)"
$now    = Get-Date
New-Item -ItemType Directory -Path $OutDir -Force | Out-Null

$adminGroups = 'Domain Admins', 'Enterprise Admins', 'Administrators', 'Schema Admins'
$admins = foreach ($g in $adminGroups) {
    Get-ADGroupMember -Identity $g -Recursive -ErrorAction SilentlyContinue | Where-Object objectClass -eq 'user' |
        ForEach-Object { $_.SamAccountName }
}
$admins = @($admins | Sort-Object -Unique)

$props = 'Department', 'Title', 'Enabled', 'LockedOut', 'LastLogonDate', 'PasswordLastSet', 'MemberOf', 'whenCreated', 'Description'
$rows = Get-ADUser -SearchBase $labOU -Filter * -Properties $props | ForEach-Object {
    $groups = @($_.MemberOf | ForEach-Object { ($_ -split ',')[0] -replace '^CN=', '' })
    $flags = [System.Collections.Generic.List[string]]::new()
    if ($_.LockedOut) { $flags.Add('Locked out') }
    if (-not $_.Enabled -and ($groups -like 'GG_*')) { $flags.Add('Disabled but still in a department group') }
    if ($_.Enabled -and -not $_.LastLogonDate) { $flags.Add('Never signed in') }
    elseif ($_.Enabled -and $_.LastLogonDate -lt $now.AddDays(-$StaleDays)) { $flags.Add("No sign-in for $StaleDays+ days") }
    if ($_.Enabled -and -not $_.PasswordLastSet) { $flags.Add('Must change password at next logon') }
    if ($_.SamAccountName -in $admins) { $flags.Add('Admin group member') }

    [pscustomobject]@{
        Username        = $_.SamAccountName
        Name            = $_.Name
        Department      = $_.Department
        Title           = $_.Title
        Enabled         = $_.Enabled
        LockedOut       = $_.LockedOut
        LastLogon       = $_.LastLogonDate
        PasswordLastSet = $_.PasswordLastSet
        Created         = $_.whenCreated
        Groups          = $groups -join '; '
        OU              = ($_.DistinguishedName -split ',', 2)[1] -replace ",$([regex]::Escape($domain.DistinguishedName))$", ''
        Flags           = $flags -join '; '
        Description     = $_.Description
    }
} | Sort-Object Department, Username

$stamp = '{0:yyyyMMdd-HHmm}' -f $now
$csv  = Join-Path $OutDir "lab-accounts-$stamp.csv"
$html = Join-Path $OutDir "lab-accounts-$stamp.html"
$rows | Export-Csv -Path $csv -NoTypeInformation

$summary = [pscustomobject]@{
    'Accounts'           = $rows.Count
    'Enabled'            = @($rows | Where-Object Enabled).Count
    'Disabled'           = @($rows | Where-Object { -not $_.Enabled }).Count
    'Locked out'         = @($rows | Where-Object LockedOut).Count
    'Need attention'     = @($rows | Where-Object Flags).Count
}
$byDept = $rows | Where-Object Enabled | Group-Object Department | Sort-Object Name |
    Select-Object @{ n = 'Department'; e = { if ($_.Name) { $_.Name } else { '(none)' } } }, @{ n = 'Active accounts'; e = { $_.Count } }

$style = '<style>body{font-family:Segoe UI,Arial,sans-serif;margin:24px;color:#1b2a33}table{border-collapse:collapse;margin:8px 0 24px}th,td{border:1px solid #cfd8dc;padding:6px 10px;text-align:left;font-size:14px}th{background:#eceff1}h1{margin-bottom:4px}.muted{color:#55656e}</style>'
$body = @(
    "<h1>$($domain.NetBIOSName) account report</h1><p class='muted'>Generated $($now.ToString('yyyy-MM-dd HH:mm')) on $env:COMPUTERNAME. Stale = no sign-in for $StaleDays days.</p>"
    '<h2>Summary</h2>' + ($summary | ConvertTo-Html -Fragment -As List)
    '<h2>Active accounts by department</h2>' + ($byDept | ConvertTo-Html -Fragment)
    '<h2>Needs attention</h2>' + (($rows | Where-Object Flags | Select-Object Username, Name, Department, Enabled, Flags) | ConvertTo-Html -Fragment)
    '<h2>All accounts</h2>' + (($rows | Select-Object Username, Name, Department, Title, Enabled, LockedOut, LastLogon, Groups, OU) | ConvertTo-Html -Fragment)
) -join "`n"
ConvertTo-Html -Head $style -Body $body -Title "$($domain.NetBIOSName) account report" | Set-Content -Path $html -Encoding UTF8

$summary | Format-List
$rows | Where-Object Flags | Format-Table Username, Department, Enabled, Flags -AutoSize -Wrap
Write-Host "CSV:  $csv" -ForegroundColor Cyan
Write-Host "HTML: $html" -ForegroundColor Cyan
