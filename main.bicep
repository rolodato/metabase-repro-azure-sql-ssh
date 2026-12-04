// Deploys everything needed to reproduce the Metabase + SSH-tunnel + Azure SQL issue:
//   1. a regular Azure SQL Database   (the "normal" SQL server)
//   2. an Azure SQL Managed Instance   (public endpoint, where the problem shows up)
//   3. an SSH tunnel host (a public container) that both sit behind
//   4. a second SSH tunnel host, a VM INSIDE the MI VNet, for the MI *private* endpoint (:1433)
// You drive the actual Metabase connections yourself; this only builds the infra.
//
//   az group create -n mb-sql-tunnel-repro -l centralus
//   ssh-keygen -t rsa -b 3072 -m PEM -f mb_tunnel -N ''
//   az deployment group create -g mb-sql-tunnel-repro -f main.bicep \
//       -p sshPublicKey="$(cat mb_tunnel.pub)" adminPassword='<16+ char password>'
// MI creation takes ~30 min; add --no-wait and poll `az sql mi show -g <rg> -n <name>`.

@description('Region. New SQL servers / MIs are capacity-closed in some big regions; centralus has worked.')
param location string = resourceGroup().location

@description('Admin login, used for BOTH the SQL Database server and the Managed Instance.')
param adminLogin string = 'mbadmin'

@secure()
@description('Admin password for both servers. 16-128 chars, 3 of {upper,lower,digit,symbol}.')
param adminPassword string

@description('OpenSSH public key authorized on the tunnel host. Generate: ssh-keygen -t rsa -b 3072 -m PEM -f mb_tunnel -N ""')
param sshPublicKey string

@description('Source allowed to the MI public endpoint (port 3342): a service tag ("Internet", "AzureCloud") or a single CIDR. Default "Internet" works for both the tunnel host and a direct Metabase connection; tighten to your tunnel host egress + Metabase egress IPs for anything real.')
param miAllowedSource string = 'Internet'

@description('Enable the MI public data endpoint (<name>.public.<zone>.database.windows.net:3342). Off = VNet-local endpoint only.')
param miPublicEndpoint bool = false

@allowed([ 'Proxy', 'Redirect' ])
@description('MI connection type for the VNet-local endpoint. Redirect (the Azure default) breaks SSH tunnels: the driver reconnects to the node IP outside the tunnel. Proxy keeps everything on :1433 through the gateway. The public endpoint is always proxy.')
param miConnectionType string = 'Redirect'

@description('Use the free Azure SQL Database offer ($0). One free DB per subscription+region; set false if already used.')
param useFreeDb bool = true

param sqlServerName string = 'mbsql-${uniqueString(resourceGroup().id)}'
param miName string = 'mbmi-${uniqueString(resourceGroup().id)}'

var tags = { purpose: 'sqlserver-ssh-tunnel-repro' }

// ---------------- 1. Regular Azure SQL Database (serverless) ----------------
resource sqlServer 'Microsoft.Sql/servers@2025-01-01' = {
  name: sqlServerName
  location: location
  tags: tags
  properties: {
    administratorLogin: adminLogin
    administratorLoginPassword: adminPassword
    publicNetworkAccess: 'Enabled'
    minimalTlsVersion: '1.2'
  }
}
resource sqlDb 'Microsoft.Sql/servers/databases@2025-01-01' = {
  parent: sqlServer
  name: 'repro'
  location: location
  sku: { name: 'GP_S_Gen5', tier: 'GeneralPurpose', family: 'Gen5', capacity: 2 }
  properties: {
    autoPauseDelay: 60
    useFreeLimit: useFreeDb
    freeLimitExhaustionBehavior: useFreeDb ? 'AutoPause' : null
    requestedBackupStorageRedundancy: 'Local'
  }
}
// Proxy = the gateway routes on the client-supplied server name, which is what the tunnel breaks.
resource sqlConnPolicy 'Microsoft.Sql/servers/connectionPolicies@2025-01-01' = {
  parent: sqlServer
  name: 'default'
  properties: { connectionType: 'Proxy' }
}
// Let Azure-internal clients (the tunnel container) reach the DB.
resource sqlAllowAzure 'Microsoft.Sql/servers/firewallRules@2025-01-01' = {
  parent: sqlServer
  name: 'AllowAllAzureServices'
  properties: { startIpAddress: '0.0.0.0', endIpAddress: '0.0.0.0' }
}

