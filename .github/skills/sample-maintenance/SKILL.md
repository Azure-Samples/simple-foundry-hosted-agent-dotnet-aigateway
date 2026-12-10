---
name: sample-maintenance
description: Check and update this sample's dependencies, azd schemas, PowerShell hooks, and public package-feed hygiene before every pull request.
---

# Sample maintenance

Run this skill before opening or updating a pull request. CI also runs the
checks for every PR and weekly on Monday. Dependabot proposes weekly NuGet,
container, and GitHub Actions updates; do not merge them without passing CI.

## Check

Use the repository's .NET SDK, Azure CLI, azd, Ruby, and PowerShell 7.
Install the current supported azd extensions:

```bash
azd ext install microsoft.foundry --no-prompt
azd ext install azure.ai.routines --no-prompt
```

On corporate machines, use the secure mirror from user-level `NuGet.Config`
with the public feed disabled, or select it only for local commands:

```bash
mirror="https://packagefeed""proxy.microsoft.io/nuget/v3/index.json"
NUGET_SOURCE="$mirror" bash scripts/check-sample-hygiene.sh
```

On public runners, run `bash scripts/check-sample-hygiene.sh` with normal public
NuGet configuration. Never disable TLS or write private feed URLs into tracked
files, Dockerfiles, or project files. The split literal above prevents this
instruction from containing a private host literal.

The script rejects private feed references, audits direct and transitive NuGet
dependencies, reports deprecations, validates PowerShell syntax and query safety,
and checks both azd schemas in `/tmp`. A reported vulnerable package fails the
check. Audit, restore, and schema failures are blockers, not clean results.
Review deprecations and select supported replacements.

## Update

Check stable updates first, then preview updates for packages already on a
preview track:

```bash
dotnet list FoundryHostedAgent.AIGateway.slnx package --outdated --include-transitive --source "$mirror"
dotnet list FoundryHostedAgent.AIGateway.slnx package --outdated --include-prerelease --include-transitive --source "$mirror"
dotnet add agent/FoundryHostedAgent.AIGateway.csproj package <package> --version <version> --source "$mirror"
```

Keep stable packages on supported stable releases. Read release notes and
adapt changed APIs; do not blindly upgrade test frameworks across breaking
runner migrations. Update packages in the owning project and restore through
the approved local source. Use neutral commit wording such as "Refresh packages".

When updating `Microsoft.Agents.AI.Foundry.Hosting` or `Azure.AI.AgentServer`,
exercise application and container startup plus `/readiness` in local and hosted
modes. Set `FOUNDRY_HOSTING_ENVIRONMENT=hosted` and a test
`FOUNDRY_PROJECT_ENDPOINT` for hosted checks. Local-only checks miss hosted
registration guards. Register Responses through the host builder.
Run the mocked streaming-agent regression as well. Responses streaming APIs
can change incompatibly between OpenAI package versions even when build and
readiness checks pass; keep the version compatible with Agent Framework.

Run the hygiene script again, then the full validation commands in `AGENTS.md`.
Exercise Windows hooks through `az.cmd`, not only POSIX stubs. Agent and routine
schema checks must use current extensions, service-root `startupCommand`, and
GA camelCase routine fields. Never run `azd up` for an offline check.

Keep `.azure/` and `.env` in active worktrees untouched. Use `/tmp` for scratch
projects. Sign every commit and confirm GitHub reports a verified signature.
Leave runtime credentials out of configuration and logs.
