# lvm-storage

Dynamic local storage from LVM Storage (LVMS, the TopoLVM CSI driver). Meant
for single-node clusters, where there is nothing to replicate to and ODF is
far too heavy.

| Path | What |
|---|---|
| `base/` | `LVMCluster` with one thin-provisioned device class, `vg1`, marked default. Finds its own disks |
| `overlays/<cluster>/` | Only where a cluster must name its disks |

The operator derives everything else from the device class name: StorageClass
`lvms-vg1` (cluster default, `WaitForFirstConsumer`, expandable) and
VolumeSnapshotClass `lvms-vg1`.

## Which disks it uses

The base names no disk. Each node's volume group takes every empty disk
present when it is first created (`deviceDiscoveryPolicy: Static`) and ignores
any that appear later. The OS disk is skipped because it has partitions and
filesystems. For the usual homelab shape — a boot disk plus one blank data
disk — point the cluster at `base/` and stop.

Add an overlay that sets `deviceSelector.paths` only when a node has more than
one blank disk and LVMS must not take them all. A disk cannot be taken back
out of a volume group that has data on it, and the last path cannot be removed
from an existing device class, so decide before the first apply.

To find a path, list the node's disks and their stable names:

```bash
oc debug node/<node> -q -- chroot /host sh -c 'lsblk -o NAME,SIZE,TYPE,FSTYPE; ls -l /dev/disk/by-path'
```

Use `/dev/disk/by-path` or `/dev/disk/by-id`, never `/dev/sdX`. A required
path must exist on every selected node; by-path is the same across VMs built
by `scripts/create-vm.sh`, by-id is not.

To see what was chosen, and why every other device was excluded:

```bash
oc get lvmcluster lvmcluster -n openshift-lvm-storage -o jsonpath='{.status.deviceClassStatuses}' | jq
```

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
- Adding a disk: with an overlay, append to `deviceSelector.paths`. Without
  one, a new disk is not picked up; name it in an overlay. A path can only be
  removed again while its disk is empty and another path remains.
- Before deleting the `LVMCluster`, delete every PVC, snapshot and clone it
  provisioned. LVMS only takes disks with no filesystem or LVM signature, so
  wipe a disk before giving it to a new `LVMCluster`, or set
  `forceWipeDevicesAndDestroyAllData` in the overlay.

## On sno1

Deployed by the `sno1-olm-lvm-storage` and `sno1-cfg-lvm-storage` Applications;
see [clusters/sno1](../../../clusters/sno1). Pruning is on, so removing either
element from that directory deletes what it manages. Clear the volumes first,
as above.

```bash
oc get lvmcluster -n openshift-lvm-storage
```

Verified on sno1 (OpenShift 5.0.4, lvms-operator.v5.0.0) on 2026-12-21:
provisioning, snapshot and restore, and online expansion. sno1 had a temporary
second worker during that test, and each node got its own `vg1`; it has since
been removed and sno1 is a true single node.
