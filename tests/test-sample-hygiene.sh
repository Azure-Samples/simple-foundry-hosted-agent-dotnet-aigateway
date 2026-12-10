#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
scratch="$(mktemp -d /tmp/sample-hygiene-tests.XXXXXX)"
trap 'rm -rf "$scratch"' EXIT
fixture="$scratch/repo"
mkdir -p "$fixture/scripts" "$fixture/infra/scripts" "$scratch/bin"
cp "$repo_root/scripts/check-sample-hygiene.sh" "$fixture/scripts/"
cp "$repo_root/azure.yaml" "$fixture/"
cp "$repo_root/FoundryHostedAgent.AIGateway.slnx" "$fixture/"
printf '$value = 1\n' > "$fixture/infra/scripts/check.ps1"
printf '$value = 1\n' > "$fixture/scripts/check.ps1"
mkdir "$fixture/.azure"
printf 'preserve\n' > "$fixture/.azure/sentinel"
printf 'preserve\n' > "$fixture/.env"
git -C "$fixture" init --quiet
git -C "$fixture" add scripts infra azure.yaml FoundryHostedAgent.AIGateway.slnx

cat > "$scratch/bin/dotnet" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$STUB_DOTNET_LOG"
if [ "$1" = restore ]; then exit 0; fi
case "$*" in
  *--vulnerable*)
    case "${STUB_AUDIT_RESULT:-clean}" in
      vulnerable)
        echo '{"version":1,"projects":[{"frameworks":[{"transitivePackages":[{"id":"unsafe-example","vulnerabilities":[{"severity":"High"}]}]}]}]}'
        ;;
      incomplete) echo '{"version":1,"projects":[]}' ;;
      failure) echo 'Package source unavailable.' >&2; exit 1 ;;
      warning) echo '{"version":1,"projects":[{"problems":[{"message":"source unavailable"}]}]}' ;;
      *) echo '{"version":1,"projects":[{"path":"sample.csproj"}]}' ;;
    esac
    ;;
  *--deprecated*) echo '{"version":1,"projects":[{"path":"sample.csproj","frameworks":[{"topLevelPackages":[{"id":"retired-example","deprecationReasons":["Legacy"]}]}]}]}' ;;
  *) echo "Unexpected dotnet command." >&2; exit 1 ;;
esac
STUB
cat > "$scratch/bin/azd" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
case "$PWD" in
  /tmp/sample-hygiene.*) ;;
  *) echo "azd must run in an isolated scratch project." >&2; exit 1 ;;
esac
printf '%s\n' "$*" >> "$STUB_AZD_LOG"
if [ "$1 $2" = "env new" ]; then mkdir -p .azure/hygiene; fi
if [ "$1 $2 $3" = "ai agent doctor" ]; then
  echo '(✓) agent definition valid (per service)'
fi
STUB
chmod +x "$scratch/bin/dotnet" "$scratch/bin/azd"
export STUB_DOTNET_LOG="$scratch/dotnet.log"
export STUB_AZD_LOG="$scratch/azd.log"

run_check() {
  PATH="$scratch/bin:$PATH" NUGET_SOURCE=https://mirror.example.invalid/v3/index.json \
    bash "$fixture/scripts/check-sample-hygiene.sh" > "$scratch/result.log" 2>&1
}
expect_failure() {
  local expected="$1"
  if run_check; then
    echo "Expected sample hygiene to reject: $expected" >&2
    exit 1
  fi
  grep -Fq "$expected" "$scratch/result.log" || { cat "$scratch/result.log" >&2; exit 1; }
}

run_check || { cat "$scratch/result.log" >&2; exit 1; }
grep -Fq 'Sample hygiene checks passed.' "$scratch/result.log"
grep -Fq 'retired-example' "$scratch/result.log"
grep -Fq -- '--source https://mirror.example.invalid/v3/index.json' "$STUB_DOTNET_LOG"
grep -Fq 'ai routine add check-routine' "$STUB_AZD_LOG"
test "$(cat "$fixture/.azure/sentinel")" = preserve
test "$(cat "$fixture/.env")" = preserve
test ! -d "$fixture/.azure/hygiene"

STUB_AUDIT_RESULT=vulnerable expect_failure 'Package audit failed: unsafe-example'
STUB_AUDIT_RESULT=incomplete expect_failure 'unsupported or incomplete report'
STUB_AUDIT_RESULT=warning expect_failure 'Package audit could not complete'
STUB_AUDIT_RESULT=failure expect_failure 'Package source unavailable'
for host in "packagefeed""proxy" "pkgs.""visualstudio.com" "pkgs.""dev.azure.com"; do
  printf '%s\n' "$host" > "$fixture/leak.txt"
  git -C "$fixture" add leak.txt
  expect_failure 'Public sample files must not reference private package feeds.'
done
git -C "$fixture" rm --quiet --force leak.txt
printf 'az account show --query id\n' > "$fixture/scripts/check.ps1"
expect_failure 'PowerShell hooks must filter Azure CLI JSON locally.'
printf 'function Broken {\n' > "$fixture/scripts/check.ps1"
expect_failure 'Missing closing'

cd "$repo_root"
ruby -ryaml -e '
  agents = File.read("AGENTS.md")
  skill = File.read(".github/skills/sample-maintenance/SKILL.md")
  metadata = YAML.load(skill.split(/^---\s*$/)[1])
  abort "Invalid maintenance skill metadata" unless
    metadata.fetch("name") == "sample-maintenance" && !metadata.fetch("description").empty?
  abort "Missing PR maintenance instruction" unless
    agents.include?(".github/skills/sample-maintenance/SKILL.md") &&
    agents.include?("bash scripts/check-sample-hygiene.sh") && agents.include?("Sign every commit")
  updates = YAML.load_file(".github/dependabot.yml")
  abort "Unsupported Dependabot config" unless updates.fetch("version") == 2
  abort "Missing update ecosystem" unless
    updates.fetch("updates").map { |update| update.fetch("package-ecosystem") }.sort == %w[docker github-actions nuget]
  updates.fetch("updates").each do |update|
    abort "Updates must be weekly and grouped" unless
      update.fetch("schedule") == {"interval"=>"weekly", "day"=>"monday"} && !update.fetch("groups").empty?
  end
  workflow = YAML.load_file(".github/workflows/ci.yml")
  events = workflow.fetch("on") { workflow.fetch(true) }
  abort "Missing PR or weekly hygiene execution" unless
    %w[pull_request push workflow_dispatch].all? { |event| events.key?(event) } &&
    events.fetch("schedule").any? { |schedule| schedule.fetch("cron") == "0 15 * * 1" }
  abort "Hygiene check must be unconditional in validate" unless
    workflow.fetch("jobs").fetch("validate").fetch("steps").any? { |step|
      !step.key?("if") && step.fetch("run", "").include?("bash scripts/check-sample-hygiene.sh")
    }
'
echo "Sample hygiene regression tests passed."
