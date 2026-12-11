#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
lifecycle_script="$repo_root/infra/scripts/manage-ai-gateway-lifecycle.sh"
powershell_script="$repo_root/infra/scripts/manage-ai-gateway-lifecycle.ps1"
temp_root="$(mktemp -d)"
trap 'rm -rf "$temp_root"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_contains() {
  local file="$1"
  local expected="$2"
  # PowerShell wraps exception text and adds ANSI styling at different terminal widths.
  if ! sed -E $'s/\033\\[[0-9;]*m//g; s/^[[:space:]]*\\|[[:space:]]*//' "$file" |
    tr '\r\n' '  ' | tr -s '[:space:]' ' ' | grep -Fq "$expected"; then
    head -40 "$file" >&2
    fail "expected '$expected' in $file"
  fi
}

assert_not_contains() {
  local file="$1"
  local unexpected="$2"
  if grep -Fq "$unexpected" "$file"; then
    fail "did not expect '$unexpected' in $file"
  fi
}

assert_file_value() {
  local file="$1"
  local expected="$2"
  local actual=""
  [ -f "$file" ] && actual="$(cat "$file")"
  [ "$actual" = "$expected" ] ||
    fail "expected $file to contain '$expected', found '$actual'"
}

stub_bin="$temp_root/bin"
mkdir -p "$stub_bin"

cat > "$stub_bin/azd" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "env" ] && [ "${2:-}" = "get-value" ]; then
  case "${3:-}" in
    AZURE_ENV_NAME) printf '%s' "${STUB_ENVIRONMENT_NAME:-tues}" ;;
    AZURE_SUBSCRIPTION_ID) printf '%s' "${STUB_SUBSCRIPTION_ID:-00000000-0000-0000-0000-000000000001}" ;;
    AI_GATEWAY_RESOURCE_GROUP)
      [ "${STUB_NO_GATEWAY_VALUES:-0}" = "0" ] || exit 1
      printf '%s' "${STUB_RESOURCE_GROUP:-rg-tues-abc12345-gateway}"
      ;;
    AI_GATEWAY_NAME)
      [ "${STUB_NO_GATEWAY_VALUES:-0}" = "0" ] || exit 1
      printf '%s' "${STUB_GATEWAY_NAME:-aigw-abc12345}"
      ;;
    AI_GATEWAY_LOCATION)
      [ "${STUB_NO_GATEWAY_LOCATION:-0}" = "0" ] || exit 1
      printf '%s' "${STUB_GATEWAY_LOCATION:-eastus2}"
      ;;
    AZURE_LOCATION) printf '%s' "${STUB_AZURE_LOCATION:-eastus2}" ;;
    *) exit 1 ;;
  esac
  exit 0
fi
if [ "${1:-}" = "env" ] && [ "${2:-}" = "set" ]; then
  [ "${STUB_FAIL_ENV_SET:-0}" = "0" ] || exit 1
  printf '%s=%s\n' "$3" "$4" >> "$STUB_STATE_DIR/env-set"
  exit 0
fi
exit 1
STUB

cat > "$stub_bin/az" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail

state_dir="${STUB_STATE_DIR:?}"
subscription_id="${STUB_SUBSCRIPTION_ID:-00000000-0000-0000-0000-000000000001}"
environment_name="${STUB_ENVIRONMENT_NAME:-tues}"
resource_group="${STUB_RESOURCE_GROUP:-rg-tues-abc12345-gateway}"
gateway_name="${STUB_GATEWAY_NAME:-aigw-abc12345}"
location="${STUB_GATEWAY_LOCATION:-eastus2}"
json_output=0
previous=""
for argument in "$@"; do
  if [ "$argument" = "--query" ] && [ "${STUB_DISALLOW_AZ_QUERY:-0}" = "1" ]; then
    echo "Windows az.cmd hooks must not pass --query expressions." >&2
    exit 2
  fi
  if [ "$previous" = "-o" ] && [ "$argument" = "json" ]; then json_output=1; fi
  previous="$argument"
done

read_state() {
  local file="$state_dir/$1"
  local default="$2"
  if [ -f "$file" ]; then
    cat "$file"
  else
    printf '%s' "$default"
  fi
}

