# Implementation notes

## Architecture

The sample has four runtime boundaries:

1. The .NET 10 ASP.NET Core process hosts one Agent Framework agent and exposes the Foundry Responses protocol at `/responses`.
2. The agent sends OpenAI-compatible Responses requests to the AI Gateway model route at `/default/models/openai/v1/responses`.
3. Foundry Toolbox discovers the `repo-digest-tools` toolbox from the Foundry project and supplies its tools to the agent at request time.
4. The toolbox connection sends MCP calls to the AI Gateway GitHub ToolServer at `/default/toolservers/github/mcp`.

The hosted process does not call GitHub directly. The GitHub credential remains in the AI Gateway ToolServer configuration.

## Minimal API host

[`agent/Program.cs`](../agent/Program.cs) uses `WebApplication.CreateBuilder`, `AddFoundryResponses`, `AddFoundryToolboxes`, and `MapFoundryResponses`. The Foundry hosting package maps `/responses` and `/readiness`.

`WebApplicationBuilder.Configuration` reads the existing environment variable names and supports the standard ASP.NET Core configuration providers. `WebApplicationBuilder.Services` remains the composition root for the agent and toolbox dependencies.

Register Responses with `builder.AddFoundryResponses(...)`, the
`IHostApplicationBuilder` overload. Hosted response storage and resilient-task
storage must bind from the same configuration section. The services-only
overload throws during hosted startup and leaves the session unready. Toolbox
registration remains on `builder.Services`. Startup tests and container smoke
checks exercise `/readiness` in local and hosted modes without calling Azure.

OpenAI stays at `2.14.0`, the API used by Agent Framework `1.28.0` and
`Microsoft.Extensions.AI.OpenAI` `10.11.0`. OpenAI `2.15.0` changes the Responses
streaming binary API and throws `MissingMethodException` during hosted
inference with this combination. The mocked streaming-agent test exercises
that path during package updates; a successful build or readiness probe alone
does not establish streaming compatibility.

