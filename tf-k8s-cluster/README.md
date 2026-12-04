# tf-k8s-cluster

A Terraform-based libvirt implementation of the working `vagrant-k8s-cluster` setup.

This project keeps the Kubernetes and Cilium provisioning behavior aligned with the existing implementation by reusing the same Ansible playbooks, Cilium values, and BGP manifests under [ansible](./ansible).

## Session Notes

For a summary of today's Terraform, Flux, and platform changes, see:

- [CHANGES-2026-07-09.md](../CHANGES-2026-07-09.md)

## What Terraform replaces

Terraform replaces the Vagrant layer by:

- Creating the six libvirt VMs.
- Cloning each VM disk from a configurable qcow2 base image.
- Injecting the `ubuntu` user, SSH key, apt bootstrap guardrails, and static network config via cloud-init.
- Generating the Ansible inventory and static hosts file.
- Running the same Ansible dependency and bootstrap playbooks via local-exec.
- Exporting a fresh kubeconfig artifact after bootstrap.

## Prerequisites

Install these on the VM host:

- Terraform
- libvirt / QEMU / KVM
- Ansible
- `kubectl`
- SSH public key at `~/.ssh/id_rsa.pub`
- A qcow2 Ubuntu 26.04 base image reachable on the VM host, or a local Bento Ubuntu 26.04 libvirt image under `~/.vagrant.d/boxes`
- Reachable bridge network (default `br0`)

### Host bridge requirement for the 192.168.89.0/24 VM subnet

If your VM host bridge (`br0`) is only configured on `192.168.88.0/24`, VMs with static `192.168.89.x` addresses will not be reachable from the host.

Add a secondary `192.168.89.x/24` address to `br0` in netplan, then apply netplan.

Example from this environment:

- Netplan file: `/etc/netplan/90-NM-9262e758-ee8e-4e1e-98e8-166f6eb9fb0e.yaml`
- `br0` addresses changed from `192.168.88.100/24` to `192.168.88.100/24, 192.168.89.254/24`

Verify after applying:

```bash
ip -4 addr show br0
```

Expected output includes both subnets on `br0`, including `192.168.89.254/24`.

## Layout

- [main.tf](./main.tf): libvirt domains, cloud-init disks, generated inventory, and Ansible orchestration.
- [variables.tf](./variables.tf): cluster sizing, addressing, and Cilium/Kubernetes variables.
- [versions.tf](./versions.tf): Terraform and provider requirements.
- [outputs.tf](./outputs.tf): IP and kubeconfig outputs.
- [terraform.tfvars.example](./terraform.tfvars.example): starting point for local configuration.
- [templates](./templates): cloud-init, hosts, and Ansible inventory templates.
- [ansible](./ansible): copied working Ansible configuration from `vagrant-k8s-cluster`.
- [hosts](./hosts): generated static hosts file consumed by cloud-init and Ansible.
- [artifacts/kubeconfig](./artifacts/kubeconfig): generated after successful bootstrap.

## Configure

Create a tfvars file:

```bash
cd /home/chris/repos/k8s-cluster/tf-k8s-cluster
cp terraform.tfvars.example terraform.tfvars
```

Set at least:

- `bridge`
- `storage_pool`

Optional Flux bootstrap controls:

- `flux_bootstrap_enabled`
- `flux_repo_name`
- `flux_branch`
- `flux_cluster_path`
- `flux_github_owner`
- `flux_git_url`
- `flux_git_http_username`
- `flux_github_token`

`base_image_path` is optional:

- If set, Terraform clones that qcow2 image for all nodes.
- If left empty, Terraform attempts to auto-discover a local Bento Ubuntu 26.04 libvirt image under `~/.vagrant.d/boxes`.
- If neither is available, `terraform apply` fails with a clear error.

The default node names and IPs match the current working cluster shape:

- `kube-cp-01..03` at `192.168.89.10..12`
- `kube-wk-01..03` at `192.168.89.20..22`
- API endpoint alias `kube-cluster-01`
- Router/BGP peer `192.168.89.1`

## Rolling Kubernetes upgrades

The [upgrade playbook](./ansible/playbooks/upgrade-k8s-packages.yml) performs a
kubeadm upgrade, not just package installation. Its default target is **1.36.6**;
it accepts stable 1.35/1.36 targets and refuses minor skips or downgrades.
Kubernetes 1.37 is intentionally blocked pending stable Cilium compatibility
validation. Do not run Terraform provisioning to upgrade the live cluster.

