# scripts

Tooling for this repo, in three groups. Only the first talks to vSphere; only
the second needs a cluster; the third needs neither.

| Script | Group | Needs |
|---|---|---|
| [`create-vm.sh`](create-vm.sh) | day 0 — provision | `govc` + vSphere |
| [`create-cluster-vms.sh`](create-cluster-vms.sh) | day 0 — provision | `govc` + vSphere |
| [`attach-iso-boot.sh`](attach-iso-boot.sh) | day 0 — provision | `govc` + vSphere |
| [`collect-nics.sh`](collect-nics.sh) | day 0 — inventory | `govc` + vSphere + `jq` |
| [`destroy-cluster-vms.sh`](destroy-cluster-vms.sh) | day 0 — teardown | `govc` + vSphere + `jq` |
| [`destroy-ipi-cluster.sh`](destroy-ipi-cluster.sh) | day 0 — teardown (reference) | `govc` + vSphere + `jq` + `openshift-install` |
| [`verify-channels.sh`](verify-channels.sh) | day 2 — cluster validation | logged-in `oc` + `jq` |
| [`list-operator-images.sh`](list-operator-images.sh) | day 2 — mirror planning | `podman` + registry login + `oc` + `jq` + `yq` |
| [`create-keycloak-realm-secrets.sh`](create-keycloak-realm-secrets.sh) | day 2 — secret bootstrap | `op` + `jq` |
| [`create-github-oauth-secret.sh`](create-github-oauth-secret.sh) | day 2 — secret bootstrap | `op` + `jq` |
| [`export-homelab-ca.sh`](export-homelab-ca.sh) | day 2 — secret bootstrap | logged-in `oc` + `op` + `jq` + `openssl` |
| [`sync-1password-ids.sh`](sync-1password-ids.sh) | day 2 — secret maintenance | `op` + `jq` + `perl` |
| [`validate.sh`](validate.sh) | repo validation | `kustomize` (or `oc`/`kubectl`) |

That last distinction decides what CI can enforce. `validate.sh` needs nothing
but the repo, so [CI runs it on every PR](../.github/workflows/validate.yaml).
`verify-channels.sh` needs a live catalog and stays a manual gate — GitHub
runners have no route to the homelab cluster.

---

# Day 0 — provisioning

`govc`-based scripts for building vSphere VMs that are later installed as if
they were bare metal. They only create hardware — no guest OS or cluster
install.

## Requirements

