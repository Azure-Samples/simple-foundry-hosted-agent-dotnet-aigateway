targetScope = 'resourceGroup'

param location string
param gatewayLocation string = location
@allowed([
  ''
  'eastus'
  'eastus2'
  'westus'
  'westus2'
  'westus3'
  'westcentralus'
  'centralus'
  'southcentralus'
  'swedencentral'
  'japaneast'
  'westeurope'
  'northeurope'
  'uksouth'
])
@description('Optional region for gateway Application Insights and Log Analytics. Must support Microsoft.Monitor/accounts. Existing monitoring resources cannot move regions.')
param monitoringLocation string = ''
param gatewayName string
param tags object = {}
param enableMonitoring bool = false
param deployApimGatewayViaBicep bool = true
param appInsightsName string = '${gatewayName}-insights'
param logAnalyticsWorkspaceName string = take('${gatewayName}-logs', 63)
param deployFoundryProvider bool = false
param foundryProviderName string = 'foundry'
param foundryProviderDisplayName string = 'Foundry'
param foundryProviderDescription string = ''
param foundryEndpoint string = ''
param foundryResourceIds array = []
param foundryManagedIdentityResource string = 'https://cognitiveservices.azure.com/'
param foundryModels array = []
param modelAliasesConfig array = []
param foundryAgentsResourceGroupName string = resourceGroup().name
param foundryAgentsAccountName string = ''
param foundryAgentsProjectName string = ''
param principalId string = ''
@description('Optional resource ID of an existing subnet in the same subscription and region, delegated to Microsoft.App/environments, for outbound VNet integration.')
param backendSubnetResourceId string = ''
@description('Optional CIDR ranges allowed to call registered models via an inline ipFilter policy. Leave empty to allow all caller IPs.')
param allowedCallerCidrRanges array = []
@secure()
param toolServerConfigs object = {}

var aiGatewayApiVersion = '2026-11-01'
var appInsightsApiVersion = '2020-02-02'
var logAnalyticsApiVersion = '2023-09-01'
var telemetryWorkspaceName = 'default'
// Native OTLP ingestion creates a managed Microsoft.Monitor/accounts resource.
var supportedMonitoringLocations = [
  'eastus'
  'australiacentral'
  'australiaeast'
  'australiasoutheast'
  'austriaeast'
  'belgiumcentral'
  'brazilsouth'
  'canadacentral'
  'canadaeast'
  'centralindia'
  'centralus'
  'chilecentral'
  'denmarkeast'
  'eastasia'
  'eastus2'
  'francecentral'
  'germanywestcentral'
  'southeastasia3'
  'indiasouthcentral'
  'indonesiacentral'
  'israelcentral'
  'italynorth'
  'japaneast'
  'japanwest'
  'jioindiacentral'
  'jioindiawest'
  'koreacentral'
  'koreasouth'
  'malaysiawest'
  'mexicocentral'
  'newzealandnorth'
  'northeurope'
  'norwayeast'
  'polandcentral'
  'southafricanorth'
  'southcentralus'
  'southeastasia'
  'southindia'
  'spaincentral'
  'swedencentral'
  'switzerlandnorth'
  'taiwannorth'
  'uaenorth'
  'uksouth'
  'ukwest'
  'westcentralus'
  'westeurope'
  'westus'
  'westus2'
  'westus3'
  'eastus2euap'
  'centraluseuap'
]
var defaultMonitoringLocation = contains(supportedMonitoringLocations, gatewayLocation) ? gatewayLocation : 'centralus'
var effectiveMonitoringLocation = !empty(monitoringLocation) ? monitoringLocation : (contains(supportedMonitoringLocations, location) ? location : defaultMonitoringLocation)
var aiGatewayModelsUserRoleDefinitionId = 'a6b68e3d-a1f0-4c60-8678-237c050cf4ea'
var normalizedFoundryEndpoint = endsWith(foundryEndpoint, '/') ? foundryEndpoint : '${foundryEndpoint}/'
var optionalIpFilterPolicies = empty(allowedCallerCidrRanges)
  ? []
  : [
      {
        type: 'ipFilter'
        action: 'Allow'
        cidrRanges: allowedCallerCidrRanges
      }
    ]
