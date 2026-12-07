<#
.SYNOPSIS
    Step 5 (run on DC01 after step 4): create and link the lab's Group Policy Objects.

.DESCRIPTION
    Scripts the Phase 5 settings from the README so the lab can be rebuilt the same way every time:

      A. Default Domain Policy: password policy (12 characters, complexity, 90-day maximum age)
         and account lockout (5 bad attempts, 15-minute lockout).
      B. "Lab RDP Access" on Lab\Computers: adds Domain Users to the workstation's local
         Remote Desktop Users group (Group Policy Preferences). With -AllowRdpWithoutNla it also
         turns off Network Level Authentication, which an Azure lab needs so new users can
         change their temporary password at their first Remote Desktop sign-in.
      C. "Map S Drive - <Dept>" on each department OU: maps S: to \\DC01\<Dept>.
      D. "Workstation Security Baseline" on Lab\Computers: 15-minute inactivity lock and an
         "authorized use only" logon banner.

    Safe to run more than once: existing GPOs are updated, not duplicated.

    How it works: registry-based settings use the GroupPolicy module (Set-GPRegistryValue).
    Mapped drives and local group membership are Group Policy Preferences, which have no
    cmdlets, so the script writes their XML into SYSVOL, registers the client-side extensions on
    the GPO, and raises the GPO version so clients pick up the change. Password and lockout
    settings live in the Default Domain Policy's security template (GptTmpl.inf).

.EXAMPLE
    .\05-Configure-GPOs.ps1 -AllowRdpWithoutNla    # Azure lab
    .\05-Configure-GPOs.ps1                        # local VirtualBox lab
#>
#Requires -Modules ActiveDirectory, GroupPolicy
[CmdletBinding(SupportsShouldProcess)]
param(
    [string[]]$Departments        = @('IT', 'HR', 'Finance', 'Operations'),
    [string]  $FileServer         = $env:COMPUTERNAME,
    [string]  $DriveLetter        = 'S',
    [int]     $MinPasswordLength  = 12,
    [int]     $MaxPasswordAgeDays = 90,
    [int]     $LockoutThreshold   = 5,
    [int]     $LockoutMinutes     = 15,
    [int]     $InactivitySeconds  = 900,
    [string]  $BannerTitle        = 'Authorized use only',
    [string]  $BannerText         = 'This system is for authorized users of the KHADKALAB lab. Activity may be monitored and recorded.',
    [switch]  $AllowRdpWithoutNla
)

$ErrorActionPreference = 'Stop'
Import-Module ActiveDirectory, GroupPolicy
Import-Module (Join-Path $PSScriptRoot 'LabTools.psm1') -Force
$domain   = Get-ADDomain
$domainDN = $domain.DistinguishedName
$labOU    = "OU=Lab,$domainDN"
$sysvol   = "\\$($domain.DNSRoot)\SYSVOL\$($domain.DNSRoot)\Policies"

# Client-side extension pairs ([CSE GUID][tool GUID]) that tell Windows which parts of a GPO to process
$GppGroupsExt = @('{00000000-0000-0000-0000-000000000000}{79F92669-4224-476C-9C5C-6EFB4D87DF4A}',
                  '{17D89FEC-5C44-4972-B12D-241CAEF74509}{79F92669-4224-476C-9C5C-6EFB4D87DF4A}')
$GppDrivesExt = @('{00000000-0000-0000-0000-000000000000}{2EA1A81B-48E5-45E9-8BB7-A6E3AC170006}',
                  '{5794DAFD-BE60-433F-88A2-1A31939AC01F}{2EA1A81B-48E5-45E9-8BB7-A6E3AC170006}')

function Get-OrNewGpo([string]$Name, [string]$Comment) {
    $gpo = Get-GPO -Name $Name -ErrorAction SilentlyContinue
    if (-not $gpo) {
        $gpo = New-GPO -Name $Name -Comment $Comment
        Write-Host "  Created GPO '$Name'" -ForegroundColor Green
    }
    return $gpo
}

function Add-GpoLink($Gpo, [string]$Target) {
    $linked = (Get-GPInheritance -Target $Target).GpoLinks | Where-Object GpoId -eq $Gpo.Id
    if (-not $linked) {
        New-GPLink -Guid $Gpo.Id -Target $Target -LinkEnabled Yes | Out-Null
        Write-Host "  Linked '$($Gpo.DisplayName)' to $Target" -ForegroundColor Green
    }
}

