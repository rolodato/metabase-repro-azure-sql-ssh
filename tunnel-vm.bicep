// SSH tunnel host INSIDE the MI VNet: a small VM with a public IP.
// Needed to reach the MI's private endpoint (<mi>.<zone>.database.windows.net:1433),
// which is only routable from inside the VNet. ACI cannot have both a VNet NIC and a public IP.
param location string
param vnetName string
param subnetName string = 'tunnel-subnet'
param sshPublicKey string
param vmSize string = 'Standard_D2als_v6'   // B-series is capacity-restricted in centralus
param adminUsername string = 'azureuser'
var tags = { purpose: 'sqlserver-ssh-tunnel-repro' }

resource nsg 'Microsoft.Network/networkSecurityGroups@2023-11-01' = {
  name: 'mb-tunnel-nsg'
  location: location
  tags: tags
  properties: {
    securityRules: [ {
      name: 'allow-ssh'
      properties: { priority: 1000, direction: 'Inbound', access: 'Allow', protocol: 'Tcp', sourcePortRange: '*', destinationPortRange: '22', sourceAddressPrefix: 'Internet', destinationAddressPrefix: '*' }
    } ]
  }
}
resource pip 'Microsoft.Network/publicIPAddresses@2023-11-01' = {
  name: 'mb-tunnel-pip'
  location: location
  tags: tags
  sku: { name: 'Standard' }
  properties: { publicIPAllocationMethod: 'Static' }
}
resource nic 'Microsoft.Network/networkInterfaces@2023-11-01' = {
  name: 'mb-tunnel-nic'
  location: location
  tags: tags
  properties: {
    networkSecurityGroup: { id: nsg.id }
    ipConfigurations: [ {
      name: 'ipconfig1'
      properties: {
        subnet: { id: resourceId('Microsoft.Network/virtualNetworks/subnets', vnetName, subnetName) }
        publicIPAddress: { id: pip.id }
        privateIPAllocationMethod: 'Dynamic'
      }
    } ]
  }
}
resource vm 'Microsoft.Compute/virtualMachines@2024-07-01' = {
  name: 'mb-tunnel-vm'
  location: location
  tags: tags
  properties: {
    hardwareProfile: { vmSize: vmSize }
    storageProfile: {
      imageReference: { publisher: 'Canonical', offer: '0001-com-ubuntu-server-jammy', sku: '22_04-lts-gen2', version: 'latest' }
      osDisk: { createOption: 'FromImage', managedDisk: { storageAccountType: 'Standard_LRS' } }
    }
    osProfile: {
      computerName: 'mb-tunnel-vm'
      adminUsername: adminUsername
      linuxConfiguration: {
        disablePasswordAuthentication: true
        ssh: { publicKeys: [ { path: '/home/${adminUsername}/.ssh/authorized_keys', keyData: sshPublicKey } ] }
      }
    }
    networkProfile: { networkInterfaces: [ { id: nic.id } ] }
  }
}

output publicIp string = pip.properties.ipAddress
output sshUser string = adminUsername