#disable-next-line BCP081
resource aiGateway 'Microsoft.ApiManagement/aigateways@2026-11-01' = if (deployApimGatewayViaBicep) {
  name: gatewayName
  location: gatewayLocation
  tags: tags
  identity: {
    type: 'SystemAssigned'
  }
  sku: {
    name: 'Standard'
  }
  properties: empty(backendSubnetResourceId)
    ? {}
    : {
        backend: {
          subnet: {
            id: backendSubnetResourceId
          }
        }
      }
}

#disable-next-line BCP081
resource defaultWorkspace 'Microsoft.ApiManagement/aigateways/workspaces@2026-11-01' existing = if (deployApimGatewayViaBicep) {
  parent: aiGateway
  name: telemetryWorkspaceName
}

module foundryUserRoleAssignments './foundry-user-role.bicep' = [for (foundryResourceId, i) in foundryResourceIds: if (deployFoundryProvider && deployApimGatewayViaBicep) {
  name: 'foundry-rbac-${i}-${uniqueString(foundryResourceId, gatewayName)}'
  scope: resourceGroup(split(foundryResourceId, '/')[2], split(foundryResourceId, '/')[4])
  params: {
    foundryAccountName: last(split(foundryResourceId, '/'))
    gatewayPrincipalId: aiGateway!.identity.principalId
    gatewayResourceId: aiGateway!.id
  }
}]

resource logAnalyticsWorkspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' = if (enableMonitoring) {
  name: logAnalyticsWorkspaceName
  location: effectiveMonitoringLocation
  tags: tags
  properties: {
    retentionInDays: 30
    features: {
      enableLogAccessUsingOnlyResourcePermissions: true
    }
    sku: {
      name: 'PerGB2018'
    }
  }
}

resource gatewayAppInsights 'Microsoft.Insights/components@2020-02-02' = if (enableMonitoring) {
  name: appInsightsName
  location: effectiveMonitoringLocation
  kind: 'web'
  tags: tags
  properties: {
    Application_Type: 'web'
    WorkspaceResourceId: logAnalyticsWorkspace.id
    #disable-next-line BCP037
    AzureMonitorWorkspaceIngestionMode: 'Enabled'
  }
}

#disable-next-line BCP081
resource foundryProvider 'Microsoft.ApiManagement/aigateways/workspaces/modelProviders@2026-11-01' = if (deployFoundryProvider && deployApimGatewayViaBicep) {
  parent: defaultWorkspace
  name: foundryProviderName
  dependsOn: [
    foundryUserRoleAssignments
  ]
  properties: {
    modelProviderType: 'Foundry'
    displayName: foundryProviderDisplayName
    description: empty(foundryProviderDescription) ? null : foundryProviderDescription
    foundry: {
      endpoint: {
        url: normalizedFoundryEndpoint
      }
      resourceIds: foundryResourceIds
    }
    authentication: {
      managedIdentity: {
        resource: foundryManagedIdentityResource
      }
    }
  }
}

#disable-next-line BCP081
resource foundryCatalogModels 'Microsoft.ApiManagement/aigateways/workspaces/modelProviders/models@2026-11-01' = [for model in foundryModels: if (deployFoundryProvider && deployApimGatewayViaBicep) {
  parent: foundryProvider
  name: model.armName
  properties: {
    description: model.?description ?? null
    displayName: model.modelName
    supportedEndpoints: model.supportedEndpoints
    deployment: {
      resourceId: model.resourceId
      modelName: last(split(model.resourceId, '/'))
      modelVersion: model.?modelVersion ?? null
    }
    policies: model.?policies ?? concat(
      [
        {
          type: 'tokenLimit'
          period: 'minute'
          count: model.?tokenLimit ?? 10000
          counterKey: [
            'identity'
          ]
        }
        {
          id: 'monthly-caller-budget'
          type: 'costLimit'
          period: 'month'
          amount: model.?costLimit ?? 10
          counterKey: [
            'identity'
          ]
        }
        {
          type: 'contentSafety'
          hateSeverity: model.?contentSafetySeverity ?? 'Medium'
          selfHarmSeverity: model.?contentSafetySeverity ?? 'Medium'
          sexualSeverity: model.?contentSafetySeverity ?? 'Medium'
          violenceSeverity: model.?contentSafetySeverity ?? 'Medium'
        }
      ],
      optionalIpFilterPolicies
    )
  }
}]

