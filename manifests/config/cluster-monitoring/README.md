# cluster-monitoring

Platform monitoring settings (`cluster-monitoring-config` in
`openshift-monitoring`): Prometheus and Alertmanager on Ceph RBD PVCs, a
size cap on the Prometheus TSDB, the label ACM observability needs, and alert
forwarding to the ACM Alertmanager.
Tracked in homelab-2026-4pq.31. It fixes the problem in homelab-2026-kwp.10.

## Why

Until this component existed, `prometheus-k8s-db` and `alertmanager-main-db` were
`emptyDir`s on the node root disk, and Prometheus had a 15d time limit but no
size limit. At 1.4 to 1.9M head series that grew to 102-118G per replica.
That filled 150-160G root disks on cnv-1/cnv-2 (Nov 2026) and store-1
(2026-12-22, where it also starved ceph `mon.c`), evicting virt-handler and
others and stalling MachineConfigPool rollouts.

## Settings

| field | value | why |
|---|---|---|
| `prometheusK8s.volumeClaimTemplate` | 60Gi on `ocs-storagecluster-ceph-rbd` | Moves the TSDB off the node root disk |
| `prometheusK8s.retentionSize` | `50GB` | About 83% of the PVC, leaving room for WAL replay and compaction, so the volume cannot fill. Prometheus `GB` is base 2 |
| `prometheusK8s.retention` | `7d` | Long-term history lives in ACM observability's Thanos; this copy is for recent local queries. At ~7G/day the size cap triggers first anyway |
| `alertmanagerMain.volumeClaimTemplate` | 2Gi on `ocs-storagecluster-ceph-rbd` | Keeps silences and the notification log across restarts |

The StorageClass is named rather than left to the cluster default. As in
[rhacm](../rhacm), an unset field means the operator decides, and a later change
to the default class would then quietly move these volumes.

Ceph cost, measured 2026-12-22 before the change: 3 TiB raw, 178 GiB used, about
810 GiB available per 3-replica pool. 2×60Gi + 2×2Gi at 3 replicas is ~372 GiB
raw if every PVC fills.

Removing a `volumeClaimTemplate` later does not delete the PVCs. Delete them by
hand if you mean to.

## The whole string is git's

`data["config.yaml"]` is one value. Server-side apply merges fields, not text,
so Argo CD owns the entire string and anything not written in git is removed
on sync. kustomize cannot patch inside it either, which is why there is no
shared base.

### Other writers, checked 2026-12-22 (ACM 5.0.2, MCE HyperShift)

```bash
oc -n openshift-monitoring get cm cluster-monitoring-config \
  -o json --show-managed-fields | jq '.metadata.managedFields'
```

- **`hypershift-operator-manager`** created the ConfigMap at install with
  `enableUserWorkload: true` (its `--enable-uwm-telemetry-remote-write` needs
  user workload monitoring). That key is kept.
- **`endpoint-monitoring-operator`** (ACM observability) last wrote it on
  2026-08-17, before ACM 5.0. It added `prometheusK8s.externalLabels` and
  `prometheusK8s.additionalAlertmanagerConfigs`. In ACM 5.0 the hub's addon
  runs in MCOA mode (`multicluster-observability-addon`, PrometheusAgent from
  COO), and the operator no longer writes this ConfigMap.
  - `externalLabels.managed_cluster` is **kept**. It is the hub's
    ManagedCluster ID and appears on federated series.
  - `additionalAlertmanagerConfigs` was **rewritten**, not kept as ACM left
    it. As written it never worked: every send to the ACM Alertmanager route
    failed with `x509: certificate signed by unknown authority`. The route
    certificate is signed by the lab CA, while `tlsConfig.ca` named
    `hub-alertmanager-router-ca-…`, which holds the service CA. It also
    depended on two hand-copied secrets, one of which went missing on
    2026-11-30 and kept Prometheus from starting. See "Alert forwarding" below.

If a future ACM release starts writing this ConfigMap again, Argo CD and ACM
will overwrite each other and the app will flap OutOfSync. Fold the key ACM
writes into git, keeping the format described below.