From the repository root, first update the local kubectl client to supported
version skew (1.36.x is suitable for a 1.35-to-1.36 upgrade), then validate:

```bash
ANSIBLE_HOST_KEY_CHECKING=True ansible-playbook \
  -i tf-k8s-cluster/ansible/inventory/hosts.ini \
  tf-k8s-cluster/ansible/playbooks/upgrade-k8s-packages.yml --check
```

Check mode performs read-only prerequisite checks, not package installation or
a kubeadm simulation. The complete inventory is required; do not use `--limit`.
Take and verify etcd and application backups before explicitly applying:

```bash
ANSIBLE_HOST_KEY_CHECKING=True ansible-playbook \
  -i tf-k8s-cluster/ansible/inventory/hosts.ini \
  tf-k8s-cluster/ansible/playbooks/upgrade-k8s-packages.yml \
  -e k8s_upgrade_version=1.36.6 \
  -e k8s_upgrade_backups_confirmed=true
```

The playbook pins an available Debian revision of the requested upstream
version, upgrades all API servers sequentially before any kubelet, then updates
control-plane kubelets and workers one at a time. It skips the kube-proxy addon
to preserve Cilium replacement, retains package holds, drains with eviction/PDB
protection, and verifies node version/readiness and Cilium before uncordoning.
Kubeadm renews its managed certificates during upgrade; etcd and CoreDNS can
also be upgraded. Expect API interruption at the primary-node endpoint.

EmptyDir deletion is refused unless you explicitly add
`-e k8s_upgrade_delete_emptydir_data=true`. This can lose photo blobs, RabbitMQ
state, monitoring history and Grafana settings; prior approval for an OS update
does not imply approval for future Kubernetes maintenance.

On failure the playbook stops; a drained node stays cordoned. Diagnose/recover
the node before uncordoning and rerunning. A partial control-plane upgrade can
require kubeadm recovery; do not attempt package downgrades as rollback.
After success verify Gateway HTTPS, DNS/BGP, Dapr, application functionality and
Flux. Update Terraform's Kubernetes version/channel inputs and generated
inventory through the normal configuration workflow so new VMs match the
upgraded cluster; this playbook does not edit provisioning inputs.

## Rolling Ubuntu OS updates

Run [scripts/update_vm_os.sh](./scripts/update_vm_os.sh) from the VM host with
SSH access, passwordless sudo on the VMs, and a working local kubectl context.
The script uses the generated Ansible inventory and verifies SSH host keys.
Confirm the displayed context is the intended cluster.

```bash
# Preview package changes; does not drain or reboot nodes.
bash tf-k8s-cluster/scripts/update_vm_os.sh --check

# Apply during a maintenance window.
bash tf-k8s-cluster/scripts/update_vm_os.sh --apply

# Control plane sequentially, then all workers in parallel.
bash tf-k8s-cluster/scripts/update_vm_os.sh --check --parallel-workers
bash tf-k8s-cluster/scripts/update_vm_os.sh --apply --parallel-workers

# Update only control-plane VMs, one at a time.
bash tf-k8s-cluster/scripts/update_vm_os.sh --apply --control-plane

# Update only workers in parallel after control-plane maintenance.
bash tf-k8s-cluster/scripts/update_vm_os.sh --apply --workers --parallel-workers
```

Run these from the repository root. Check mode cannot predict the results of a
fresh apt-index download or validate disruption budgets; it is not a full
rollout simulation. Take backups first and allow for single-replica downtime.

The [playbook](./ansible/playbooks/update-vm-os.yml) checks all inventory VMs are
Ubuntu, Ready and schedulable and that kubeadm/kubelet/kubectl are already held.
It processes control-plane nodes first, then workers, alphabetically within
each group. By default it handles one node at a time: drain, apt full-upgrade,
reboot if required, wait for cluster readiness, and uncordon. Held packages are
not upgraded; this is OS maintenance, not a Kubernetes version upgrade.
Updates requiring package removal are refused for operator review.

`--parallel-workers` uses parallel Ansible SSH connections to update all workers
as one batch, only after control-plane maintenance succeeds. All drains in a
batch must succeed before its package updates start. This may leave no
schedulable workers and cause application downtime or blocked evictions; use a
maintenance window. Existing disruption budgets and emptyDir protections still
apply. If a parallel task fails, in-flight operations can finish, but no later
maintenance tasks proceed. Fix and recover all affected nodes before retrying.