#disable-next-line BCP081
resource modelAliases 'Microsoft.ApiManagement/aigateways/workspaces/aliases@2026-11-01' = [for alias in modelAliasesConfig: if (deployFoundryProvider && deployApimGatewayViaBicep) {
  parent: defaultWorkspace
  name: alias.armName
  dependsOn: [
    foundryCatalogModels
  ]
  properties: {
    aliasName: alias.aliasName
    description: alias.?description ?? null
    backendModels: [for target in alias.backendModels: {
      resourceId: resourceId(
        'Microsoft.ApiManagement/aigateways/workspaces/modelProviders/models',
        gatewayName,
        telemetryWorkspaceName,
        foundryProviderName,
        target.modelArmName
      )
      priority: target.priority
      weight: target.weight
    }]
  }
}]

#disable-next-line BCP081
resource toolServers 'Microsoft.ApiManagement/aigateways/workspaces/toolServers@2026-11-01' = [for config in items(toolServerConfigs): if (deployApimGatewayViaBicep) {
  parent: defaultWorkspace
  name: config.key
  properties: config.value
}]

resource aiGatewayDeveloperUserRoleAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (deployFoundryProvider && deployApimGatewayViaBicep && !empty(modelAliasesConfig) && !empty(principalId)) {
  scope: modelAliases[0]
  name: guid(modelAliases[0].id, aiGatewayModelsUserRoleDefinitionId, principalId)
  properties: {
    principalId: principalId
    principalType: 'User'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', aiGatewayModelsUserRoleDefinitionId)
  }
}

var runtimeHostname = deployApimGatewayViaBicep ? (aiGateway!.properties.?frontend.?defaultHostname ?? replace(aiGateway!.properties.?gatewayUrl ?? '', 'https://', '')) : ''

module githubConnection '../foundry-agents/github-connection.bicep' = if (deployApimGatewayViaBicep && !empty(foundryAgentsProjectName)) {
  name: 'github-connection-${uniqueString(gatewayName, foundryAgentsProjectName)}'
  scope: resourceGroup(foundryAgentsResourceGroupName)
  params: {
    aiServicesName: foundryAgentsAccountName
    aiProjectName: foundryAgentsProjectName
    gatewayUrl: 'https://${runtimeHostname}'
  }
}

var modelAliasResourceIds = [for alias in modelAliasesConfig: resourceId('Microsoft.ApiManagement/aigateways/workspaces/aliases', gatewayName, telemetryWorkspaceName, alias.armName)]

output apimGatewayId string = resourceId('Microsoft.ApiManagement/aigateways', gatewayName)
output appInsightsId string = enableMonitoring ? gatewayAppInsights.id : ''
output appInsightsName string = enableMonitoring ? gatewayAppInsights.name : ''
output logAnalyticsWorkspaceId string = enableMonitoring ? logAnalyticsWorkspace.id : ''
output logAnalyticsWorkspaceName string = enableMonitoring ? logAnalyticsWorkspace.name : ''
output runtimeHostname string = runtimeHostname
output gatewayPrincipalId string = deployApimGatewayViaBicep ? aiGateway!.identity.principalId : ''
output foundryUserRoleAssignmentName string = deployFoundryProvider && deployApimGatewayViaBicep && !empty(foundryResourceIds) ? foundryUserRoleAssignments[0]!.outputs.roleAssignmentName : ''
output modelAliasIds array = deployFoundryProvider && deployApimGatewayViaBicep ? modelAliasResourceIds : []
output defaultModelAliasName string = !empty(modelAliasesConfig) ? modelAliasesConfig[0].aliasName : ''
output defaultModelAliasResourceName string = !empty(modelAliasesConfig) ? modelAliasesConfig[0].armName : ''
output gatewayLocation string = gatewayLocation
output apiVersions object = {
  aiGateway: aiGatewayApiVersion
  appInsights: appInsightsApiVersion
  logAnalytics: logAnalyticsApiVersion
}
