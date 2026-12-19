#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
TEST_REPO_ROOT="$repo_root"
source "$repo_root/scripts/test-support.sh"
test_sanitize_localai_environment
scratch="$(test_mktemp_dir installer-safety)"
trap 'rm -rf -- "$scratch"' EXIT

source "$repo_root/lib/config.sh"
source "$repo_root/lib/installer_safety.sh"

fail() {
  printf 'installer safety test failed: %s\n' "$*" >&2
  exit 1
}

# Register each fixture root so only expected scratch paths can cross a test
# host boundary. The state/project paths are canonical allowed names used only
# for validation and the run0 argument probe; the test never creates them.
declare -A SYNTHETIC_ROOTS=()
declare -A SYNTHETIC_FILES=()
register_synthetic_root() {
  local role="$1" path="$2"
  [[ "$path" == /* ]] || fail "synthetic root must be absolute: $role"
  [[ -z "${SYNTHETIC_ROOTS[$role]+registered}" ]] || fail "duplicate synthetic root role: $role"
  SYNTHETIC_ROOTS["$role"]="$path"
}

register_synthetic_file() {
  local role="$1" path="$2"
  [[ "$path" == "$scratch/"* ]] || fail "synthetic file must stay under task scratch: $role"
  [[ -z "${SYNTHETIC_FILES[$role]+registered}" ]] || fail "duplicate synthetic file role: $role"
  SYNTHETIC_FILES["$role"]="$path"
}

synthetic_root() {
  local role="$1"
  [[ -n "${SYNTHETIC_ROOTS[$role]+registered}" ]] || fail "unregistered synthetic root: $role"
  printf '%s\n' "${SYNTHETIC_ROOTS[$role]}"
}

is_registered_synthetic_root() {
  local role="$1" path="$2"
  [[ -n "${SYNTHETIC_ROOTS[$role]+registered}" && "${SYNTHETIC_ROOTS[$role]}" == "$path" ]]
}

synthetic_file() {
  local role="$1"
  [[ -n "${SYNTHETIC_FILES[$role]+registered}" ]] || fail "unregistered synthetic file: $role"
  printf '%s\n' "${SYNTHETIC_FILES[$role]}"
}

is_registered_synthetic_file() {
  local role="$1" path="$2"
  [[ -n "${SYNTHETIC_FILES[$role]+registered}" && "${SYNTHETIC_FILES[$role]}" == "$path" ]]
}

register_synthetic_root state "/var/lib/localai-test-${BASHPID}"
register_synthetic_root project "$(synthetic_root state)/build/localai-oci"
register_synthetic_root backend_volume "$scratch/backend-volume"
register_synthetic_root backend_bind "$scratch/backends"
register_synthetic_root old_backend_bind "$scratch/old-backends"
register_synthetic_root unrelated_bind "$scratch/models"
register_synthetic_file selinux_metadata "$scratch/selinux.state"
register_synthetic_file invalid_selinux_metadata "$scratch/invalid.state"
register_synthetic_file duplicate_selinux_metadata "$scratch/duplicate.state"
register_synthetic_file readability_config "$scratch/readability.conf"
synthetic_state_root="$(synthetic_root state)"
synthetic_project_root="$(synthetic_root project)"
synthetic_backend_volume="$(synthetic_root backend_volume)"
synthetic_backend_bind="$(synthetic_root backend_bind)"
synthetic_old_backend_bind="$(synthetic_root old_backend_bind)"
synthetic_unrelated_bind="$(synthetic_root unrelated_bind)"
synthetic_container_id=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
metadata="$(synthetic_file selinux_metadata)"
invalid_metadata="$(synthetic_file invalid_selinux_metadata)"
duplicate_metadata="$(synthetic_file duplicate_selinux_metadata)"
readability_config="$(synthetic_file readability_config)"

expect_reject() {
  local description="$1"; shift
  if "$@" >/dev/null 2>&1; then fail "expected rejection: $description"; fi
}

# This only examines /etc metadata; no host state is created or modified.
localai_installer_check_config_parent /etc/localai/localai.conf || fail "canonical config parent was rejected"
expect_reject noncanonical-config-parent localai_installer_check_config_parent /etc/unrelated/localai.conf
expect_reject service-data-under-etc localai_installer_validate_managed_path /etc/localai state
(
  LOCALAI_INSTALLER_TEMP_FILES=()
  localai_installer_cleanup_temps
) || fail "empty temporary-file cleanup returned failure"
bash -c 'set -e; source "$1/lib/installer_safety.sh"; LOCALAI_INSTALLER_TEMP_FILES=(); trap localai_installer_cleanup_temps EXIT; exit 0' _ "$repo_root" || fail "empty cleanup changed successful EXIT status"

mkdir -p "$scratch/old-assets" "$scratch/new-assets"
printf 'old\n' > "$scratch/old-assets/localai.lock"
printf 'new\n' > "$scratch/new-assets/localai.lock"
localai_installer_check_legacy_assets "$scratch/old-assets" "$scratch/new-assets" "$(id -u)" || fail "known legacy assets rejected"
printf 'unknown\n' > "$scratch/old-assets/unknown"
expect_reject unknown-legacy-asset localai_installer_check_legacy_assets "$scratch/old-assets" "$scratch/new-assets" "$(id -u)"
rm "$scratch/old-assets/unknown"
chmod 0666 "$scratch/old-assets/localai.lock"
expect_reject writable-legacy-asset localai_installer_check_legacy_assets "$scratch/old-assets" "$scratch/new-assets" "$(id -u)"
chmod 0644 "$scratch/old-assets/localai.lock"
rm "$scratch/old-assets/localai.lock"
ln -s "$scratch/new-assets/localai.lock" "$scratch/old-assets/localai.lock"
expect_reject linked-legacy-asset localai_installer_check_legacy_assets "$scratch/old-assets" "$scratch/new-assets" "$(id -u)"
mkdir -p "$scratch/copy-source" "$scratch/copy-destination"
printf 'asset\n' > "$scratch/copy-source/tool"
chmod 0755 "$scratch/copy-source/tool" "$scratch/copy-source"
chmod 0700 "$scratch/copy-destination"
localai_installer_copy_project_assets "$scratch/copy-source" "$scratch/copy-destination" || fail "asset copy failed"
[[ "$(stat -c '%a' "$scratch/copy-destination")" == 700 && -x "$scratch/copy-destination/tool" ]] || fail "asset copy changed destination mode or lost executable mode"

expect_reject_with_message() {
  local description="$1" expected_message="$2" output
  shift 2
  if output="$("$@" 2>&1)"; then fail "expected rejection: $description"; fi
  [[ "$output" == *"$expected_message"* ]] || fail "wrong rejection reason for $description: $output"
}

assert_call_order() {
  local file="$1" first="$2" second="$3" third="$4" first_line second_line third_line
  first_line="$(/usr/bin/grep -n -E "^[[:space:]]*$first([[:space:]]|$)" "$file" | /usr/bin/head -n 1 | /usr/bin/cut -d: -f1)"
  second_line="$(/usr/bin/grep -n -E "^[[:space:]]*$second([[:space:]]|$)" "$file" | /usr/bin/head -n 1 | /usr/bin/cut -d: -f1)"
  third_line="$(/usr/bin/grep -n -E "^[[:space:]]*$third([[:space:]]|$)" "$file" | /usr/bin/head -n 1 | /usr/bin/cut -d: -f1)"
  [[ -n "$first_line" && -n "$second_line" && -n "$third_line" ]] || fail "missing lifecycle guard call in $file"
  (( first_line < second_line && second_line < third_line )) || fail "unsafe lifecycle guard order in $file"
}

printf 'Managed path and service account checks\n'
localai_installer_validate_managed_path /var/lib/localai-test state || fail "ordinary dedicated state path rejected"
localai_installer_validate_managed_path /var/lib/localai/models models || fail "LocalAI state descendant rejected"
localai_installer_validate_managed_path "$synthetic_state_root" fixture-state || fail "registered synthetic state root rejected"
localai_installer_validate_managed_path "$synthetic_project_root" fixture-project || fail "registered synthetic project root rejected"
if [[ "$(/usr/bin/realpath -m -- /srv/localai-data)" == /srv/localai-data ]]; then
  localai_installer_validate_managed_path /srv/localai-data data || fail "custom /srv state path rejected"
fi
if [[ "$(/usr/bin/realpath -m -- /opt/localai-data)" == /opt/localai-data ]]; then
  localai_installer_validate_managed_path /opt/localai-data data || fail "custom /opt state path rejected"
fi
expect_reject filesystem-root localai_installer_validate_managed_path / root
expect_reject shared-var-root localai_installer_validate_managed_path /var var
expect_reject system-state-root localai_installer_validate_managed_path /var/lib lib
expect_reject non-localai-var-lib localai_installer_validate_managed_path /var/lib/containers/storage data
expect_reject forbidden-var-lib-sibling localai_installer_validate_managed_path /var/lib/postgresql data
expect_reject etc-descendant localai_installer_validate_managed_path /etc/ssl/private data
expect_reject canonical-config-as-service-state localai_installer_validate_managed_path /etc/localai data
expect_reject usr-descendant localai_installer_validate_managed_path /usr/lib/systemd data
expect_reject proc-descendant localai_installer_validate_managed_path /proc/sys data
expect_reject dev-descendant localai_installer_validate_managed_path /dev/dri data
expect_reject run-descendant localai_installer_validate_managed_path /run/user/1000 data
expect_reject tmp-descendant localai_installer_validate_managed_path /tmp/localai data
expect_reject user-home-descendant localai_installer_validate_managed_path /home/test-user/data data
expect_reject logs-descendant localai_installer_validate_managed_path /var/log/journal data
expect_reject traversal localai_installer_validate_managed_path /var/lib/localai/../other traversal
expect_reject root-account localai_installer_validate_service_account_name root service
expect_reject numeric-root-account localai_installer_validate_service_account_name 0 service
mkdir -p "$scratch/real"
ln -s "$scratch/real" "$scratch/link"
expect_reject symlink-path localai_installer_validate_managed_path "$scratch/link/data" symlink

mkdir -p "$scratch/no-op-on-failure"
chmod 0710 "$scratch/no-op-on-failure"
before_owner="$(/usr/bin/stat -c '%u' -- "$scratch/no-op-on-failure")"
before_mode="$(/usr/bin/stat -c '%a' -- "$scratch/no-op-on-failure")"
(
  source "$repo_root/lib/installer_safety.sh"
  localai_installer_validate_managed_path() { return 1; }
  localai_installer_ensure_service_directory "$scratch/no-op-on-failure" blocked "$(id -un)" "$(id -gn)" "$(id -u)" 0700 && exit 1
  [[ "$(/usr/bin/stat -c '%u' -- "$scratch/no-op-on-failure")" == "$before_owner" ]]
  [[ "$(/usr/bin/stat -c '%a' -- "$scratch/no-op-on-failure")" == "$before_mode" ]]
) || fail "service-directory helper changed ownership or mode after path rejection"

printf 'Legacy user-unit parent migration checks\n'
(
  legacy_parent="$scratch/legacy-systemd"
  mkdir -p "$legacy_parent/user"
  chmod 0750 "$legacy_parent"
  chmod 0700 "$legacy_parent/user"
  printf 'managed unit\n' >"$legacy_parent/user/localai.service"
  test_uid="$(id -u)" test_user="$(id -un)" test_group="$(id -gn)"
  # The fixture is in task scratch; only this exact synthetic path is allowed.
  # shellcheck disable=SC2329
  localai_installer_validate_managed_path() {
    [[ "$1" == "$legacy_parent" || "$1" == "$legacy_parent/user" ]]
  }
  # Simulate the legacy root owner while retaining a user-owned scratch fixture.
  # shellcheck disable=SC2329
  localai_installer_systemd_stat() {
    if [[ "$1" == -c && "$2" == %u && "$4" == "$legacy_parent" ]]; then
      printf '0\n'
    else
      /usr/bin/stat "$@"
    fi
  }
  localai_installer_check_user_systemd_parent "$legacy_parent" legacy "$test_uid"
  localai_installer_ensure_user_systemd_parent "$legacy_parent" legacy "$test_user" "$test_group" "$test_uid"
  [[ "$(stat -c %a "$legacy_parent")" == 751 ]]
  [[ "$(<"$legacy_parent/user/localai.service")" == 'managed unit' ]]
  chmod 0750 "$legacy_parent"
  : >"$legacy_parent/unknown"
  expect_reject unknown-legacy-entry localai_installer_check_user_systemd_parent "$legacy_parent" legacy "$test_uid"
  [[ "$(stat -c %a "$legacy_parent")" == 750 ]]
  rm "$legacy_parent/unknown"
  chmod 0755 "$legacy_parent/user"
  expect_reject public-legacy-user-dir localai_installer_check_user_systemd_parent "$legacy_parent" legacy "$test_uid"
  [[ "$(stat -c %a "$legacy_parent")" == 750 ]]
)

printf 'Installer lifecycle guard ordering checks\n'
assert_call_order "$repo_root/secureblue-localai-install/install.sh" \
  preflight_existing_backend_state preflight_user_systemd_parent stop_existing_managed_service
assert_call_order "$repo_root/secureblue-localai-install/install.sh" \
  stop_existing_managed_service remove_preflighted_existing_container ensure_container_userns
assert_call_order "$repo_root/localai-podman-compose/install.sh" \
  confirm_localai_rebind preflight_localai_backend_state ensure_user_manager
assert_call_order "$repo_root/localai-podman-compose/install.sh" \
  select_compose_file write_caddyfile write_compose_file
assert_call_order "$repo_root/localai-podman-compose/install.sh" \
  preflight_tls_podman_parents localai_installer_prepare_config ensure_tls_user
assert_call_order "$repo_root/localai-podman-compose/install.sh" \
  label_container_state write_caddyfile rebind_localai_if_requested
assert_call_order "$repo_root/secureblue-localai-install/uninstall.sh" \
  preflight_backend_state stop_service remove_container
assert_call_order "$repo_root/secureblue-localai-install/uninstall.sh" \
  preflight_backend_state confirm_service_account_removal stop_service
assert_call_order "$repo_root/secureblue-localai-install/uninstall.sh" \
  remove_user_subids disable_user_linger remove_state_dir
assert_call_order "$repo_root/localai-podman-compose/uninstall.sh" \
  preflight_removal_targets confirm_tls_service_account_removal stop_service
assert_call_order "$repo_root/localai-podman-compose/uninstall.sh" \
  stop_service remove_container remove_unit_and_config
assert_call_order "$repo_root/localai-podman-compose/uninstall.sh" \
  disable_tls_user_linger remove_tls_user remove_state
! rg -q 'podman_migrate\(\)|/usr/bin/podman system migrate' \
  "$repo_root/secureblue-localai-install/install.sh" "$repo_root/localai-podman-compose/install.sh" || fail "installer still runs automatic account-wide Podman migration"
! rg -q 'podman image rm -f' "$repo_root/secureblue-localai-install/uninstall.sh" || fail "image removal still force-removes containers that use the image"
! rg -q '^ExecStartPre=.*podman rm' "$repo_root/secureblue-localai-install/localai.service.in" || fail "generated LocalAI unit still removes a same-name container unconditionally"
rg -F -q -- '--label=io.localai.secureblue.managed=localai' "$repo_root/secureblue-localai-install/localai.service.in" || fail "generated LocalAI unit is missing its managed-role label"
rg -F -q -- '--label=io.localai.secureblue.state=${LOCALAI_STATE_DIR}' "$repo_root/secureblue-localai-install/localai.service.in" || fail "generated LocalAI unit is missing its state-specific ownership label"
rg -F -q -- '--label=io.localai.secureblue.container=${LOCALAI_CONTAINER_NAME}' "$repo_root/secureblue-localai-install/localai.service.in" || fail "generated LocalAI unit is missing its container-name ownership label"
rg -F -q -- '--filter=label=io.localai.secureblue.managed=localai' "$repo_root/secureblue-localai-install/localai.service.in" || fail "generated LocalAI stop command is missing the managed-role filter"
rg -F -q -- '--filter=label=io.localai.secureblue.state=${LOCALAI_STATE_DIR}' "$repo_root/secureblue-localai-install/localai.service.in" || fail "generated LocalAI stop command is missing the state filter"
rg -F -q -- '--filter=label=io.localai.secureblue.container=${LOCALAI_CONTAINER_NAME}' "$repo_root/secureblue-localai-install/localai.service.in" || fail "generated LocalAI stop command is missing the container-name filter"
unit_state_dir=/var/lib/localai-unit-test
unit_container_name=localai-unit-test
stop_command="$(sed -n 's/^ExecStop=//p' "$repo_root/secureblue-localai-install/localai.service.in" | \
  sed -e "s|\${LOCALAI_STATE_DIR}|$unit_state_dir|g" \
      -e "s|\${LOCALAI_CONTAINER_NAME}|$unit_container_name|g")"
read -r -a actual_stop_argv <<<"$stop_command"
expected_stop_argv=(
  /usr/bin/podman stop -t 30
  --filter=label=io.localai.secureblue.managed=localai
  "--filter=label=io.localai.secureblue.state=$unit_state_dir"
  "--filter=label=io.localai.secureblue.container=$unit_container_name"
)
[[ "${#actual_stop_argv[@]}" -eq "${#expected_stop_argv[@]}" ]] || fail "generated ExecStop argv has an unexpected shape"
for index in "${!expected_stop_argv[@]}"; do
  [[ "${actual_stop_argv[$index]}" == "${expected_stop_argv[$index]}" ]] || fail "generated ExecStop argv does not match the managed label filters"
done

printf 'TLS upgrade preserves a running backend and the legacy Compose definition\n'
# The installer functions read fixture variables and call these stubs indirectly.
# shellcheck disable=SC1090,SC2034,SC2329
(
  installer="$repo_root/localai-podman-compose/install.sh"
  # shellcheck disable=SC1090
  source <(sed -n '/^confirm_localai_rebind() {$/,/^}/p' "$installer")
  # shellcheck disable=SC1090
  source <(sed -n '/^rebind_localai_if_requested() {$/,/^}/p' "$installer")
  tls_backend_port=11455 tls_public_host=localai.example.test tls_public_port=443
  rebind_localai_loopback=1 tls_backend_host=127.0.0.1 LOCALAI_BIND_HOST=127.0.0.2
  confirm() { return 1; }
  confirm_localai_rebind 2>/dev/null
  [[ "$rebind_localai_loopback" == 0 && "$tls_backend_host" == "$LOCALAI_BIND_HOST" ]]
  rebind_localai_if_requested
)
# The installer functions read fixture variables and call these stubs indirectly.
# shellcheck disable=SC1090,SC2034,SC2329
(
  source "$repo_root/lib/tls_compose_render.sh"
  source <(sed -n '/^select_compose_file() {$/,/^}/p' "$repo_root/localai-podman-compose/install.sh")
  yaml_quote() { localai_tls_compose_yaml_quote "$1"; }
  log() { :; }
  die() { printf '%s\n' "$*" >&2; exit 1; }
  tls_state_dir="$scratch/upgrade-tls"
  tls_compose_dir="$tls_state_dir/compose"
  tls_compose_file_name=localai-tls-compose.yaml
  tls_service_name=localai-tls-compose.service
  tls_container_name=localai-tls tls_project_name=localai-tls tls_uid="$(id -u)"
  unit="$tls_state_dir/.config/systemd/user/$tls_service_name"
  legacy="$tls_compose_dir/$tls_compose_file_name"
  mkdir -p "${unit%/*}" "$tls_compose_dir"
  printf "services:\n  localai-tls:\n    container_name: 'localai-tls'\n" >"$legacy"
  if (select_compose_file) 2>/dev/null; then fail "unreferenced definition was accepted"; fi
  printf 'Description=LocalAI TLS reverse proxy compose stack\nExecStart=/usr/bin/podman compose -p localai-tls -f %s up -d\n' "$legacy" >"$unit"
  select_compose_file
  [[ "$tls_compose_file_name" == localai-tls-compose.managed.yaml ]]
  [[ ! -e "$tls_compose_dir/$tls_compose_file_name" && -f "$legacy" ]]
  printf 'unrelated\n' >"$tls_compose_dir/$tls_compose_file_name"
  tls_compose_file_name=localai-tls-compose.yaml
  if (select_compose_file) 2>/dev/null; then fail "an unrelated migration target was accepted"; fi
  printf '%s\n' '# Managed by LocalAI secureblue TLS installer.' >"$tls_compose_dir/localai-tls-compose.managed.yaml"
  select_compose_file
  [[ "$tls_compose_file_name" == localai-tls-compose.managed.yaml ]]
)

printf 'SELinux rollback metadata parser checks\n'
cat >"$metadata" <<'EOF'
version=1
action=modify
port=8443
previous_type=http_port_t
new_type=systemd_socket_proxyd_port_t
EOF
chmod 0600 "$metadata"
if [[ "$(id -u)" != 0 ]]; then
  expect_reject non-root-owned-rollback-metadata localai_installer_check_root_file "$metadata" "SELinux rollback metadata"
fi
localai_installer_check_root_file() {
  if [[ "$#" == 2 ]]; then
    case "$2" in
      'SELinux rollback metadata')
        if is_registered_synthetic_file selinux_metadata "$1" || \
          is_registered_synthetic_file invalid_selinux_metadata "$1" || \
          is_registered_synthetic_file duplicate_selinux_metadata "$1"; then
          [[ -f "$1" && ! -L "$1" ]]
          return
        fi
        ;;
      'installed configuration')
        if is_registered_synthetic_file readability_config "$1"; then
          [[ -f "$1" && ! -L "$1" ]]
          return
        fi
        ;;
    esac
  fi
  /usr/bin/bash -c 'source "$1"; shift; localai_installer_check_root_file "$@"' \
    -- "$repo_root/lib/installer_safety.sh" "$@"
}
[[ "$(localai_installer_read_selinux_port_state "$metadata")" == 'modify|8443|http_port_t|systemd_socket_proxyd_port_t' ]] || fail "valid rollback metadata was not parsed"
printf 'LOCALAI_BIND_HOST=127.0.0.1\n' >"$readability_config"
chmod 0640 "$readability_config"
expect_reject group-only-readable-config localai_installer_check_root_config_file "$readability_config"
chmod 0644 "$readability_config"
localai_installer_check_root_config_file "$readability_config" || fail "world-readable shared config rejected"
sed 's/new_type=/unknown=/' "$metadata" >"$invalid_metadata"
chmod 0600 "$invalid_metadata"
expect_reject unknown-metadata-key localai_installer_read_selinux_port_state "$invalid_metadata"
cat >"$duplicate_metadata" <<'EOF'
version=1
action=add
action=modify
port=8443
previous_type=
new_type=systemd_socket_proxyd_port_t
EOF
chmod 0600 "$duplicate_metadata"
expect_reject duplicate-metadata-key localai_installer_read_selinux_port_state "$duplicate_metadata"

printf 'Legacy TLS alias precedence checks\n'
cat >"$scratch/config" <<'EOF'
LOCALAI_TLS_ENABLED=false
LOCALAI_TLS_PUBLIC_HOST=canonical-file.example
LOCALAI_TLS_PUBLIC_PORT=9443
EOF
(
  export LOCALAI_TLS_PUBLIC_HOST=canonical-env.example
  export LOCALAI_TLS_BIND_HOST=legacy-env.example
  export LOCALAI_TLS_PUBLIC_PORT=9444
  export LOCALAI_TLS_BIND_PORT=9445
  source "$repo_root/lib/config.sh"
  source "$repo_root/lib/installer_safety.sh"
  localai_installer_load_config "$scratch/config" canonical
  [[ "$LOCALAI_TLS_PUBLIC_HOST" == canonical-env.example ]] || exit 1
  [[ "$LOCALAI_TLS_PUBLIC_PORT" == 9444 ]] || exit 1
) || fail "canonical TLS environment keys did not win over legacy aliases"

printf 'Rootless volume ownership checks\n'
(
  # Exercise the production lookup against fixture ranges, never host allocations.
  uid="$(id -u)"
  printf '%s:1310720:65536\n%s:1500000:1\nother-account:2000000:100\n' "$(id -un)" "$uid" >"$scratch/subuid"
  # shellcheck disable=SC1090,SC2016
  source <(sed -n '/^localai_installer_volume_owner_allowed() {$/,/^}/{
    s|/etc/subuid|"$scratch/subuid"|
    p
  }' "$repo_root/lib/installer_safety.sh")
  root=/var/lib/localai/.local/share/containers/storage/volumes
  path="$root/test/_data"
  localai_installer_volume_owner_allowed "$path" "$root" test "$uid" 1310720
  localai_installer_volume_owner_allowed "$path" "$root" test "$uid" 1376255
  localai_installer_volume_owner_allowed "$path" "$root" test "$uid" 1500000
  for owner in 1310719 1376256 2000000; do
    expect_reject "unassigned owner $owner" localai_installer_volume_owner_allowed "$path" "$root" test "$uid" "$owner"
  done
  for invalid in "$root/test" "$root/other/_data" "$path/nested" "/other/test/_data"; do
    expect_reject "unexpected mount $invalid" localai_installer_volume_owner_allowed "$invalid" "$root" test "$uid" 1310720
  done
  expect_reject ordinary-path localai_installer_volume_owner_allowed "$path" "" "" "$uid" 1310720
)

printf 'Backend volume preflight checks with multiple mounts\n'
(
  # The test scratch directory is under /var/home, which production correctly
  # rejects as a managed path. Stub only the two path checks for this exact
  # synthetic Podman volume so these assertions exercise its contents. Real
  # protected-path and symlink checks above still use the production helpers.
  localai_installer_validate_managed_path() {
    if [[ "$#" == 2 && "$2" == "legacy backend volume path" ]] && is_registered_synthetic_root backend_volume "$1"; then
      return 0
    fi
    /usr/bin/bash -c 'source "$1"; shift; localai_installer_validate_managed_path "$@"' \
      -- "$repo_root/lib/installer_safety.sh" "$@"
  }
  localai_installer_check_directory_chain() {
    if [[ "$#" == 5 && "$2" == "legacy backend volume path" && "$3" == "$(id -u)" ]] && is_registered_synthetic_root backend_volume "$1"; then
      return 0
    fi
    /usr/bin/bash -c 'source "$1"; shift; localai_installer_check_directory_chain "$@"' \
      -- "$repo_root/lib/installer_safety.sh" "$@"
  }
  expect_reject_with_message unregistered-scratch-volume-path \
    'legacy backend volume path may not be inside a protected system tree' \
    localai_installer_validate_managed_path "$scratch/unregistered-volume" "legacy backend volume path"

  mkdir -p "$synthetic_backend_volume"
  printf 'existing-backend\n' >"$synthetic_backend_volume/marker"
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  fake_podman() {
    [[ "$1" == /usr/bin/podman ]] || return 90
    shift
    case "$1" in
      ps)
        printf 'localai\n'
        ;;
      inspect)
        case "$3" in
          '{{.Id}}') printf '%s\n' "$synthetic_container_id" ;;
          '{{json .Config.Labels}}') printf '{"io.localai.secureblue.managed":"localai","io.localai.secureblue.state":"%s","io.localai.secureblue.container":"localai"}\n' "$synthetic_state_root" ;;
          '{{json .Mounts}}')
            printf '[{"Type":"bind","Name":"","Source":"%s","Destination":"/models"},' "$synthetic_unrelated_bind"
            printf '{"Type":"volume","Name":"backends-id","Source":"%s","Destination":"/backends/models"}]\n' "$synthetic_backend_volume"
            ;;
          *) return 91 ;;
        esac
        ;;
      volume)
        [[ "$2" == inspect ]] || return 92
        printf 'volume-inspect %s\n' "$5" >>"$scratch/podman.calls"
        printf '"%s"\n' "$synthetic_backend_volume"
        ;;
      diff)
        printf 'diff\n' >>"$scratch/podman.calls"
        printf ''
        ;;
      *) return 93 ;;
    esac
  }
  expect_reject_with_message populated-anonymous-backend-volume \
    'has data in anonymous or named /backends volume backends-id' \
    localai_installer_preflight_backend_containers fake_podman "$synthetic_backend_bind" "$(id -u)" "$synthetic_state_root" localai
  rm -f "$synthetic_backend_volume/marker"
  localai_installer_preflight_backend_containers fake_podman "$synthetic_backend_bind" "$(id -u)" "$synthetic_state_root" localai || fail "empty /backends volume was not allowed"
  [[ "$(/usr/bin/grep -c '^volume-inspect backends-id$' "$scratch/podman.calls")" == 2 ]] || fail "both volume-content fixtures did not inspect the synthetic volume"
  [[ "$(/usr/bin/grep -c '^diff$' "$scratch/podman.calls")" == 1 ]] || fail "the empty-volume positive control did not reach the writable-layer check"
) || fail "backend volume preflight fixtures failed"

fake_missing_destination_podman() {
  [[ "$1" == /usr/bin/podman ]] || return 90
  shift
  case "$1" in
    ps) printf 'localai\n' ;;
    inspect)
      case "$3" in
        '{{.Id}}') printf '%s\n' "$synthetic_container_id" ;;
        '{{json .Config.Labels}}') printf '{"io.localai.secureblue.managed":"localai","io.localai.secureblue.state":"%s","io.localai.secureblue.container":"localai"}\n' "$synthetic_state_root" ;;
        '{{json .Mounts}}') printf '[{"Type":"bind","Name":"","Source":"%s/backends"}]\n' "$scratch" ;;
        *) return 91 ;;
      esac
      ;;
    diff) printf '' ;;
    *) return 93 ;;
  esac
}
expect_reject_with_message missing-mount-destination 'has malformed mount metadata' \
localai_installer_preflight_backend_containers fake_missing_destination_podman "$synthetic_backend_bind" "$(id -u)" "$synthetic_state_root" localai

fake_nonlist_mounts_podman() {
  [[ "$1" == /usr/bin/podman ]] || return 90
  shift
  case "$1" in
    ps) printf 'localai\n' ;;
    inspect)
      case "$3" in
        '{{.Id}}') printf '%s\n' "$synthetic_container_id" ;;
        '{{json .Config.Labels}}') printf '{"io.localai.secureblue.managed":"localai","io.localai.secureblue.state":"%s","io.localai.secureblue.container":"localai"}\n' "$synthetic_state_root" ;;
        '{{json .Mounts}}') printf 'false\n' ;;
        *) return 91 ;;
      esac
      ;;
    diff) printf '' ;;
    *) return 93 ;;
  esac
}
expect_reject_with_message non-list-mount-metadata 'has malformed mount metadata' \
  localai_installer_preflight_backend_containers fake_nonlist_mounts_podman "$synthetic_backend_bind" "$(id -u)" "$synthetic_state_root" localai

# The function is called indirectly by a helper or test.
# shellcheck disable=SC2329
fake_podman() {
  [[ "$1" == /usr/bin/podman ]] || return 90
  shift
  case "$1" in
    ps) printf 'localai\n' ;;
    inspect)
      case "$3" in
        '{{.Id}}') printf '%s\n' "$synthetic_container_id" ;;
        '{{json .Config.Labels}}') printf '{"io.localai.secureblue.managed":"localai","io.localai.secureblue.state":"%s","io.localai.secureblue.container":"localai"}\n' "$synthetic_state_root" ;;
        '{{json .Mounts}}') printf '[{"Type":"bind","Name":"","Source":"%s","Destination":"/backends"}]\n' "$synthetic_backend_bind" ;;
        *) return 91 ;;
      esac
      ;;
    diff) printf '' ;;
    *) return 93 ;;
  esac
}
localai_installer_preflight_backend_containers fake_podman "$synthetic_backend_bind" "$(id -u)" "$synthetic_state_root" localai || fail "canonical host-backed /backends mount was rejected"

# The function is called indirectly by a helper or test.
# shellcheck disable=SC2329
fake_podman() {
  [[ "$1" == /usr/bin/podman ]] || return 90
  shift
  case "$1" in
    ps) printf 'localai\n' ;;
    inspect)
      case "$3" in
        '{{.Id}}') printf '%s\n' "$synthetic_container_id" ;;
        '{{json .Config.Labels}}') printf '{"io.localai.secureblue.managed":"localai","io.localai.secureblue.state":"%s","io.localai.secureblue.container":"localai"}\n' "$synthetic_state_root" ;;
        '{{json .Mounts}}') printf '[{"Type":"bind","Name":"","Source":"%s","Destination":"/backends"}]\n' "$synthetic_old_backend_bind" ;;
        *) return 91 ;;
      esac
      ;;
    diff) printf '' ;;
    *) return 93 ;;
  esac
}
expect_reject_with_message changed-bind-source \
  "stores backends at $synthetic_old_backend_bind for /backends, while the new service uses $synthetic_backend_bind" \
  localai_installer_preflight_backend_containers fake_podman "$synthetic_backend_bind" "$(id -u)" "$synthetic_state_root" localai

fake_podman() {
  [[ "$1" == /usr/bin/podman ]] || return 90
  shift
  case "$1" in
    ps) printf 'localai\n' ;;
    inspect)
      case "$3" in
        '{{.Id}}') printf '%s\n' "$synthetic_container_id" ;;
        '{{json .Config.Labels}}') printf '{"io.localai.secureblue.managed":"localai","io.localai.secureblue.state":"%s","io.localai.secureblue.container":"localai"}\n' "$synthetic_state_root" ;;
        '{{json .Mounts}}') printf '[]\n' ;;
        *) return 91 ;;
      esac
      ;;
    diff) printf 'C /backends/downloaded.gguf\n' ;;
    *) return 93 ;;
  esac
}
expect_reject_with_message writable-layer-backend-data 'has writable-layer data under /backends' \
  localai_installer_preflight_backend_containers fake_podman "$synthetic_backend_bind" "$(id -u)" "$synthetic_state_root" localai

(
  # shellcheck disable=SC2329
  fake_named_volume_podman() {
    [[ "$1" == /usr/bin/podman ]] || return 90
    shift
    case "$1" in
      ps) printf 'localai\n' ;;
      inspect)
        case "$3" in
          '{{.Id}}') printf '%s\n' "$synthetic_container_id" ;;
          '{{json .Config.Labels}}') printf '{"io.localai.secureblue.managed":"localai","io.localai.secureblue.state":"%s","io.localai.secureblue.container":"localai"}\n' "$synthetic_state_root" ;;
          '{{json .Mounts}}') printf '[{"Type":"volume","Name":"%s","Source":"%s","Destination":"%s"}]\n' "$mock_volume" "$synthetic_backend_volume" "$mock_destination" ;;
          *) return 91 ;;
        esac ;;
      volume)
        [[ "$2" == inspect && "$3" == --format && "$4" == '{{json .}}' ]] || return 92
        printf '{"Name":"localai-image-backends","Driver":"local","Options":{},"Labels":{"io.localai.secureblue.managed":"image-volume","io.localai.secureblue.state":"%s","io.localai.secureblue.container":"localai","io.localai.secureblue.role":"backends"}}\n' "$synthetic_state_root" ;;
      diff) printf '%s\n' "$mock_diff" ;;
      *) return 93 ;;
    esac
  }
  mock_volume=localai-image-backends
  mock_destination=/backends
  mock_diff='A /backends'
  localai_installer_preflight_backend_containers fake_named_volume_podman "$synthetic_backend_bind" "$(id -u)" "$synthetic_state_root" localai || fail "managed persistent volume was rejected"
  mock_diff='A /backends/file'
  expect_reject writable-layer-under-managed-volume localai_installer_preflight_backend_containers fake_named_volume_podman "$synthetic_backend_bind" "$(id -u)" "$synthetic_state_root" localai
  mock_volume=unknown-volume
  mock_destination=/models
  mock_diff=
  expect_reject unknown-image-volume localai_installer_preflight_backend_containers fake_named_volume_podman "$synthetic_backend_bind" "$(id -u)" "$synthetic_state_root" localai
)

printf 'Project and Podman storage separation checks\n'
localai_installer_check_project_location "$synthetic_state_root/build/localai-oci" "$synthetic_state_root" || fail "normal project directory rejected"
for project_path in "$synthetic_state_root/.local" "$synthetic_state_root/.local/share/containers/storage/volumes" "$synthetic_state_root/.config/containers"; do
  expect_reject overlapping-project-directory localai_installer_check_project_location "$project_path" "$synthetic_state_root"
done

printf 'Managed-container ownership integration checks\n'
source_production_function() {
  local source_file="$1" function_name="$2"
  # The source path is selected or generated at runtime.
  # shellcheck disable=SC1090
  source <(/usr/bin/sed -n "/^${function_name}() {$/,/^}/p" "$source_file")
}

printf 'Optional ROCm policy installation checks\n'
# shellcheck disable=SC2034,SC2329
(
  script_dir="$repo_root/secureblue-localai-install"
  # Substitute host probes and policy tools without changing the host.
  # shellcheck disable=SC1090
  source <(sed -n '/^install_rocm_policy() {$/,/^}/{
    s|/dev/kfd|/dev/null|g
    s|/usr/share/udica/templates/base_container.cil|/dev/null|g
    s|/usr/bin/selinuxenabled|true|g
    s|/usr/bin/getsebool|mock_boolean|g
    s|/usr/bin/semodule|mock_install|g
    p
  }' "$script_dir/install.sh")
  die() { exit 1; }
  mock_boolean() { [[ "$1" == localai_rocm_map && -e "$scratch/policy-installed" ]]; }
  mock_install() {
    [[ "$*" == "-i /dev/null $script_dir/localai-rocm.cil" ]] || exit 1
    grep -Fxq '(boolean localai_rocm_map false)' "$3" || exit 1
    echo installed >>"$scratch/policy-installed"
  }
  enable_rocm_access_control=0 install_service=1
  install_rocm_policy
  [[ ! -e "$scratch/policy-installed" ]] || exit 1
  enable_rocm_access_control=1
  if (install_service=0; install_rocm_policy); then exit 1; fi
  install_rocm_policy
  install_rocm_policy
  [[ "$(cat "$scratch/policy-installed")" == installed ]]
)

printf 'TLS container label checks\n'
# shellcheck disable=SC2034,SC2329
(
  source_production_function "$repo_root/localai-podman-compose/install.sh" label_container_state
  tls_state_dir="$scratch/label-state"
  tls_config_dir="$tls_state_dir/caddy" tls_cache_dir="$tls_state_dir/cache"
  tls_certs_dir="$tls_state_dir/certs" tls_app_home_dir="$tls_state_dir/home"
  tls_storage_dir="$tls_state_dir/storage"
  mkdir -p "$tls_state_dir"/{caddy,cache,certs,home,storage,data,config} "$scratch/label-bin" "$scratch/outside"
  touch "$tls_config_dir/Caddyfile" "$scratch/outside/untouched"
  ln -s "$scratch/outside" "$tls_config_dir/link"
  selinuxenabled() { return 0; }
  log() { :; }
  die() { printf '%s\n' "$*" >&2; exit 1; }
  export PATH="$scratch/label-bin:$PATH" LABEL_LOG="$scratch/labels"
  cat >"$scratch/label-bin/chcon" <<'STUB'
#!/usr/bin/env bash
[[ "$1 $2 $3 $4" == '-h -t container_file_t --' ]] || exit 2
shift 4
printf '%s\n' "$@" >>"$LABEL_LOG"
exit "${LABEL_STATUS:-0}"
STUB
  chmod +x "$scratch/label-bin/chcon"
  label_container_state
  grep -Fxq "$tls_config_dir/Caddyfile" "$LABEL_LOG" || fail "Caddyfile was skipped"
  if grep -q '/untouched$' "$LABEL_LOG"; then fail "followed a directory symlink"; fi
  export LABEL_STATUS=1
  if (label_container_state) 2>"$scratch/label-error"; then fail "ignored a label failure"; fi
  grep -q 'Could not label the mounted TLS directories' "$scratch/label-error"
)

printf 'Private rootless Podman storage ancestry checks\n'
(
  source_production_function "$repo_root/secureblue-localai-install/install.sh" ensure_private_rootless_storage_ancestry
  state_dir="$scratch/rootless-storage-home"
  service_user="$(id -un)"
  service_uid="$(id -u)"
  mkdir -m 0750 -- "$state_dir"
  mkdir -m 0755 -- "$state_dir/.local"
  mkdir -m 0755 -- "$state_dir/.local/share"
  mkdir -m 0755 -- "$state_dir/.local/share/containers"
  printf 'preserved\n' >"$state_dir/.local/share/containers/marker"
  # Test the production helper's directory policy and mode arguments without
  # asking the system installer to manage a path under the test checkout.
  # shellcheck disable=SC2329
  localai_installer_check_directory_chain() {
    [[ "$1" == "$state_dir" || "$1" == "$state_dir/"* ]]
  }
  # shellcheck disable=SC2329
  localai_installer_ensure_service_directory() {
    mkdir -p -- "$1"
    chown "$3:$4" -- "$1"
    chmod "$6" -- "$1"
  }
  # shellcheck disable=SC2329
  die() { fail "rootless storage ancestry: $*"; }
  ensure_private_rootless_storage_ancestry
  for path in "$state_dir/.local" "$state_dir/.local/share" "$state_dir/.local/share/containers"; do
    [[ "$(stat -c '%a:%u' -- "$path")" == "700:$(id -u)" ]] || fail "rootless storage ancestor was not private and service-owned"
  done
  [[ "$(<"$state_dir/.local/share/containers/marker")" == preserved ]] || fail "rootless storage hardening removed existing data"
)

printf 'SELinux TCP port override classification checks\n'
(
  source_production_function "$repo_root/localai-podman-compose/install.sh" tcp_port_match_from_listing
  source_production_function "$repo_root/localai-podman-compose/install.sh" tcp_port_local_override
  source_production_function "$repo_root/localai-podman-compose/install.sh" tcp_port_base_match
  source_production_function "$repo_root/localai-podman-compose/install.sh" tcp_port_type
  source_production_function "$repo_root/localai-podman-compose/install.sh" selinux_port_change_action
  # shellcheck disable=SC2329
  semanage() {
    [[ "$1" == port && "$2" == -l ]] || return 90
    if [[ "${3:-}" == -C ]]; then printf '%s\n' "$mock_local_ports"; else printf '%s\n' "$mock_base_ports"; fi
  }
  mock_base_ports=$'unreserved_port_t tcp 1024-65535\nhttp_port_t tcp 80, 443\nreserved_port_t tcp 8443'
  mock_local_ports=''
  [[ "$(tcp_port_match_from_listing "$mock_base_ports" 18444)" == 'range|unreserved_port_t' ]]
  [[ -z "$(tcp_port_local_override 18444)" ]]
  [[ "$(tcp_port_type 18444)" == unreserved_port_t ]]
  [[ "$(selinux_port_change_action "$(tcp_port_local_override 18444)" "$(tcp_port_base_match 18444)")" == 'add|add|' ]]
  [[ "$(tcp_port_base_match 8443)" == 'exact|reserved_port_t' ]]
  [[ "$(tcp_port_type 8443)" == reserved_port_t ]]
  [[ "$(selinux_port_change_action "$(tcp_port_local_override 8443)" "$(tcp_port_base_match 8443)")" == 'add|modify|' ]]

  mock_local_ports=$'custom_port_t tcp 18444\nadmin_range_t tcp 20000-21000'
  [[ "$(tcp_port_local_override 18444)" == 'exact|custom_port_t' ]]
  [[ "$(tcp_port_type 18444)" == custom_port_t ]]
  [[ "$(selinux_port_change_action "$(tcp_port_local_override 18444)" "$(tcp_port_base_match 18444)")" == 'modify|modify|custom_port_t' ]]
  [[ "$(tcp_port_local_override 20444)" == 'range|admin_range_t' ]]
  if selinux_port_change_action "$(tcp_port_local_override 20444)" "$(tcp_port_base_match 20444)"; then
    fail "administrator-defined SELinux port range was marked safe to modify"
  else
    [[ "$?" == 2 ]] || fail "administrator-defined SELinux port range returned an unexpected classification"
  fi

  mock_local_ports='local_range_t tcp 18000-19000,18444'
  [[ "$(tcp_port_local_override 18444)" == 'exact|local_range_t' ]]
  mock_local_ports=$'local_range_t tcp 18000-19000\nlocal_exact_t tcp 18444'
  [[ "$(tcp_port_type 18444)" == local_exact_t ]]
  [[ "$(selinux_port_change_action "$(tcp_port_local_override 18444)" "$(tcp_port_base_match 18444)")" == 'modify|modify|local_exact_t' ]]
) || fail "SELinux TCP port override classification failed"

printf 'SELinux port rollback preserves local override state checks\n'
(
  source_production_function "$repo_root/localai-podman-compose/install.sh" restore_forward_selinux_port_if_tracked
  # shellcheck disable=SC2034
  tls_selinux_port_type=systemd_socket_proxyd_port_t
  mock_state_file="$scratch/selinux-port-state"
  mock_base_type=reserved_port_t mock_local_override=systemd_socket_proxyd_port_t
  touch "$mock_state_file"
  # shellcheck disable=SC2329
  selinux_port_state_file() { printf '%s\n' "$mock_state_file"; }
  # shellcheck disable=SC2329
  localai_installer_read_selinux_port_state() { printf '%s\n' "$mock_state"; }
  # shellcheck disable=SC2329
  tcp_port_type() { [[ -n "$mock_local_override" ]] && printf '%s\n' "$mock_local_override" || printf '%s\n' "$mock_base_type"; }
  # shellcheck disable=SC2329
  tcp_port_local_override() {
    if [[ -n "$mock_local_override" ]]; then printf 'exact|%s\n' "$mock_local_override"; fi
    return 0
  }
  # shellcheck disable=SC2329
  require_cmd() { :; }
  # shellcheck disable=SC2329
  log() { :; }
  # shellcheck disable=SC2329
  die() { printf 'ERROR: %s\n' "$*" >&2; return 1; }
  # shellcheck disable=SC2329
  run0_pipe() {
    printf '%s\n' "$*" >> "$scratch/selinux-port-rollback-calls"
    if [[ "$3" == -d ]]; then mock_local_override=''
    elif [[ "$3" == -m ]]; then mock_local_override="$5"
    fi
  }
  # shellcheck disable=SC2329
  localai_installer_remove_selinux_port_state() { : > "$scratch/selinux-port-removed"; }

  mock_state='add|8443||systemd_socket_proxyd_port_t'
  restore_forward_selinux_port_if_tracked public
  [[ -z "$mock_local_override" && "$(tcp_port_type 8443)" == reserved_port_t ]]
  rg -q '^semanage port -d -p tcp 8443$' "$scratch/selinux-port-rollback-calls"

  : > "$scratch/selinux-port-rollback-calls"
  : > "$scratch/selinux-port-removed"
  mock_local_override=systemd_socket_proxyd_port_t
  mock_state='modify|18444|admin_port_t|systemd_socket_proxyd_port_t'
  restore_forward_selinux_port_if_tracked internal
  [[ "$mock_local_override" == admin_port_t ]]
  rg -q '^semanage port -m -t admin_port_t -p tcp 18444$' "$scratch/selinux-port-rollback-calls"

  : > "$scratch/selinux-port-rollback-calls"
  : > "$scratch/selinux-port-removed"
  mock_local_override=''
  mock_base_type=systemd_socket_proxyd_port_t
  mock_state='modify|8443|reserved_port_t|systemd_socket_proxyd_port_t'
  restore_forward_selinux_port_if_tracked public
  [[ ! -s "$scratch/selinux-port-rollback-calls" ]] || fail "SELinux rollback recreated an override deleted by an administrator"
  [[ -e "$scratch/selinux-port-removed" ]] || fail "SELinux rollback retained metadata after an administrator removed its override"
) || fail "SELinux port rollback did not restore the original local override state"

printf 'Uninstall rollback prefers exact SELinux entries over ranges checks\n'
(
  source_production_function "$repo_root/localai-podman-compose/uninstall.sh" tcp_port_type
  source_production_function "$repo_root/localai-podman-compose/uninstall.sh" tcp_port_match_from_listing
  source_production_function "$repo_root/localai-podman-compose/uninstall.sh" tcp_port_local_override
  source_production_function "$repo_root/localai-podman-compose/uninstall.sh" restore_one_selinux_port_label
  mock_state_file="$scratch/uninstall-selinux-port-state"
  mock_base_listing='unreserved_port_t tcp 1024-65535'
  mock_listing=$'unreserved_port_t tcp 1024-65535\nsystemd_socket_proxyd_port_t tcp 8443'
  mock_local_listing='systemd_socket_proxyd_port_t tcp 8443'
  touch "$mock_state_file"
  # shellcheck disable=SC2329
  selinux_port_state_file() { printf '%s\n' "$mock_state_file"; }
  # shellcheck disable=SC2329
  localai_installer_read_selinux_port_state() { printf 'add|8443||systemd_socket_proxyd_port_t\n'; }
  # shellcheck disable=SC2329
  localai_installer_remove_selinux_port_state() { : > "$scratch/uninstall-selinux-port-removed"; }
  # shellcheck disable=SC2329
  semanage() {
    [[ "$1" == port && "$2" == -l ]] || return 90
    if [[ "${3:-}" == -C ]]; then printf '%s\n' "$mock_local_listing"
    else printf '%s\n' "$mock_listing"; fi
  }
  # shellcheck disable=SC2329
  run0_pipe() {
    printf '%s\n' "$*" >> "$scratch/uninstall-selinux-port-calls"
    [[ "$*" == 'semanage port -d -p tcp 8443' ]] || return 91
    mock_listing="$mock_base_listing"
  }
  # shellcheck disable=SC2329
  log() { :; }
  # shellcheck disable=SC2329
  die() { printf 'ERROR: %s\n' "$*" >&2; return 1; }
  [[ "$(tcp_port_type 8443)" == systemd_socket_proxyd_port_t ]]
  restore_one_selinux_port_label internal
  [[ "$mock_listing" == "$mock_base_listing" ]]
  rg -q '^semanage port -d -p tcp 8443$' "$scratch/uninstall-selinux-port-calls"
  [[ -e "$scratch/uninstall-selinux-port-removed" ]]

  : > "$scratch/uninstall-selinux-port-calls"
  rm -f "$scratch/uninstall-selinux-port-removed"
  mock_listing=$'unreserved_port_t tcp 1024-65535\nsystemd_socket_proxyd_port_t tcp 8443'
  mock_local_listing=''
  # shellcheck disable=SC2329
  localai_installer_read_selinux_port_state() { printf 'modify|8443|reserved_port_t|systemd_socket_proxyd_port_t\n'; }
  restore_one_selinux_port_label internal
  [[ ! -s "$scratch/uninstall-selinux-port-calls" ]] || fail "uninstall rollback recreated an override deleted by an administrator"
  [[ -e "$scratch/uninstall-selinux-port-removed" ]] || fail "uninstall rollback retained metadata after administrator override deletion"
) || fail "uninstall rollback removed metadata while leaving a local exact port override"

printf 'TLS uninstall stops managed units before removing them checks\n'
(
  source_production_function "$repo_root/localai-podman-compose/uninstall.sh" stop_service
  source_production_function "$repo_root/localai-podman-compose/uninstall.sh" stop_tls_user_unit_if_present
  source_production_function "$repo_root/localai-podman-compose/uninstall.sh" remove_tls_user_unit_enablement
  # shellcheck disable=SC2329
  tls_host_unit_path() { printf '%s/%s\n' "$scratch/system-units" "$1"; }
  tls_forward_socket_name=localai-tls-forward.socket
  tls_forward_service_name=localai-tls-forward.service
  tls_service_name=localai-tls-compose.service
  legacy_tls_service_name=localai-tls.service
  tls_state_dir="$scratch/tls-stop-state"
  tls_user=localai-tls
  tls_uid=''
  mkdir -p "$scratch/system-units"
  : > "$scratch/system-units/$tls_forward_socket_name"
  : > "$scratch/system-units/$tls_forward_service_name"
  # shellcheck disable=SC2329
  log() { :; }
  # shellcheck disable=SC2329
  die() { printf 'ERROR: %s\n' "$*" >&2; return 1; }
  # shellcheck disable=SC2329
  run0_pipe() {
    printf '%s\n' "$*" >> "$scratch/tls-stop-calls"
    if [[ "${TEST_FAIL_SOCKET_STOP:-0}" == 1 && "$*" == *"$tls_forward_socket_name" ]]; then return 1; fi
  }
  export TEST_FAIL_SOCKET_STOP=1
  if stop_service 2>/dev/null; then fail "failed HTTPS socket stop was ignored"; fi
  [[ "$(wc -l < "$scratch/tls-stop-calls")" -eq 1 ]] || fail "uninstall continued stopping units after socket stop failure"
  unset TEST_FAIL_SOCKET_STOP
  : > "$scratch/tls-stop-calls"
  stop_service
  [[ "$(wc -l < "$scratch/tls-stop-calls")" -eq 2 ]] || fail "managed host units were not stopped"

  rm -f "$scratch/system-units/$tls_forward_socket_name" "$scratch/system-units/$tls_forward_service_name"
  : > "$scratch/tls-stop-calls"
  stop_service
  [[ ! -s "$scratch/tls-stop-calls" ]] || fail "absent managed units caused stop commands"

  mkdir -p "$tls_state_dir/.config/systemd/user"
  : > "$tls_state_dir/.config/systemd/user/$tls_service_name"
  mkdir -p "$tls_state_dir/.config/systemd/user/default.target.wants"
  ln -s "../$tls_service_name" "$tls_state_dir/.config/systemd/user/default.target.wants/$tls_service_name"
  tls_uid="$(id -u)"
  mock_manager_status=3
  # shellcheck disable=SC2329
  localai_installer_user_manager_is_active() { return "$mock_manager_status"; }
  # shellcheck disable=SC2329
  run_as_tls() {
    printf '%s\n' "$*" >> "$scratch/tls-user-stop-calls"
    [[ "${TEST_FAIL_USER_STOP:-0}" != 1 ]]
  }
  # shellcheck disable=SC2329
  localai_installer_check_directory_chain() { :; }
  # shellcheck disable=SC2329
  run0_pipe() {
    printf '%s\n' "$*" >> "$scratch/tls-stop-calls"
    if [[ "${1:-}" == /usr/bin/rm ]]; then "$@"; fi
  }
  stop_service
  [[ ! -e "$scratch/tls-user-stop-calls" ]] || fail "inactive user manager was treated as an unhandled stop failure"
  remove_tls_user_unit_enablement
  [[ ! -e "$tls_state_dir/.config/systemd/user/default.target.wants/$tls_service_name" ]] || fail "inactive-manager uninstall left the service enabled for reinstall"
  mock_manager_status=0
  stop_service
  [[ "$(wc -l < "$scratch/tls-user-stop-calls")" -eq 1 ]] || fail "active user manager did not receive a managed-unit stop"
  : > "$scratch/tls-user-stop-calls"
  mock_manager_status=4
  if stop_service 2>/dev/null; then fail "unknown user-manager state was treated as inactive"; fi
  [[ ! -s "$scratch/tls-user-stop-calls" ]] || fail "unknown manager state issued a user stop command"
) || fail "TLS uninstall ignored a managed service stop failure"

printf 'TLS state purge requires service-account quiescence checks\n'
(
  source_production_function "$repo_root/localai-podman-compose/uninstall.sh" remove_state
  tls_state_dir="$scratch/purge-tls-state"
  tls_cache_dir="$scratch/purge-tls-cache"
  tls_certs_dir="$scratch/purge-tls-certs"
  tls_config_dir="$scratch/purge-tls-config"
  tls_compose_dir="$scratch/purge-tls-compose"
  tls_uid=956
  purge_state=1 remove_user=0
  # shellcheck disable=SC2329
  tls_user_processes_running() { return 0; }
  # shellcheck disable=SC2329
  confirm() { return 0; }
  # shellcheck disable=SC2329
  run0_pipe() { printf 'purge-command\n' >> "$scratch/purge-commands"; }
  # shellcheck disable=SC2329
  die() { printf 'ERROR: %s\n' "$*" >&2; return 1; }
  if remove_state 2>/dev/null; then fail "state purge proceeded while TLS account processes were active"; fi
  [[ ! -e "$scratch/purge-commands" ]] || fail "state purge removed files before checking TLS account quiescence"
) || fail "TLS state purge did not fail closed while service processes remained"

printf 'TLS purge manager classification requires trusted process identity checks\n'
(
  source_production_function "$repo_root/localai-podman-compose/uninstall.sh" tls_user_pid_is_manager
  proc_root="$scratch/proc-fixture"
  mkdir -p "$proc_root/42" "$proc_root/43" "$proc_root/44"
  printf 'Uid:\t956\t956\t956\t956\n' > "$proc_root/42/status"
  printf '0::/user.slice/user-956.slice/user@956.service/init.scope\n' > "$proc_root/42/cgroup"
  printf '/usr/lib/systemd/systemd\0--user\0' > "$proc_root/42/cmdline"
  ln -s /usr/lib/systemd/systemd "$proc_root/42/exe"
  [[ -e "$proc_root/42/exe" ]]
  tls_user_pid_is_manager 42 956 42 /user.slice/user-956.slice/user@956.service "$proc_root" || fail "trusted user manager was not recognized"

  # A workload may copy the manager's argv; its executable still identifies it as a workload.
  printf 'Uid:\t956\t956\t956\t956\n' > "$proc_root/43/status"
  printf '0::/user.slice/user-956.slice/user@956.service/app.slice/workload.service\n' > "$proc_root/43/cgroup"
  printf '/usr/lib/systemd/systemd\0--user\0' > "$proc_root/43/cmdline"
  ln -s /usr/bin/bash "$proc_root/43/exe"
  if tls_user_pid_is_manager 43 956 42 /user.slice/user-956.slice/user@956.service "$proc_root"; then
    fail "spoofed systemd argv was accepted as the manager"
  fi

  # Even the systemd executable is not trusted outside the system manager's init scope.
  printf 'Uid:\t956\t956\t956\t956\n' > "$proc_root/44/status"
  printf '0::/user.slice/user-956.slice/user@956.service/app.slice/workload.service\n' > "$proc_root/44/cgroup"
  printf '/usr/lib/systemd/systemd\0--user\0' > "$proc_root/44/cmdline"
  ln -s /usr/lib/systemd/systemd "$proc_root/44/exe"
  if tls_user_pid_is_manager 44 956 44 /user.slice/user-956.slice/user@956.service "$proc_root"; then
    fail "systemd process outside init.scope was accepted as the manager"
  fi
) || fail "TLS process manager identity checks accepted a spoofed workload"

printf 'TLS uninstall removes only managed user-unit enablement links checks\n'
(
  source_production_function "$repo_root/localai-podman-compose/uninstall.sh" remove_tls_user_unit_enablement
  tls_state_dir="$scratch/unit-enablement-state"
  tls_service_name=localai-tls-compose.service
  legacy_tls_service_name=localai-tls.service
  tls_uid="$(id -u)"
  unit_dir="$tls_state_dir/.config/systemd/user"
  wants_dir="$unit_dir/default.target.wants"
  mkdir -p "$wants_dir"
  : > "$unit_dir/$tls_service_name"
  : > "$unit_dir/$legacy_tls_service_name"
  : > "$scratch/unrelated-unit.service"
  ln -s "$unit_dir/$tls_service_name" "$wants_dir/$tls_service_name"
  ln -s "../$legacy_tls_service_name" "$wants_dir/$legacy_tls_service_name"
  ln -s "$scratch/unrelated-unit.service" "$wants_dir/unrelated.service"
  # shellcheck disable=SC2329
  log() { :; }
  # The path-check behavior is covered elsewhere; this fixture isolates exact link-target cleanup.
  # shellcheck disable=SC2329
  localai_installer_check_directory_chain() { :; }
  # shellcheck disable=SC2329
  die() { exit 76; }
  # shellcheck disable=SC2329
  run0_pipe() { "$@"; }
  remove_tls_user_unit_enablement
  [[ ! -e "$wants_dir/$tls_service_name" && ! -L "$wants_dir/$tls_service_name" ]] || fail "managed enablement link survived uninstall"
  [[ ! -e "$wants_dir/$legacy_tls_service_name" && ! -L "$wants_dir/$legacy_tls_service_name" ]] || fail "legacy enablement link survived uninstall"
  [[ -L "$wants_dir/unrelated.service" ]] || fail "unrelated enablement link was removed"
) || fail "TLS uninstall did not safely clean its user-unit enablement links"

printf 'TLS Podman parent directory ownership checks\n'
(
  source_production_function "$repo_root/localai-podman-compose/install.sh" install_dirs
  tls_user=localai-tls tls_uid=955 tls_state_dir="$scratch/tls-state"
  tls_app_home_dir="$scratch/tls-state/app-home" tls_storage_dir="$scratch/tls-state/storage"
  tls_config_dir="$scratch/tls-state/config" tls_cache_dir="$scratch/tls-state/cache"
  tls_certs_dir="$scratch/tls-state/certs" tls_compose_dir="$scratch/tls-state/.local/share/localai-tls-compose"
  # shellcheck disable=SC2329
  localai_installer_ensure_service_directory() {
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "$6" >>"$scratch/tls-parent-calls"
  }
  # shellcheck disable=SC2329
  log() { :; }
  # shellcheck disable=SC2329
  die() { exit 75; }
  install_dirs
  expected="$(printf '%s\t%s\t%s\t%s\t%s\t%s\n%s\t%s\t%s\t%s\t%s\t%s\n%s\t%s\t%s\t%s\t%s\t%s' \
    "$tls_state_dir" 'TLS state directory' localai-tls localai-tls 955 0750 \
    "$tls_state_dir/.local" 'TLS Podman home directory' localai-tls localai-tls 955 0750 \
    "$tls_state_dir/.local/share" 'TLS Podman share directory' localai-tls localai-tls 955 0750)"
  [[ "$(head -n 3 "$scratch/tls-parent-calls")" == "$expected" ]]
  [[ "$(wc -l <"$scratch/tls-parent-calls")" -gt 3 ]]
) || fail "TLS Podman parents were not created as service-owned directories first"
rm -f -- "$scratch/tls-parent-calls"
if (
  source_production_function "$repo_root/localai-podman-compose/install.sh" install_dirs
  tls_user=localai-tls tls_uid=955 tls_state_dir="$scratch/tls-state-fail"
  # shellcheck disable=SC2034
  tls_app_home_dir="$scratch/tls-state-fail/app-home" tls_storage_dir="$scratch/tls-state-fail/storage"
  # shellcheck disable=SC2034
  tls_config_dir="$scratch/tls-state-fail/config" tls_cache_dir="$scratch/tls-state-fail/cache"
  # shellcheck disable=SC2034
  tls_certs_dir="$scratch/tls-state-fail/certs" tls_compose_dir="$scratch/tls-state-fail/.local/share/localai-tls-compose"
  # shellcheck disable=SC2329
  localai_installer_ensure_service_directory() {
    printf '%s\n' "$1" >>"$scratch/tls-parent-failure-calls"
    [[ "$1" != "$tls_state_dir/.local/share" ]]
  }
  # shellcheck disable=SC2329
  log() { :; }
  # shellcheck disable=SC2329
  die() { exit 75; }
  install_dirs
); then
  fail "TLS directory setup continued after parent-directory refusal"
else
  [[ "$?" == 75 ]] || fail "TLS directory setup returned an unexpected refusal status"
  [[ "$(wc -l <"$scratch/tls-parent-failure-calls")" == 3 ]] || fail "TLS directory setup continued after a parent refusal"
fi

printf 'TLS Podman parent paths are preflighted before account/config changes checks\n'
(
  source_production_function "$repo_root/localai-podman-compose/install.sh" preflight_tls_podman_parents
  tls_user=localai-tls
  tls_state_dir="$scratch/preflight-tls-state"
  # shellcheck disable=SC2329
  getent() { return 2; }
  # shellcheck disable=SC2329
  localai_installer_preflight_service_directory() {
    printf '%s\n' "$1" >> "$scratch/early-tls-preflight-paths"
    [[ "$1" != "$tls_state_dir/.local/share" ]]
  }
  if preflight_tls_podman_parents; then fail "unsafe Podman share parent passed early preflight"; fi
  [[ "$(wc -l < "$scratch/early-tls-preflight-paths")" -eq 3 ]] || fail "early preflight did not inspect each Podman parent"
  [[ "$(tail -n 1 "$scratch/early-tls-preflight-paths")" == "$tls_state_dir/.local/share" ]] || fail "early preflight missed the graphroot parent"
) || fail "unsafe TLS Podman parents were not rejected before setup mutations"

(
  source_production_function "$repo_root/localai-podman-compose/install.sh" retire_forward_units
  # These mocks are used by the extracted production function.
  # shellcheck disable=SC2329
  localai_installer_check_managed_file() { [[ ! -e "$1" ]] || rg -q '^# Managed by LocalAI secureblue TLS installer\.$' "$1"; }
  # shellcheck disable=SC2329
  run0_pipe() { printf '%s\n' "$*" >> "$scratch/retire-calls"; }
  # shellcheck disable=SC2329
  die() { exit 1; }
  mkdir -p "$scratch/forward-units"
  printf '# Managed by LocalAI secureblue TLS installer.\n' > "$scratch/forward-units/example.socket"
  printf '# Managed by LocalAI secureblue TLS installer.\n' > "$scratch/forward-units/example.service"
  printf '# Managed by LocalAI secureblue TLS installer.\n' > "$scratch/forward-units/previous.socket"
  printf '# Managed by LocalAI secureblue TLS installer.\n' > "$scratch/forward-units/previous.service"
  # Variables are consumed by the extracted function.
  # shellcheck disable=SC2034
  install_service=1 install_public_socket=0 tls_forward_socket_name=example.socket tls_forward_service_name=example.service
  retire_forward_units "$scratch/forward-units"
  rg -q 'systemctl disable --now example.socket' "$scratch/retire-calls"
  rg -q 'systemctl stop example.service' "$scratch/retire-calls"
  rg -q 'systemctl disable --now previous.socket' "$scratch/retire-calls"
  rg -q 'systemctl stop previous.service' "$scratch/retire-calls"
  printf 'unrelated\n' > "$scratch/forward-units/example.socket"
  : > "$scratch/retire-calls"
  if (retire_forward_units "$scratch/forward-units"); then exit 1; fi
  [[ ! -s "$scratch/retire-calls" ]]
)

(
  source_production_function "$repo_root/secureblue-localai-install/install.sh" install_project_files
  # Exercise the refusal to touch a project copy owned by another user.
  project_dir="$scratch/foreign-project"
  # Read by the extracted production function.
  # shellcheck disable=SC2034
  asset_dir="$scratch/new-assets"
  service_uid=1234567
  mkdir -p "$project_dir"
  printf 'preserve\n' > "$project_dir/sentinel"
  # These mocks are called by the extracted production function.
  # shellcheck disable=SC2329
  localai_installer_check_directory_chain() { :; }
  # shellcheck disable=SC2329
  log() { printf '%s\n' "$*" >> "$scratch/foreign-project-log"; }
  # shellcheck disable=SC2329
  die() { fail "$*"; }
  install_project_files
  [[ "$(<"$project_dir/sentinel")" == preserve ]] || fail "foreign project copy changed"
  rg -q 'leaving the existing project asset copy untouched' "$scratch/foreign-project-log" || fail "foreign project copy warning missing"
)

printf 'User unit directory ownership checks\n'
(
  source_production_function "$repo_root/secureblue-localai-install/install.sh" install_systemd_service
  source_production_function "$repo_root/localai-podman-compose/install.sh" write_compose_service
  # These stubs keep generated files in scratch and record service-owned directories.
  # shellcheck disable=SC2329
  localai_installer_mktemp_var() { printf -v "$1" '%s' "$scratch/generated-unit"; }
  # shellcheck disable=SC2329
  localai_installer_ensure_service_directory() { printf '%s %s %s %s\n' "$1" "$3" "$4" "$6" >>"$scratch/unit-directories"; }
  # shellcheck disable=SC2329
  localai_installer_ensure_user_systemd_parent() { printf '%s %s %s 0700\n' "$1" "$3" "$4" >>"$scratch/unit-directories"; }
  # shellcheck disable=SC2329
  localai_installer_check_managed_file() { :; }
  # shellcheck disable=SC2329
  localai_tls_render_compose_service_template() { printf '[Service]\n'; }
  # shellcheck disable=SC2329
  run0_pipe() { :; }
  # shellcheck disable=SC2329
  run_as_localai() { :; }
  # shellcheck disable=SC2329
  run_as_tls() { :; }
  # shellcheck disable=SC2329
  restore_existing_service() { :; }
  # shellcheck disable=SC2329
  log() { :; }
  # shellcheck disable=SC2329
  die() { exit 1; }
  # shellcheck disable=SC2329
  localai_image_ref() { printf 'example.invalid/image:cpu\n'; }
  for name in models app_home backends download_staging backend_temp data config generated_content upload cache log; do
    eval "localai_${name}_path() { printf '%s\\n' '$scratch/data'; }"
  done
  # The installer calls these two helpers with different names.
  # shellcheck disable=SC2329
  localai_config_dir() { localai_config_path; }
  # shellcheck disable=SC2329
  localai_backend_temp_dir() { localai_backend_temp_path; }
  # shellcheck disable=SC2329
  localai_cache_dir() { localai_cache_path; }
  # shellcheck disable=SC2329
  localai_log_dir() { localai_log_path; }
  state_dir="$scratch/backend" service_user=test-service service_uid=12345
  # The extracted installer reads this directory indirectly.
  # shellcheck disable=SC2034
  script_dir="$repo_root/secureblue-localai-install"
  : >"$scratch/unit-directories"
  install_systemd_service
  [[ "$(<"$scratch/unit-directories")" == $"$scratch/backend/.config/systemd test-service test-service 0700"$'\n'$"$scratch/backend/.config/systemd/user test-service test-service 0700" ]]
  install_service=1 tls_state_dir="$scratch/tls" tls_user=test-tls tls_uid=12346
  # The extracted TLS installer reads these values indirectly.
  # shellcheck disable=SC2034
  tls_compose_dir="$scratch/compose" tls_compose_file_name=compose.yaml tls_service_name=tls.service tls_project_name=test
  : >"$scratch/unit-directories"
  write_compose_service
  [[ "$(<"$scratch/unit-directories")" == $"$scratch/tls/.config/systemd test-tls test-tls 0700"$'\n'$"$scratch/tls/.config/systemd/user test-tls test-tls 0700" ]]
) || fail "generated user units lack service-owned parent directories"

printf 'Backend install and upgrade state checks\n'
(
  source_production_function "$repo_root/secureblue-localai-install/install.sh" localai_install_exit
  # These mocks and the flag are read by the extracted production function.
  # shellcheck disable=SC2329
  log() { return 1; }
  # shellcheck disable=SC2329
  localai_installer_cleanup_temps() { :; }
  # shellcheck disable=SC2329
  run_as_localai() { printf 'restore attempted\n' > "$scratch/failed-upgrade-restore"; return 1; }
  # shellcheck disable=SC2034
  existing_service_stopped=1
  localai_install_exit 23
) 2>"$scratch/failed-upgrade-error" && fail "failed upgrade lost its exit status" || status=$?
[[ "$status" == 23 && -f "$scratch/failed-upgrade-restore" ]] || fail "failed upgrade did not attempt restoration"
rg -q 'Failed to restore' "$scratch/failed-upgrade-error" || fail "failed restoration was not reported"
(
  source_production_function "$repo_root/secureblue-localai-install/install.sh" snapshot_existing_service_state
  # These mocks and settings are used by the extracted function.
  # shellcheck disable=SC2329
  sleep() { :; }
  # shellcheck disable=SC2329
  die() { return 1; }
  # shellcheck disable=SC2329
  run_as_localai() {
    if [[ ! -e "$scratch/transition-seen" ]]; then
      : > "$scratch/transition-seen"
      printf 'activating\n'
      return 3
    fi
    if [[ ! -e "$scratch/refresh-seen" ]]; then
      : > "$scratch/refresh-seen"
      printf 'refreshing\n'
      return 0
    fi
    printf 'active\n'
  }
  # shellcheck disable=SC2034
  existing_service_unit=1 install_service=1 existing_service_active=0
  snapshot_existing_service_state
  [[ "$existing_service_active" == 1 ]] || fail "transitional service did not settle to active"
)
(
  source_production_function "$repo_root/secureblue-localai-install/install.sh" snapshot_existing_service_state
  source_production_function "$repo_root/secureblue-localai-install/install.sh" stop_existing_managed_service
  source_production_function "$repo_root/secureblue-localai-install/install.sh" restore_existing_service
  # The functions below are called by the production helpers.
  # shellcheck disable=SC2329
  log() { :; }
  # shellcheck disable=SC2329
  die() { return 1; }
  # shellcheck disable=SC2329
  run_as_localai() {
    case "${*:3}" in
      'is-active localai.service') printf '%s\n' "$mock_active"; [[ "$mock_active" == active ]] && return 0; return 3 ;;
      'stop localai.service'|'start localai.service') printf '%s\n' "${*:3}" >>"$scratch/state-calls" ;;
      *) return 1 ;;
    esac
  }
  install_service=1 start_service=1 existing_service_unit=1
  for mock_enabled in enabled disabled; do
    for mock_active in active inactive; do
      : >"$scratch/state-calls"
      existing_service_active=0
      snapshot_existing_service_state
      stop_existing_managed_service
      restore_existing_service
      if [[ "$mock_active" == active ]]; then
        [[ "$(<"$scratch/state-calls")" == $'stop localai.service\nstart localai.service' ]]
      else
        [[ ! -s "$scratch/state-calls" ]]
      fi
      [[ "$mock_enabled" == enabled || "$mock_enabled" == disabled ]]
    done
  done
  existing_service_unit=0 existing_service_active=0
  : >"$scratch/state-calls"
  snapshot_existing_service_state
  stop_existing_managed_service
  restore_existing_service
  [[ ! -s "$scratch/state-calls" ]]
  existing_service_unit=1 mock_active=activating
  if snapshot_existing_service_state; then exit 1; fi
) || fail "backend fresh or upgrade state changed unexpectedly"

printf 'TLS install and upgrade state checks\n'
(
  source_production_function "$repo_root/localai-podman-compose/install.sh" localai_service_lifecycle_requested
  source_production_function "$repo_root/localai-podman-compose/install.sh" guard_tls_manager_start
  source_production_function "$repo_root/localai-podman-compose/install.sh" preserve_linked_service_states
  # These functions are called by the production helpers.
  # shellcheck disable=SC2329
  log() { :; }
  # shellcheck disable=SC2329
  die() { exit 1; }
  # shellcheck disable=SC2329
  run_as_tls() { exit 1; }
  # shellcheck disable=SC2329
  run_as_localai() { exit 1; }
  # shellcheck disable=SC2329
  run0_pipe() { exit 1; }
  # shellcheck disable=SC2329
  localai_installer_user_manager_is_active() { return "$manager_status"; }
  install_service=1 start_service=1 rebind_localai_loopback=0
  if localai_service_lifecycle_requested; then exit 1; fi
  # The production helper consumes this value indirectly.
  # shellcheck disable=SC2034
  rebind_localai_loopback=1
  localai_service_lifecycle_requested
  for enabled in enabled disabled; do
    for running in active inactive; do
      preserve_linked_service_states
      [[ "$enabled" == enabled || "$enabled" == disabled ]]
      [[ "$running" == active || "$running" == inactive ]]
    done
  done
  tls_state_dir="$scratch/tls-state" tls_service_name=localai-tls-compose.service legacy_tls_service_name=localai-tls.service tls_uid=955
  mkdir -p "$tls_state_dir/.config/systemd/user"
  manager_status=3
  guard_tls_manager_start
  : >"$tls_state_dir/.config/systemd/user/$tls_service_name"
  if (guard_tls_manager_start); then exit 1; fi
  rm "$tls_state_dir/.config/systemd/user/$tls_service_name"
  : >"$tls_state_dir/.config/systemd/user/$legacy_tls_service_name"
  if (guard_tls_manager_start); then exit 1; fi
  manager_status=0
  guard_tls_manager_start
  manager_status=1
  if (guard_tls_manager_start); then exit 1; fi
) || fail "TLS fresh or upgrade state changed unexpectedly"

TEST_CONTAINER_STATE_DIR="$synthetic_state_root"
TEST_CONTAINER_BACKENDS="$synthetic_state_root/backends"
TEST_CONTAINER_ID="$synthetic_container_id"
TEST_REPLACEMENT_CONTAINER_ID=fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210
TEST_CONTAINER_LABELS='{}'
TEST_CONTAINER_CALLS="$scratch/container-lifecycle.calls"

fake_container_runner() {
  [[ "$1" == /usr/bin/podman ]] || return 90
  shift
  # Separate redirects keep the test operations explicit.
  # shellcheck disable=SC2129
  printf 'podman' >>"$TEST_CONTAINER_CALLS"
  printf ' %q' "$@" >>"$TEST_CONTAINER_CALLS"
  printf '\n' >>"$TEST_CONTAINER_CALLS"
  case "$1" in
    ps)
      printf 'localai\n'
      ;;
    inspect)
      case "$3" in
        '{{.Id}}') printf '%s\n' "$TEST_CONTAINER_ID" ;;
        '{{json .Config.Labels}}') printf '%s\n' "$TEST_CONTAINER_LABELS" ;;
        '{{json .Mounts}}')
          printf '[{"Type":"bind","Name":"","Source":"%s","Destination":"/backends"}]\n' "$TEST_CONTAINER_BACKENDS"
          ;;
        *) return 91 ;;
      esac
      ;;
      diff)
      # Ordinary unmounted cache/temp writes are ephemeral for a managed
      # --rm container; they do not establish ownership of a name collision.
      printf 'C /tmp/localai-cache-entry\n'
      ;;
    rm)
      return 0
      ;;
    *) return 92 ;;
  esac
}

run_install_preflight_sequence() {
  (
    TEST_CONTAINER_LABELS="$1"
    TEST_CONTAINER_CALLS="$2"
    TEST_CONTAINER_ID="$synthetic_container_id"
    source_production_function "$repo_root/secureblue-localai-install/install.sh" preflight_existing_backend_state
    source_production_function "$repo_root/secureblue-localai-install/install.sh" stop_existing_managed_service
    source_production_function "$repo_root/secureblue-localai-install/install.sh" remove_preflighted_existing_container
    service_uid=955
    # The value is consumed by a sourced or dynamically extracted helper.
    # shellcheck disable=SC2034
    service_user_created=0
    state_dir="$TEST_CONTAINER_STATE_DIR"
    # The value is consumed by a sourced or dynamically extracted helper.
    # shellcheck disable=SC2034
    existing_service_unit=0
    # Simulate a running managed service after the ownership preflight.
    # shellcheck disable=SC2034
    existing_service_active=1
    # The value is consumed by a sourced or dynamically extracted helper.
    # shellcheck disable=SC2034
    install_service=1
    # The value is consumed by a sourced or dynamically extracted helper.
    # shellcheck disable=SC2034
    start_service=1
    LOCALAI_CONTAINER_NAME=localai
    # The function is called indirectly by a helper or test.
    # shellcheck disable=SC2329
    localai_backends_path() { printf '%s\n' "$TEST_CONTAINER_BACKENDS"; }
    # The function is called indirectly by a helper or test.
    # shellcheck disable=SC2329
    localai_installer_user_manager_is_active() { return 0; }
    # The function is called indirectly by a helper or test.
    # shellcheck disable=SC2329
    run_as_localai() { fake_container_runner "$@"; }
    # The function is called indirectly by a helper or test.
    # shellcheck disable=SC2329
    log() { :; }
    # The function is called indirectly by a helper or test.
    # shellcheck disable=SC2329
    die() { printf 'ERROR: %s\n' "$*" >&2; return 1; }
    ensure_user_manager() { printf 'manager-start\n' >>"$TEST_CONTAINER_CALLS"; }
    preflight_existing_backend_state && ensure_user_manager && \
      stop_existing_managed_service && {
        TEST_CONTAINER_ID="$TEST_REPLACEMENT_CONTAINER_ID"
        remove_preflighted_existing_container
      }
  )
}

run_uninstall_preflight_sequence() {
  (
    TEST_CONTAINER_LABELS="$1"
    # The subshell change is isolated deliberately.
    # shellcheck disable=SC2030
    TEST_CONTAINER_CALLS="$2"
    TEST_CONTAINER_ID="$synthetic_container_id"
    source_production_function "$repo_root/secureblue-localai-install/uninstall.sh" preflight_backend_state
    source_production_function "$repo_root/secureblue-localai-install/uninstall.sh" stop_service
    source_production_function "$repo_root/secureblue-localai-install/uninstall.sh" run_localai_unit
    source_production_function "$repo_root/secureblue-localai-install/uninstall.sh" remove_container
    service_uid=955
    service_user=localai
    # The value is consumed by a sourced or dynamically extracted helper.
    # shellcheck disable=SC2034
    container_name=localai
    state_dir="$TEST_CONTAINER_STATE_DIR"
    # The value is consumed by a sourced or dynamically extracted helper.
    # shellcheck disable=SC2034
    purge_state=1
    # The value is consumed by a sourced or dynamically extracted helper.
    # shellcheck disable=SC2034
    purge_state_confirmed=0
    # The value is consumed by a sourced or dynamically extracted helper.
    # shellcheck disable=SC2034
    LOCALAI_CONTAINER_NAME=localai
    # The function is called indirectly by a helper or test.
    # shellcheck disable=SC2329
    localai_installer_user_manager_is_active() { return 0; }
    # The function is called indirectly by a helper or test.
    # shellcheck disable=SC2329
    run_as_localai() {
      if [[ "$1" == /usr/bin/podman ]]; then
        fake_container_runner "$@"
      else
        # Separate redirects keep the test operations explicit.
        # shellcheck disable=SC2129
        printf 'lifecycle %q' "$1" >>"$TEST_CONTAINER_CALLS"
        printf ' %q' "${@:2}" >>"$TEST_CONTAINER_CALLS"
        printf '\n' >>"$TEST_CONTAINER_CALLS"
        return 0
      fi
    }
    # The function is called indirectly by a helper or test.
    # shellcheck disable=SC2329
    confirm() { printf 'purge-confirmed\n' >>"$TEST_CONTAINER_CALLS"; return 0; }
    # The function is called indirectly by a helper or test.
    # shellcheck disable=SC2329
    log() { :; }
    # The function is called indirectly by a helper or test.
    # shellcheck disable=SC2329
    die() { printf 'ERROR: %s\n' "$*" >&2; return 1; }
    preflight_backend_state && {
      TEST_CONTAINER_ID="$TEST_REPLACEMENT_CONTAINER_ID"
      stop_service && remove_container
    }
  )
}

managed_state_labels="$(printf '{"io.localai.secureblue.managed":"localai","io.localai.secureblue.state":"%s","io.localai.secureblue.container":"localai"}' "$TEST_CONTAINER_STATE_DIR")"
wrong_state_labels='{"io.localai.secureblue.managed":"localai","io.localai.secureblue.state":"/var/lib/localai-other","io.localai.secureblue.container":"localai"}'

# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
: >"$TEST_CONTAINER_CALLS"
# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
expect_reject_with_message install-unowned-name-collision \
  "container localai is not marked for LocalAI state $TEST_CONTAINER_STATE_DIR" \
  run_install_preflight_sequence '{}' "$TEST_CONTAINER_CALLS"
# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
! rg -q 'podman diff|podman rm|podman stop|podman run|manager-start|lifecycle' "$TEST_CONTAINER_CALLS" || fail "install continued past unowned container collision"

# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
: >"$TEST_CONTAINER_CALLS"
# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
expect_reject_with_message install-wrong-state-container \
  "container localai is not marked for LocalAI state $TEST_CONTAINER_STATE_DIR" \
  run_install_preflight_sequence "$wrong_state_labels" "$TEST_CONTAINER_CALLS"
# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
! rg -q 'podman diff|podman rm|podman stop|podman run|manager-start|lifecycle' "$TEST_CONTAINER_CALLS" || fail "install accepted container state for another deployment"

# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
: >"$TEST_CONTAINER_CALLS"
wrong_role_labels="$(printf '{\"io.localai.secureblue.managed\":\"other\",\"io.localai.secureblue.state\":\"%s\",\"io.localai.secureblue.container\":\"localai\"}' "$TEST_CONTAINER_STATE_DIR")"
# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
expect_reject_with_message install-wrong-role-container \
  "container localai is not marked for LocalAI state $TEST_CONTAINER_STATE_DIR" \
  run_install_preflight_sequence "$wrong_role_labels" "$TEST_CONTAINER_CALLS"
# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
! rg -q 'podman diff|podman rm|podman stop|podman run|manager-start|lifecycle' "$TEST_CONTAINER_CALLS" || fail "install accepted a container with a different role label"

# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
: >"$TEST_CONTAINER_CALLS"
wrong_container_labels="$(printf '{\"io.localai.secureblue.managed\":\"localai\",\"io.localai.secureblue.state\":\"%s\",\"io.localai.secureblue.container\":\"other\"}' "$TEST_CONTAINER_STATE_DIR")"
# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
expect_reject_with_message install-wrong-container-label \
  "container localai is not marked for LocalAI state $TEST_CONTAINER_STATE_DIR" \
  run_install_preflight_sequence "$wrong_container_labels" "$TEST_CONTAINER_CALLS"
# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
! rg -q 'podman diff|podman rm|podman stop|podman run|manager-start|lifecycle' "$TEST_CONTAINER_CALLS" || fail "install accepted a different container-name ownership label"

# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
: >"$TEST_CONTAINER_CALLS"
# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
run_install_preflight_sequence "$managed_state_labels" "$TEST_CONTAINER_CALLS" || fail "install rejected a matching managed container with ephemeral /tmp data"
# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
rg -q "^podman diff $synthetic_container_id$" "$TEST_CONTAINER_CALLS" || fail "matching managed install did not reach writable-layer validation by ID"
# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
rg -q '^manager-start$' "$TEST_CONTAINER_CALLS" || fail "matching managed install did not proceed after preflight"
# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
rg -q "^podman rm -f $synthetic_container_id$" "$TEST_CONTAINER_CALLS" || fail "matching managed install did not remove its preflight-checked container ID"

# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
: >"$TEST_CONTAINER_CALLS"
# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
expect_reject_with_message uninstall-unowned-name-collision-even-with-purge \
  "container localai is not marked for LocalAI state $TEST_CONTAINER_STATE_DIR" \
  run_uninstall_preflight_sequence '{}' "$TEST_CONTAINER_CALLS"
# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
rg -q '^purge-confirmed$' "$TEST_CONTAINER_CALLS" || fail "purge fixture did not exercise the explicit confirmation path"
# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
! rg -q 'podman diff|podman rm|podman stop|podman run|lifecycle' "$TEST_CONTAINER_CALLS" || fail "uninstall purge bypassed container ownership preflight"

# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
: >"$TEST_CONTAINER_CALLS"
# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
expect_reject_with_message uninstall-wrong-state-container-even-with-purge \
  "container localai is not marked for LocalAI state $TEST_CONTAINER_STATE_DIR" \
  run_uninstall_preflight_sequence "$wrong_state_labels" "$TEST_CONTAINER_CALLS"
# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
! rg -q 'podman diff|podman rm|podman stop|podman run|lifecycle' "$TEST_CONTAINER_CALLS" || fail "uninstall accepted a container owned by another state path"

# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
: >"$TEST_CONTAINER_CALLS"
# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
run_uninstall_preflight_sequence "$managed_state_labels" "$TEST_CONTAINER_CALLS" || fail "uninstall rejected a matching managed container with ephemeral /tmp data"
# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
rg -q "^podman diff $synthetic_container_id$" "$TEST_CONTAINER_CALLS" || fail "matching managed uninstall did not reach writable-layer validation by ID"
# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
rg -q '^lifecycle /usr/bin/systemctl --user disable --now localai.service$' "$TEST_CONTAINER_CALLS" || fail "matching managed uninstall did not stop its service"
# The subshell change is isolated deliberately.
# shellcheck disable=SC2031
rg -q "^podman rm -f $synthetic_container_id$" "$TEST_CONTAINER_CALLS" || fail "matching managed uninstall did not remove its preflight-checked container ID"

printf 'No account-wide migration or image-force cleanup checks\n'
! rg -q '/usr/bin/podman system migrate|podman_migrate\(\)' \
  "$repo_root/secureblue-localai-install/install.sh" "$repo_root/localai-podman-compose/install.sh" || fail "automatic account-wide Podman migration remains active"

TEST_SUBID_CALLS="$scratch/subid.calls"
run_backend_existing_storage_subid_guard() (
  source_production_function "$repo_root/secureblue-localai-install/install.sh" ensure_subids
  state_dir="$scratch/backend-existing-storage"
  mkdir -p "$state_dir/.local/share/containers/storage"
  service_user=localai
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  has_subid() { return 1; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  find_common_subid_range() { printf '200000-265535\n'; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  subid_line() { :; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  confirm() { printf 'unexpected-confirm\n' >>"$TEST_SUBID_CALLS"; return 0; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  log() { :; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  run0_pipe() { printf '%s\n' "$*" >>"$TEST_SUBID_CALLS"; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
  ensure_subids
)

run_tls_existing_storage_subid_guard() (
  source_production_function "$repo_root/localai-podman-compose/install.sh" ensure_subids
  tls_state_dir="$scratch/tls-existing-storage"
  mkdir -p "$tls_state_dir/.local/share/containers/storage"
  tls_user=localai-tls
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  has_subid() { return 1; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  find_common_subid_range() { printf '200000-265535\n'; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  subid_line() { :; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  confirm() { printf 'unexpected-confirm\n' >>"$TEST_SUBID_CALLS"; return 0; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  log() { :; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  run0_pipe() { printf '%s\n' "$*" >>"$TEST_SUBID_CALLS"; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
  ensure_subids
)

run_backend_fresh_subid_add() (
  source_production_function "$repo_root/secureblue-localai-install/install.sh" ensure_subids
  state_dir="$scratch/backend-fresh-account"
  service_user=localai
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  has_subid() { return 1; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  find_common_subid_range() { printf '200000-265535\n'; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  subid_line() { :; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  confirm() { return 0; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  log() { :; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  run0_pipe() { printf '%s\n' "$*" >>"$TEST_SUBID_CALLS"; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
  ensure_subids
)

run_tls_fresh_subid_add() (
  source_production_function "$repo_root/localai-podman-compose/install.sh" ensure_subids
  tls_state_dir="$scratch/tls-fresh-account"
  tls_user=localai-tls
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  has_subid() { return 1; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  find_common_subid_range() { printf '200000-265535\n'; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  subid_line() { :; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  confirm() { return 0; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  log() { :; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  run0_pipe() { printf '%s\n' "$*" >>"$TEST_SUBID_CALLS"; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
  ensure_subids
)

: >"$TEST_SUBID_CALLS"
expect_reject_with_message backend-existing-storage-needs-manual-id-migration \
  "Existing Podman storage for localai needs subordinate IDs" run_backend_existing_storage_subid_guard
expect_reject_with_message tls-existing-storage-needs-manual-id-migration \
  "Existing Podman storage for localai-tls needs subordinate IDs" run_tls_existing_storage_subid_guard
[[ ! -s "$TEST_SUBID_CALLS" ]] || fail "existing-storage migration refusal prompted or changed subordinate IDs"
: >"$TEST_SUBID_CALLS"
run_backend_fresh_subid_add || fail "fresh backend account could not add subordinate IDs"
run_tls_fresh_subid_add || fail "fresh TLS account could not add subordinate IDs"
rg -q '^/usr/sbin/usermod --add-subuids 200000-265535 --add-subgids 200000-265535 localai$' "$TEST_SUBID_CALLS" || fail "fresh backend account did not use the expected scoped usermod call"
rg -q '^/usr/sbin/usermod --add-subuids 200000-265535 --add-subgids 200000-265535 localai-tls$' "$TEST_SUBID_CALLS" || fail "fresh TLS account did not use the expected scoped usermod call"

TEST_ACCOUNT_CALLS="$scratch/account.calls"
run_backend_disable_linger_only() (
  source_production_function "$repo_root/secureblue-localai-install/uninstall.sh" disable_user_linger
  service_uid=955
  service_user=localai
  disable_linger=1
  remove_user=0
  remove_user_confirmed=0
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  log() { :; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  run0_pipe() { printf '%s\n' "$*" >>"$TEST_ACCOUNT_CALLS"; }
  disable_user_linger
)

run_backend_approved_user_removal() (
  source_production_function "$repo_root/secureblue-localai-install/uninstall.sh" disable_user_linger
  service_uid=955
  service_user=localai
  disable_linger=1
  remove_user=1
  remove_user_confirmed=1
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  log() { :; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  run0_pipe() { printf '%s\n' "$*" >>"$TEST_ACCOUNT_CALLS"; }
  disable_user_linger
)

run_backend_unapproved_user_removal() (
  source_production_function "$repo_root/secureblue-localai-install/uninstall.sh" disable_user_linger
  service_uid=955
  service_user=localai
  # The value is consumed by a sourced or dynamically extracted helper.
  # shellcheck disable=SC2034
  disable_linger=1
  remove_user=1
  remove_user_confirmed=0
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  log() { :; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  run0_pipe() { printf '%s\n' "$*" >>"$TEST_ACCOUNT_CALLS"; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
  disable_user_linger
)

run_tls_approved_user_removal() (
  source_production_function "$repo_root/localai-podman-compose/uninstall.sh" disable_tls_user_linger
  source_production_function "$repo_root/localai-podman-compose/uninstall.sh" wait_for_tls_user_processes
  tls_uid=956
  tls_user=localai-tls
  remove_user=1
  remove_user_confirmed=1
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  log() { :; }
  # shellcheck disable=SC2329
  tls_user_processes_running() { return 1; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  run0_pipe() { printf '%s\n' "$*" >>"$TEST_ACCOUNT_CALLS"; }
  disable_tls_user_linger
)

run_tls_unapproved_user_removal() (
  source_production_function "$repo_root/localai-podman-compose/uninstall.sh" disable_tls_user_linger
  tls_uid=956
  tls_user=localai-tls
  remove_user=1
  remove_user_confirmed=0
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  log() { :; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  run0_pipe() { printf '%s\n' "$*" >>"$TEST_ACCOUNT_CALLS"; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
  disable_tls_user_linger
)

run_backend_user_delete_after_approval() (
  source_production_function "$repo_root/secureblue-localai-install/uninstall.sh" remove_service_user
  service_uid=955
  service_user=localai
  remove_user=1
  remove_user_confirmed=1
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  getent() { return 0; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  confirm() { printf 'unexpected-late-confirmation\n' >>"$TEST_ACCOUNT_CALLS"; return 1; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  log() { :; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  run0_pipe() { printf '%s\n' "$*" >>"$TEST_ACCOUNT_CALLS"; }
  remove_service_user
)

run_tls_user_delete_after_approval() (
  source_production_function "$repo_root/localai-podman-compose/uninstall.sh" remove_tls_user
  tls_uid=956
  tls_user=localai-tls
  remove_user=1
  remove_user_confirmed=1
  printf present >"$scratch/tls-user-exists"
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  getent() { [[ -f "$scratch/tls-user-exists" ]]; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  confirm() { printf 'unexpected-late-confirmation\n' >>"$TEST_ACCOUNT_CALLS"; return 1; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  log() { :; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  run0_pipe() {
    printf '%s\n' "$*" >>"$TEST_ACCOUNT_CALLS"
    if [[ "${1:-}" == /usr/sbin/userdel ]]; then rm -f -- "$scratch/tls-user-exists"; fi
  }
  remove_tls_user
)

run_tls_user_delete_after_in_use_race() (
  source_production_function "$repo_root/localai-podman-compose/uninstall.sh" remove_tls_user
  tls_user=localai-tls
  remove_user=1
  remove_user_confirmed=1
  printf present >"$scratch/tls-user-exists"
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  getent() { [[ -f "$scratch/tls-user-exists" ]]; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  log() { :; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  sleep() { [[ "$1" == 1 ]]; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  run0_pipe() {
    printf '%s\n' "$*" >>"$TEST_ACCOUNT_CALLS"
    if [[ "${1:-}" == /usr/sbin/userdel ]]; then
      call_count="$(rg -c '^/usr/sbin/userdel localai-tls$' "$TEST_ACCOUNT_CALLS")"
      if [[ "$call_count" == 1 ]]; then
        printf 'Compte en cours d utilisation par processus 12345\n' >&2
        return 8
      fi
      rm -f -- "$scratch/tls-user-exists"
    fi
  }
  remove_tls_user
)

run_tls_user_delete_reports_persistent_failure() (
  source_production_function "$repo_root/localai-podman-compose/uninstall.sh" remove_tls_user
  tls_user=localai-tls
  remove_user=1
  remove_user_confirmed=1
  printf present >"$scratch/tls-user-exists"
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  getent() { [[ -f "$scratch/tls-user-exists" ]]; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  log() { :; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  run0_pipe() { return 1; }
  remove_tls_user
)

: >"$TEST_ACCOUNT_CALLS"
run_backend_disable_linger_only || fail "disable-linger-only path failed"
rg -qx '/usr/bin/loginctl disable-linger localai' "$TEST_ACCOUNT_CALLS" || fail "disable-linger-only did not disable linger"
! rg -q 'terminate-user' "$TEST_ACCOUNT_CALLS" || fail "disable-linger-only terminated all service-user processes"

: >"$TEST_ACCOUNT_CALLS"
expect_reject_with_message backend-process-termination-requires-confirmation \
  "Refusing to terminate service-account processes without prior confirmation" \
  run_backend_unapproved_user_removal
[[ ! -s "$TEST_ACCOUNT_CALLS" ]] || fail "backend user removal changed logind state before account confirmation"

: >"$TEST_ACCOUNT_CALLS"
run_backend_approved_user_removal || fail "explicit backend account removal lifecycle failed"
[[ "$(wc -l <"$TEST_ACCOUNT_CALLS")" -eq 2 ]] || fail "explicit backend account removal emitted an unexpected process-lifecycle command count"
rg -qx '/usr/bin/loginctl terminate-user localai' "$TEST_ACCOUNT_CALLS" || fail "approved backend account removal did not terminate service-user processes"
[[ "$(sed -n '1p' "$TEST_ACCOUNT_CALLS")" == '/usr/bin/loginctl disable-linger localai' ]] || fail "backend removal did not disable linger before termination"
[[ "$(sed -n '2p' "$TEST_ACCOUNT_CALLS")" == '/usr/bin/loginctl terminate-user localai' ]] || fail "backend removal did not terminate only after explicit approval"
: >"$TEST_ACCOUNT_CALLS"
run_backend_user_delete_after_approval || fail "approved backend account deletion failed"
rg -qx '/usr/sbin/userdel localai' "$TEST_ACCOUNT_CALLS" || fail "backend account was not deleted after approval"
! rg -q 'unexpected-late-confirmation' "$TEST_ACCOUNT_CALLS" || fail "backend uninstaller prompted after process termination"

: >"$TEST_ACCOUNT_CALLS"
expect_reject_with_message tls-process-termination-requires-confirmation \
  "Refusing to terminate TLS service-account processes without prior confirmation" \
  run_tls_unapproved_user_removal
[[ ! -s "$TEST_ACCOUNT_CALLS" ]] || fail "TLS user removal changed logind state before account confirmation"

: >"$TEST_ACCOUNT_CALLS"
run_tls_approved_user_removal || fail "explicit TLS account removal lifecycle failed"
[[ "$(wc -l <"$TEST_ACCOUNT_CALLS")" -eq 2 ]] || fail "explicit TLS account removal emitted an unexpected process-lifecycle command count"
[[ "$(sed -n '1p' "$TEST_ACCOUNT_CALLS")" == '/usr/bin/loginctl disable-linger localai-tls' ]] || fail "TLS removal did not disable linger before termination"
[[ "$(sed -n '2p' "$TEST_ACCOUNT_CALLS")" == '/usr/bin/loginctl terminate-user localai-tls' ]] || fail "TLS removal did not terminate after explicit approval"
: >"$TEST_ACCOUNT_CALLS"
run_tls_user_delete_after_approval || fail "approved TLS account deletion failed"
rg -qx '/usr/sbin/userdel localai-tls' "$TEST_ACCOUNT_CALLS" || fail "TLS account was not deleted after approval"
! rg -q 'unexpected-late-confirmation' "$TEST_ACCOUNT_CALLS" || fail "TLS uninstaller prompted after process termination"

: >"$TEST_ACCOUNT_CALLS"
run_tls_user_delete_after_in_use_race || fail "transient TLS account-in-use race was not retried safely"
[[ "$(rg -c '^/usr/sbin/userdel localai-tls$' "$TEST_ACCOUNT_CALLS")" == 2 ]] || fail "TLS account deletion did not retry once after a busy-user result"

if run_tls_user_delete_reports_persistent_failure 2>"$scratch/tls-userdel-failure"; then
  fail "persistent TLS account deletion failure was silently accepted"
fi
rg -qx 'ERROR: Could not remove the TLS service account\.' "$scratch/tls-userdel-failure" || fail "TLS account deletion failure was not reported"

run_backend_account_removal_confirmation() (
  source_production_function "$repo_root/secureblue-localai-install/uninstall.sh" confirm_service_account_removal
  service_uid=955
  service_user=localai
  remove_user=1
  remove_user_confirmed=0
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  confirm() { printf 'PROMPT: %s\n' "$1"; return 0; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
  confirm_service_account_removal
  [[ "$remove_user_confirmed" == 1 ]]
)

run_tls_account_removal_confirmation() (
  source_production_function "$repo_root/localai-podman-compose/uninstall.sh" confirm_tls_service_account_removal
  tls_uid=956
  tls_user=localai-tls
  remove_user=1
  remove_user_confirmed=0
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  confirm() { printf 'PROMPT: %s\n' "$1"; return 0; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
  confirm_tls_service_account_removal
  [[ "$remove_user_confirmed" == 1 ]]
)

run_backend_yes_account_removal_confirmation() (
  source_production_function "$repo_root/secureblue-localai-install/uninstall.sh" confirm
  source_production_function "$repo_root/secureblue-localai-install/uninstall.sh" confirm_service_account_removal
  assume_yes=1
  service_uid=955
  service_user=localai
  remove_user=1
  remove_user_confirmed=0
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
  confirm_service_account_removal
  printf 'confirmed=%s\n' "$remove_user_confirmed"
)

run_tls_yes_account_removal_confirmation() (
  source_production_function "$repo_root/localai-podman-compose/uninstall.sh" confirm
  source_production_function "$repo_root/localai-podman-compose/uninstall.sh" confirm_tls_service_account_removal
  # The value is consumed by a sourced or dynamically extracted helper.
  # shellcheck disable=SC2034
  assume_yes=1
  # The value is consumed by a sourced or dynamically extracted helper.
  # shellcheck disable=SC2034
  tls_uid=956
  # The value is consumed by a sourced or dynamically extracted helper.
  # shellcheck disable=SC2034
  tls_user=localai-tls
  # The value is consumed by a sourced or dynamically extracted helper.
  # shellcheck disable=SC2034
  remove_user=1
  remove_user_confirmed=0
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
  confirm_tls_service_account_removal
  printf 'confirmed=%s\n' "$remove_user_confirmed"
)

backend_account_prompt="$(run_backend_account_removal_confirmation)"
tls_account_prompt="$(run_tls_account_removal_confirmation)"
[[ "$backend_account_prompt" == *"terminates every process running as the account, including unrelated containers and services"* ]] || fail "backend account-removal confirmation omitted its account-wide scope"
[[ "$tls_account_prompt" == *"terminates every process running as the account, including unrelated containers and services"* ]] || fail "TLS account-removal confirmation omitted its account-wide scope"
[[ "$(run_backend_yes_account_removal_confirmation)" == 'confirmed=1' ]] || fail "--yes did not supply the explicit backend account-removal confirmation"
[[ "$(run_tls_yes_account_removal_confirmation)" == 'confirmed=1' ]] || fail "--yes did not supply the explicit TLS account-removal confirmation"

TEST_IMAGE_CALLS="$scratch/image-remove.calls"
TEST_IMAGE_OUTPUT="$scratch/image-remove.output"
run_image_removal_with_in_use_container() (
  source_production_function "$repo_root/secureblue-localai-install/uninstall.sh" remove_local_image
  # The value is consumed by a sourced or dynamically extracted helper.
  # shellcheck disable=SC2034
  remove_image=1
  # The value is consumed by a sourced or dynamically extracted helper.
  # shellcheck disable=SC2034
  service_uid=955
  # The value is consumed by a sourced or dynamically extracted helper.
  # shellcheck disable=SC2034
  image_ref=docker.io/localai/localai:test
  # The value is consumed by a sourced or dynamically extracted helper.
  # shellcheck disable=SC2034
  service_user=localai
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  confirm() { return 0; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  log() { printf '%s\n' "$*" >>"$TEST_IMAGE_OUTPUT"; }
  # The function is called indirectly by a helper or test.
  # shellcheck disable=SC2329
  run_localai_unit() {
    printf '%s\n' "$*" >>"$TEST_IMAGE_CALLS"
    printf 'Error: image is in use by another container\n' >&2
    return 2
  }
  remove_local_image
)
: >"$TEST_IMAGE_CALLS"
: >"$TEST_IMAGE_OUTPUT"
run_image_removal_with_in_use_container || fail "optional image removal did not preserve an image used by a container"
rg -qx '/usr/bin/podman image rm docker.io/localai/localai:test' "$TEST_IMAGE_CALLS" || fail "image removal argv was not scoped to the selected image without force"
! rg -q ' -f( |$)|--force' "$TEST_IMAGE_CALLS" || fail "image removal could still force-delete containers"
rg -q 'Podman retained the image.*No containers were force-removed' "$TEST_IMAGE_OUTPUT" || fail "in-use image refusal was not reported clearly"

printf 'run0 login-shell re-exec environment propagation\n'
[[ "$(id -u)" != 0 ]] || fail "run this stubbed elevation test as the normal desktop user, not root"
mkdir -p "$scratch/bin"
cat >"$scratch/probe.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "${LOCALAI_TEST_ELEVATED:-}" == 1 ]]
[[ "${LOCALAI_TEST_UNEXPECTED+x}" != x ]]
[[ "${LOCALAI_BIND_HOST:-}" == 192.0.2.43 ]]
[[ "${LOCALAI_TLS_PUBLIC_HOST:-}" == canonical-env.example ]]
[[ "${LOCALAI_TLS_BIND_HOST:-}" == legacy-env.example ]]
[[ "${LOCALAI_CONFIG_FILE:-}" == "$LOCALAI_TEST_EXPECTED_CONFIG" ]]
[[ "${LOCALAI_STATE_DIR:-}" == "$LOCALAI_TEST_EXPECTED_STATE" ]]
[[ "${LOCALAI_ASSET_DIR:-}" == "$LOCALAI_TEST_EXPECTED_ASSET" ]]
[[ "${LOCALAI_PROJECT_DIR:-}" == "$LOCALAI_TEST_EXPECTED_PROJECT" ]]
EOF
cat >"$scratch/bin/run0" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == -i ]] || exit 90
shift
[[ "${1:-}" == /usr/bin/env ]] || exit 91
shift
env_args=()
while [[ "$#" -gt 0 && "$1" != /usr/bin/bash ]]; do
  env_args+=("$1")
  shift
done
[[ "${1:-}" == /usr/bin/bash ]] || exit 92
shift
[[ "${1:-}" == "$LOCALAI_TEST_EXPECTED_SCRIPT" ]] || exit 93
shift
exec /usr/bin/env -i \
  "${env_args[@]}" \
  LOCALAI_TEST_ELEVATED=1 \
  "LOCALAI_TEST_EXPECTED_CONFIG=$LOCALAI_TEST_EXPECTED_CONFIG" \
  "LOCALAI_TEST_EXPECTED_STATE=$LOCALAI_TEST_EXPECTED_STATE" \
  "LOCALAI_TEST_EXPECTED_ASSET=$LOCALAI_TEST_EXPECTED_ASSET" \
  "LOCALAI_TEST_EXPECTED_PROJECT=$LOCALAI_TEST_EXPECTED_PROJECT" \
  /usr/bin/bash "$LOCALAI_TEST_PROBE" "$@"
EOF
chmod 0755 "$scratch/bin/run0" "$scratch/probe.sh"
cp "$repo_root/config/localai.conf.example" "$scratch/config-for-install"
# The installed canonical config takes precedence over LOCALAI_CONFIG_FILE.
# Keep the elevation probe independent of the host's installed version.
{
  printf 'source %q\n' "$repo_root/lib/installer_safety.sh"
  printf 'LOCALAI_INSTALLER_CONFIG_DEST=%q\n' "$scratch/absent-canonical.conf"
} >"$scratch/probe-safety.sh"
LOCALAI_INSTALLER_SAFETY_LIB="$scratch/probe-safety.sh" \
PATH="$scratch/bin:/usr/bin:/bin" \
LOCALAI_CONFIG_FILE="$scratch/config-for-install" \
LOCALAI_STATE_DIR="$synthetic_state_root" \
LOCALAI_PROJECT_DIR="$synthetic_project_root" \
LOCALAI_BIND_HOST=192.0.2.43 \
LOCALAI_TLS_PUBLIC_HOST=canonical-env.example \
LOCALAI_TLS_BIND_HOST=legacy-env.example \
LOCALAI_TEST_UNEXPECTED=should-not-cross \
LOCALAI_TEST_PROBE="$scratch/probe.sh" \
LOCALAI_TEST_EXPECTED_SCRIPT="$repo_root/secureblue-localai-install/install.sh" \
LOCALAI_TEST_EXPECTED_CONFIG="$scratch/config-for-install" \
LOCALAI_TEST_EXPECTED_STATE="$synthetic_state_root" \
LOCALAI_TEST_EXPECTED_ASSET="$repo_root/localai" \
LOCALAI_TEST_EXPECTED_PROJECT="$synthetic_project_root" \
/usr/bin/bash "$repo_root/secureblue-localai-install/install.sh" --no-pull --no-service

printf 'Installer safety checks passed.\n'