The host follows the [.NET 10 Minimal API guidance](https://learn.microsoft.com/en-us/aspnet/core/fundamentals/minimal-apis?view=aspnetcore-10.0) where it applies to a framework-mapped protocol. MAF owns the route handlers, response types, endpoint metadata, health checks, and streaming behavior. The application therefore does not add controllers, app-owned route groups, typed results, OpenAPI, Problem Details, authentication, HTTPS redirection, CORS, or request timeouts around those endpoints. Foundry provides authenticated HTTPS ingress, while the container listens on HTTP behind that ingress. Adding generic API middleware would change protocol errors, streaming, or readiness behavior without adding an application-owned route.

The agent is named `daily-repo-digest`. The hosted service and deployment resource are named `simple-foundry-hosted-agent-dotnet-aigateway`.

## AI Gateway model client

`DailyRepoDigestAgent` requires `AZURE_AI_GATEWAY_ENDPOINT` and an Entra credential authorized on the configured model alias. It does not read gateway key settings.

It defaults `AZURE_AI_GATEWAY_MODEL` to `gpt-latest`, `GITHUB_REPOSITORY` to `microsoft/agent-framework`, and `TOOLBOX_NAME` to `repo-digest-tools`.

The OpenAI SDK receives the non-secret placeholder `workload-identity-auth`. A pipeline policy replaces its Authorization header with an Entra bearer token before transport. Hosted managed identity and application tokens request `https://ai.gateway.azure.com/.default`. Local model calls invoke Azure CLI with `--scope https://ai.gateway.azure.com/Data.All`, cache the token until refresh is needed, and keep it in memory. The .NET AzureCliCredential converts scopes to `--resource`, so it is not used for delegated gateway tokens. Process, timeout, cancellation, malformed-response, and expired-token failures surface explicitly without printing credential contents.

The model route is:

```text
{AZURE_AI_GATEWAY_ENDPOINT}/default/models/openai/v1/
```

The agent limits output to 2,048 tokens, sets reasoning effort to `low`, and uses
Responses with `store: false`. GPT-6.1 requires Responses for reasoning with
function tools. Chat Completions rejects those tools, and that model does not
support disabling reasoning.

External model clients use the same base route and alias name. They must acquire and refresh Entra bearer tokens for the gateway audience. An API-key-only provider does not implement this sample's authentication contract.

The local developer and hosted agent instance each receive AI Gateway Models User (`a6b68e3d-a1f0-4c60-8678-237c050cf4ea`) only on `workspaces/default/aliases/primary-router`. The agent instance principal is resolved after deployment from `azd ai agent show --output json`, field `instance_identity.principal_id`. It is not assumed to be the project identity. The optional mini alias receives no default grant.

The Foundry project identity receives AI Gateway Tools User (`dce03f8d-857f-4e40-a90d-67770fa6ecd2`) only on `workspaces/default/toolServers/github`. Its `aigw-github` connection uses `ProjectManagedIdentity` and audience `https://ai.gateway.azure.com`. Callers without the target resource's role receive `403`. Neither identity receives a gateway-wide runtime role.

Check local delegated token availability without printing the credential:

```bash
az account get-access-token --scope https://ai.gateway.azure.com/Data.All --query expiresOn --output tsv
```

This prints only the expiry. The sample acquires and refreshes tokens in memory.
An external client, including a custom model provider, must acquire and refresh
Entra bearer tokens for the AI Gateway audience. Configure:

- Base URL: `<AZURE_AI_GATEWAY_ENDPOINT with its trailing slash removed>/default/models/openai/v1`
- Model: the `AZURE_AI_GATEWAY_MODEL` alias name, `gpt-latest` by default
- Authentication: `Authorization: Bearer <Entra access token>`

A gateway Owner must enable key access when keys are required; this sample has
no key fallback.

## Foundry Toolbox authentication

The hosted runtime injects `FOUNDRY_PROJECT_ENDPOINT`. `AddFoundryToolboxes` derives the toolbox MCP proxy endpoint from that project endpoint.

`DefaultAzureCredential` excludes managed identity during local development. The local helpers include `FOUNDRY_PROJECT_ENDPOINT` so Toolbox discovery is enabled. In Foundry hosting, `FOUNDRY_HOSTING_ENVIRONMENT` is present and managed identity is enabled. The deployed app therefore uses managed identity for Foundry Toolbox and does not require a Foundry API key.

## GitHub MCP credential and read-only guardrails

If GitHub CLI reports that you are not signed in, run:

```powershell
gh auth login --hostname github.com
```

The deployment hook obtains the active GitHub CLI token without printing it or saving it to the azd environment. A dedicated fine-grained token is the safest option. Restrict it to the repository configured by `GITHUB_REPOSITORY`, grant read-only Metadata, Actions, Issues, and Pull requests permissions, and grant no organization or account permissions. Contents access is not required by the allowlisted tools.

Before updating the ToolServer, the hook validates the `owner/repository` format, then runs an advisory, non-blocking credential check. It warns without failing when the selected credential is broader than the recommended least-privilege token, or when a fine-grained token cannot read repository metadata, pull requests, issues, or workflow runs. This preserves the documented `azd up` flow with an existing login. Use a read-only, repository-scoped token. Agent middleware overwrites repository arguments on every tool call with the configured owner and repository. The hook cannot determine whether the credential has extra permissions, so the person provisioning the sample remains responsible for limiting the token at issuance. See [Tighten the GitHub credential to least privilege](#tighten-the-github-credential-to-least-privilege).

The ToolServer sends these headers:

- `Authorization: Bearer <active gh token>`
- `X-MCP-Readonly: true`
- `X-MCP-Tools: list_pull_requests,list_issues,actions_list`

The ToolServer's GitHub endpoint uses `mode: failClosed`. `infra/toolbox.yaml` also sets `require_approval: "never"` because the exposed tools are read-only and explicitly allowlisted.

The application does not accept a GitHub token environment variable. A local or hosted agent invocation reaches GitHub only through Foundry Toolbox and AI Gateway.

## Tighten the GitHub credential to least privilege

If `azd up` prints a warning that the GitHub credential is a broad, account-wide OAuth or classic token, provisioning still succeeds, but the postprovision hook stores that credential in the cloud AI Gateway ToolServer. Replace it with a fine-grained, repository-scoped, read-only token by following both parts below: create the token in the GitHub portal, then re-apply it from the command line.

> **Seeing `403 Forbidden` or empty MCP results for a public repo you do not own (for example `microsoft/agent-framework`)?** The token was applied, but it is being refused. Two common causes:
>
> - **Enterprise token-lifetime policy.** The repo owner's enterprise can cap fine-grained token lifetimes. The **Microsoft Open Source** enterprise forbids fine-grained tokens whose lifetime is **greater than 8 days** and returns `403` on every call (the body names the enterprise and links to your token's settings). Regenerate the token with an **expiration of 7 days or less** (step 3 below).
> - **Missing public-repo scope.** A fine-grained token cannot read a repository you do not own unless it is scoped with **Repository access → Public repositories (read-only)** (step 5 below). "Only select repositories" cannot include a repo you do not administer, so it yields no read access.
>
> Confirm the exact reason by reading the response body:
>
> ```bash
> curl -sS -H "Authorization: ******" \
>   -H "Accept: application/vnd.github+json" \
>   https://api.github.com/repos/microsoft/agent-framework
> ```

### 1. Create the token in the GitHub portal

1. Open <https://github.com/settings/personal-access-tokens/new>. This is **Settings → Developer settings → Personal access tokens → Fine-grained tokens → Generate new token**.
2. **Token name**: for example `foundry-ai-gateway-repo-digest`.
3. **Expiration**: choose the shortest window that fits your rotation policy. If the repository owner belongs to an enterprise that caps fine-grained token lifetimes, you must stay within that cap or every API call returns `403`. The **Microsoft Open Source** enterprise (which owns `microsoft/agent-framework`) forbids fine-grained tokens with a lifetime greater than **8 days**, so pick **7 days** for that and other Microsoft-owned public repositories.
4. **Resource owner**: select the account or organization that owns the repository being summarized. For a public repository you do not own, select your own account.
5. **Repository access**:
   - For a repository you own or administer, choose **Only select repositories** and pick that single repository.
   - For a public repository you do not own, choose **Public repositories (read-only)**. This grants the read-only `pull` permission with no repository-permission selection required; skip to step 7.
6. **Repository permissions** (only when you selected a specific repository): set each of these to **Read-only** and leave everything else at **No access**:
   - Metadata (required; auto-selected)
   - Actions
   - Contents
   - Issues
   - Pull requests
7. Click **Generate token** and copy the `github_pat_...` value. You cannot view it again after leaving the page.

Avoid repository write, administration, organization administration, workflow write, or classic `repo` scope.

### 2. Apply the token from the command line

Re-run provisioning with the fine-grained token exported as `GH_TOKEN`. The hook prefers `GH_TOKEN` over the account-wide GitHub CLI login and writes the tighter credential into the ToolServer.

For a token supplied by your secret manager, limit it to the provisioning
process instead of saving it in the repository or azd environment:

```powershell
$env:GH_TOKEN = "<fine-grained-token>"
azd up
Remove-Item Env:GH_TOKEN
```

```bash
GH_TOKEN="<fine-grained-token>" azd up
```

macOS or Linux (bash):

```bash
read -rsp "Fine-grained GitHub token: " GH_TOKEN && echo
export GH_TOKEN
azd provision
```

macOS (zsh, the default macOS shell). The `read` prompt syntax differs from bash: the prompt goes *inside* the variable spec as `VAR?prompt`, and `-p` must not be used (in zsh `-p` reads from a coprocess, so no prompt appears). Paste one line at a time so `read` does not consume the following lines as input:

```zsh
read -rs "GH_TOKEN?Fine-grained GitHub token: " && echo
export GH_TOKEN
azd provision
```

Shell-agnostic alternative (hidden entry, works in both bash and zsh):

```bash
export GH_TOKEN="$(python3 -c 'import getpass; print(getpass.getpass("Fine-grained GitHub token: "))')"
azd provision
```

Windows (PowerShell 7):

```powershell
$GH_TOKEN = Read-Host -Prompt "Fine-grained GitHub token" -AsSecureString
$env:GH_TOKEN = [System.Net.NetworkCredential]::new("", $GH_TOKEN).Password
azd provision
```

`azd up` also works in place of `azd provision`. A GitHub App installation access token (`ghs_...`) is an equally accepted least-privilege credential.

### 3. Confirm the warning is gone

Re-running provisioning with the fine-grained token should print `Using the active GitHub CLI login for GitHub MCP.` with no credential warning. The advisory check runs inside the postprovision hook (`Assert-GitHubAccess` in `configure-ai-gateway.ps1`, `verify_github_access` in `configure-ai-gateway.sh`). GitHub does not return the complete selected-repository boundary or every granular write permission through the coarse repository role flags, so the advisory check cannot certify least privilege on its own; scoping the token in the portal as above is what enforces it.

## Tool middleware

[`GitHubMcpMiddleware`](../agent/GitHubMcpMiddleware.cs) runs only for these source tool names:

- `github_list_pull_requests`
- `github_list_issues`
- `github_actions_list`

Toolbox prefixes are removed by taking the text after the final `___`.

Before invocation, middleware forces bounded arguments:

| Tool | Enforced arguments |
| --- | --- |
| Pull requests | `state=all`, `sort=updated`, `direction=desc`, `perPage=100`, `page=1` |
| Issues (`list_issues`) | `orderBy=UPDATED_AT`, `direction=DESC`, `since=<UTC cutoff>`, `perPage=100` (no `query`, no `page`) |
| Workflow runs | `method=list_workflow_runs`, `status=completed`, `per_page=100`, `page=1` |

`list_issues` uses the core GitHub API (not the Search API), which avoids the Search API's stricter rate limits and the `403`/empty results it returns for public repositories the credential does not own. The cutoff is exactly 24 hours before function invocation. Pull requests and issues are filtered locally by `updated_at`. Workflow results retain only failed runs updated or created since the cutoff.

The middleware removes large fields such as issue bodies, pull request bodies, commits, and workflow payloads. It keeps identifiers, titles, state, timestamps, URLs, labels, and actor information needed by the digest. The MCP SDK returns a serialized content envelope; middleware compacts its text and structured payloads while preserving envelope metadata and annotations. Non-JSON tool errors, error envelopes, and unexpected result shapes are returned unchanged.

## Infrastructure

The Bicep layout separates model, hosted-agent, and gateway resources:

- `infra/main.bicep` creates three resource groups and composes the deployment.
- `infra/foundry-models/main.bicep` owns model deployments in a separate AI Services account.
- `infra/foundry-agents/main.bicep` owns the Foundry project, storage, container registry, and monitoring resources.
- `infra/ai-gateway/main.bicep` owns standalone AI Gateway, the Foundry provider, model catalog entries, aliases, telemetry, ToolServer resource surface, and developer alias-scoped Models User assignment.
- `infra/ai-gateway/agent-models-user-role.bicep` grants the hosted instance Models User on the primary alias after deployment.
- `infra/ai-gateway/tools-user-role.bicep` grants the Foundry project Tools User on the GitHub ToolServer after its creation.
- `infra/ai-gateway/foundry-user-role.bicep` grants the gateway managed identity Foundry User access to the model account.

Module responsibilities are documented in [`infra/README.md`](../infra/README.md) and each module's README.

### Deployment regions

Foundry, its Log Analytics-based Application Insights, storage, and ACR use
`AZURE_LOCATION`. The gateway defaults to the same region for `eastus`, `eastus2`,
and `swedencentral`, with mappings `northcentralus` to `westcentralus`, `westus`
to `westus2`, and `japaneast` to `eastus2`. `AI_GATEWAY_LOCATION` binds the
`aiGatewayLocation` infrastructure parameter and overrides this mapping.

Gateway Application Insights enables Azure Monitor workspace ingestion for
native OTLP. Its managed `Microsoft.Monitor/accounts` resource does not support
`northcentralus`. Gateway monitoring therefore keeps the application region
where supported, otherwise uses a supported gateway region, otherwise `centralus`.
Both gateway Application Insights and its Log Analytics workspace use this
monitoring region. Foundry monitoring does not change.

Before provisioning, the lifecycle hook preserves an existing environment-owned
gateway's location in `AI_GATEWAY_LOCATION` when no override is saved or supplied.
This keeps older environments that used `eastus2` from attempting an immutable
location change. Supported existing monitoring locations are also unchanged.
For a new gateway, the hook checks the regional subscription count and stops at
five with an `azd env set AI_GATEWAY_LOCATION <supported-region>` hint. Failure
to read the count is reported before provisioning. Choose an available region
and rerun `azd up`; do not change the location of an existing gateway.

The scheduled digest uses `azure.ai.routines` 1.0 or later. Its GA manifest
fields are `action.agentName`, `triggers.default.cronExpression`, and
`triggers.default.timeZone`. CI validates the routine offline in a temporary
project before deployment.

The gateway resource is `Microsoft.ApiManagement/aigateways@2026-11-01`, with `Standard` SKU, system-assigned identity, and default `properties: {}` unless backend subnet integration is configured. It is not a `Microsoft.ApiManagement/service` resource. Its existing `workspaces/default` resource is the parent for telemetry exporters, model providers and their catalog models, aliases, and ToolServers. All Gateway resources and configuration hooks use the `2026-11-01` GA API. Providers use `modelProviderType`, `foundry.endpoint.url`, and top-level `authentication.managedIdentity`; ToolServers use `toolServerType` and per-endpoint `mode`, `mcp.endpoint.url`, and `authentication.headers`. The templates create no runtime API keys and do not set an unsupported local-auth property. Foundry ARM API versions, catalog model versions, and the MCP protocol version are independent and unchanged.

The service-managed built-in subscription is separate from sample provisioning.
The sample never retrieves its secrets or uses it. The absence of an `apiKeys`
resource in the template does not establish whether the service permits key-based
access.

The runtime endpoint uses `properties.frontend.defaultHostname`, falling back to `properties.gatewayUrl`. Endpoint normalization preserves the existing `/default/models/openai/v1/` and `/default/toolservers/github/mcp` routes.

Storage shared key access, Cognitive Services local authentication, and Container Registry admin credentials are disabled. Project access uses Microsoft Entra ID and managed identities.

The templates allow public network access by default. Configure the optional backend subnet and caller CIDR controls, and add required private endpoints before placing sensitive production resources behind the gateway.

## Provisioning hooks

The preprovision hook:

1. Preserves a healthy, environment-owned AI Gateway.
2. Deletes only an environment-owned gateway in terminal `Failed` state, or waits for an existing deletion; other nonterminal states fail closed.
3. Waits for standalone gateway deletion and managed identity cleanup before Bicep retries creation.
4. Removes legacy script-owned Foundry User role assignments so Bicep can adopt the assignment.

The postprovision hook:

1. Verifies Bicep created a standalone `Microsoft.ApiManagement/aigateways` resource with system-assigned identity.
2. Verifies the Foundry provider uses managed identity.
3. Reads the active GitHub CLI token.
4. Configures the read-only GitHub ToolServer.
5. Grants the project identity Tools User only on that ToolServer.
6. Makes a bounded, minimal Responses request with an Entra delegated token until the Bicep-provisioned model route and developer alias role are ready.
7. Preserves the Bicep-owned managed-identity Foundry remote-tool connection.
8. Creates the Foundry Toolbox if it does not exist.
9. Removes stale gateway key settings and saves only non-secret runtime configuration required by the hosted agent.

The postdeploy hook resolves the hosted agent instance identity and grants Models User only on its configured alias. Missing identity or deployment settings stop the hook without assigning access.

The postdown hook completes deletion and the same identity settle wait. Standalone gateway cleanup does not access or purge legacy APIM `deletedservices` records.

The lifecycle uses exact resource outputs when available; otherwise it looks for a unique environment-tagged `Microsoft.ApiManagement/aigateways` resource with `Standard` SKU. If outputs are incomplete and no live candidate is found, it examines the 10 most recent failed subscription deployments and their failed nested resource-group deployment operations, bounded to depth 3 and 30 nested deployments.

A recovery candidate must be a failed operation with `FailedIdentityOperation` or `ActivationFailed`, targeting an exact standalone gateway resource type and ID in the current subscription. Retired APIM services and child resources do not qualify. The resource group and gateway name must match supplied hints or the environment's deterministic naming, including the shared resource token; the resource group's `azd-env-name` tag must also match. Candidate IDs are deduplicated; no candidates means no cleanup is needed. Ambiguous candidates, traversal-limit exhaustion, and ownership failures stop recovery rather than guessing.

Live ownership and SKU checks still apply before deletion, healthy gateways are preserved, and other nonterminal live states fail closed even when a deployment failure matched. Cleanup waits for deletion and identity settling, including when a recovered gateway is already absent. Only a confirmed 404 is treated as absence; authorization, throttling, and service errors fail closed.

## Model deployment

The default `GlobalStandard` model deployments are:

| Deployment name | Foundry model | Version | Capacity |
| --- | --- | --- | --- |
| `gpt-latest` | `gpt-6.1-sol` | `2026-09-29` | 20 |
| `gpt-6-sol` | `gpt-6-sol` | `2026-09-22` | 20 |
| `gpt-mini-latest` | `gpt-5-mini` | `2025-08-07` | 200 |

`gpt-latest` is the public alias served by `primary-router`. Its backends select `gpt-latest` at priority 0, `gpt-6-sol` at priority 1, and `gpt-mini-latest` at priority 2, each with weight 100. `modelAliasBackends` overrides this primary chain. `gpt-mini-latest` uses `mini-router` with the mini backend at priority 0 and weight 100.

Alias backends reference Gateway catalog model resource IDs, not raw `Microsoft.CognitiveServices/accounts/deployments` IDs. The catalog entries reference those Foundry deployment IDs and set `deployment.modelName` to the final segment of the deployment `resourceId`, not the backing catalog model name.

These are infrastructure defaults, not application constants. The mini capacity accommodates requests with large built-in tool schemas. Adjust deployment parameters for regional availability and quota. Inline model policies set per-identity token limits derived from deployment capacity, monthly cost limits, and content safety.

AI Gateway model entries support:

- `/openai/v1/chat/completions`
- `/openai/v1/responses`

The .NET agent uses Responses through the OpenAI-compatible AI Gateway route.

## Monitoring

The deployment creates separate Application Insights and Log Analytics resources for:

- AI Gateway telemetry
- Foundry hosted-agent tracing

The AI Gateway telemetry exporter disables payload capture. Do not enable payload capture without reviewing repository data, prompts, tool output, and credential handling requirements.

## Local development

After `azd provision`, run `scripts/create-dev-env.sh` or `scripts/create-dev-env.ps1`. The script creates `.env` with mode `0600` or an equivalent Windows ACL and refuses to overwrite an existing file unless forced.

`DotNetEnv` loads `.env` without replacing variables already present in the process environment.

## Deployment packaging

The Docker image uses a .NET 10 SDK build stage and a .NET 10 ASP.NET runtime stage. The service listens on port 8088 through `ASPNETCORE_URLS`.

`.agentignore` excludes tests, local state, and deployment metadata from the hosted-agent package. `.dockerignore` excludes the same development-only surfaces from the Docker build context.

## Testing

Run `bash scripts/check-sample-hygiene.sh` before opening or updating a PR.
It audits direct and transitive packages, reports deprecated packages, validates
both azd schemas offline, and checks public feed and PowerShell rules. See the
[maintenance skill](../.github/skills/sample-maintenance/SKILL.md) for local
package-source selection and update commands.

CI runs the same check for PRs, pushes to `main`, and every Monday at 15:00 UTC.
Dependabot opens grouped weekly updates for NuGet, Docker, and GitHub Actions.
Weekly runs begin once this workflow is on the default branch. Configure branch
protection to require `validate` and `windows-hooks` before merging.

`tests/FoundryHostedAgent.AIGateway.Tests/GitHubMcpMiddlewareTests.cs` covers:

- argument normalization
- issue time filtering and field compaction
- pull request time filtering
- failed workflow filtering
- non-JSON error preservation
- Entra bearer headers, exact token scopes, token caching and refresh, and invalid-token failures

Run:

```bash
dotnet test tests/FoundryHostedAgent.AIGateway.Tests/FoundryHostedAgent.AIGateway.Tests.csproj
bash tests/test-apim-lifecycle.sh
bash tests/test-ai-gateway-model-registration.sh
bash tests/test-entra-auth.sh
```

`tests/test-entra-auth.sh` runs both Bash and PowerShell helpers with mocked CLI
commands. It verifies keyless local settings, overwrite protection, exact hosted
instance alias parameters, and fail-closed behavior when the instance identity is
missing or invalid.

For a live hosted-agent check, authenticate Azure CLI and azd, select an azd environment, then run `bash tests/test-azd-smoke.sh`. It invokes the existing deployment by default. Opt-in `--deploy` runs `azd deploy` first; `--up` runs `azd up --no-prompt` first and also requires provisioning credentials. This checks the digest response, not actual fallback or failover between model backends.
