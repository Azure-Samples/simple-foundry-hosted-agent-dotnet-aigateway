#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if ! grep -Fxq '        startupCommand: dotnet FoundryHostedAgent.AIGateway.dll' "$repo_root/azure.yaml" ||
   grep -Eq '^[[:space:]]*config:' "$repo_root/azure.yaml"; then
  echo "The hosted agent must use service-level startupCommand without a nested config block." >&2
  exit 1
fi

test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT
mkdir "$test_dir/bin"
export MOCK_AZ_LOG="$test_dir/az.log"
export MOCK_AZD_LOG="$test_dir/azd.log"

cat > "$test_dir/bin/azd" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$MOCK_AZD_LOG"
if [ "$1 $2 $3" = "ai agent show" ]; then
  printf '%s\n' "$MOCK_AGENT_JSON"
  exit 0
fi
if [ "$1 $2" != "env get-value" ]; then exit 1; fi
case "$3" in
  AZURE_SUBSCRIPTION_ID) echo '11111111-1111-1111-1111-111111111111' ;;
  AI_GATEWAY_RESOURCE_GROUP) echo 'rg-test-entra' ;;
  AI_GATEWAY_NAME) echo 'aigw-test-entra' ;;
  AI_GATEWAY_DEFAULT_MODEL_ALIAS_RESOURCE_NAME) echo 'primary-router' ;;
  AZURE_AI_GATEWAY_ENDPOINT) echo 'https://gateway.example.com/' ;;
  AZURE_AI_GATEWAY_MODEL) echo 'gpt-latest' ;;
  AZURE_AI_GATEWAY_MINI_MODEL) echo 'gpt-mini-latest' ;;
  TOOLBOX_ENDPOINT) echo 'https://toolbox.example.com/' ;;
  FOUNDRY_PROJECT_ENDPOINT) echo 'https://foundry.example.com/api/projects/test' ;;
  TOOLBOX_NAME) echo 'repo-digest-tools' ;;
  GITHUB_REPOSITORY) echo 'microsoft/agent-framework' ;;
  *) exit 1 ;;
esac
EOF
cat > "$test_dir/bin/az" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$@" >> "$MOCK_AZ_LOG"
EOF
chmod +x "$test_dir/bin/azd" "$test_dir/bin/az"
export PATH="$test_dir/bin:$PATH"

run_helper() {
  local extension="$1"
  local script="$2"
  if [ "$extension" = sh ]; then
    bash "$script"
  else
    pwsh -NoLogo -NoProfile -File "$script"
  fi
}

for extension in sh ps1; do
  if [ "$extension" = ps1 ] && ! command -v pwsh >/dev/null 2>&1; then
    echo "PowerShell is required to validate authentication hook parity." >&2
    exit 1
  fi
  next_steps="$(run_helper "$extension" "$repo_root/infra/scripts/show-next-steps.$extension")"
  grep -Fq 'azd ai agent invoke "Create a concise daily repo digest for microsoft/agent-framework."' <<< "$next_steps"
  grep -Fq 'azd ai agent invoke "Create a concise daily repo digest for microsoft/agent-framework."' "$repo_root/README.md"
  grep -Fq "show-next-steps.$extension" "$repo_root/azure.yaml"
  case_dir="$test_dir/$extension"
  mkdir "$case_dir"
  (
    cd "$case_dir"
    run_helper "$extension" "$repo_root/scripts/create-dev-env.$extension" >/dev/null
    grep -Fq 'AZURE_AI_GATEWAY_MODEL="gpt-latest"' .env
    grep -Fq 'FOUNDRY_PROJECT_ENDPOINT="https://foundry.example.com/api/projects/test"' .env
    if grep -Eq 'API_KEY|Bearer|accessToken' .env; then
      echo "Local developer configuration must contain no runtime credentials." >&2
      exit 1
    fi
    if run_helper "$extension" "$repo_root/scripts/create-dev-env.$extension" >/dev/null 2>&1; then
      echo "Local configuration must not overwrite an existing file without force." >&2
      exit 1
    fi
  )

  export MOCK_AGENT_JSON='{"instance_identity":{"principal_id":"22222222-2222-2222-2222-222222222222"}}'
  : > "$MOCK_AZ_LOG"
  run_helper "$extension" "$repo_root/infra/scripts/configure-hosted-agent-rbac.$extension" >/dev/null
  grep -Fxq 'gateway-agent-models-user' "$MOCK_AZ_LOG"
  grep -Fxq 'aliasResourceName=primary-router' "$MOCK_AZ_LOG"
  grep -Fxq 'agentPrincipalId=22222222-2222-2222-2222-222222222222' "$MOCK_AZ_LOG"
  for identity in '{}' '{"instance_identity":null}' '{"instance_identity":{"principal_id":""}}' \
                  '{"instance_identity":{"principal_id":"not-a-guid"}}'; do
    export MOCK_AGENT_JSON="$identity"
    : > "$MOCK_AZ_LOG"
    if run_helper "$extension" "$repo_root/infra/scripts/configure-hosted-agent-rbac.$extension" >/dev/null 2>&1; then
      echo "Missing or invalid instance identity must stop runtime RBAC." >&2
      exit 1
    fi
    if [ -s "$MOCK_AZ_LOG" ]; then
      echo "An invalid instance identity must not reach Azure role assignment." >&2
      exit 1
    fi
  done
done

if grep -Fq 'AZURE_AI_GATEWAY_API_KEY' "$MOCK_AZD_LOG"; then
  echo "Developer settings must not retrieve legacy runtime keys." >&2
  exit 1
fi
echo "Entra authentication hook tests passed."
