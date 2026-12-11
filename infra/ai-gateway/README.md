# AI Gateway

Run the commands in this README from the `infra/ai-gateway/` directory.

[`main.bicep`](main.bicep) is a resource-group-scoped module for an AI Gateway
with Standard SKU. With the default `deployApimGatewayViaBicep: true`, it
creates `Microsoft.ApiManagement/aigateways` without runtime API keys. The Gateway,
its workspace children, and the configuration hooks use the `2026-11-01` GA API.
When monitoring is enabled, it also provisions Log Analytics and a
workspace-based Application Insights component (`AzureMonitorWorkspaceIngestionMode: Enabled`).

When `deployFoundryProvider` is enabled, the module assigns the Gateway identity
the Foundry User role on each account in `foundryResourceIds`, registers the
supplied `foundryModels` under `modelProviders/foundry`, and creates the
configured aliases. The sample routes `gpt-latest` through three tiers:
`gpt-6.1-sol` -> `gpt-6-sol` -> `gpt-5-mini` (priorities 0, 1, and 2,
respectively, with weight 100 each). `gpt-mini-latest` targets the mini model
directly.

> **Note:** `Microsoft.ApiManagement/aigateways` is a hidden resource type in
> the Azure Portal until the portal extension rollout completes. In the
> resource group view, check **Show hidden types** to see it.

## Default Gateway policies

Each registered model receives a per-caller `tokenLimit` of 1,000 times its
deployment capacity per minute. With the sample capacities, `gpt-latest` and
`gpt-6-sol` allow 20,000 tokens per minute, while `gpt-mini-latest` allows
200,000. Each model also receives a `$10.00/month` `costLimit` per caller
identity (`id: monthly-caller-budget`) and `Medium` `contentSafety` thresholds
for Hate, Self-Harm, Sexual, and Violence. The postprovision configuration adds
the same `Medium` content-safety thresholds to the `toolServers/github` MCP
server. You can optionally pass `allowedCallerCidrRanges` (for example
`['10.0.0.0/8']`) to add an inline `ipFilter` policy (`action: Allow`) to each
model registration, and `backendSubnetResourceId` (pointing to a subnet in the
same subscription and region delegated to `Microsoft.App/environments`) to
enable outbound VNet integration (`properties.backend.subnet.id`). The
`gpt-latest` alias routes through `gpt-6.1-sol` (priority 0), `gpt-6-sol`
(priority 1), and `gpt-5-mini` (priority 2).

## Gateway without a Foundry provider

Create a resource group, then deploy just the Gateway.
This minimal mode leaves `deployFoundryProvider` disabled, so it does not
register model catalog entries or aliases:

```bash
az group create --name rg-ai-gateway --location eastus2

az deployment group create \
  --resource-group rg-ai-gateway \
  --template-file ./main.bicep \
  --parameters location=eastus2 gatewayName=aigw-example
```

## Connect an existing Foundry model account

The existing account must already contain deployments named `gpt-latest`,
`gpt-6-sol`, and `gpt-mini-latest` (or update the model names below to match its
deployments). The following example gets the account ID and endpoint, creates a
parameters file, and deploys the Gateway with registrations and aliases. The
operator needs permission to create the Gateway and assign its identity the
Foundry User role on the account.

```bash
FOUNDRY_RESOURCE_GROUP=rg-foundry-models
FOUNDRY_ACCOUNT_NAME=aimodels-example
FOUNDRY_ACCOUNT_ID="$(az cognitiveservices account show \
  --resource-group "$FOUNDRY_RESOURCE_GROUP" \
  --name "$FOUNDRY_ACCOUNT_NAME" \
  --query id --output tsv)"
FOUNDRY_ENDPOINT="$(az cognitiveservices account show \
  --resource-group "$FOUNDRY_RESOURCE_GROUP" \
  --name "$FOUNDRY_ACCOUNT_NAME" \
  --query properties.endpoint --output tsv)"

az group create --name rg-ai-gateway --location eastus2

cat > /tmp/ai-gateway.parameters.json <<EOF
{
  "\$schema": "https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#",
  "contentVersion": "1.0.0.0",
  "parameters": {
    "location": {"value": "eastus2"},
    "gatewayName": {"value": "aigw-example"},
    "enableMonitoring": {"value": true},
    "appInsightsName": {"value": "aigw-example-insights"},
    "logAnalyticsWorkspaceName": {"value": "aigw-example-logs"},
    "deployFoundryProvider": {"value": true},
    "foundryEndpoint": {"value": "$FOUNDRY_ENDPOINT"},
    "foundryResourceIds": {"value": ["$FOUNDRY_ACCOUNT_ID"]},
    "foundryModels": {"value": [
      {
        "armName": "gpt-latest",
        "modelName": "gpt-6.1-sol",
        "modelVersion": "2026-09-29",
        "supportedEndpoints": ["/openai/v1/chat/completions", "/openai/v1/responses"],
        "resourceId": "$FOUNDRY_ACCOUNT_ID/deployments/gpt-latest"
      },
      {
        "armName": "gpt-6-sol",
        "modelName": "gpt-6-sol",
        "modelVersion": "2026-09-22",
        "supportedEndpoints": ["/openai/v1/chat/completions", "/openai/v1/responses"],
        "resourceId": "$FOUNDRY_ACCOUNT_ID/deployments/gpt-6-sol"
      },
      {
        "armName": "gpt-mini-latest",
        "modelName": "gpt-5-mini",
        "modelVersion": "2025-08-07",
        "supportedEndpoints": ["/openai/v1/chat/completions", "/openai/v1/responses"],
        "resourceId": "$FOUNDRY_ACCOUNT_ID/deployments/gpt-mini-latest"
      }
    ]},
    "modelAliasesConfig": {"value": [
      {
        "armName": "primary-router",
        "aliasName": "gpt-latest",
        "description": "Three-tier GPT model failover.",
        "backendModels": [
          {"modelArmName": "gpt-latest", "priority": 0, "weight": 100},
          {"modelArmName": "gpt-6-sol", "priority": 1, "weight": 100},
          {"modelArmName": "gpt-mini-latest", "priority": 2, "weight": 100}
        ]
      },
      {
        "armName": "mini-router",
        "aliasName": "gpt-mini-latest",
        "description": "Direct alias for the mini deployment.",
        "backendModels": [
          {"modelArmName": "gpt-mini-latest", "priority": 0, "weight": 100}
        ]
      }
    ]}
  }
}
EOF

az deployment group create \
  --resource-group rg-ai-gateway \
  --template-file ./main.bicep \
  --parameters @/tmp/ai-gateway.parameters.json
```

