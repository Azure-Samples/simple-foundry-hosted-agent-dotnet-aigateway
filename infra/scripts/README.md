# Infrastructure scripts

The scripts provide azd lifecycle hooks for safely recovering the AI Gateway
and finishing setup that requires a local GitHub credential. `azure.yaml`
invokes the matching PowerShell scripts on Windows and Bash scripts on POSIX.
Run the commands in this README from the `infra/scripts/` directory.

## Gateway lifecycle

[`manage-ai-gateway-lifecycle.sh`](manage-ai-gateway-lifecycle.sh) and
[`manage-ai-gateway-lifecycle.ps1`](manage-ai-gateway-lifecycle.ps1) have two
modes:

- `prepare` is used before provisioning. It only recovers an environment-owned
  AI Gateway in a terminal failed state and waits for its managed-identity
  cleanup.
- `cleanup` completes an explicit teardown/recovery operation and waits for the
  Gateway resource and identity cleanup. The azd `postdown` hook invokes this
  after `azd down`.

Standalone usage:

```bash
bash ./manage-ai-gateway-lifecycle.sh prepare
bash ./manage-ai-gateway-lifecycle.sh cleanup
```

On Windows, use `./manage-ai-gateway-lifecycle.ps1 prepare` or
`./manage-ai-gateway-lifecycle.ps1 cleanup`. Polling intervals and the overall
bound can be adjusted with
`APIM_LIFECYCLE_POLL_INITIAL_SECONDS`,
`APIM_LIFECYCLE_POLL_MAX_SECONDS`,
`APIM_LIFECYCLE_IDENTITY_SETTLE_SECONDS`, and
`APIM_LIFECYCLE_OPERATION_TIMEOUT_SECONDS`.

The PowerShell hooks read Azure CLI JSON and filter it in PowerShell. They do
not pass query expressions through Windows `az.cmd`, which can strip quoted
property names and reinterpret shell operators. Optional resource and login
probes check native exit codes explicitly.

## Postprovision Gateway configuration

[`configure-ai-gateway.sh`](configure-ai-gateway.sh) and
[`configure-ai-gateway.ps1`](configure-ai-gateway.ps1) have two uses:

- The `--prepare-bicep` mode runs lifecycle `prepare` and prepares the Gateway
  role assignment before Bicep provisioning. `azure.yaml` calls this from its
  preprovision hook.
- The default mode runs after provisioning. It registers the read-only GitHub
  MCP endpoint as the Gateway `toolServers/github`, grants the project identity
  Tools User on that child resource, preserves the Bicep-owned managed-identity
  `aigw-github` project connection, and creates
  the Foundry Toolbox `repo-digest-tools`.

`azd provision` runs these hooks automatically; azd finds the repository's
`../../azure.yaml` when invoked from `infra/scripts/`. To run the postprovision
step manually after deploying the resources:

```bash
bash ./configure-ai-gateway.sh
```

Use `./configure-ai-gateway.ps1` on Windows. The configuration
step needs Azure CLI and azd access to the deployment, a GitHub CLI login
(`gh auth login`) or `GH_TOKEN`, and the provisioned Gateway, Foundry project,
and endpoint settings in the azd environment. The script verifies the Gateway
model route with `az account get-access-token --scope https://ai.gateway.azure.com/Data.All`
before creating the Toolbox connection. It removes stale runtime-key settings
and never creates or retrieves a gateway runtime key.
It does not print or store the GitHub credential in Bicep outputs.

## Hosted instance authorization

The `azure.yaml` postdeploy hook runs `configure-hosted-agent-rbac.sh` or
`configure-hosted-agent-rbac.ps1`. It reads `AZURE_SUBSCRIPTION_ID`,
`AI_GATEWAY_RESOURCE_GROUP`, `AI_GATEWAY_NAME`, and
`AI_GATEWAY_DEFAULT_MODEL_ALIAS_RESOURCE_NAME`, then resolves
`instance_identity.principal_id` from `azd ai agent show --output json`.
Missing settings or identity stop the hook without assigning access.

The hook deploys `../ai-gateway/agent-models-user-role.bicep` to grant Models
User only on the configured alias. It does not grant model access to the
project identity or gateway-wide access to any caller. Allow RBAC propagation
before invoking the deployed agent.

## After deployment

The interactive `postup` hook runs `show-next-steps.sh` or
`show-next-steps.ps1` only after `azd up` and its deployment hooks succeed. It
prints the hosted-agent invocation command from the README.