function Step-GpoVersion([Guid]$Id, [ValidateSet('Machine', 'User')][string]$Side, [string[]]$Extensions) {
    # Raises the version in both AD and GPT.INI (clients only re-apply a GPO whose version changed),
    # and registers client-side extensions so the new SYSVOL files are processed.
    $dn  = "CN={$Id},CN=Policies,CN=System,$domainDN"
    $obj = Get-ADObject -Identity $dn -Properties versionNumber, gPCMachineExtensionNames, gPCUserExtensionNames
    $version = [int]$obj.versionNumber
    $version = if ($Side -eq 'User') { $version + 0x10000 } else { $version + 1 }
    $replace = @{ versionNumber = $version }
    if ($Extensions) {
        $attr = if ($Side -eq 'User') { 'gPCUserExtensionNames' } else { 'gPCMachineExtensionNames' }
        $replace[$attr] = Merge-GpoExtensionName -Current $obj.$attr -Add $Extensions
    }
    Set-ADObject -Identity $dn -Replace $replace
    $ini = Join-Path $sysvol "{$Id}\GPT.INI"
    $lines = if (Test-Path $ini) { @(Get-Content $ini | Where-Object { $_ -notmatch '^Version=' }) } else { @('[General]') }
    Set-Content -Path $ini -Value ($lines + "Version=$version") -Encoding ASCII
}

function Write-GppFile([Guid]$Id, [string]$RelativePath, [string]$Xml) {
    $path = Join-Path $sysvol "{$Id}\$RelativePath"
    New-Item -ItemType Directory -Path (Split-Path $path) -Force | Out-Null
    Set-Content -Path $path -Value $Xml -Encoding UTF8
}

$stamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'

# --- A. Password and lockout policy ------------------------------------------------------
Write-Host 'A. Password and lockout policy (Default Domain Policy)...' -ForegroundColor Cyan
$ddp = Get-GPO -Name 'Default Domain Policy'
$inf = Join-Path $sysvol "{$($ddp.Id)}\MACHINE\Microsoft\Windows NT\SecEdit\GptTmpl.inf"
$settings = [ordered]@{
    MinimumPasswordLength = $MinPasswordLength
    PasswordComplexity    = 1
    MaximumPasswordAge    = $MaxPasswordAgeDays
    LockoutBadCount       = $LockoutThreshold
    ResetLockoutCount     = $LockoutMinutes
    LockoutDuration       = $LockoutMinutes
}
if ($PSCmdlet.ShouldProcess('Default Domain Policy', 'Set password and lockout policy')) {
    $lines = Merge-IniValue -Lines (Get-Content -Path $inf -Encoding Unicode) -Section 'System Access' -Values $settings
    Set-Content -Path $inf -Value $lines -Encoding Unicode
    Step-GpoVersion -Id $ddp.Id -Side Machine
    # Also apply it to the domain right away instead of waiting for the next policy refresh.
    Set-ADDefaultDomainPasswordPolicy -Identity $domain.DNSRoot `
        -MinPasswordLength $MinPasswordLength -ComplexityEnabled $true `
        -MaxPasswordAge (New-TimeSpan -Days $MaxPasswordAgeDays) `
        -LockoutThreshold $LockoutThreshold `
        -LockoutDuration (New-TimeSpan -Minutes $LockoutMinutes) `
        -LockoutObservationWindow (New-TimeSpan -Minutes $LockoutMinutes)
    Write-Host "  $MinPasswordLength-character complex passwords, $MaxPasswordAgeDays-day maximum age, lockout after $LockoutThreshold attempts for $LockoutMinutes minutes" -ForegroundColor Green
}

# --- B. Remote Desktop access for domain users --------------------------------------------
Write-Host 'B. Remote Desktop access on lab computers...' -ForegroundColor Cyan
$rdp = Get-OrNewGpo -Name 'Lab RDP Access' -Comment 'Lets domain users sign in to lab workstations over Remote Desktop.'
if ($PSCmdlet.ShouldProcess('Lab RDP Access', 'Add Domain Users to local Remote Desktop Users')) {
    $domainUsers = Get-ADGroup -Identity 'Domain Users'
    $groupsXml = @"
<?xml version="1.0" encoding="utf-8"?>
<Groups clsid="{3125E937-EB16-4b4c-9934-544FC6D24D26}"><Group clsid="{6D4A79E4-529C-4481-ABD0-F5BD7EA93BA7}" name="Remote Desktop Users (built-in)" image="2" changed="$stamp" uid="{$([guid]::NewGuid().ToString().ToUpper())}"><Properties action="U" newName="" description="" deleteAllUsers="0" deleteAllGroups="0" removeAccounts="0" groupSid="S-1-5-32-555" groupName="Remote Desktop Users (built-in)"><Members><Member name="$($domain.NetBIOSName)\Domain Users" action="ADD" sid="$($domainUsers.SID.Value)"/></Members></Properties></Group></Groups>
"@
    # Registry setting first: Set-GPRegistryValue rewrites the GPO's version and extension list,
    # so the Preferences file and its extensions are added after it.
    $nlaValue = if ($AllowRdpWithoutNla) { 0 } else { 1 }
    Set-GPRegistryValue -Guid $rdp.Id -Key 'HKLM\Software\Policies\Microsoft\Windows NT\Terminal Services' `
        -ValueName 'UserAuthentication' -Type DWord -Value $nlaValue | Out-Null
    Write-GppFile -Id $rdp.Id -RelativePath 'Machine\Preferences\Groups\Groups.xml' -Xml $groupsXml
    Step-GpoVersion -Id $rdp.Id -Side Machine -Extensions $GppGroupsExt
    Add-GpoLink -Gpo $rdp -Target "OU=Computers,$labOU"
    Write-Host "  Domain Users can use Remote Desktop; Network Level Authentication $(if ($AllowRdpWithoutNla) { 'off (lab only)' } else { 'on' })" -ForegroundColor Green
}