## Foundry GitHub remote-tool connection

When `foundryAgentsProjectName` is provided (as in the subscription-scoped
`../main.bicep` entry point), this module deploys
`../foundry-agents/github-connection.bicep` into the agents resource group.

The `aigw-github` project connection uses
`Microsoft.CognitiveServices/accounts/projects/connections@2025-06-01`,
category `RemoteTool`, authentication `ProjectManagedIdentity`
(`audience: https://ai.gateway.azure.com`), and target
`https://<gateway-host>/default/toolservers/github/mcp`. It is shared with the
project and has `metadata.type: custom_MCP`.

The developer receives Models User
(`a6b68e3d-a1f0-4c60-8678-237c050cf4ea`) only on the first configured alias,
which is the agent's primary model route. The postdeploy hook grants the
actual hosted instance identity the same alias-scoped role through
`agent-models-user-role.bicep`. The postprovision hook grants the project
identity Tools User (`dce03f8d-857f-4e40-a90d-67770fa6ecd2`) only on
`workspaces/default/toolServers/github` through `tools-user-role.bicep`.
Neither role is assigned at gateway scope. Stable names and incremental
deployment keep repeat provisioning idempotent.

Managed identity and application credentials request
`https://ai.gateway.azure.com/.default`. Delegated Azure CLI credentials use
`az account get-access-token --scope https://ai.gateway.azure.com/Data.All`.
An authenticated caller without the resource-scoped role receives `403`.

## AI Gateway monitoring

The AI Gateway module creates a workspace-based Application Insights component
with `AzureMonitorWorkspaceIngestionMode: Enabled`. The property is not yet in
the Bicep type for `Microsoft.Insights/components@2020-02-02`, so the template
documents and suppresses BCP037 for that property.

Native OTLP requires a managed `Microsoft.Monitor/accounts` workspace, which
is not available in `northcentralus`. Both Application Insights and Log Analytics
keep `location` when it supports that resource type. Otherwise they use
`gatewayLocation` if supported, then `centralus`. A standalone deployment with
`location=northcentralus` and no gateway-region override therefore puts monitoring
in `centralus`. Existing supported monitoring locations do not change on redeploy.

For standalone deployments, `monitoringLocation` optionally selects an explicit
monitoring region. Bicep validates overrides against `eastus`, `eastus2`, `westus`,
`westus2`, `westus3`, `westcentralus`, `centralus`, `southcentralus`,
`swedencentral`, `japaneast`, `westeurope`, `northeurope`, and `uksouth`.
Do not change this parameter to move existing monitoring resources.

The `azd` postprovision hook configures native OpenTelemetry monitoring after
Application Insights has created its managed DCR/DCE and OTLP endpoints:

1. Register `Microsoft.Monitor` if it is not already registered.
2. Wait for the Application Insights ingestion endpoints and managed DCR scope.
3. Assign the Gateway system identity **Monitoring Metrics Publisher**
   (`3913510d-42f4-4e42-8a64-420c390055eb`) at the generated DCR scope using a
   direct ARM role-assignment PUT. The managed resource group's deny assignment
   blocks creating this nested role assignment from ARM/Bicep.
4. Create
   `Microsoft.ApiManagement/aigateways/{gatewayName}/workspaces/default/telemetryExporters/applicationInsights`
   as `telemetryExporterType: OpenTelemetry`, using the Application Insights
   metrics/logs/traces OTLP endpoint objects (`url`), and top-level `authentication.managedIdentity`
   audience `https://monitor.azure.com`.

The exporter supplies only `openTelemetry`, not `applicationInsights`: the GA
service accepts only the configuration for the selected exporter type.

Exporter `telemetryExporterType` is immutable. The hook deletes an existing exporter with a
different `telemetryExporterType` before recreating it as OpenTelemetry. The service can
omit `tracesEndpoint` from exporter GET responses; metrics and logs are enough
for the portal dashboard eligibility check.

## Postprovision configuration

After the Gateway and Foundry project exist, run the postprovision configuration
script to configure native OpenTelemetry monitoring, add the GitHub MCP
ToolServer, and create the `repo-digest-tools`
Toolbox:

```bash
bash ../scripts/configure-ai-gateway.sh
```

The POSIX and PowerShell postprovision hooks no longer create the connection.
They still register the GitHub ToolServer using the local `GH_TOKEN` or GitHub
CLI credential, verify model-route readiness with an Entra token, remove
stale runtime-key settings from the local azd environment, and create the
`repo-digest-tools` Toolbox through the Foundry data-plane API.
`toolbox.yaml` references `project_connection_id: aigw-github`.

See [the scripts README](../scripts/README.md) for required azd values and
GitHub authentication. A standalone Gateway deployment does not create the
Foundry project; deploy the
[Foundry agents module](../foundry-agents/README.md) as well before configuring
the Toolbox.
