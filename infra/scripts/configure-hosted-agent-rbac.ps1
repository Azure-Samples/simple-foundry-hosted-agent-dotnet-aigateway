$ErrorActionPreference = "Stop"
$PSNativeCommandUseErrorActionPreference = $true

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "../..")).Path
$subscriptionId = ([string](azd env get-value AZURE_SUBSCRIPTION_ID)).Trim()
$resourceGroup = ([string](azd env get-value AI_GATEWAY_RESOURCE_GROUP)).Trim()
$gatewayName = ([string](azd env get-value AI_GATEWAY_NAME)).Trim()
$aliasResourceName = ([string](azd env get-value AI_GATEWAY_DEFAULT_MODEL_ALIAS_RESOURCE_NAME)).Trim()
$agent = azd ai agent show --output json | Out-String | ConvertFrom-Json
$agentPrincipalId = [string]$agent.instance_identity.principal_id
$parsedPrincipalId = [guid]::Empty
if (-not [guid]::TryParse($agentPrincipalId, [ref]$parsedPrincipalId)) {
    throw "The deployed agent has no valid instance identity; runtime RBAC was not assigned."
}
foreach ($value in @($subscriptionId, $resourceGroup, $gatewayName, $aliasResourceName)) {
    if ([string]::IsNullOrWhiteSpace($value)) {
        throw "Gateway deployment settings are missing; runtime RBAC was not assigned."
    }
}

az deployment group create --subscription $subscriptionId `
    --resource-group $resourceGroup --name gateway-agent-models-user `
    --template-file (Join-Path $repoRoot "infra/ai-gateway/agent-models-user-role.bicep") `
    --parameters "gatewayName=$gatewayName" "aliasResourceName=$aliasResourceName" `
        "agentPrincipalId=$agentPrincipalId" -o none
Write-Host "Granted the hosted agent Models User on its configured alias. Allow time for role propagation before invoking it."
