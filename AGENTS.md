# Coding agent instructions

## Repository shape

Keep the repository root limited to cross-project files such as `README.md`, `AGENTS.md`, `azure.yaml`, `global.json`, and the solution.

- `agent/` contains the hosted agent project, Dockerfile, deployment manifest, agent construction, and tool middleware.
- `chat/` contains the console chat client project.
- `tests/` contains .NET and deployment-script tests.
- `infra/` contains Bicep, toolbox configuration, and deployment hooks.
- `scripts/` contains local developer helpers.
- `docs/` contains implementation details.

Do not split small agent concerns into root-level files. Keep agent instructions, defaults, AI Gateway client setup, and agent construction together in `agent/DailyRepoDigestAgent.cs`. Keep GitHub result normalization and compaction in `agent/GitHubMcpMiddleware.cs`.

## Public sample behavior

Keep environment variable names, routes, tool arguments, defaults, security boundaries, and failure behavior consistent across the agent, deployment scripts, infrastructure, documentation, and tests. Update the implementation and its tests together.

Use Entra ID for runtime authentication with alias-scoped Models User and
ToolServer-scoped Tools User. Create no default runtime API keys and provide no
key fallback. Keep the upstream GitHub MCP token isolated in the AI Gateway
ToolServer.

Keep the README setup block to `azd up` and `dotnet restore`. CLI tools report
missing authentication. Keep `docker.remoteBuild: true` so azd builds in ACR.

## Deployment compatibility

- Require `azure.ai.agents >=1.3.0`. Put `startupCommand` at service root, never under `config`. Validate with `azd ai agent doctor --local-only`.
- Require `azure.ai.routines >=1.0.0`. Use `action.agentName`, `triggers.<name>.cronExpression`, and `triggers.<name>.timeZone`. Validate offline with `azd ai routine add`.
- PowerShell hooks must request Azure CLI JSON and use `ConvertFrom-Json` with native property access and filtering. Never pass JMESPath query arguments through Windows `az.cmd`.
- Handle expected native-command nonzero exits explicitly on PowerShell 7.2 and 7.4+. Parse all PowerShell scripts with the AST parser and run lifecycle regressions on `windows-latest` through `.cmd` wrappers.
- Never modify `.azure/` or `.env` in an active developer worktree. Use `mktemp -d` under `/tmp` for scratch azd checks.
- Register Responses with `builder.AddFoundryResponses`, not the services-only overload. During Foundry Hosting or AgentServer upgrades, exercise startup and `/readiness` in both local and hosted modes with `FOUNDRY_HOSTING_ENVIRONMENT` and `FOUNDRY_PROJECT_ENDPOINT`; hosted-only registration guards do not run locally.
- Run the mocked streaming-agent regression during OpenAI upgrades. Keep its Responses streaming API compatible with Agent Framework; build and readiness alone do not catch binary incompatibilities.

## Maintenance before every PR

Run `.github/skills/sample-maintenance/SKILL.md` and
`bash scripts/check-sample-hygiene.sh` before opening or updating a PR.
Keep dependency and security maintenance commit messages neutral, such as
"Refresh packages", without advisory identifiers.

On corporate machines, restore and audit through the secure Microsoft NuGet
mirror in user-level `NuGet.Config`, with the public feed disabled, or use the
local `--source` command in the skill. Never disable TLS. Never commit private
package-feed hosts into tracked files, including `NuGet.Config`, `.csproj`, and
Dockerfiles. Public CI and container builds keep public NuGet configuration.

Weekly CI checks current extension schemas and package advisories; Dependabot
opens grouped weekly NuGet, Docker, and GitHub Actions updates. Review API and
runner changes before adopting new versions. Sign every commit with a
GitHub-verifiable signature.

## Coding conventions

- Target .NET 10 and use ASP.NET Core minimal APIs.
- Keep `agent/Program.cs` as a top-level Minimal API host. Read settings from `builder.Configuration`, register dependencies through `builder.Services`, and let MAF map the Foundry Responses and readiness endpoints.
- Do not add controllers, app-owned route groups, OpenAPI, Problem Details, authentication, HTTPS redirection, CORS, or request timeouts unless the hosted-agent protocol and deployment environment explicitly require them.
- Keep nullable reference types and implicit usings enabled.
- Prefer small private methods over new files when the concern belongs only to `DailyRepoDigestAgent`.
- Keep middleware external to the agent class.
- Preserve type safety and explicit error handling.
- Do not log or persist GitHub tokens or AI Gateway keys.
- Keep GitHub MCP read-only, allowlisted, and fail-closed.
- Use managed identity for Azure resources that support it.
- Do not add em dashes.

## Validation

Run the smallest relevant commands, then run the full set before finishing a parity or deployment change:

```bash
dotnet build FoundryHostedAgent.AIGateway.slnx --configuration Release
dotnet test tests/FoundryHostedAgent.AIGateway.Tests/FoundryHostedAgent.AIGateway.Tests.csproj --configuration Release
bash tests/test-apim-lifecycle.sh
bash tests/test-ai-gateway-model-registration.sh
bash tests/test-entra-auth.sh
bash tests/test-sample-hygiene.sh
find infra -name '*.bicep' -print0 | xargs -0 -n1 az bicep build --stdout --file >/dev/null
bash -n scripts/create-dev-env.sh
bash -n infra/scripts/configure-ai-gateway.sh
bash -n infra/scripts/manage-ai-gateway-lifecycle.sh
bash -n infra/scripts/configure-hosted-agent-rbac.sh
docker build --tag simple-foundry-hosted-agent-dotnet-aigateway:ci agent
bash tests/test-container-startup.sh
```

Do not run `azd up` or `azd down` unless the task explicitly includes changing Azure resources.
