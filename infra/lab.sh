#!/usr/bin/env bash
# Builds and manages the AD home lab in Azure. Run it in Azure Cloud Shell (Bash), which already
# has the Azure CLI and is signed in: portal.azure.com -> the >_ icon at the top.
#
#   git clone https://github.com/Avi0790/ad-home-lab && cd ad-home-lab
#   ./infra/lab.sh up        # create the VMs and build the whole domain (about 40 minutes)
#   ./infra/lab.sh status    # power state and IP addresses
#   ./infra/lab.sh stop      # deallocate both VMs (stops compute billing)
#   ./infra/lab.sh start     # start them again
#   ./infra/lab.sh destroy   # delete everything
#
# Settings can be overridden with environment variables, e.g. LOCATION=centralus ./infra/lab.sh up
set -euo pipefail

RG="${RG:-rg-adlab}"
LOCATION="${LOCATION:-southcentralus}"
DOMAIN="${DOMAIN:-lab.khadka.local}"
NETBIOS="${NETBIOS:-KHADKALAB}"
ADMIN="${ADMIN:-labadmin}"
DC_IP="10.0.50.10"
REPO_ZIP="${REPO_ZIP:-https://github.com/Avi0790/ad-home-lab/archive/refs/heads/main.zip}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

say()  { printf '\n\033[1;36m== %s\033[0m\n' "$*"; }
ok()   { printf '\033[32m%s\033[0m\n' "$*"; }
die()  { printf '\033[31m%s\033[0m\n' "$*" >&2; exit 1; }