increment() {
  local file="$state_dir/$1"
  local value
  value="$(read_state "$1" 0)"
  printf '%s' $((value + 1)) > "$file"
}

if [ "${1:-}" = "account" ] && [ "${2:-}" = "show" ]; then
  if [ "${STUB_FAIL_ACCOUNT_SHOW:-0}" = "1" ]; then
    echo "account show must not run when the subscription is already set" >&2
    exit 2
  fi
  if [ "$json_output" = "1" ]; then
    printf '{"id":"%s"}\n' "$subscription_id"
  else
    printf '%s\n' "$subscription_id"
  fi
  exit 0
fi

if [ "${1:-}" = "resource" ] && [ "${2:-}" = "list" ]; then
  if [ "${STUB_INVALID_RESOURCE_LIST:-0}" = "1" ]; then
    echo null
    exit 0
  fi
  if [ "${STUB_FAIL_RESOURCE_LIST:-0}" = "1" ]; then
    echo "AuthorizationFailed" >&2
    exit 1
  fi
  if [[ "$*" == *"length("* ]]; then
    printf '%s\n' "$*" >> "$state_dir/quota-query"
    if [[ "$*" == *"location=='${STUB_QUOTA_LOCATION:-eastus2}'"* ]]; then
      printf '%s\n' "${STUB_QUOTA_COUNT:-0}"
    else
      echo 0
    fi
    exit 0
  fi
  if [ "$json_output" = "1" ] && [ -n "${STUB_QUOTA_COUNT:-}" ]; then
    printf '['
    for ((i=0; i<STUB_QUOTA_COUNT; i++)); do
      [ "$i" = 0 ] || printf ','
      printf '{"name":"other-%s","location":"%s"}' "$i" "${STUB_QUOTA_LOCATION:-eastus2}"
    done
    printf ']\n'
    exit 0
  fi
  if [ "$(read_state live 0)" = "1" ] && [ "${STUB_DISCOVERY_ENABLED:-0}" = "1" ]; then
    if [ "$json_output" = "1" ]; then
      printf '[{"name":"unrelated","resourceGroup":"rg-unrelated","tags":{"azd-env-name":"other"},"sku":{"name":"Standard"}},{"name":"%s","resourceGroup":"%s","location":"%s","tags":{"azd-env-name":"%s"},"sku":{"name":"%s"}}]\n' \
        "$gateway_name" "$resource_group" "$location" "$(read_state owner "$environment_name")" "$(read_state sku Standard)"
    else
      printf '%s\t%s\t%s\n' "$gateway_name" "$resource_group" "$location"
    fi
  elif [ "$json_output" = "1" ]; then
    echo '[]'
  fi
  exit 0
fi

if [ "${1:-}" = "deployment" ] && [ "${2:-}" = "sub" ] && [ "${3:-}" = "list" ]; then
  if [ -n "${STUB_FAILED_DEPLOYMENT:-}" ]; then
    if [ "$json_output" = "1" ]; then
      printf '[{"name":"healthy-unrelated","properties":{"provisioningState":"Succeeded","timestamp":"2026-12-10T00:00:00Z"}},{"name":"%s","properties":{"provisioningState":"Failed","timestamp":"2026-12-09T00:00:00Z"}}]\n' "$STUB_FAILED_DEPLOYMENT"
    else
      printf '%s\n' "$STUB_FAILED_DEPLOYMENT"
    fi
  elif [ "$json_output" = "1" ]; then
    echo '[]'
  fi
  exit 0
fi

