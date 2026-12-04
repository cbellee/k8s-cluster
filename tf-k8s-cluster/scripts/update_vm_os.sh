#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TF_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

usage() {
  echo "Usage: $0 [--check | --apply] [--parallel-workers] [--control-plane | --workers] [--delete-emptydir-data]"
  echo "Defaults to --check. --apply drains and updates one VM at a time."
  echo "--parallel-workers updates workers together after sequential control-plane updates."
  echo "--control-plane limits maintenance to control-plane VMs."
  echo "--workers limits maintenance to worker VMs."
  echo "--delete-emptydir-data permits loss of pod-local data during eviction."
  echo "Drains refuse emptyDir deletion by default. Kubernetes packages must already be held."
}

MODE=(--check --diff)
WORKER_BATCH_SIZE=1
LIMIT=()
DELETE_EMPTYDIR_DATA=false
for arg in "$@"; do
  case "$arg" in
    --check) MODE=(--check --diff) ;;
    --apply) MODE=() ;;
    --parallel-workers) WORKER_BATCH_SIZE=100% ;;
    --control-plane) LIMIT=(--limit control_plane) ;;
    --workers) LIMIT=(--limit workers) ;;
    --delete-emptydir-data) DELETE_EMPTYDIR_DATA=true ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done

for tool in ansible-playbook kubectl; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "Required command not found: $tool" >&2
    exit 1
  fi
done

echo "Kubernetes context: $(kubectl config current-context)"
echo "Inventory: $TF_DIR/ansible/inventory/hosts.ini"
echo "Worker batch size: $WORKER_BATCH_SIZE (control-plane batch size: 1)"
echo "Allow emptyDir deletion: $DELETE_EMPTYDIR_DATA"
export ANSIBLE_HOST_KEY_CHECKING=True
exec ansible-playbook \
  -i "$TF_DIR/ansible/inventory/hosts.ini" \
  "$TF_DIR/ansible/playbooks/update-vm-os.yml" \
  --forks 10 \
  --extra-vars "update_worker_batch_size=$WORKER_BATCH_SIZE" \
  --extra-vars "update_delete_emptydir_data=$DELETE_EMPTYDIR_DATA" \
  "${LIMIT[@]}" \
  "${MODE[@]}"