ask_secret() { # ask_secret VAR "prompt" : reads twice, checks length, never echoes
  local first second
  while true; do
    read -r -s -p "$2: " first; echo
    [[ ${#first} -ge 12 ]] || { echo "Use at least 12 characters."; continue; }
    read -r -s -p "Type it again: " second; echo
    [[ "$first" == "$second" ]] && break
    echo "They didn't match. Try again."
  done
  printf -v "$1" '%s' "$first"
}

# Runs PowerShell on a VM with Azure "managed Run Command". Secrets go in as protected
# parameters, which Azure encrypts and does not show in the run's output or history.
# Usage: run_ps VM "label" "script" [name=value ...] [--protected name=value ...]
run_ps() {
  local vm="$1" label="$2" script="$3"; shift 3
  local name params=() protected=() mode=params
  name="lab-$(date +%s)"
  for arg in "$@"; do
    if [[ "$arg" == --protected ]]; then mode=protected; continue; fi
    if [[ $mode == params ]]; then params+=("$arg"); else protected+=("$arg"); fi
  done
  echo "  [$vm] $label"
  local args=(vm run-command create -g "$RG" --vm-name "$vm" --name "$name" --script "$script"
              --async-execution false --timeout-in-seconds 3600 --only-show-errors -o none)
  ((${#params[@]})) && args+=(--parameters "${params[@]}")
  ((${#protected[@]})) && args+=(--protected-parameters "${protected[@]}")
  az "${args[@]}" || true
  local view
  view=$(az vm run-command show -g "$RG" --vm-name "$vm" --name "$name" --instance-view -o json)
  az vm run-command delete -g "$RG" --vm-name "$vm" --name "$name" --yes --no-wait -o none 2>/dev/null || true
  jq -r '.instanceView.output // ""' <<<"$view" | sed 's/^/    /'
  local state code err
  state=$(jq -r '.instanceView.executionState' <<<"$view")
  code=$(jq -r '.instanceView.exitCode // 0' <<<"$view")
  err=$(jq -r '.instanceView.error // ""' <<<"$view")
  if [[ "$state" != "Succeeded" || "$code" != "0" ]]; then
    [[ -n "$err" ]] && printf '%s\n' "$err" | sed 's/^/    ! /' >&2
    return 1
  fi
}

wait_for_ad() {
  echo "  Waiting for DC01 to restart as a domain controller (5-15 minutes)..."
  for _ in $(seq 1 40); do
    if run_ps DC01 "checking Active Directory" 'Import-Module ActiveDirectory; (Get-ADDomain).DNSRoot' >/dev/null 2>&1; then
      ok "  Active Directory is up."
      return 0
    fi
    sleep 30
  done
  die "DC01 didn't come back as a domain controller. Check it in the portal (Boot diagnostics)."
}

# PowerShell run on the VMs. Each fetches the scripts from GitHub, so they match the repo.
PS_FETCH='param([string]$RepoZip)
$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$zip = "$env:TEMP\ad-home-lab.zip"
Invoke-WebRequest -UseBasicParsing -Uri $RepoZip -OutFile $zip
Remove-Item C:\ad-home-lab -Recurse -Force -ErrorAction SilentlyContinue
Expand-Archive $zip -DestinationPath $env:TEMP\ad-home-lab-src -Force
Move-Item (Get-ChildItem $env:TEMP\ad-home-lab-src -Directory | Select-Object -First 1).FullName C:\ad-home-lab
Remove-Item $env:TEMP\ad-home-lab-src -Recurse -Force
Get-ChildItem C:\ad-home-lab\scripts\*.ps1, C:\ad-home-lab\scripts\*.psm1 | Unblock-File
"Scripts copied to C:\ad-home-lab"'

PS_PROMOTE='param([string]$DomainName, [string]$NetbiosName, [string]$DsrmPassword)
Set-Location C:\ad-home-lab\scripts
$ErrorActionPreference = "Stop"
$dsrm = ConvertTo-SecureString $DsrmPassword -AsPlainText -Force
Install-WindowsFeature AD-Domain-Services -IncludeManagementTools | Out-Null
Install-ADDSForest -DomainName $DomainName -DomainNetbiosName $NetbiosName -InstallDns `
  -SafeModeAdministratorPassword $dsrm -NoRebootOnCompletion -Force | Out-Null
# Run Command waits for this script to finish, so restart a few seconds after it returns.
Start-Process powershell -ArgumentList "-NoProfile -Command Start-Sleep 10; Restart-Computer -Force" -WindowStyle Hidden
"Forest $DomainName created; restarting"'

PS_CONFIGURE='param([string]$TempPassword)
$ErrorActionPreference = "Stop"
Set-Location C:\ad-home-lab\scripts
.\03-Configure-DNS-DHCP.ps1 -Azure
.\04-Build-OUStructure.ps1
.\05-Configure-GPOs.ps1 -AllowRdpWithoutNla
$temp = ConvertTo-SecureString $TempPassword -AsPlainText -Force
.\New-LabUser.ps1 -CsvPath ..\data\new-hires.csv -TemporaryPassword $temp'

PS_JOIN='param([string]$DomainName, [string]$User, [string]$Password)
$cred = [pscredential]::new($User, (ConvertTo-SecureString $Password -AsPlainText -Force))
for ($i = 1; $i -le 10; $i++) {
  try { Resolve-DnsName $DomainName -ErrorAction Stop | Out-Null; break }
  catch { "DNS not ready yet ($i)"; ipconfig /renew | Out-Null; Start-Sleep 15 }
}
Add-Computer -DomainName $DomainName -Credential $cred -Force -ErrorAction Stop
Start-Process powershell -ArgumentList "-NoProfile -Command Start-Sleep 10; Restart-Computer -Force" -WindowStyle Hidden
"Joined $DomainName; restarting"'

PS_VERIFY='Set-Location C:\ad-home-lab\scripts
$results = .\Test-LabBuild.ps1 | Where-Object { $_.PSObject.Properties.Name -contains "Result" }
.\Get-LabReport.ps1 | Out-Null
"Report saved under C:\ad-home-lab\reports"
if ($results | Where-Object Result -eq "FAIL") { exit 1 }'

cmd_up() {
  command -v az >/dev/null || die "Azure CLI not found. Run this in Azure Cloud Shell."
  command -v jq >/dev/null || die "jq not found."
  az account show -o none 2>/dev/null || die "Not signed in. Run: az login"

  say "AD home lab: $DOMAIN in $RG ($LOCATION)"
  echo "This creates 2 Windows Server VMs (B2s). They cost money while running; both shut down"
  echo "automatically at 11 PM Central, and './infra/lab.sh stop' stops them sooner."
  echo
  read -r -p "Your home public IP (search 'what is my ip' on your Mac; Remote Desktop will only accept it): " MYIP
  [[ "$MYIP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "That doesn't look like an IPv4 address."
  ask_secret ADMIN_PW "Password for '$ADMIN' (local admin, then domain admin)"
  ask_secret DSRM_PW "Directory Services Restore Mode password (AD recovery)"
  ask_secret TEMP_PW "Temporary password for the new users (they must change it)"
  read -r -p "Create the lab now? [y/N] " go
  [[ "$go" =~ ^[Yy] ]] || exit 0

  say "1/6 Azure resources (about 5 minutes)"
  az group create -n "$RG" -l "$LOCATION" -o none
  # The password goes in a private temporary file, not on the command line.
  local params; params=$(mktemp); chmod 600 "$params"
  jq -n --arg u "$ADMIN" --arg p "$ADMIN_PW" --arg ip "$MYIP" \
    '{adminUsername:{value:$u}, adminPassword:{value:$p}, allowedRdpIp:{value:$ip}}' > "$params"
  az deployment group create -g "$RG" -n adlab -f "$HERE/main.bicep" -p "@$params" -o none --only-show-errors \
    || { rm -f "$params"; die "Deployment failed. If the VM size isn't available, try LOCATION=centralus."; }
  rm -f "$params"
  ok "  VNet, NSG (RDP from $MYIP only), DC01 at $DC_IP, CLIENT01, auto-shutdown"

  say "2/6 Domain controller (about 15 minutes)"
  run_ps DC01 "copying scripts" "$PS_FETCH" "RepoZip=$REPO_ZIP" >/dev/null
  run_ps DC01 "installing AD DS and creating $DOMAIN" "$PS_PROMOTE" "DomainName=$DOMAIN" "NetbiosName=$NETBIOS" \
    --protected "DsrmPassword=$DSRM_PW"
  sleep 60
  wait_for_ad

  say "3/6 DNS, OUs, groups, shares, Group Policy, users"
  run_ps DC01 "running scripts 03, 04, 05 and New-LabUser" "$PS_CONFIGURE" --protected "TempPassword=$TEMP_PW"

  say "4/6 Point the virtual network's DNS at DC01"
  az network vnet update -g "$RG" -n vnet-adlab --dns-servers "$DC_IP" -o none
  az vm restart -g "$RG" -n CLIENT01 -o none
  ok "  VNet DNS = $DC_IP; CLIENT01 restarted to pick it up"

  say "5/6 Join CLIENT01 to the domain"
  run_ps CLIENT01 "joining $DOMAIN" "$PS_JOIN" "DomainName=$DOMAIN" "User=$NETBIOS\\$ADMIN" --protected "Password=$ADMIN_PW"
  sleep 120

  say "6/6 Verify"
  run_ps DC01 "Test-LabBuild and Get-LabReport" "$PS_VERIFY" || echo "Some checks failed; see above."
  unset ADMIN_PW DSRM_PW TEMP_PW
  cmd_status
  cat <<EOF

Next, on your Mac (Windows App -> Add PC):
  DC01      $(ip_of DC01)   sign in as $NETBIOS\\$ADMIN
  CLIENT01  $(ip_of CLIENT01)   sign in as $NETBIOS\\ppatel (temporary password, then change it)
Then follow README Phases 5-6 to test Group Policy and the help-desk scenarios.
Stop the VMs when you're done:  ./infra/lab.sh stop
EOF
}

ip_of() { az network public-ip show -g "$RG" -n "pip-$(tr '[:upper:]' '[:lower:]' <<<"$1")" --query ipAddress -o tsv 2>/dev/null || echo "?"; }

cmd_status() {
  say "Status of $RG"
  az vm list -g "$RG" -d --query "[].{VM:name, Power:powerState, PublicIP:publicIps, PrivateIP:privateIps}" -o table
}

cmd_stop()  { say "Deallocating VMs (compute billing stops)"; az vm deallocate -g "$RG" -n DC01 --no-wait; az vm deallocate -g "$RG" -n CLIENT01 --no-wait; ok "Stopping. Check with: ./infra/lab.sh status"; }
cmd_start() { say "Starting DC01 first, then CLIENT01"; az vm start -g "$RG" -n DC01 -o none; az vm start -g "$RG" -n CLIENT01 -o none; cmd_status; }

cmd_destroy() {
  say "Delete resource group $RG and everything in it"
  read -r -p "Type the resource group name to confirm: " typed
  [[ "$typed" == "$RG" ]] || die "Not deleted."
  az group delete -n "$RG" --yes --no-wait
  ok "Deleting in the background. It takes a few minutes."
}

case "${1:-}" in
  up) cmd_up ;;
  status) cmd_status ;;
  stop) cmd_stop ;;
  start) cmd_start ;;
  destroy) cmd_destroy ;;
  *) sed -n '2,13p' "$0"; exit 1 ;;
esac
