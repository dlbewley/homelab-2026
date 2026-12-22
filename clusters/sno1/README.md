# sno1

Single-node OpenShift. `apps.sno1.lab.bewley.net`, OpenShift 5.0.4, platform
**None** on a vSphere VM. Rebuilt regularly for testing.

It runs its own Argo CD, like the hub. The hub does not manage it.

## Node

| Node | Role | Notes |
|---|---|---|
| sno1 | control plane + worker | 12 CPU, 32GiB, `192.168.4.201`. 120G boot disk, 512G data disk for LVM Storage |

## What gets created

```
sno1-root                      ← this directory
├── sno1-olm-lvm-storage       ← manifests/olm/*
├── sno1-olm-nmstate
├── sno1-olm-bewley-catalog
├── sno1-olm-ovn-recon
├── sno1-olm-external-secrets
├── sno1-olm-cert-manager
├── sno1-olm-virtualization
├── sno1-cfg-lvm-storage       ← manifests/config/*
├── sno1-cfg-nmstate
├── sno1-cfg-ovn-recon
├── sno1-cfg-external-secrets
├── sno1-cfg-cert-manager
├── sno1-cfg-oauth
└── sno1-cfg-virtualization
```

The router serves a `*.apps.sno1.lab.bewley.net` certificate signed by the
lab-wide `Bewley Homelab CA`, which comes from 1Password — so a client that
trusts the hub trusts sno1.

Login is through Keycloak on the hub, client `ocp-sno1` in the `homelab`
realm, so it needs the hub up. `kubeadmin` is the fallback. Who is a cluster
admin comes from `bootstrap/rbac.yaml`, the same as on the hub.

## Apply

On a freshly built sno1:

```bash
oc apply -k bootstrap/
```

Wait for the Argo CD instance. `NotFound` means the operator is still
installing; run it again:

```bash
oc wait --for=jsonpath='{.status.phase}'=Available argocd/openshift-gitops -n openshift-gitops --timeout=10m
```

```bash
oc apply -k clusters/sno1
```

Applied once by hand. After that `sno1-root` self-manages this directory.

### Seed the 1Password token

**The one secret GitOps cannot create.** Until it exists the `1password-sdk`
store stays `Ready: False`, no CA is fetched, and `sno1-cfg-cert-manager`
retries. Once Argo CD has created the `external-secrets` namespace:

```bash
oc get ns external-secrets
```

```bash
oc create secret generic onepassword-connect-token \
  --namespace external-secrets \
  --from-literal=token="$(op read 'op://development/eso-service-account/token')"
```

Same token as the hub; adjust the `op://` reference if yours lives elsewhere.
A rebuild needs this step again. See
[external-secrets](../../manifests/config/external-secrets/README.md).

### Keycloak login

Needs three things, in order:

1. The 1Password field `keycloak-homelab/ocp-sno1-client-secret`, created once
   with `scripts/create-keycloak-realm-secrets.sh --add-missing`.
2. The `ocp-sno1` client in the hub's running realm. The realm import runs only
   once, so a client added to git later must also be added by hand; see
   [keycloak](../../manifests/config/keycloak/README.md#adding-a-clusters-client).
3. The `homelab-ca` ConfigMap in `openshift-config`, which cert-manager creates.

Until all three exist the Keycloak button is missing from sno1's login page.
OpenShift reports no error for that, so check these:

```bash
oc get secret keycloak-client-secret -n openshift-config
```

```bash
oc get cm homelab-ca -n openshift-config
```

A rebuild of sno1 needs none of this again; the client and the field outlive it.

### Virtualization needs VT-x

OpenShift Virtualization installs without it, but no VM starts: the node has
no `/dev/kvm`. sno1 is itself a vSphere VM, so vSphere must expose hardware
virtualization to it. Check:

```bash
oc debug node/sno1 -q -- chroot /host ls -l /dev/kvm
```

As of 2026-12-21 it was missing. The setting only changes while the VM is off,
which takes the whole cluster down. Shut the node down:

```bash
oc debug node/sno1 -q -- chroot /host shutdown -h 1
```

Once vSphere shows it powered off, with the `GOVC_*` variables set and
assuming the VM is named `sno1`:

```bash
govc vm.change -vm sno1 -nested-hv-enabled=true
```

```bash
govc vm.power -on sno1
```

When rebuilding the VM, pass `--nested` to `scripts/create-vm.sh` instead.

VMs here cannot live-migrate and stop whenever the node does. The six common
boot images are imported to `lvms-vg1`, 30GiB each, thin-provisioned.

### What applying cert-manager does to the node

- `proxy/cluster` gains the homelab CA as a trusted bundle. The Machine Config
  Operator writes it to the node and restarts services there; it does not
  reboot.
- The router switches to the wildcard certificate. With one router replica,
  ingress drops briefly.
- `kubeadmin` keeps working throughout. The API server may restart to pick up
  the new trust bundle; on sno1 that is about a minute of refused connections.

### Adopting operators installed from the console

As of 2026-12-21, sno1 had NMState and OVN Recon installed from the console,
which generates an OperatorGroup with a random suffix. Git declares its own
under a different name, and OLM fails every CSV in a namespace that holds two.
Delete the generated ones **after** `bootstrap/` and **immediately before**
`oc apply -k clusters/sno1`:

```bash
oc delete operatorgroup openshift-nmstate-6d9wk -n openshift-nmstate
```

```bash
oc delete operatorgroup ovn-recon-2gspq -n ovn-recon
```

The operators keep running; OLM reports `NoOperatorGroup` on their CSVs until
Argo CD creates the replacements. A rebuilt cluster does not need this step.

## Verify

```bash
oc get applications.argoproj.io -n openshift-gitops
```

```bash
oc get operatorgroup,csv -n openshift-nmstate
```

```bash
oc get operatorgroup,csv -n ovn-recon
```

```bash
oc get lvmcluster -n openshift-lvm-storage
```

```bash
oc get hyperconverged,csv -n openshift-cnv
```

```bash
oc get node sno1 -o jsonpath='{.status.allocatable.devices\.kubevirt\.io/kvm}'
```

```bash
oc get clustersecretstore,clusterissuer
```

```bash
echo | openssl s_client -connect console-openshift-console.apps.sno1.lab.bewley.net:443 2>/dev/null | openssl x509 -noout -issuer
```

Expect every Application Synced and Healthy, one OperatorGroup per namespace,
every CSV `Succeeded`, the LVMCluster `Ready`, a non-zero KVM device count,
both stores and the `homelab-ca` issuer `Ready`, and the router's issuer
`Bewley Homelab CA`. Then:

```bash
oc get co
```

Nothing Degraded; see the cert-manager README for `RouterCertsDegraded`.