if [ "${1:-}" = "deployment" ] && [ "${2:-}" = "operation" ] && [ "${3:-}" = "sub" ]; then
  if [ "$json_output" = "1" ]; then
    if [ -n "${STUB_FAILED_DEPLOYMENT:-}" ]; then
      if [ "${STUB_NESTED_FAILURE:-0}" = "1" ]; then
        target="/subscriptions/$subscription_id/resourceGroups/$resource_group/providers/Microsoft.Resources/deployments/ai-gateway-test"
      else
        target="/subscriptions/$subscription_id/resourceGroups/$resource_group/providers/Microsoft.ApiManagement/aigateways/$gateway_name"
      fi
      printf '[{"properties":{"statusMessage":{"error":{"code":"FailedIdentityOperation"}},"targetResource":{"id":"%s"}}}]\n' "$target"
    else
      echo '[]'
    fi
    exit 0
  fi
  if [ -n "${STUB_FAILED_DEPLOYMENT:-}" ]; then
    if [ "${STUB_NESTED_FAILURE:-0}" = "1" ]; then
      printf '/subscriptions/%s/resourceGroups/%s/providers/Microsoft.Resources/deployments/ai-gateway-test\n' \
        "$subscription_id" "$resource_group"
    else
      printf '/subscriptions/%s/resourceGroups/%s/providers/Microsoft.ApiManagement/aigateways/%s\n' \
        "$subscription_id" "$resource_group" "$gateway_name"
    fi
  fi
  exit 0
fi

if [ "${1:-}" = "deployment" ] && [ "${2:-}" = "operation" ] && [ "${3:-}" = "group" ]; then
  target="/subscriptions/$subscription_id/resourceGroups/$resource_group/providers/Microsoft.ApiManagement/aigateways/$gateway_name"
  if [ "$json_output" = "1" ]; then
    printf '[{"properties":{"statusMessage":"ActivationFailed","targetResource":{"id":"%s"}}}]\n' "$target"
  else
    printf '%s\n' "$target"
  fi
  exit 0
fi

if [ "${1:-}" = "group" ] && [ "${2:-}" = "show" ]; then
  if [ "$json_output" = "1" ]; then
    printf '{"tags":{"azd-env-name":"%s"}}\n' "${STUB_GROUP_OWNER:-$environment_name}"
  else
    printf '%s\n' "${STUB_GROUP_OWNER:-$environment_name}"
  fi
  exit 0
fi

if [ "${1:-}" != "rest" ]; then
  echo "unsupported az command: $*" >&2
  exit 2
fi

method=""
uri=""
query=""
shift
while [ "$#" -gt 0 ]; do
  case "$1" in
    --method) method="$2"; shift 2 ;;
    --uri) uri="$2"; shift 2 ;;
    --query) query="$2"; shift 2 ;;
    -o) shift 2 ;;
    *) shift ;;
  esac
done

case "$uri" in
  *"/resourceGroups/${resource_group}/providers/Microsoft.ApiManagement/aigateways/${gateway_name}?"*)
    if [ "$method" = "get" ]; then
      if [ "$(read_state live 0)" != "1" ]; then
        echo "Status Code: 404 ResourceNotFound" >&2
        exit 1
      fi
      if [ -n "$query" ]; then
        printf '%s|%s|%s|%s|%s\n' \
          "$(read_state provisioning_state Succeeded)" \
          "$(read_state sku Standard)" \
          "$(read_state owner "$environment_name")" \
          "$location" \
          "$(read_state target_state null)"
      elif [ "$json_output" = "1" ]; then
        printf '{"properties":{"provisioningState":"%s","targetProvisioningState":"%s"},"sku":{"name":"%s"},"tags":{"azd-env-name":"%s"},"location":"%s"}\n' \
          "$(read_state provisioning_state Succeeded)" "$(read_state target_state null)" \
          "$(read_state sku Standard)" "$(read_state owner "$environment_name")" "$location"
      fi
      if [ "$(read_state target_state null)" = "Deleting" ] &&
        [ "${STUB_TRANSIENT_DELETE:-0}" = "1" ]; then
        printf '0' > "$state_dir/live"
      fi
      exit 0
    fi
    if [ "$method" = "delete" ]; then
      if [ "${STUB_TRANSIENT_DELETE:-0}" = "1" ]; then
        printf 'Succeeded' > "$state_dir/provisioning_state"
        printf 'Deleting' > "$state_dir/target_state"
      else
        printf '0' > "$state_dir/live"
      fi
      increment delete_count
      exit 0
    fi
    ;;
esac

echo "unsupported az rest call: $method $uri" >&2
exit 2
STUB

chmod +x "$stub_bin/az" "$stub_bin/azd"

if ! command -v pwsh >/dev/null 2>&1; then
  fail "PowerShell is required to validate Windows lifecycle hook behavior"