// ---------------- 2. Managed Instance (+ required networking) ----------------
resource nsg 'Microsoft.Network/networkSecurityGroups@2023-11-01' = {
  name: 'mbmi-nsg'
  location: location
  tags: tags
  properties: {
    securityRules: [
      {
        name: 'allow-public-endpoint-3342'
        properties: {
          priority: 1000
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourcePortRange: '*'
          destinationPortRange: '3342'
          sourceAddressPrefix: miAllowedSource
          destinationAddressPrefix: '*'
        }
      }
    ]
  }
}
resource rt 'Microsoft.Network/routeTables@2023-11-01' = {
  name: 'mbmi-rt'
  location: location
  tags: tags
}
resource vnet 'Microsoft.Network/virtualNetworks@2023-11-01' = {
  name: 'mbmi-vnet'
  location: location
  tags: tags
  properties: {
    addressSpace: { addressPrefixes: [ '10.0.0.0/16' ] }
    subnets: [
      {
        name: 'mi-subnet'
        properties: {
          addressPrefix: '10.0.0.0/27'
          delegations: [ { name: 'miDelegation', properties: { serviceName: 'Microsoft.Sql/managedInstances' } } ]
          networkSecurityGroup: { id: nsg.id }
          routeTable: { id: rt.id }
        }
      }
      // Second subnet for the in-VNet tunnel VM (needed to reach the MI *private* endpoint).
      { name: 'tunnel-subnet', properties: { addressPrefix: '10.0.1.0/24' } }
    ]
  }
}
resource mi 'Microsoft.Sql/managedInstances@2023-08-01' = {
  name: miName
  location: location
  tags: tags
  sku: { name: 'GP_Gen5', tier: 'GeneralPurpose', family: 'Gen5', capacity: 4 }
  properties: {
    administratorLogin: adminLogin
    administratorLoginPassword: adminPassword
    subnetId: '${vnet.id}/subnets/mi-subnet'
    licenseType: 'BasePrice'
    storageSizeInGB: 32
    vCores: 4
    publicDataEndpointEnabled: miPublicEndpoint
    proxyOverride: miConnectionType
    requestedBackupStorageRedundancy: 'Local'
  }
}

// ---------------- 3. SSH tunnel host (public container) ----------------
// Vanilla OpenSSH so TCP forwarding is on by default; key-only auth.
resource sshd 'Microsoft.ContainerInstance/containerGroups@2023-05-01' = {
  name: 'mb-sshd'
  location: location
  tags: tags
  properties: {
    osType: 'Linux'
    restartPolicy: 'Always'
    ipAddress: { type: 'Public', ports: [ { protocol: 'TCP', port: 2222 } ] }
    containers: [
      {
        name: 'sshd'
        properties: {
          image: 'mcr.microsoft.com/mirror/docker/library/ubuntu:22.04'
          ports: [ { protocol: 'TCP', port: 2222 } ]
          resources: { requests: { cpu: 1, memoryInGB: 1 } }
          environmentVariables: [ { name: 'PUBKEY', value: sshPublicKey } ]
          command: [
            'bash'
            '-lc'
            'set -e; apt-get update -qq; DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openssh-server >/dev/null; mkdir -p /root/.ssh /run/sshd; printf %s "$PUBKEY" > /root/.ssh/authorized_keys; chmod 700 /root/.ssh; chmod 600 /root/.ssh/authorized_keys; exec /usr/sbin/sshd -D -e -p 2222 -o AllowTcpForwarding=yes -o PermitRootLogin=prohibit-password'
          ]
        }
      }
    ]
  }
}

// ---------------- outputs: what to type into Metabase ----------------
var miZone = split(mi.properties.fullyQualifiedDomainName, '.')[1]
// ---------------- 4. SSH tunnel host INSIDE the VNet (VM) ----------------
// The MI private endpoint <mi>.<zone>.database.windows.net:1433 only resolves/routes inside the VNet,
// so the public ACI host above cannot reach it. This VM can. See tunnel-vm.bicep.
module tunnelVm 'tunnel-vm.bicep' = {
  name: 'tunnel-vm'
  params: { location: location, vnetName: vnet.name, sshPublicKey: sshPublicKey }
}

output regular_sql_host string = sqlServer.properties.fullyQualifiedDomainName
output regular_sql_port int = 1433
output regular_sql_server_shortname string = sqlServerName   // the @suffix for the SQL DB username
output managed_instance_host string = miPublicEndpoint ? '${miName}.public.${miZone}.database.windows.net' : ''   // empty when the public endpoint is off
output managed_instance_port int = 3342
output managed_instance_shortname string = miName            // the @suffix for the MI username / login name
output ssh_tunnel_host string = sshd.properties.ipAddress.ip
output ssh_tunnel_port int = 2222
output ssh_tunnel_user string = 'root'
output admin_login string = adminLogin
output managed_instance_private_host string = mi.properties.fullyQualifiedDomainName   // :1433, VNet-only
output vnet_tunnel_host string = tunnelVm.outputs.publicIp                              // ssh user azureuser, port 22
