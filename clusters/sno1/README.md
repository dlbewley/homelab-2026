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
├── sno1-cfg-lvm-storage       ← manifests/config/*
├── sno1-cfg-nmstate
└── sno1-cfg-ovn-recon
```

There is no External Secrets, cert-manager or OAuth here yet, so no 1Password
token is needed, the router serves its built-in certificate, and `kubeadmin`
is the only login.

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

Expect every Application Synced and Healthy, one OperatorGroup per namespace,
every CSV `Succeeded`, and the LVMCluster `Ready`.