fi
if command -v cygpath >/dev/null 2>&1; then
  for cli in az azd; do
    printf '@echo off\r\n"%s" "%%~dp0%s" %%*\r\n' \
      "$(cygpath -w "$(command -v bash)")" "$cli" > "$stub_bin/$cli.cmd"
  done
  env PATH="$stub_bin:$PATH" pwsh -NoLogo -NoProfile -Command '
    foreach ($cli in "az", "azd") {
      if ((Get-Command $cli).Name -ne "$cli.cmd") {
        throw "Windows regression tests must execute the .cmd wrappers."
      }
    }
  '
fi

new_case() {
  local name="$1"
  case_dir="$temp_root/$lifecycle_language-$name"
  mkdir -p "$case_dir"
  printf '0' > "$case_dir/live"
  printf 'Standard' > "$case_dir/sku"
  printf 'tues' > "$case_dir/owner"
  printf 'Succeeded' > "$case_dir/provisioning_state"
  output_file="$case_dir/output"
  error_file="$case_dir/error"
  marker_file="$case_dir/apim-lifecycle.state"
  native_marker_file="$marker_file"
  if command -v cygpath >/dev/null 2>&1; then
    native_marker_file="$(cygpath -w "$marker_file")"
  fi
}

run_lifecycle() {
  env \
    PATH="$stub_bin:$PATH" \
    STUB_STATE_DIR="$case_dir" \
    AZURE_ENV_NAME=tues \
    AZURE_SUBSCRIPTION_ID=00000000-0000-0000-0000-000000000001 \
    AI_GATEWAY_RESOURCE_GROUP=rg-tues-abc12345-gateway \
    AI_GATEWAY_NAME=aigw-abc12345 \
    AI_GATEWAY_LOCATION="${TEST_GATEWAY_LOCATION-eastus2}" \
    APIM_LIFECYCLE_STATE_FILE="$native_marker_file" \
    APIM_LIFECYCLE_POLL_INITIAL_SECONDS=0 \
    APIM_LIFECYCLE_POLL_MAX_SECONDS=0 \
    APIM_LIFECYCLE_IDENTITY_SETTLE_SECONDS="${TEST_SETTLE_SECONDS:-0}" \
    APIM_LIFECYCLE_OPERATION_TIMEOUT_SECONDS="${TEST_TIMEOUT_SECONDS:-2}" \
    "${lifecycle_command[@]}" "$1" >"$output_file" 2>"$error_file"
}

run_lifecycle_without_gateway_values() {
  env \
    PATH="$stub_bin:$PATH" \
    STUB_STATE_DIR="$case_dir" \
    STUB_NO_GATEWAY_VALUES=1 \
    STUB_DISCOVERY_ENABLED="${STUB_DISCOVERY_ENABLED:-0}" \
    STUB_FAILED_DEPLOYMENT="${STUB_FAILED_DEPLOYMENT:-}" \
    STUB_NESTED_FAILURE="${STUB_NESTED_FAILURE:-0}" \
    STUB_GROUP_OWNER="${STUB_GROUP_OWNER:-tues}" \
    AZURE_ENV_NAME=tues \
    AZURE_SUBSCRIPTION_ID=00000000-0000-0000-0000-000000000001 \
    AI_GATEWAY_LOCATION="${TEST_GATEWAY_LOCATION-eastus2}" \
    APIM_LIFECYCLE_STATE_FILE="$native_marker_file" \
    APIM_LIFECYCLE_POLL_INITIAL_SECONDS=0 \
    APIM_LIFECYCLE_POLL_MAX_SECONDS=0 \
    APIM_LIFECYCLE_IDENTITY_SETTLE_SECONDS=0 \
    APIM_LIFECYCLE_OPERATION_TIMEOUT_SECONDS=2 \
    "${lifecycle_command[@]}" "$1" >"$output_file" 2>"$error_file"
}

for lifecycle_language in bash powershell; do
  if [ "$lifecycle_language" = powershell ]; then
    lifecycle_command=(pwsh -NoLogo -NoProfile -File "$powershell_script")
    export STUB_DISALLOW_AZ_QUERY=1 STUB_FAIL_ACCOUNT_SHOW=1
  else
    lifecycle_command=(bash "$lifecycle_script")
    unset STUB_DISALLOW_AZ_QUERY STUB_FAIL_ACCOUNT_SHOW
  fi

