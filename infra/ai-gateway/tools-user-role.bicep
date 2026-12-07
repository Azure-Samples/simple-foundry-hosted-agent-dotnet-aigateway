targetScope = 'resourceGroup'

param gatewayName string
param projectPrincipalId string

#disable-next-line BCP081
resource gateway 'Microsoft.ApiManagement/aigateways@2026-11-01' existing = {
  name: gatewayName
}

#disable-next-line BCP081
resource workspace 'Microsoft.ApiManagement/aigateways/workspaces@2026-11-01' existing = {
  parent: gateway
  name: 'default'
}

#disable-next-line BCP081
resource githubToolServer 'Microsoft.ApiManagement/aigateways/workspaces/toolServers@2026-11-01' existing = {
  parent: workspace
  name: 'github'
}

var toolsUserRoleId = 'dce03f8d-857f-4e40-a90d-67770fa6ecd2'

resource projectToolsUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: githubToolServer
  name: guid(githubToolServer.id, toolsUserRoleId, projectPrincipalId)
  properties: {
    principalId: projectPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', toolsUserRoleId)
  }
}
