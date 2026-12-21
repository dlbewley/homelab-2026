# lvm-storage

Dynamic local storage from LVM Storage (LVMS, the TopoLVM CSI driver). Meant
for single-node clusters, where there is nothing to replicate to and ODF is
far too heavy.

| Path | What |
|---|---|
| `base/` | `LVMCluster` with one thin-provisioned device class, `vg1`, marked default |
| `overlays/<cluster>/` | Which disks join `vg1` on that cluster's hardware |

The operator derives everything else from the device class name: StorageClass
`lvms-vg1` (cluster default, `WaitForFirstConsumer`, expandable) and
VolumeSnapshotClass `lvms-vg1`.

## What it is not

- **Not replicated.** A volume is a logical volume on one node's disk. Lose
  the disk or the node and the data is gone.
- **Not shared.** ReadWriteOnce only. A pod is pinned to the node holding its
  volume, so on more than one node this is per-node storage, not cluster
  storage — and a VM on it cannot live-migrate the ordinary way, which needs
  ReadWriteMany.

## Changing it later

- The StorageClass reclaim policy, binding mode and parameters are immutable.
  `overprovisionRatio` can be changed after creation.
- Adding a disk: append to `deviceSelector.paths`. A path can only be removed
  again while its disk is empty and another path remains.
- Before deleting the `LVMCluster`, delete every PVC, snapshot and clone it
  provisioned. LVMS only takes disks with no filesystem or LVM signature, so
  wipe a disk before giving it to a new `LVMCluster`, or set
  `forceWipeDevicesAndDestroyAllData` in the overlay.

## Applying by hand

Until a cluster has a `clusters/<name>/` directory:

```bash
oc apply -k manifests/olm/lvm-storage/base
```

```bash
oc apply -k manifests/config/lvm-storage/overlays/sno1
```

```bash
oc get lvmcluster -n openshift-lvm-storage
```

Verified on sno1 (OpenShift 5.0.4, lvms-operator.v5.0.0) on 2026-12-21:
provisioning on both nodes, snapshot and restore, and online expansion.