new_case fresh-environment
run_lifecycle_without_gateway_values prepare
[ ! -f "$marker_file" ] || fail "fresh environment created a lifecycle marker"
assert_contains "$output_file" "no lifecycle cleanup is needed"

new_case healthy-preserved
printf '1' > "$case_dir/live"
run_lifecycle prepare
assert_file_value "$case_dir/live" 1
[ ! -f "$case_dir/delete_count" ] || fail "healthy gateway was deleted"
assert_contains "$output_file" "Preserving healthy environment-owned AI Gateway"

for application_location in westus japaneast northcentralus; do
  new_case "preserve-old-$application_location"
  printf '1' > "$case_dir/live"
  export STUB_NO_GATEWAY_LOCATION=1 TEST_GATEWAY_LOCATION="" STUB_AZURE_LOCATION="$application_location"
  run_lifecycle prepare
  assert_file_value "$case_dir/env-set" "AI_GATEWAY_LOCATION=eastus2"
  assert_file_value "$case_dir/live" 1
  unset STUB_NO_GATEWAY_LOCATION TEST_GATEWAY_LOCATION STUB_AZURE_LOCATION
done

new_case preserve-discovered-region
printf '1' > "$case_dir/live"
export STUB_NO_GATEWAY_LOCATION=1 TEST_GATEWAY_LOCATION="" STUB_DISCOVERY_ENABLED=1 STUB_GATEWAY_LOCATION=swedencentral
run_lifecycle_without_gateway_values prepare
assert_file_value "$case_dir/env-set" "AI_GATEWAY_LOCATION=swedencentral"
unset STUB_NO_GATEWAY_LOCATION TEST_GATEWAY_LOCATION STUB_DISCOVERY_ENABLED STUB_GATEWAY_LOCATION

new_case preserve-region-before-recovery
printf '1' > "$case_dir/live"
printf 'Failed' > "$case_dir/provisioning_state"
export STUB_NO_GATEWAY_LOCATION=1 TEST_GATEWAY_LOCATION=""
run_lifecycle prepare
assert_file_value "$case_dir/env-set" "AI_GATEWAY_LOCATION=eastus2"
assert_file_value "$case_dir/delete_count" 1
unset STUB_NO_GATEWAY_LOCATION TEST_GATEWAY_LOCATION

new_case preserve-region-save-fails
printf '1' > "$case_dir/live"
export STUB_NO_GATEWAY_LOCATION=1 TEST_GATEWAY_LOCATION="" STUB_FAIL_ENV_SET=1
if run_lifecycle prepare; then fail "failed region persistence was ignored"; fi
assert_contains "$error_file" "could not preserve the existing AI Gateway region"
[ ! -f "$case_dir/delete_count" ] || fail "gateway was deleted before its region was saved"
unset STUB_NO_GATEWAY_LOCATION TEST_GATEWAY_LOCATION STUB_FAIL_ENV_SET

for mapping in eastus:eastus eastus2:eastus2 swedencentral:swedencentral northcentralus:westcentralus westus:westus2 japaneast:eastus2; do
  new_case "regional-limit-${mapping%%:*}"
  export STUB_NO_GATEWAY_LOCATION=1 TEST_GATEWAY_LOCATION="" STUB_AZURE_LOCATION="${mapping%%:*}"
  export STUB_QUOTA_LOCATION="${mapping#*:}" STUB_QUOTA_COUNT=5
  if run_lifecycle_without_gateway_values prepare; then fail "regional gateway limit was ignored"; fi
  assert_contains "$error_file" "region ${mapping#*:} already has 5 AI Gateways"
  assert_contains "$error_file" "azd env set AI_GATEWAY_LOCATION <supported-region>"
  unset STUB_NO_GATEWAY_LOCATION TEST_GATEWAY_LOCATION STUB_AZURE_LOCATION STUB_QUOTA_LOCATION STUB_QUOTA_COUNT
done