- [`govc`](https://github.com/vmware/govmomi/tree/main/govc)
- `GOVC_URL`, `GOVC_USERNAME`, `GOVC_PASSWORD` exported in the environment
  (see [`../setup_env.sh`](../setup_env.sh))
- `jq`, for `collect-nics.sh` and `destroy-cluster-vms.sh`

Every script here takes `--dry-run` (or `-o -`). Use it first.

## `create-vm.sh` — single-VM primitive

Creates one VM: RHEL9/EFI, pvscsi, vmxnet3, an OS disk on a **shared** datastore
and an optional data disk on a **unique** per-VM datastore. Everything (CPU,
memory, NICs, firmware, disks, datastores, nested virtualization) is a flag, so
other VM types reuse it.

```bash
# store node: OS on shared VMData, 1 TB OSD disk on the EVO-1 SSD
./create-vm.sh --name bm-store-1 --cpu 14 --primary-ds VMData --secondary-ds EVO-1
```

```bash
# nested-virt (CNV) node: expose VT-x to the guest, 12c/48G, two NICs, HW v19
./create-vm.sh --name bm-cnv-1 --cpu 12 --memory 49152 \
    --nested --vpmc --cpu-hot-add --hw-version 19 \
    --network lab-192-168-4-0-b24 --network Trunk --no-secondary
```

Run `./create-vm.sh --help` for the full flag list. Key flags:

| Flag | Purpose |
|------|---------|
| `--cpu` / `--memory` / `--cores-per-socket` | CPU & RAM |
| `--network` (repeatable) / `--nic-adapter` | NICs; first is the primary adapter |
| `--primary-ds` / `--primary-size` | OS disk (shared datastore) |
| `--secondary-ds` / `--secondary-size` / `--no-secondary` | data disk (unique datastore) |
| `--nested` / `--vpmc` / `--cpu-hot-add` / `--mem-hot-add` | nested virtualization & hot-add |
| `--hw-version` / `--firmware` / `--guest-id` | VM hardware version, firmware, guest id |
| `--power-on` / `--dry-run` | power on after create / print commands only |

## `create-cluster-vms.sh` — cluster wrapper

Provisions a full set of nodes by calling `create-vm.sh` per VM. Counts, name
prefixes, datastores, sizes and per-role networks live in a `CONFIG` block at
the top of the file.

| Role | Prefix | Qty | CPU | RAM | NICs | Extra |
|------|--------|-----|-----|-----|------|-------|
| control plane | `bm-ctrl` | 3 | 12 | 32 GB | 1 | — |
| CNV | `bm-cnv` | 4 | 12 | 48 GB | 4 | nested virt + vPMC + CPU hot-add |
| store | `bm-store` | 3 | 14 | 34 GB | 2 | 1 TB data disk on a unique EVO SSD |

Keep every VM at 14 vCPUs or fewer: the ESXi host has two 14-core sockets, and a
wider VM is split across them. The counts are `CTRL_CPU` / `CNV_CPU` /
`STORE_CPU` in the `CONFIG` block.

Common to all: 150 GB root disk on the shared datastore, RHEL9 guest, HW version
19, created powered-off.

```bash
./create-cluster-vms.sh --dry-run       # print every govc command, change nothing
```

```bash
ONLY=store ./create-cluster-vms.sh      # limit to one role: ctrl | cnv | store
```

`./create-cluster-vms.sh` creates all VMs powered off; add `--power-on` to start
them.

**Networking model:** every node's first NIC is on `PRIMARY_NET`
(`lab-192-168-4-0-b24`), the network all nodes share; any additional NICs are on
`TRUNK_NET` (`Trunk`). Per-role NIC counts are `CTRL_NICS` / `CNV_NICS` /
`STORE_NICS`. Override the networks via the `PRIMARY_NET` / `TRUNK_NET` env vars.

**Review before a real run:** `FOLDER` defaults to `/Garden/vm`; set it to a
per-cluster folder if desired. It must already exist — `govc` will not create it.

## `attach-iso-boot.sh` — boot VMs from a discovery ISO

Attaches an ISO (typically the assisted-installer `discovery.iso`) to a set of
VMs and boots them from it. Per VM it ensures a CD-ROM exists, inserts the ISO
and marks it connect-at-power-on, sets the EFI boot order to `cdrom,disk`, then
powers on — or resets, if already running.

Idempotent: re-running reuses the existing CD-ROM and just re-inserts and
reboots.

```bash
./attach-iso-boot.sh --dry-run                    # print govc commands, change nothing
```

```bash
./attach-iso-boot.sh                              # every VM in the default folder
```

```bash
./attach-iso-boot.sh bm-ctrl-1 bm-ctrl-2          # only these VMs
```

Defaults, each overridable by flag or env: ISO `ISO/discovery.iso` on datastore
`VMData`, folder `/Garden/vm/bm-hub`, controller `ide-200`, boot order
`cdrom,disk`. `--no-power` attaches without powering on.

## `collect-nics.sh` — NIC and MAC inventory

Writes each VM's NICs — adapter, network, MAC, and IP where known — to YAML.
MAC and network come from VM hardware so they are always present; the IP comes
from VMware Tools and is absent unless the guest is running Tools and has an
IPv4 address. A missing IP is normal, not an error.

```bash
./collect-nics.sh -o -                            # YAML to stdout
```

```bash
./collect-nics.sh --folder /Garden/vm/bm-hub -o bm-hub-nics.yaml
```

This is where the NIC facts in
[`manifests/config/nmstate/overlays/hub/`](../manifests/config/nmstate/overlays/hub/)
come from — which physical adapter is the `br-ex` uplink and which are spare
Trunk NICs. Regenerate it before changing a `NodeNetworkConfigurationPolicy`:
pointing a bridge at the wrong NIC will cut the node off the network.

Output is not committed. Generate it when you need it.

## `destroy-cluster-vms.sh` — burn down the node VMs

The inverse of `create-cluster-vms.sh`: removes the node VMs so the cluster can
be redeployed from scratch. Per VM it records the hardware, hard powers off,
ejects every CD-ROM, then destroys the VM **and every attached disk** —
including the 1 TB OSD disk on its EVO datastore.

```bash
./destroy-cluster-vms.sh --dry-run                # show the plan, change nothing
```

```bash
./destroy-cluster-vms.sh                          # every node VM in the folder
```

```bash
ONLY=store ./destroy-cluster-vms.sh bm-store-1    # one role, or named VMs
```

**Scoping.** Only VMs directly inside `FOLDER` (`/Garden/vm/bm-hub`) whose
name matches `NAME_REGEX` (`^bm-(ctrl|cnv|store)-[0-9]+$`) are touched; any
other VM is skipped with a warning, even when named on the command line. The
vCenter holds plenty of unrelated VMs — including old `hub-*` IPI clusters — so
both checks apply to every target. A real run asks you to type the folder name;
`--yes` skips that.

**Record first.** Before destroying anything it writes `collect-nics.sh`
output and full device listings to `.bak/destroy-<folder>-<timestamp>/`
(gitignored). The rebuilt VMs get **new MACs**, so the NIC facts in
[`manifests/config/nmstate/overlays/hub/`](../manifests/config/nmstate/overlays/hub/)
and any DHCP reservations need updating from the new hardware. The record is
how you tell what changed.

**Why eject.** Every node's CD-ROM points at the shared `[VMData]
ISO/discovery.iso`. Destroy should leave ISO backings alone, but ejecting first
means it never has to be trusted with that.

**Leftovers.** After each destroy it checks the datastore directories the VM
used and reports any that survived — a stray `osd-001.vmdk` would make the
rebuild's `vm.disk.create` fail. `--purge-dirs` removes them, but only
directories named exactly after the VM.

**Not covered.** This removes vSphere hardware only. An Assisted Installer
cluster also has a record on console.redhat.com; delete it there before
reinstalling. The inventory folder is left in place, since
`create-cluster-vms.sh` needs it to exist.

## `destroy-ipi-cluster.sh` — burn down an IPI cluster (reference)

**Reference only: dry-run tested against the old `hub-4k77l` cluster, never run
for real.** Kept for tearing down an installer-provisioned (IPI) vSphere
cluster. The hub this repo manages is an Assisted Installer cluster; use
`destroy-cluster-vms.sh` for that.

```bash
./destroy-ipi-cluster.sh --metadata ~/src/homelab/202510/hub/metadata.json --dry-run
```

It wraps `openshift-install destroy cluster`, which deletes whatever carries
the cluster's tag: VMs, RHCOS templates, the folder, the tag and tag category,
the storage policy, and the CNS volumes behind PVCs. Around that it:

- **records** the NICs, devices, CNS volumes and tagged objects under `.bak/` first,
- **sweeps** untagged `<infra-id>-*` VMs in the cluster folder before the
  installer runs. Templates added on day 2 carry no tag, like the
  nested-virtualization template `hub-4k77l-rhcos-oak-cnv`, so the installer
  would orphan them and fail to delete the non-empty folder. The
  `hub-q7dgr-*`, `hub-v57jl-*` and `hub-tq2sk-*` VMs in `Infra/` and `legacy/`
  look like leftovers of exactly this,
- **builds `metadata.json`** from the `GOVC_*` credentials in a 0700 temp
  directory that is deleted on exit, so the vCenter password never sits on disk,
- **verifies** afterwards that the VMs, tag, tag category, storage policy, CNS
  volumes, folder and datastore directories are gone, and exits 1 if not.

It refuses to run if the folder holds any VM that is neither tagged nor named
`<infra-id>-*`, because the installer deletes the folder.

---

# Day 2 — cluster validation

## `verify-channels.sh`

Checks every `manifests/olm/*` component against the connected cluster's
catalog, in two passes:

1. the pinned channel in `subscription.yaml` vs the catalog's default channel
2. the OperatorGroup shape vs the install modes the operator supports **on the
   channel that `subscription.yaml` pins**

```bash
./verify-channels.sh
```

Pass 2 exists because an OperatorGroup asking for a mode the operator does not
support fails at resolution time with a message that names the mode but not the
fix:

```
OwnNamespace InstallModeType not supported, cannot configure to watch own namespace
```

`targetNamespaces` requests OwnNamespace — or SingleNamespace, if it targets a
namespace other than its own; an empty `spec: {}` requests AllNamespaces.

Install modes are read from the **pinned** channel, not the default and not the
first listed. Channels genuinely disagree — `kubearmor-operator-certified`
offers `AllNamespaces` on `alpha` but only `OwnNamespace,SingleNamespace` on
`stable` — so reading the wrong one can report a false `ok`.

Exit 1 on any problem. Statuses: `DRIFT`, `UNSUPPORTED`, `CHANNEL NOT FOUND`,
`NOT IN CATALOG`. Re-run after a cluster upgrade and whenever a component is
added.

Needs a logged-in `oc` and `jq`.

## `list-operator-images.sh`

Lists every image the operators in `clusters/<cluster>/operators.yaml` will
pull, read from the catalogs, so it works **before** anything is installed —
to size or build a mirror for a disconnected install.

```bash
./list-operator-images.sh -v 4.22          # PACKAGE CHANNEL BUNDLE IMAGE table
```

```bash
./list-operator-images.sh -v 4.22 -i       # unique images, catalogs included
```

```bash
./list-operator-images.sh -v 4.22 -a -i    # every bundle in each channel
```

Subscriptions are read from the **rendered** components, not `base/`, because
an overlay can change the channel — `ovn-recon`'s hub overlay does. Each
source maps to a catalog image: the default Red Hat sources to their index at
the `-v` minor, anything else to the `CatalogSource` of that name in the same
components. Only the package's directory is copied out of each catalog with
`podman`, so no `opm render` of the whole index.

By default it reports the channel **head**, the bundle a fresh Subscription
installs today. `-a` adds every older bundle in the channel, which a mirror
needs if clusters will upgrade through them — 374 images becomes ~5,200 on the
hub's 4.22 catalogs.

Each bundle contributes its bundle image and its `relatedImages`. A package
whose CSV leaves an operand out of `relatedImages` will under-report; the
installed CSVs (`oc get csv -A -l '!olm.copiedFrom'`) show what actually
runs once the operators are in.

Exit 1 if a source, package or channel is missing from its catalog. Needs
`podman` logged in to `registry.redhat.io`; `-v` is only optional when `oc` is
logged in to a cluster to read it from.

---

# Day 2 — secret bootstrap

## `create-keycloak-realm-secrets.sh`

Creates the 1Password item backing the homelab Keycloak realm — one field per
secret the `ExternalSecret` in
[`manifests/config/keycloak/overlays/hub`](../manifests/config/keycloak/overlays/hub)
pulls.

```bash
./create-keycloak-realm-secrets.sh --dry-run
```

```bash
./create-keycloak-realm-secrets.sh
```

Refuses to overwrite an existing item, and prints the `op item edit` form for
rotating a single field.

When a field is added to the script after the item exists, such as
`ocp-sno1-client-secret` for sno1's client, add just the missing ones:

```bash
./create-keycloak-realm-secrets.sh --add-missing
```

It generates values only for fields the item lacks and leaves existing ones
alone. `op item edit` takes the item as a template *file*, so the values pass
through a mode-600 temp file that is removed on exit.

**Why this exists rather than a plain `op item create`.** Assignment statements
take *literal* values, so

```bash
op item create ... 'dev1-password[password]=generate'
```

sets the password to the string `generate` — for every field, with no error.
`--generate-password` does generate a value, but only for an item's single
built-in password field, not custom ones. `op item create --help` also warns
that assignment values are recorded in shell history and visible to other
processes. This script pipes a JSON template on stdin and builds values with a
shell builtin, so no secret becomes a process argument.

`--dry-run` writes JSON to stdout with values masked, and its commentary to
stderr, so it can be piped:

```bash
./create-keycloak-realm-secrets.sh --dry-run | jq -r '.fields[].label'
```

## `create-github-oauth-secret.sh`

Stores a GitHub OAuth App's client ID and secret in 1Password for the `github`
identity provider.

```bash
./create-github-oauth-secret.sh --client-id <id> --dry-run
```

```bash
./create-github-oauth-secret.sh --client-id <id>
```

The mirror image of the script above: that one **generates** values, this one
**stores** values GitHub gave you. The shared constraint is that neither may put
a secret in a process argument, so the secret is read from a hidden prompt and
reaches `op` over a pipe rather than as an assignment statement.

Refuses to overwrite an existing item, and prints the `op item edit` form plus
the annotation to force the ExternalSecret to re-read after a rotation.

## `export-homelab-ca.sh`

Exports the existing homelab root CA from a cluster into 1Password, so every
cluster shares one root instead of generating its own.

```bash
./export-homelab-ca.sh --dry-run
```

```bash
./export-homelab-ca.sh
```

**Run once, before merging the change that switches cert-manager to the
ExternalSecret.** After that the ExternalSecret is the only source of the CA —
if 1Password does not already hold it, cert-manager has nothing to issue from.

Exports the *existing* root rather than generating a new one, so anything
already trusting `Bewley Homelab CA` keeps working.

Refuses to overwrite an existing item, since that would be a CA rotation rather
than an export. Before publishing it checks `basicConstraints CA:TRUE` and that
the private key matches the certificate — a mismatched pair distributed to every
cluster is a failure worth catching locally. The key is never printed and never
becomes a process argument.

## `sync-1password-ids.sh`

The 1Password store names its vault, and every ExternalSecret key names its
item, by UUID, with the title in a trailing comment. A UUID saves External
Secrets a lookup on each refresh, but changes when an item is deleted and
re-created or moved to another vault. This script looks every title up again
and rewrites the UUIDs that have changed. It also converts keys still written
by title (`key: OpenAI/token`), so a new ExternalSecret can be written that way.

```bash
./sync-1password-ids.sh --dry-run
```

```bash
./sync-1password-ids.sh
```

Two 1Password calls in all, however many references there are. `--dry-run`
changes nothing and exits 1 if anything is out of date. Either mode exits 1 if a
title is not in the vault or names more than one item; those references are
left for you to fix by hand.

---

# Repo validation

## `validate.sh`

Everything that can be checked without a cluster. [CI runs this same
script](../.github/workflows/validate.yaml), so a green local run means a green
CI run.

```bash
./validate.sh
```

1. **every directory containing a `kustomization.yaml` builds**
2. **no manifest is present-but-unreferenced**

Check 2 exists because kustomize renders an unreferenced file as *nothing at
all* and exits 0. A manifest you believe is deployed but silently is not looks
identical to a healthy one in ArgoCD.

Deliberate exceptions live in [`allowed-orphans.txt`](allowed-orphans.txt), one
path per line with a reason and the issue that retires it. An `ORPHAN` is
therefore always one of three things: a file to wire into its
`kustomization.yaml`, a file to delete, or an exception to record.

Uses `kustomize` if installed, else `oc`, else `kubectl`. CI pins kustomize so
an upstream release cannot change what this repo renders without a reviewable
commit.

### What it does not cover

Server-side apply dry-run, which is what catches CRD schema errors — a field
valid in one operator release and removed in the next. It needs a live cluster,
so run it by hand before trusting a change to operator CRs:

```bash
oc kustomize manifests/config/odf/overlays/hub | oc apply --server-side --dry-run=server -f -
```
