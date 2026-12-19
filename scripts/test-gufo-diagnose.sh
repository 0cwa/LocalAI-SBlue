#!/usr/bin/env bash
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091
source "$root/localai/gufo-diagnose.sh"

# Never touch a real GPU, image store or registry during repository checks.
amd_nodes() { printf '%s' "$mock_nodes"; }
check_host() { :; }
podman() {
  [[ "$1" == --remote=false ]] || exit 90
  shift
  case "$1 ${2:-}" in
    'image exists') return "$exists" ;;
    'image inspect') echo "$observed" ;;
    'pull '*) [[ "${deny_pull:-0}" == 0 ]] || return 1; echo "pull $2" ;;
    'run '*) echo "$*" ;;
    *) exit 91 ;;
  esac
}

reject() {
  local output
  if output="$(set -e; main "$@" 2>&1)"; then
    echo "Unexpected success: $*" >&2
    exit 1
  fi
  [[ "$output" != *"run --rm"* && "$output" != *"pull ghcr.io"* ]]
}

mock_nodes=/dev/dri/renderD129
exists=0
observed="$digest"
output="$(main)"
[[ "$output" == *"--device=/dev/kfd --device=$mock_nodes "* ]]
[[ "$output" == *"--entrypoint=gufo $image diagnose" ]]
[[ "$output" != *"pull ghcr.io"* && "$output" != *"--volume"* ]]
for flag in --pull=never --network=none --read-only --image-volume=ignore --http-proxy=false \
  --cap-drop=ALL --security-opt=no-new-privileges --security-opt=label=type:localai_rocm.process; do
  [[ "$output" == *" $flag "* ]]
done
reject 0.43.0
reject --device /dev/sda
reject --device
reject --device "$mock_nodes" --device "$mock_nodes"
mock_nodes='' reject
mock_nodes=$'/dev/dri/renderD128\n/dev/dri/renderD129'
reject
output="$(main --device /dev/dri/renderD129)"
[[ "$output" == *"--device=/dev/dri/renderD129 "* && "$output" != *renderD128* ]]
mock_nodes=/dev/dri/renderD129
observed=wrong reject
exists=125 reject --pull
exists=1 reject
exists=1 deny_pull=1 reject --pull
output="$(exists=1 main --pull)"
[[ "$output" == "pull $image"* && "$output" == *"$image diagnose" ]]
echo 'Gufo diagnostic checks passed.'