new_case regional-limit-override
export TEST_GATEWAY_LOCATION=westus3 STUB_QUOTA_COUNT=5 STUB_QUOTA_LOCATION=eastus2
run_lifecycle_without_gateway_values prepare
unset TEST_GATEWAY_LOCATION STUB_QUOTA_COUNT STUB_QUOTA_LOCATION

new_case regional-limit-read-fails
export STUB_FAIL_RESOURCE_LIST=1
if run_lifecycle prepare; then fail "failed regional limit read was ignored"; fi
assert_contains "$error_file" "could not check the regional AI Gateway limit"
unset STUB_FAIL_RESOURCE_LIST

new_case regional-limit-invalid-response
export STUB_INVALID_RESOURCE_LIST=1
if run_lifecycle prepare; then fail "invalid regional limit response was accepted"; fi
assert_contains "$error_file" "Azure returned an invalid regional AI Gateway"
unset STUB_INVALID_RESOURCE_LIST

new_case regional-limit-not-full
export STUB_QUOTA_COUNT=4
run_lifecycle_without_gateway_values prepare
unset STUB_QUOTA_COUNT

new_case existing-gateway-at-limit
printf '1' > "$case_dir/live"
export STUB_QUOTA_COUNT=5
run_lifecycle prepare
[ ! -f "$case_dir/quota-query" ] || fail "existing gateway was treated as a new gateway"
[ ! -f "$case_dir/env-set" ] || fail "explicit gateway location was overwritten"
unset STUB_QUOTA_COUNT

new_case failed-owned-discovered
printf '1' > "$case_dir/live"
printf 'Failed' > "$case_dir/provisioning_state"
STUB_DISCOVERY_ENABLED=1
export STUB_DISCOVERY_ENABLED
run_lifecycle_without_gateway_values prepare
unset STUB_DISCOVERY_ENABLED
assert_file_value "$case_dir/live" 0
assert_file_value "$case_dir/delete_count" 1
assert_contains "$output_file" "Recovering terminal-Failed"

new_case failed-owned
printf '1' > "$case_dir/live"
printf 'Failed' > "$case_dir/provisioning_state"
run_lifecycle prepare
assert_file_value "$case_dir/live" 0
assert_file_value "$case_dir/delete_count" 1
assert_contains "$marker_file" "state=settled"
assert_contains "$output_file" "Recovering terminal-Failed"

new_case failed-owned-deleting-transition
printf '1' > "$case_dir/live"
printf 'Failed' > "$case_dir/provisioning_state"
STUB_TRANSIENT_DELETE=1
export STUB_TRANSIENT_DELETE
run_lifecycle prepare
unset STUB_TRANSIENT_DELETE
assert_file_value "$case_dir/live" 0
assert_file_value "$case_dir/delete_count" 1
assert_contains "$output_file" "Waiting for AI Gateway aigw-abc12345 to finish deleting"
assert_contains "$marker_file" "state=settled"

new_case already-deleting
printf '1' > "$case_dir/live"
printf 'Succeeded' > "$case_dir/provisioning_state"
printf 'Deleting' > "$case_dir/target_state"
STUB_TRANSIENT_DELETE=1
export STUB_TRANSIENT_DELETE
run_lifecycle prepare
unset STUB_TRANSIENT_DELETE
[ ! -f "$case_dir/delete_count" ] || fail "already-deleting gateway received another DELETE"
assert_file_value "$case_dir/live" 0
assert_contains "$output_file" "Waiting for environment-owned AI Gateway"
assert_contains "$marker_file" "state=settled"

new_case postdown-already-deleting
printf '1' > "$case_dir/live"
printf 'Succeeded' > "$case_dir/provisioning_state"
printf 'Deleting' > "$case_dir/target_state"
STUB_TRANSIENT_DELETE=1
export STUB_TRANSIENT_DELETE
run_lifecycle cleanup
unset STUB_TRANSIENT_DELETE
[ ! -f "$case_dir/delete_count" ] || fail "postdown sent another DELETE to an already-deleting gateway"
assert_file_value "$case_dir/live" 0
assert_contains "$output_file" "Waiting for environment-owned AI Gateway"
assert_contains "$marker_file" "state=settled"

