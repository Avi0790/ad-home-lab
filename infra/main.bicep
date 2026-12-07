// Azure resources for the AD home lab: one virtual network, a domain controller (DC01) with a
// static private IP, and a domain-joined "workstation" (CLIENT01). Deployed by infra/lab.sh.

@description('Azure region, e.g. southcentralus or centralus.')
param location string = resourceGroup().location

@description('Local admin username on both VMs. It becomes the domain admin after promotion.')
param adminUsername string = 'labadmin'

@secure()
@description('Admin password (12+ characters with upper, lower, digit and symbol).')
param adminPassword string

@description('Your public IP address. Remote Desktop is only allowed from here.')
param allowedRdpIp string

@description('DNS servers for the virtual network. Empty = Azure DNS. Set to the DC IP after promotion.')
param dnsServers array = []

param vmSize string = 'Standard_B2s'
param dcPrivateIp string = '10.0.50.10'

@description('Daily auto-shutdown time (24h, HHmm) so a forgotten VM stops billing.')
param shutdownTime string = '2300'
param shutdownTimeZone string = 'Central Standard Time'

var image = {
  publisher: 'MicrosoftWindowsServer'
  offer: 'WindowsServer'
  sku: '2025-datacenter-g2' // Desktop Experience (GUI), Gen2
  version: 'latest'
}
var vms = [
  { name: 'DC01', staticIp: dcPrivateIp, role: 'Domain controller: AD DS, DNS, file shares' }
  { name: 'CLIENT01', staticIp: '', role: 'Domain-joined workstation' }
]

resource nsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: 'nsg-adlab'
  location: location
  properties: {
    securityRules: [
      {
        name: 'Allow-RDP-from-my-IP'
        properties: {
          priority: 100
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefix: '${allowedRdpIp}/32'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '3389'
        }
      }
    ]
  }
}

resource vnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: 'vnet-adlab'
  location: location
  properties: {
    addressSpace: { addressPrefixes: [ '10.0.0.0/16' ] }
    dhcpOptions: { dnsServers: dnsServers }
    subnets: [
      {
        name: 'snet-lab'
        properties: {
          addressPrefix: '10.0.50.0/24'
          networkSecurityGroup: { id: nsg.id }
        }
      }
    ]
  }
}

resource pip 'Microsoft.Network/publicIPAddresses@2024-05-01' = [for vm in vms: {
  name: 'pip-${toLower(vm.name)}'
  location: location
  sku: { name: 'Standard' }
  properties: { publicIPAllocationMethod: 'Static' }
}]

resource nic 'Microsoft.Network/networkInterfaces@2024-05-01' = [for (vm, i) in vms: {
  name: 'nic-${toLower(vm.name)}'
  location: location
  properties: {
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          subnet: { id: vnet.properties.subnets[0].id }
          privateIPAllocationMethod: empty(vm.staticIp) ? 'Dynamic' : 'Static'
          privateIPAddress: empty(vm.staticIp) ? null : vm.staticIp
          publicIPAddress: { id: pip[i].id }
        }
      }
    ]
  }
}]

resource machine 'Microsoft.Compute/virtualMachines@2024-07-01' = [for (vm, i) in vms: {
  name: vm.name
  location: location
  tags: { role: vm.role }
  properties: {
    hardwareProfile: { vmSize: vmSize }
    osProfile: {
      computerName: vm.name
      adminUsername: adminUsername
      adminPassword: adminPassword
      windowsConfiguration: { provisionVMAgent: true, enableAutomaticUpdates: true, timeZone: shutdownTimeZone }
    }
    storageProfile: {
      imageReference: image
      osDisk: {
        name: 'osdisk-${toLower(vm.name)}'
        createOption: 'FromImage'
        managedDisk: { storageAccountType: 'StandardSSD_LRS' }
        deleteOption: 'Delete'
      }
    }
    networkProfile: { networkInterfaces: [ { id: nic[i].id, properties: { deleteOption: 'Delete' } } ] }
    securityProfile: { securityType: 'TrustedLaunch', uefiSettings: { secureBootEnabled: true, vTpmEnabled: true } }
  }
}]

resource shutdown 'Microsoft.DevTestLab/schedules@2018-09-15' = [for (vm, i) in vms: {
  name: 'shutdown-computevm-${vm.name}'
  location: location
  properties: {
    status: 'Enabled'
    taskType: 'ComputeVmShutdownTask'
    dailyRecurrence: { time: shutdownTime }
    timeZoneId: shutdownTimeZone
    targetResourceId: machine[i].id
    notificationSettings: { status: 'Disabled' }
  }
}]

output dcPublicIp string = pip[0].properties.ipAddress
output clientPublicIp string = pip[1].properties.ipAddress
