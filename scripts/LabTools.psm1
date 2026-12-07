<#
    Helpers shared by the lab scripts. They hold the logic that is worth unit testing
    (username rules, admin-account protection, password handling) and keep it out of
    the scripts that talk to Active Directory.
#>

$script:ProtectedGroups = @(
    'Domain Admins', 'Enterprise Admins', 'Schema Admins', 'Administrators',
    'Account Operators', 'Backup Operators', 'Server Operators', 'Print Operators'
)

function Get-LabUsername {
    <#
    .SYNOPSIS
        First initial + last name, lower case, letters and digits only (Jane O'Neil -> joneil).
        Adds 2, 3, ... when the name is taken in AD or already used earlier in the same run.
    .PARAMETER Exists
        Script block that returns $true when a sAMAccountName already exists in AD.
    .PARAMETER Reserved
        Names handed out earlier in this run. The chosen name is added to it.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$FirstName,
        [Parameter(Mandatory)][string]$LastName,
        [Parameter(Mandatory)][scriptblock]$Exists,
        [System.Collections.Generic.HashSet[string]]$Reserved = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    )
    $first = ($FirstName -replace '[^a-zA-Z0-9]', '')
    $last  = ($LastName -replace '[^a-zA-Z0-9]', '')
    if (-not $first -or -not $last) { throw 'FirstName and LastName need at least one letter or digit.' }

    # sAMAccountName allows 20 characters; keep 2 spare for a numeric suffix.
    $base = ($first.Substring(0, 1) + $last).ToLowerInvariant()
    if ($base.Length -gt 18) { $base = $base.Substring(0, 18) }

    $name = $base
    $n = 1
    while ($Reserved.Contains($name) -or (& $Exists $name)) {
        $n++
        $name = "$base$n"
    }
    [void]$Reserved.Add($name)
    return $name
}

function Test-LabProtectedAccount {
    <#
    .SYNOPSIS
        Returns a reason string if scripts must not touch this account, otherwise $null.
        Help-desk scripts only manage accounts inside OU=Lab that aren't administrators.
    .PARAMETER User
        An AD user with DistinguishedName, SamAccountName, MemberOf (group DNs) and AdminCount.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$User)

    if ($User.SamAccountName -in @('Administrator', 'krbtgt', 'Guest', 'labadmin')) {
        return "$($User.SamAccountName) is a built-in or lab admin account."
    }
    if ($User.AdminCount -eq 1) {
        return "$($User.SamAccountName) is (or was) a member of a protected admin group (adminCount = 1)."
    }
    foreach ($dn in @($User.MemberOf)) {
        $cn = ($dn -split ',')[0] -replace '^CN=', ''
        if ($cn -in $script:ProtectedGroups) { return "$($User.SamAccountName) is a member of $cn." }
    }
    if ($User.DistinguishedName -notmatch ',OU=Lab,DC=') {
        return "$($User.SamAccountName) is outside the Lab OU, so these scripts don't manage it."
    }
    return $null
}

function Get-LabRandomPassword {
    <# A 36-character random password that always meets AD complexity rules. #>
    [CmdletBinding()]
    [OutputType([securestring])]
    param()
    $bytes = [byte[]]::new(24)
    # Create().GetBytes works in Windows PowerShell 5.1 (the default on Windows Server) and PowerShell 7.
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    # Base64 of 24 random bytes, plus a suffix that guarantees upper, lower, digit and symbol.
    ConvertTo-SecureString -String ([Convert]::ToBase64String($bytes) + 'aA1!') -AsPlainText -Force
}

function Resolve-LabPassword {
    <#
    .SYNOPSIS
        Returns the given SecureString, or prompts for one. Used so scripts work both
        interactively and from automation (Azure Run Command passes the value in).
    #>
    [CmdletBinding()]
    [OutputType([securestring])]
    param([securestring]$Password, [Parameter(Mandatory)][string]$Prompt)
    if ($Password -and $Password.Length -gt 0) { return $Password }
    return Read-Host -Prompt $Prompt -AsSecureString
}

function Merge-GpoExtensionName {
    <#
    .SYNOPSIS
        Merges client-side extension entries into a GPO's gPCMachineExtensionNames or
        gPCUserExtensionNames value: "[{cse}{tool}][{cse}{tool}{tool}]".
        Windows expects each list sorted by GUID, with no duplicates.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyString()][string]$Current, [string[]]$Add)
    $map = @{}
    $entries = @([regex]::Matches("$Current", '\[([^\]]+)\]') | ForEach-Object { $_.Groups[1].Value }) + @($Add)
    foreach ($entry in $entries) {
        $guids = @([regex]::Matches("$entry", '\{[0-9A-Fa-f-]{36}\}') | ForEach-Object { $_.Value.ToUpperInvariant() })
        if (-not $guids) { continue }
        if (-not $map.ContainsKey($guids[0])) { $map[$guids[0]] = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal) }
        $guids | Select-Object -Skip 1 | ForEach-Object { [void]$map[$guids[0]].Add($_) }
    }
    ($map.Keys | Sort-Object -CaseSensitive | ForEach-Object { '[' + $_ + (@($map[$_]) -join '') + ']' }) -join ''
}

function Merge-IniValue {
    <#
    .SYNOPSIS
        Sets "Key = Value" lines inside one [Section] of an INI-style file (given as lines),
        replacing existing keys and adding missing ones. Used for the security template
        (GptTmpl.inf) that holds the domain password and lockout policy.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [AllowEmptyCollection()][string[]]$Lines,
        [Parameter(Mandatory)][string]$Section,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Values
    )
    $list = [System.Collections.Generic.List[string]]::new()
    if ($Lines) { $list.AddRange([string[]]$Lines) }
    $start = $list.IndexOf("[$Section]")
    if ($start -lt 0) { $list.Add("[$Section]"); $start = $list.Count - 1 }
    foreach ($key in $Values.Keys) {
        $line = "$key = $($Values[$key])"
        $i = $start + 1
        $found = $false
        while ($i -lt $list.Count -and $list[$i] -notmatch '^\[') {
            if ($list[$i] -match "^$([regex]::Escape($key))\s*=") { $list[$i] = $line; $found = $true; break }
            $i++
        }
        if (-not $found) { $list.Insert($start + 1, $line) }
    }
    return , $list.ToArray()
}

Export-ModuleMember -Function Get-LabUsername, Test-LabProtectedAccount, Get-LabRandomPassword, Resolve-LabPassword, Merge-GpoExtensionName, Merge-IniValue