# --- C. Department mapped drives ---------------------------------------------------------
Write-Host "C. $($DriveLetter): drive for each department..." -ForegroundColor Cyan
foreach ($dept in $Departments) {
    $gpo = Get-OrNewGpo -Name "Map $DriveLetter Drive - $dept" -Comment "Maps $($DriveLetter): to \\$FileServer\$dept for the $dept department."
    if ($PSCmdlet.ShouldProcess($gpo.DisplayName, "Map $($DriveLetter): to \\$FileServer\$dept")) {
        $drivesXml = @"
<?xml version="1.0" encoding="utf-8"?>
<Drives clsid="{8FDDCC1A-0C3C-43cd-A6B4-71A6DF20DA8C}"><Drive clsid="{935D1B74-9CB8-4e3c-9914-7DD559B7A417}" name="$($DriveLetter):" status="$($DriveLetter):" image="2" changed="$stamp" uid="{$([guid]::NewGuid().ToString().ToUpper())}" bypassErrors="1"><Properties action="U" thisDrive="NOCHANGE" allDrives="NOCHANGE" userName="" path="\\$FileServer\$dept" label="$dept Share" persistent="1" useLetter="1" letter="$DriveLetter"/></Drive></Drives>
"@
        Write-GppFile -Id $gpo.Id -RelativePath 'User\Preferences\Drives\Drives.xml' -Xml $drivesXml
        Step-GpoVersion -Id $gpo.Id -Side User -Extensions $GppDrivesExt
        Add-GpoLink -Gpo $gpo -Target "OU=$dept,OU=Users,$labOU"
    }
}

# --- D. Workstation security baseline -----------------------------------------------------
Write-Host 'D. Workstation security baseline...' -ForegroundColor Cyan
$base = Get-OrNewGpo -Name 'Workstation Security Baseline' -Comment 'Screen lock after inactivity and a logon banner.'
if ($PSCmdlet.ShouldProcess('Workstation Security Baseline', 'Set inactivity limit and logon banner')) {
    $key = 'HKLM\Software\Microsoft\Windows\CurrentVersion\Policies\System'
    Set-GPRegistryValue -Guid $base.Id -Key $key -ValueName 'InactivityTimeoutSecs' -Type DWord -Value $InactivitySeconds | Out-Null
    Set-GPRegistryValue -Guid $base.Id -Key $key -ValueName 'LegalNoticeCaption' -Type String -Value $BannerTitle | Out-Null
    Set-GPRegistryValue -Guid $base.Id -Key $key -ValueName 'LegalNoticeText' -Type String -Value $BannerText | Out-Null
    Add-GpoLink -Gpo $base -Target "OU=Computers,$labOU"
    Write-Host "  Locks after $InactivitySeconds seconds; banner '$BannerTitle'" -ForegroundColor Green
}

Write-Host ''
Write-Host 'Group Policy is configured. On a workstation, run gpupdate /force (or restart it), then gpresult /r to see what applied.' -ForegroundColor Green
Get-GPO -All | Where-Object DisplayName -in (@('Default Domain Policy', 'Lab RDP Access', 'Workstation Security Baseline') + ($Departments | ForEach-Object { "Map $DriveLetter Drive - $_" })) |
    Select-Object DisplayName, @{ n = 'ComputerVersion'; e = { $_.Computer.DSVersion } }, @{ n = 'UserVersion'; e = { $_.User.DSVersion } }, ModificationTime |
    Format-Table -AutoSize
