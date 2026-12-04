targetScope = 'resourceGroup'

param gatewayName string
param aliasResourceName string
param agentPrincipalId string

#disable-next-line BCP081
resource gateway 'Microsoft.ApiManagement/aigateways@2025-09-01-preview' existing = {
  name: gatewayName
}

#disable-next-line BCP081
resource workspace 'Microsoft.ApiManagement/aigateways/workspaces@2025-09-01-preview' existing = {
  parent: gateway
  name: 'default'
}

#disable-next-line BCP081
resource modelAlias 'Microsoft.ApiManagement/aigateways/workspaces/aliases@2025-09-01-preview' existing = {
  parent: workspace
  name: aliasResourceName
}

var modelsUserRoleId = 'a6b68e3d-a1f0-4c60-8678-237c050cf4ea'

resource agentModelsUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: modelAlias
  name: guid(modelAlias.id, modelsUserRoleId, agentPrincipalId)
  properties: {
    principalId: agentPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', modelsUserRoleId)
  }
}