new_case mismatched-ownership
printf '1' > "$case_dir/live"
printf 'Failed' > "$case_dir/provisioning_state"
printf 'another-environment' > "$case_dir/owner"
if run_lifecycle prepare; then
  fail "mismatched ownership was accepted"
fi
[ ! -f "$case_dir/delete_count" ] || fail "mismatched gateway was deleted"
assert_contains "$error_file" "expected azd-env-name=tues"

new_case postdown-delete
printf '1' > "$case_dir/live"
run_lifecycle cleanup
assert_file_value "$case_dir/live" 0
assert_file_value "$case_dir/delete_count" 1
assert_contains "$marker_file" "state=settled"

new_case recent-identity-failure
STUB_FAILED_DEPLOYMENT=tues-failed-deployment
export STUB_FAILED_DEPLOYMENT
run_lifecycle_without_gateway_values prepare
unset STUB_FAILED_DEPLOYMENT
assert_contains "$marker_file" "failure_id=tues-failed-deployment:"
assert_contains "$marker_file" "state=settled"

new_case unowned-recent-failure
STUB_FAILED_DEPLOYMENT=tues-unowned-failed-deployment
STUB_GROUP_OWNER=another-environment
export STUB_FAILED_DEPLOYMENT STUB_GROUP_OWNER
if run_lifecycle_without_gateway_values prepare; then
  fail "mismatched failed-deployment ownership was accepted"
fi
unset STUB_FAILED_DEPLOYMENT STUB_GROUP_OWNER
[ ! -f "$marker_file" ] || fail "unowned failure created a lifecycle marker"
assert_contains "$error_file" "resource group is tagged for"
assert_contains "$error_file" "azd environment another-environment"

new_case nested-recent-identity-failure
STUB_FAILED_DEPLOYMENT=tues-nested-failed-deployment
STUB_NESTED_FAILURE=1
export STUB_FAILED_DEPLOYMENT STUB_NESTED_FAILURE
run_lifecycle_without_gateway_values prepare
unset STUB_FAILED_DEPLOYMENT STUB_NESTED_FAILURE
assert_contains "$marker_file" "failure_id=tues-nested-failed-deployment:"
assert_contains "$marker_file" "Microsoft.Resources/deployments/ai-gateway-test"
assert_contains "$marker_file" "state=settled"

new_case empty-postdown
run_lifecycle_without_gateway_values cleanup
[ ! -f "$marker_file" ] || fail "empty postdown created a lifecycle marker"
assert_contains "$output_file" "no lifecycle cleanup is needed"

new_case settle-exhausted
cat > "$marker_file" <<'MARKER'
version=1
environment_name=tues
subscription_id=00000000-0000-0000-0000-000000000001
resource_group=rg-tues-abc12345-gateway
gateway_name=aigw-abc12345
location=eastus2
state=ready
action_epoch=0
failure_id=
MARKER
TEST_SETTLE_SECONDS=30 TEST_TIMEOUT_SECONDS=0
export TEST_SETTLE_SECONDS TEST_TIMEOUT_SECONDS
if run_lifecycle prepare; then
  fail "identity settle exhaustion reported success"
fi
unset TEST_SETTLE_SECONDS TEST_TIMEOUT_SECONDS
assert_contains "$error_file" "cleanup did not remain quiet"
assert_contains "$error_file" "rerun 'azd provision'"
assert_contains "$error_file" "run 'azd down'"
assert_contains "$marker_file" "state=pending"
done
unset STUB_DISALLOW_AZ_QUERY STUB_FAIL_ACCOUNT_SHOW

new_case powershell-fresh-preprovision
env \
  PATH="$stub_bin:$PATH" \
  STUB_STATE_DIR="$case_dir" \
  STUB_DISALLOW_AZ_QUERY=1 \
  STUB_FAIL_ACCOUNT_SHOW=1 \
  AZURE_ENV_NAME=tues \
  AZURE_SUBSCRIPTION_ID=00000000-0000-0000-0000-000000000001 \
  AI_GATEWAY_RESOURCE_GROUP=rg-tues-abc12345-gateway \
  AI_GATEWAY_NAME=aigw-abc12345 \
  APIM_LIFECYCLE_STATE_FILE="$native_marker_file" \
  APIM_LIFECYCLE_IDENTITY_SETTLE_SECONDS=0 \
  pwsh -NoLogo -NoProfile -File "$repo_root/infra/scripts/configure-ai-gateway.ps1" --prepare-bicep \
  >"$output_file" 2>"$error_file" || {
    head -40 "$error_file" >&2
    fail "fresh PowerShell preprovision failed on an expected missing-resource probe"
  }
