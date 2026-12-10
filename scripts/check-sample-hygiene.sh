#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

if git grep -n -e "packagefeed""proxy" -e "pkgs.""visualstudio.com" -e "pkgs.""dev.azure.com"; then
  echo "Public sample files must not reference private package feeds." >&2
  exit 1
else
  status=$?
  if [ "$status" -ne 1 ]; then exit "$status"; fi
fi

for tool in dotnet azd ruby pwsh; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "$tool is required for sample maintenance checks." >&2
    exit 1
  fi
done

scratch="$(mktemp -d /tmp/sample-hygiene.XXXXXX)"
trap 'rm -rf "$scratch"' EXIT
dotnet_with_source() {
  if [ -n "${NUGET_SOURCE:-}" ]; then
    dotnet "$@" --source "$NUGET_SOURCE"
  else
    dotnet "$@"
  fi
}
solution="FoundryHostedAgent.AIGateway.slnx"
dotnet_with_source restore "$solution"
for audit in vulnerable deprecated; do
  dotnet_with_source list "$solution" package "--$audit" --include-transitive --no-restore \
    --format json > "$scratch/$audit.json"
  ruby -rjson - "$scratch/$audit.json" "$audit" <<'RUBY'
report = JSON.parse(File.read(ARGV[0]))
abort "Package audit returned an unsupported or incomplete report." unless
  report.fetch("version") == 1 && !report.fetch("projects").empty?
inspect_problems = lambda do |value|
  case value
  when Hash
    abort "Package audit could not complete: #{value['problems']}" if value.fetch("problems", []).any?
    value.each_value { |child| inspect_problems.call(child) }
  when Array
    value.each { |child| inspect_problems.call(child) }
  end
end
inspect_problems.call(report)
packages = report.fetch("projects").flat_map do |project|
  project.fetch("frameworks", []).flat_map do |framework|
    framework.fetch("topLevelPackages", []) + framework.fetch("transitivePackages", [])
  end
end
if ARGV[1] == "vulnerable"
  affected = packages.select { |package| package.fetch("vulnerabilities", []).any? }
  abort "Package audit failed: #{affected.map { |package| package.fetch('id') }.uniq.join(', ')}" unless affected.empty?
  puts "No vulnerable direct or transitive packages reported."
else
  puts JSON.pretty_generate(report)
end
RUBY
done

if grep -n -- '--query' infra/scripts/*.ps1 scripts/*.ps1; then
  echo "PowerShell hooks must filter Azure CLI JSON locally." >&2
  exit 1
fi
pwsh -NoLogo -NoProfile -Command '
  $ErrorActionPreference = "Stop"
  Get-ChildItem infra/scripts,scripts -Filter *.ps1 | ForEach-Object {
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw ($errors | Out-String) }
  }
'

git ls-files -z | tar --null -T - -cf - | tar -xf - -C "$scratch"
cd "$scratch"
azd env new hygiene --no-prompt
azd env set FOUNDRY_PROJECT_ENDPOINT https://example.invalid/api/projects/hygiene
azd env set TOOLBOX_ENDPOINT https://example.invalid/api/projects/hygiene
azd ai agent doctor --local-only | tee "$scratch/agent-doctor.log"
grep -Fq '(✓) agent definition valid (per service)' "$scratch/agent-doctor.log"
ruby -ryaml -e '
  routine = YAML.load_file("azure.yaml").fetch("services").fetch("daily-repo-digest")
  routine.delete("host")
  routine.delete("uses")
  File.write(ARGV[0], YAML.dump(routine))
' "$scratch/routine.yaml"
azd ai routine add check-routine --file "$scratch/routine.yaml" --no-prompt
echo "Sample hygiene checks passed."
