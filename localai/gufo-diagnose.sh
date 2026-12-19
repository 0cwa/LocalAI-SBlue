#!/usr/bin/env bash
# Standalone rootless diagnostic. No LocalAI state or model mounts.
set -euo pipefail

# Gufo 0.43.0, linux/amd64. Update the digest and tests together.
digest=sha256:c4595aabf4e4222b0daa2966e851ef05612c3bc3704e12569fb838c4ae34cf6d
image="ghcr.io/gufo-org/toolboxes/gufo-runtime@$digest"

die() { printf 'gufo-diagnose: %s\n' "$*" >&2; exit 1; }

amd_nodes() {
  local node vendor
  for node in /dev/dri/renderD*; do
    [[ -c "$node" && ! -L "$node" ]] || continue
    vendor="/sys/class/drm/${node##*/}/device/vendor"
    [[ -r "$vendor" ]] || continue
    if [[ "$(<"$vendor")" == 0x1002 ]]; then
      printf '%s\n' "$node"
    fi
  done
}

select_node() {
  local requested="$1" node
  local -a nodes
  mapfile -t nodes < <(amd_nodes)
  (( ${#nodes[@]} )) || die "No AMD render node found."
  if [[ -z "$requested" ]]; then
    (( ${#nodes[@]} == 1 )) || die "Choose one AMD device with --device from: ${nodes[*]}"
    requested="${nodes[0]}"
  fi
  for node in "${nodes[@]}"; do
    if [[ "$node" == "$requested" && "$node" =~ ^/dev/dri/renderD[0-9]+$ ]]; then
      printf '%s\n' "$node"
      return 0
    fi
  done
  die "Expected an AMD render node from: ${nodes[*]}"
}

check_host() {
  local device
  (( EUID != 0 )) || die "Run as a regular user."
  [[ "$(uname -m)" == x86_64 ]] || die "This image requires x86_64."
  for device in /dev/kfd "$1"; do
    [[ -c "$device" && ! -L "$device" && -r "$device" && -w "$device" ]] ||
      die "Read and write access required for $device."
  done
  [[ "$(getsebool localai_rocm_map)" == 'localai_rocm_map --> on' ]] ||
    die "The LocalAI ROCm SELinux policy must be installed and enabled."
  [[ "$(podman --remote=false info --format '{{.Host.Security.Rootless}}')" == true ]] ||
    die "Local rootless Podman is required."
}

main() {
  local pull=0 requested='' node status actual
  while (( $# )); do
    case "$1" in
      --pull) pull=1 ;;
      --device)
        [[ -z "$requested" && -n "${2:-}" ]] || die "Specify one render node."
        requested="$2"
        shift ;;
      -h|--help)
        echo "Usage: gufo-diagnose.sh [--pull] [--device /dev/dri/renderD<number>]"
        return 0 ;;
      *) die "Unknown option. See --help." ;;
    esac
    shift
  done
  node="$(select_node "$requested")" || return 1
  check_host "$node" || return 1
  if podman --remote=false image exists "$image"; then
    :
  else
    status=$?
    (( status == 1 )) || die "Cannot query Podman image storage."
    (( pull )) || die "Pinned Gufo image missing. Use --pull to download it."
    podman --remote=false pull "$image" || die "Gufo pull failed."
  fi
  actual="$(podman --remote=false image inspect --format '{{.Digest}}' "$image")"
  [[ "$actual" == "$digest" ]] || die "Gufo image digest mismatch."
  printf 'Gufo %s on %s\n' "$digest" "$node"
  printf 'Host locked memory soft/hard limits (KiB): %s/%s\n' "$(ulimit -Sl)" "$(ulimit -Hl)"
  podman --remote=false run --rm --pull=never --network=none --no-healthcheck \
    --read-only --image-volume=ignore --http-proxy=false --cap-drop=ALL \
    --userns=keep-id:uid=1000,gid=1000 --user=1000:1000 --group-add=keep-groups \
    --security-opt=no-new-privileges --security-opt=label=type:localai_rocm.process \
    --device=/dev/kfd --device="$node" --memory=2g --cpus=2 --pids-limit=256 \
    --entrypoint=gufo "$image" diagnose
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