### Keep the formatting

Write keys in sorted order, with list items at the same indent as their key.
That is how Go's `sigs.k8s.io/yaml` writes YAML. Any controller that
unmarshals and re-marshals the string then produces the same bytes and has no
reason to write it.

## Alert forwarding to the ACM Alertmanager

Platform alerts go to
`alertmanager-open-cluster-management-observability.apps.hub.lab.bewley.net`,
the route in front of ACM's Alertmanager (oauth-proxy, reencrypt).

- **TLS: no `ca` on purpose.** CMO mounts the cluster trust bundle into the
  Prometheus container at `/etc/pki/ca-trust/extracted/pem/`. That bundle
  already holds the lab CA, because `proxy/cluster` `spec.trustedCA` points at
  `homelab-ca-bundle` (see [cert-manager](../cert-manager)). Naming a `ca`
  *replaces* that trust rather than adding to it. Checked 2026-12-22 from
  `prometheus-k8s-0`: curl to the route gives `ssl_verify_result 0` with no CA
  given.
- **Token: copied by External Secrets.** `acm-alertmanager-accessor` in
  `openshift-monitoring` is an ExternalSecret through a namespaced
  kubernetes-provider SecretStore. It reads only
  `open-cluster-management-observability/observability-alertmanager-accessor`,
  which `mco-operator` owns and rotates (the token in use on 2026-12-22
  expires 2027-08-08). With the token, `/api/v2/status` returned 200.
- **Ordering:** RBAC wave 1, store 2, ExternalSecret 3, ConfigMap 5. Argo CD
  waits for the ExternalSecret to be Healthy before writing the ConfigMap, so
  CMO never names a Secret that does not exist yet.

Leftovers from before ACM 5.0 that nothing uses once this syncs, which can be
deleted by hand (homelab-2026-4pq.44): `observability-alertmanager-accessor-c2f50438535345d6902`
and `hub-alertmanager-router-ca-c2f50438535345d6902` in `openshift-monitoring`.
The copies in `openshift-user-workload-monitoring` are still referenced by the
UWM ConfigMap, so they stay until 4pq.43 is settled.

To confirm forwarding works after a sync (the error ratio per Alertmanager should be
0 for the ACM URL; no result for it means no alerts were sent in the window):

```bash
oc -n openshift-monitoring exec prometheus-k8s-0 -c prometheus -- curl -s \
  http://localhost:9090/api/v1/query --data-urlencode \
  'query=sum by (alertmanager) (rate(prometheus_notifications_errors_total[10m])) / sum by (alertmanager) (rate(prometheus_notifications_sent_total[10m]) + rate(prometheus_notifications_errors_total[10m]))'
```

## user-workload-monitoring-config is NOT managed here

`openshift-user-workload-monitoring/user-workload-monitoring-config` is
rewritten by `hypershift-operator-manager`. It owns `config.yaml` and
reconciles `prometheus.remoteWrite` to Red Hat telemetry. That block includes a
metric allowlist that changes between MCE releases, so a copy in git would go
stale and fight HyperShift after every upgrade. UWM Prometheus holds about 7k
series, so it is not what fills the disks. Its storage is a separate decision.

## Verify after a sync

```bash
oc -n openshift-monitoring get pvc
```

```bash
oc -n openshift-monitoring get pod prometheus-k8s-0 -o jsonpath='{.spec.volumes[?(@.name=="prometheus-k8s-db")]}'
```

That the hub still reports into ACM observability. The two numbers in the
result (query time, newest sample) should be within a few minutes of each
other. The thanos-query image has no curl or wget, so the query runs from a
Prometheus pod:

```bash
oc -n openshift-monitoring exec prometheus-k8s-0 -c prometheus -- curl -s \
  http://observability-thanos-query.open-cluster-management-observability.svc:9090/api/v1/query \
  --data-urlencode 'query=max(timestamp(up{cluster="local-cluster"}))'
```

Baseline before the change, 2026-12-22: newest sample 16s old.
