# Daily Repo Digest with AI Gateway

Run a .NET 10 Agent Framework agent in Microsoft Foundry to summarize live GitHub repository activity. AI Gateway handles model calls and read-only GitHub MCP tools, with Microsoft Entra ID and resource-scoped access instead of runtime API keys.

In this quickstart, you:

- Deploy a hosted agent, AI Gateway, models, and a scheduled digest.
- Invoke a digest of pull requests, issues, and failed workflows.
- Run the same agent locally and choose a repository to follow.

> **Prefer Python?** Use the [Python counterpart](https://github.com/Azure-Samples/simple-foundry-hosted-agent-python-aigateway).

## Prerequisites

- [.NET SDK 10.0.302+](https://dotnet.microsoft.com/download/dotnet/10.0)
- [Azure Developer CLI 1.27.0+](https://learn.microsoft.com/en-us/azure/developer/azure-developer-cli/install-azd) and [Azure CLI 2.54+](https://learn.microsoft.com/cli/azure/install-azure-cli)
- [GitHub CLI](https://cli.github.com/) with access to the repository you want to summarize
- [PowerShell 7](https://learn.microsoft.com/en-us/powershell/scripting/install/installing-powershell) on Windows; [jq](https://jqlang.org/download/) on macOS or Linux
- An Azure subscription with Foundry model quota and permissions to create resources and role assignments

Install the Foundry extension:

```powershell
azd ext install microsoft.foundry
```

## 1. Clone and deploy the sample

```powershell
git clone https://github.com/Azure-Samples/simple-foundry-hosted-agent-dotnet-aigateway.git
cd simple-foundry-hosted-agent-dotnet-aigateway
```

```powershell
azd up
dotnet restore
```

The postprovision hook uses your active `gh` login for the GitHub ToolServer. You do not need to copy a token. The CLIs report missing authentication.

Foundry stays in the region you select. AI Gateway uses that region for `eastus`,
`eastus2`, and `swedencentral`; it maps `northcentralus` to `westcentralus`,
`westus` to `westus2`, and `japaneast` to `eastus2`. Gateway monitoring keeps the
selected region where Azure Monitor workspaces are supported, otherwise it uses
the gateway region. Foundry's separate Application Insights stays in the selected region.
Existing environments retain their gateway and monitoring regions on redeploy.

If the gateway region has reached the five-gateway subscription limit, choose
another supported region before retrying:

```powershell
azd env set AI_GATEWAY_LOCATION westus3
azd up
```

Supported gateway overrides are `westus2`, `westus3`, `eastus`, `westcentralus`,
`swedencentral`, and `eastus2`. An override cannot move an existing gateway.

For multiple GitHub accounts, select the login before deployment.

PowerShell:

```powershell
$env:GITHUB_MCP_GH_USER = "your-github-login"
azd up
```

Bash:

```bash
GITHUB_MCP_GH_USER="your-github-login" azd up
```

The hook warns without failing if the credential is broader than recommended. Use a read-only, repository-scoped token for production. See [Tighten the GitHub credential to least privilege](docs/implementation-notes.md#tighten-the-github-credential-to-least-privilege), including public-repository `403` troubleshooting.

## 2. Invoke the hosted agent

After `azd up` and its hooks finish, request a digest:

```powershell
azd ai agent invoke "Create a concise daily repo digest for microsoft/agent-framework."
```

The scheduled routine runs at 9 AM Pacific time. Dispatch it immediately with:

```powershell
azd ai routine dispatch daily-repo-digest
```

## 3. Run the agent locally

### Windows PowerShell

Create local settings from your selected azd environment and start the agent:

```powershell
pwsh ./scripts/create-dev-env.ps1
dotnet run --project agent/FoundryHostedAgent.AIGateway.csproj
```

In another terminal:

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

```bash
./scripts/create-dev-env.sh
dotnet run --project agent/FoundryHostedAgent.AIGateway.csproj
```

In another terminal:

```bash
curl -sS -X POST http://localhost:8088/responses \
  -H "Content-Type: application/json" \
  -d '{"input": "Create a concise daily repo digest for microsoft/agent-framework.", "stream": false}'
```

Or use the console client:

```bash
dotnet run --project chat/FoundryHostedAgent.AIGateway.Chat.csproj
```

## 4. Choose a repository

```powershell
azd env set GITHUB_REPOSITORY "owner/repo"
azd provision
```

The default is `microsoft/agent-framework`; the agent enforces the configured repository on every tool call. Update `services.daily-repo-digest.action.input` in `azure.yaml` to change the scheduled prompt, then run `azd deploy daily-repo-digest`.

## How it works

- [`agent/DailyRepoDigestAgent.cs`](agent/DailyRepoDigestAgent.cs) keeps agent instructions, defaults, AI Gateway authentication, and agent construction together.
- [`agent/GitHubMcpMiddleware.cs`](agent/GitHubMcpMiddleware.cs) constrains repository arguments and compacts GitHub results.
- [`agent/Program.cs`](agent/Program.cs) registers the Foundry Responses server through the host builder and maps the Responses and readiness endpoints.
- AI Gateway is the hub between the hosted agent and its model and GitHub spokes. Model requests use the Responses route; Foundry Toolbox routes the three read-only GitHub tools through the gateway. The GitHub credential stays in the ToolServer.

See [implementation notes](docs/implementation-notes.md) for authentication, RBAC, guardrails, lifecycle recovery, and monitoring. See [infrastructure](infra/README.md) for deployment modules, model defaults, and hook responsibilities.

## Clean up resources

```powershell
azd down --force --purge
```