Ansible uses `ubuntu` and your SSH agent/default keys (normally
`~/.ssh/id_rsa`), and requires verified host keys. To select a different private
key, set `ANSIBLE_PRIVATE_KEY_FILE` when invoking the script.

Drains respect PodDisruptionBudgets and **refuse emptyDir deletion by default**. Workloads
such as this cluster's photo stack may therefore block maintenance; arrange
data-safe workload shutdown/migration first, or explicitly approve pod-local
data loss with `--delete-emptydir-data`:

```bash
# Destructive: permit loss of emptyDir state, updating workers one at a time.
bash tf-k8s-cluster/scripts/update_vm_os.sh --apply --workers --delete-emptydir-data
```

This can discard photo blobs, RabbitMQ state, Prometheus history and locally
saved Grafana settings. It does not bypass disruption budgets. The Dapr
scheduler budget and node-local PVCs can prevent all-worker parallel draining;
use sequential workers in this cluster. The script never forces eviction.
On failure it stops, leaving the affected node cordoned rather than continuing
or claiming success. Diagnose the failure and verify recovery before manually
running `kubectl uncordon <node>` and starting a new run.

This installs available fixes from enabled apt repositories, not unpublished
fixes or container-image updates. Ubuntu Pro/ESM coverage must be configured on
each VM separately. Confirm application health after maintenance; Node Ready
alone does not prove applications have recovered.

## Updating SSH access on existing VMs

For new VM builds, cloud-init injects the key from `ssh_public_key_path`.
If VMs already exist, changing `ssh_public_key_path` in Terraform does not reliably update user keys on running instances.

Set the key path in [terraform.tfvars](./terraform.tfvars):

```hcl
ssh_public_key_path = "~/.ssh/id_rsa.pub"
```

Then push the current host key to all existing nodes with Ansible:

```bash
cd /home/chris/repos/k8s-cluster/tf-k8s-cluster
ansible all -i ./ansible/inventory/hosts.ini -u ubuntu -b -m authorized_key -a "user=ubuntu state=present key='$(cat ~/.ssh/id_rsa.pub)'"
```

### If you get "REMOTE HOST IDENTIFICATION HAS CHANGED"

This is expected after node rebuilds. Clear stale host keys and re-scan current keys:

```bash
for ip in 192.168.89.10 192.168.89.11 192.168.89.12 192.168.89.20 192.168.89.21 192.168.89.22; do
	ssh-keygen -f ~/.ssh/known_hosts -R "$ip"
	ssh-keyscan -H "$ip" >> ~/.ssh/known_hosts
done
```

Validate connectivity:

```bash
ansible all -i ./ansible/inventory/hosts.ini -u ubuntu -b -m ping
```

Re-run the `authorized_key` command after connectivity is restored.

### Helper script

You can run the same recovery and key-push flow with:

```bash
cd /home/chris/repos/k8s-cluster/tf-k8s-cluster
./scripts/refresh_ssh_access.sh
```

Optional custom key path:

```bash
./scripts/refresh_ssh_access.sh ~/.ssh/your_other_key.pub
```

## Post-apply recovery helper

If a VM memory resize leaves worker nodes shut off, run:

```bash
cd /home/chris/repos/k8s-cluster/tf-k8s-cluster
./scripts/post_apply_recover.sh
```

This script:

- Starts any shutoff cluster domains (`kube-cp-*`, `kube-wk-*`)
- Waits until all Kubernetes nodes are `Ready`
- Prints final `kubectl get nodes -o wide`

Optional tuning:

```bash
MAX_ATTEMPTS=60 SLEEP_SECONDS=5 ./scripts/post_apply_recover.sh
```

## Build the cluster

```bash
cd /home/chris/repos/k8s-cluster/tf-k8s-cluster
terraform init
terraform apply
```

### Optional: bootstrap Flux automatically during `terraform apply`

If you want Terraform to bootstrap Flux after cluster bootstrap and kubeconfig export:

1. Set `flux_bootstrap_enabled = true` in [terraform.tfvars](./terraform.tfvars).
2. Set either:
	- `flux_github_owner` (and let Terraform build `https://github.com/<owner>/<repo>.git`), or
	- `flux_git_url` directly.
3. Export token input for Terraform in the same shell that runs Terraform:

```bash
export TF_VAR_flux_github_token=<your-token>
```

Optional if needed for custom Git auth username:

```bash
export TF_VAR_flux_git_http_username=<username>
```

What happens during `apply`:

1. Terraform creates six libvirt VMs with static bridged IPs.
2. Terraform waits for SSH to come up on all nodes.
3. Terraform runs `ansible/playbooks/kube-dependencies.yml`.
4. Terraform runs `ansible/playbooks/bootstrap-cluster.yml`.
5. Terraform exports a kubeconfig to [artifacts/kubeconfig](./artifacts/kubeconfig).
6. By default, Terraform also updates `~/.kube/config` on the VM host.
7. If `flux_bootstrap_enabled=true`, Terraform runs Flux bootstrap declaratively using the `fluxcd/flux` provider (`flux_bootstrap_git`) against the exported kubeconfig.

## Cilium values and upgrades

[ansible/cilium/cilium-values.yaml](./ansible/cilium/cilium-values.yaml) contains
only the intentional cluster settings: BGP, kube-proxy replacement, Hubble
Relay/UI and metrics, and the existing cluster-pool IPAM allocation settings.
Component images and other defaults come from the selected chart version.

The values also enable the Cilium Gateway API controller. Install the Gateway
API v1.6.3 standard CRDs before applying these values. Enabling the controller
does not create application Gateways or HTTPRoutes, or replace existing Ingress
resources.

The [blue colour server Gateway pilot](../gitops/apps/colour-server/blue-gateway.yaml)
exposes `https://colourserver-blue.gateway` using an `internal-ca` certificate,
the existing `default/colourserver-blue` Service on port 80, and Cilium's
LoadBalancer IPAM/BGP. The HTTPRoute carries the MikroTik DNS opt-in; the
route-aware DNS controller resolves its accepted Gateway address. Deploy the
updated controller image and RBAC before switching from the original generated
Service annotations. Clients must use the MikroTik DNS resolver (or a resolver forwarding
to it) and trust the internal CA. The original blue LoadBalancer remains
unchanged. The pilot is included in the apps Flux kustomization; Gateway API
CRDs, the enabled Cilium controller and the `internal-ca` issuer must exist before
reconciliation.

See [Cilium Gateway API installation and blue application pilot](./docs/cilium-gateway-api.md)
for the installation commands, DNS/BGP integration, certificate setup and macOS
trust troubleshooting.

The API endpoint `192.168.89.10:6443` matches the current kubeconfig and lets
Cilium reach Kubernetes without depending on ClusterIP service routing. This is
a single control-plane address, not an HA endpoint; update it if the cluster API
endpoint changes.

Preserve the existing IPAM pool (`10.0.0.0/8`) and node mask (`/24`) during
upgrades. Bootstrap can override the pool through
`cilium_cluster_pool_ipv4_cidr`. `upgradeCompatibility: "1.18"` reflects the
cluster's initial Cilium minor version.

For the upgrade from 1.18.15 to 1.20.5, first update to 1.18.17, then 1.19.11,
then 1.20.5. Run the target-version preflight checks and validate connectivity
at each stage. Pass the minimal values explicitly rather than using
`--reuse-values` or a full export of old chart defaults. The LoadBalancer IP pool
manifests use `cilium.io/v2`; reconcile them before upgrading to 1.19.
Preparing these files does not apply the manifests or upgrade the cluster.

See the [Cilium upgrade guide](https://docs.cilium.io/en/stable/operations/upgrade/).
The completed upgrade and kube-proxy removal, including commands, verification
and rollback, are recorded in [Cilium upgrade and kube-proxy removal](./docs/cilium-upgrade.md).

## Verify

```bash
kubectl get nodes -o wide
ssh ubuntu@192.168.89.10 "kubectl -n kube-system rollout status ds/cilium --timeout=10m"
ssh ubuntu@192.168.89.10 "kubectl -n kube-system get pods -o wide"
```

## Destroy

```bash
cd /home/chris/repos/k8s-cluster/tf-k8s-cluster
terraform destroy
```

This removes the Terraform-managed VMs and their related libvirt volumes/cloud-init disks. It does not restore any previous `~/.kube/config` backup automatically.

## Notes

- This project intentionally preserves the same Ansible bootstrap logic as the working Vagrant version rather than re-implementing Kubernetes and Cilium configuration in HCL.
- If you want exact OS image parity with the Vagrant flow, either rely on the Bento auto-discovery path or point `base_image_path` at the same Ubuntu 26.04 image family used for your libvirt VMs.
- The copied Ansible assets in this folder can diverge from `vagrant-k8s-cluster` over time. If you change one implementation, update the other deliberately.
