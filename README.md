# Daily Repo Digest with AI Gateway

This .NET 10 sample runs a Microsoft Agent Framework repo digest agent in Foundry Hosted Agents. Its model calls use AI Gateway, and Foundry Toolbox routes read-only GitHub MCP calls through AI Gateway. Both gateway routes use Microsoft Entra ID with resource-scoped RBAC. The sample creates no AI Gateway runtime keys.

## Prerequisites

- [.NET SDK 10.0.302+](https://dotnet.microsoft.com/download/dotnet/10.0)
- [Azure Developer CLI 1.27.0+](https://learn.microsoft.com/en-us/azure/developer/azure-developer-cli/install-azd)
- [GitHub CLI](https://cli.github.com/) signed in to `github.com`
- [PowerShell 7](https://learn.microsoft.com/en-us/powershell/scripting/install/installing-powershell) on Windows or when using the PowerShell helper scripts
- [Azure CLI 2.54+](https://learn.microsoft.com/cli/azure/install-azure-cli) signed in to the target subscription
- An Azure subscription with Foundry models and permissions to create resources and role assignments
- [jq](https://jqlang.org/download/) for the POSIX deployment hooks

Install the Foundry azd extension:

```powershell
azd ext install microsoft.foundry
```

## Set up

```powershell
gh auth status --hostname github.com
az login --scope https://ai.gateway.azure.com/Data.All
azd auth login
azd up
dotnet restore
```

`azd up` uses your active `gh` login. You do not need to copy a GitHub token. The hook warns, without failing, when the credential is broader than recommended. Use a read-only, repo-scoped fine-grained token for production: your CLI login is account-wide and the hook stores the credential in the cloud AI Gateway ToolServer. See [Tighten the GitHub credential to least privilege](docs/implementation-notes.md#tighten-the-github-credential-to-least-privilege), including the exact GitHub portal settings that fix a `403 Forbidden` / empty MCP results on a public repository you do not own (for example `microsoft/agent-framework`).

If GitHub CLI is not signed in:

```powershell
gh auth login --hostname github.com
```

If you have more than one GitHub account, select one without copying its token:

```powershell
$env:GITHUB_MCP_GH_USER = "your-github-login"
azd up
```

On macOS or Linux:

```bash
GITHUB_MCP_GH_USER="your-github-login" azd up
```

### GitHub credential permissions

AI Gateway stores the selected GitHub credential in the ToolServer so it can call the three allowlisted GitHub MCP tools. For least privilege, use a dedicated fine-grained personal access token with:

- Repository access limited to the repository configured by `GITHUB_REPOSITORY`.
- Read-only repository permissions for Metadata, Actions, Issues, and Pull requests.
- No organization or account permissions.

The allowlisted tools do not require repository Contents access. GitHub enables Metadata read access automatically for fine-grained tokens.

Set the token only for the provisioning command instead of saving it in this repository or the azd environment:

```powershell
$env:GH_TOKEN = "<fine-grained-token>"
azd up
Remove-Item Env:GH_TOKEN
```

```bash
GH_TOKEN="<fine-grained-token>" azd up
```

The provisioning hook runs an advisory (non-blocking) check of read access to the configured repository, pull requests, issues, and workflow runs before updating the ToolServer, warning rather than failing when the credential is broad or cannot read an endpoint. It never prints the token, removes legacy token values from the azd environment, configures the GitHub endpoint with `mode: failClosed`, sends `X-MCP-Readonly: true`, and restricts the ToolServer to `list_pull_requests`, `list_issues`, and `actions_list`. Agent middleware overwrites repository arguments on every tool call so callers cannot use the stored credential against another repository. These controls restrict how the sample uses the credential, but they cannot remove permissions already granted to the token. To tighten a broad login to a repo-scoped, read-only token, follow [Tighten the GitHub credential to least privilege](docs/implementation-notes.md#tighten-the-github-credential-to-least-privilege).

## Gateway authentication

The local developer receives **AI Gateway Models User** (`a6b68e3d-a1f0-4c60-8678-237c050cf4ea`) only on `workspaces/default/aliases/primary-router`. After deployment, the hook reads the hosted agent's instance identity and grants that identity the same alias-scoped role. The Foundry project identity receives **AI Gateway Tools User** (`dce03f8d-857f-4e40-a90d-67770fa6ecd2`) only on `workspaces/default/toolServers/github`. No runtime role is granted at gateway scope or on the unused mini alias.

Managed identity and application tokens use `https://ai.gateway.azure.com/.default`. Local delegated Azure CLI tokens use:

```bash
az account get-access-token --scope https://ai.gateway.azure.com/Data.All --query expiresOn --output tsv
```

This check prints the expiry, not the credential. The sample acquires and refreshes tokens in memory. An authenticated caller without the resource's runtime role receives `403`.

An external client, including a custom model provider, must support Entra bearer-token acquisition and refresh. Use:

- Base URL: `<AZURE_AI_GATEWAY_ENDPOINT with its trailing slash removed>/default/models/openai/v1`
- Model: the `AZURE_AI_GATEWAY_MODEL` alias name, `gpt-latest` by default
- Authentication: `Authorization: Bearer <Entra access token>` for the AI Gateway audience

A gateway Owner must enable key access when keys are required; this sample has no key fallback.

## Run locally

### Windows

Create `.env` from the selected azd environment and start the agent:

```powershell
pwsh ./scripts/create-dev-env.ps1
dotnet run --project agent/FoundryHostedAgent.AIGateway.csproj
```

In another terminal, request a digest:

```powershell
$body = @{
    input = "Create a concise daily repo digest for microsoft/agent-framework."
    stream = $false
} | ConvertTo-Json

Invoke-RestMethod `
    -Method Post `
    -Uri http://localhost:8088/responses `
    -ContentType "application/json" `
    -Body $body
```

Or use the console client:

```powershell
dotnet run --project chat/FoundryHostedAgent.AIGateway.Chat.csproj
```

### macOS or Linux

Create `.env` from the selected azd environment and start the agent:

```bash
./scripts/create-dev-env.sh
dotnet run --project agent/FoundryHostedAgent.AIGateway.csproj
```

In another terminal, request a digest:

```bash
curl -sS -X POST http://localhost:8088/responses \
  -H "Content-Type: application/json" \
  -d '{"input": "Create a concise daily repo digest for microsoft/agent-framework.", "stream": false}'
```

Or use the console client:

```bash
dotnet run --project chat/FoundryHostedAgent.AIGateway.Chat.csproj
```

## Deploy

```powershell
azd up
azd ai agent invoke "Create a concise daily repo digest for microsoft/agent-framework."
```

If Azure leaves a failed AI Gateway after an activation or managed identity conflict, rerun `azd up`. The preprovision hook preserves healthy gateways and validates environment ownership before cleanup. When gateway outputs are incomplete and live discovery finds nothing, a bounded search of recent failed subscription and nested resource-group deployments can recover the gateway identity from matching activation or identity errors. Nonterminal live gateways still fail closed. Cleanup waits for deletion and managed identity settling without purging legacy APIM `deletedservices` records. `azd down` uses the same bounded cleanup and settle process.

Run the scheduled digest immediately:

```powershell
azd ai routine dispatch daily-repo-digest
```

## Change the agent repository

```powershell
azd env set GITHUB_REPOSITORY "owner/repo"
azd provision
```

The default is `microsoft/agent-framework`. The agent enforces this setting for every GitHub tool call. The included scheduled routine keeps its explicit `microsoft/agent-framework` prompt.

## How it works

Start with [`agent/DailyRepoDigestAgent.cs`](agent/DailyRepoDigestAgent.cs). It contains the instructions, AI Gateway model configuration, and Agent Framework construction in one place, matching the role of the Python agent module.

[`agent/GitHubMcpMiddleware.cs`](agent/GitHubMcpMiddleware.cs) normalizes GitHub tool arguments before invocation and compacts results after invocation. [`agent/Program.cs`](agent/Program.cs) is the minimal API host.

The OpenAI SDK receives a non-secret placeholder credential. `DailyRepoDigestAgent` replaces its Authorization header with an Entra bearer token before sending each request. Local gateway calls use an explicit Azure CLI `--scope` request because the .NET `AzureCliCredential` converts scopes to `--resource`. Foundry Toolbox keeps its own `DefaultAzureCredential`.

Model calls use the Gateway Responses route with stored output disabled.
GPT-6.1 requires Responses for reasoning with function tools.

Infrastructure uses standalone `Microsoft.ApiManagement/aigateways@2026-11-01` with the `Standard` SKU. The default `gpt-latest` alias routes through `primary-router`: `gpt-6.1-sol` -> `gpt-6-sol` -> `gpt-5-mini` (deployment names `gpt-latest`, `gpt-6-sol`, and `gpt-mini-latest`). The `gpt-mini-latest` alias uses `mini-router` to select the mini deployment directly. Grant a separate alias-scoped role before calling that optional alias.

See [`infra/README.md`](infra/README.md) for deployment modules, model defaults, and hook responsibilities.

See [`docs/implementation-notes.md`](docs/implementation-notes.md) for architecture, authentication, AI Gateway contracts, security boundaries, configuration, monitoring, and deployment details.