[ ! -f "$case_dir/delete_count" ] || fail "fresh preprovision deleted a resource"

if grep -n -- '--query' "$repo_root"/infra/scripts/*.ps1 "$repo_root"/scripts/*.ps1; then
  fail "PowerShell scripts must filter Azure CLI JSON locally instead of using query expressions"
fi
(
  cd "$repo_root"
  pwsh -NoLogo -NoProfile -Command '
    $ErrorActionPreference = "Stop"
    Get-ChildItem infra/scripts,scripts -Filter *.ps1 | ForEach-Object {
      $tokens = $null
      $errors = $null
      [void][System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$tokens, [ref]$errors)
      if ($errors.Count) { throw ($errors | Out-String) }
    }
  '
)

for token in \
  "2026-11-01" \
  "Microsoft.ApiManagement/aigateways" \
  "Standard" \
  "azd-env-name" \
  "FailedIdentityOperation" \
  "ActivationFailed" \
  "If-Match=*" \
  "APIM_LIFECYCLE_IDENTITY_SETTLE_SECONDS" \
  "APIM_LIFECYCLE_OPERATION_TIMEOUT_SECONDS"; do
  assert_contains "$lifecycle_script" "$token"
  assert_contains "$powershell_script" "$token"
done
for legacy_contract in \
  "Microsoft.ApiManagement/service" \
  "deletedservices" \
  "AIGateway"; do
  assert_not_contains "$lifecycle_script" "$legacy_contract"
  assert_not_contains "$powershell_script" "$legacy_contract"
done

assert_contains "$repo_root/azure.yaml" "postdown:"
assert_contains "$repo_root/azure.yaml" "manage-ai-gateway-lifecycle.sh cleanup"
assert_contains "$repo_root/azure.yaml" "manage-ai-gateway-lifecycle.ps1 cleanup"
assert_contains "$repo_root/infra/scripts/configure-ai-gateway.sh" "manage-ai-gateway-lifecycle.sh\" prepare"
assert_contains "$repo_root/infra/scripts/configure-ai-gateway.ps1" "manage-ai-gateway-lifecycle.ps1\") prepare"
for postprovision_script in \
  "$repo_root/infra/scripts/configure-ai-gateway.sh" \
  "$repo_root/infra/scripts/configure-ai-gateway.ps1"; do
  assert_contains "$postprovision_script" "Microsoft.ApiManagement/aigateways"
  assert_contains "$postprovision_script" "Microsoft.ApiManagement/service"
  assert_contains "$postprovision_script" "frontend.defaultHostname"
  assert_contains "$postprovision_script" "/default/models/openai/v1/responses"
  assert_contains "$postprovision_script" "contentSafety"
  assert_contains "$postprovision_script" "hateSeverity"
  assert_contains "$postprovision_script" "selfHarmSeverity"
  assert_contains "$postprovision_script" "sexualSeverity"
  assert_contains "$postprovision_script" "violenceSeverity"
  assert_contains "$postprovision_script" "Medium"
done

assert_contains "$repo_root/infra/scripts/configure-ai-gateway.sh" '"policies": [{'
assert_contains "$repo_root/infra/scripts/configure-ai-gateway.ps1" 'policies = @('
for script_file in \
  "$repo_root/infra/scripts/configure-ai-gateway.sh" \
  "$repo_root/infra/scripts/configure-ai-gateway.ps1" \
  "$repo_root/infra/scripts/manage-ai-gateway-lifecycle.sh" \
  "$repo_root/infra/scripts/manage-ai-gateway-lifecycle.ps1"; do
  assert_not_contains "$script_file" "python3"
  assert_not_contains "$script_file" "github_credential_validator.py"
  assert_not_contains "$script_file" "jq "
done

echo "APIM lifecycle tests passed."
