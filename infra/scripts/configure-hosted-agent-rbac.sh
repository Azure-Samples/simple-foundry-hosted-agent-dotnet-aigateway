#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
subscription_id="$(azd env get-value AZURE_SUBSCRIPTION_ID)"
resource_group="$(azd env get-value AI_GATEWAY_RESOURCE_GROUP)"
gateway_name="$(azd env get-value AI_GATEWAY_NAME)"
alias_resource_name="$(azd env get-value AI_GATEWAY_DEFAULT_MODEL_ALIAS_RESOURCE_NAME)"
agent_json="$(azd ai agent show --output json)"
agent_principal_id="$(jq -er '.instance_identity.principal_id | select(type == "string" and test("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"))' <<< "$agent_json")" || {
  echo "The deployed agent has no valid instance identity; runtime RBAC was not assigned." >&2
  exit 1
}

for value in "$subscription_id" "$resource_group" "$gateway_name" "$alias_resource_name"; do
  if [ -z "$value" ]; then
    echo "Gateway deployment settings are missing; runtime RBAC was not assigned." >&2
    exit 1
  fi
done

az deployment group create --subscription "$subscription_id" \
  --resource-group "$resource_group" --name gateway-agent-models-user \
  --template-file "$repo_root/infra/ai-gateway/agent-models-user-role.bicep" \
  --parameters gatewayName="$gateway_name" aliasResourceName="$alias_resource_name" \
    agentPrincipalId="$agent_principal_id" -o none
echo "Granted the hosted agent Models User on its configured alias. Allow time for role propagation before invoking it."
