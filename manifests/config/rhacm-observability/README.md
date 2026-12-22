# rhacm-observability

Thanos-backed metrics across managed clusters, via `MultiClusterObservability`.

Split out of [rhacm](../rhacm) so the hub is usable without paying for
observability storage, and so the two expensive decisions — how much disk, and
which object store — are made on their own merits rather than bundled into
"install ACM".

## Why this is a separate Application

It owns a different namespace, its CRD only appears after `MultiClusterHub`
reports Running, and it is the optional half of ACM. Separate also means its
retry loop cannot hold up `MultiClusterHub`'s.

## Sizes are set explicitly, and that is the point

The CRD carries defaults:

| Field | CRD default |
|---|---|
| `compactStorageSize` | 100Gi |
| `receiveStorageSize` | 100Gi |
| `storeStorageSize` | 10Gi |
| `ruleStorageSize` | 1Gi |
| `alertmanagerStorageSize` | 1Gi |
| | **212Gi** |

So omitting `storageConfig` does not get you small PVCs — it gets you 212Gi. And
those are **per-replica**, so the real figure is higher. Measured on hub
2026-08-13, Ceph offers roughly 1024GiB usable, so the defaults would claim a
fifth of the cluster to observe a hub that currently observes only itself.

This is the same trap as [Search's `dbStorage`](../rhacm#search-database-persistence):
a field left unset does not mean "no opinion", it means "the CRD's opinion".

What is set here instead, sized for a hub watching one or two clusters:

| Field | Here | Why |
|---|---|---|
| `compactStorageSize` | 50Gi | scales with retention, not cluster count |
| `receiveStorageSize` | 20Gi | scales with ingest, not cluster count |
| `storeStorageSize` | 10Gi | already small at its default |
| `ruleStorageSize` | 1Gi | already small |
| `alertmanagerStorageSize` | 1Gi | already small |
| `instanceSize: minimal` | | sizes the read and write paths. Does **not** cut replica counts — see below |
| `storageClass` | named | a silently changing default relocates data |

Revisit when `homelab-2026-4pq.9` adds a spoke and real consumption is visible.
That is a better moment to size than guessing now.

### `instanceSize` is not the replica lever

Replica counts come from `spec.advanced.<component>.replicas`, not from
`instanceSize`. The CRD exposes `advanced.{alertmanager,compact,grafana,
observatoriumAPI,query,queryFrontend,queryFrontendMemcached,rbacQueryProxy,
receive,rule,store,storeMemcached}`, each with its own `.replicas`.

This matters because the sizes above are **per-replica**. `receive` defaults to
6 replicas; it is set to 3 here, which gives:

| | replicas | each | total |
|---|---|---|---|
| receive | 3 | 20Gi | 60Gi |
| compact | 1 | 50Gi | 50Gi |
| store | 3 | 10Gi | 30Gi |
| rule | 3 | 1Gi | 3Gi |
| alertmanager | 3 | 1Gi | 3Gi |
| | | | **146Gi** |

Three is the floor for `receive`: it runs with a replication factor of 3, so with
three replicas writes survive losing one pod, but not two.

Scaling down does not delete PVCs. The StatefulSet's retention policy is
`Retain`, so `data-observability-thanos-receive-default-{3,4,5}` (60Gi) stay
until someone deletes them. Tracked in `homelab-2026-4pq.26`.

### CPU requests are set explicitly too

`instanceSize: minimal` is the smallest size and still requests far more than a
hub watching only itself uses. Measured on hub 2026-12-22, the namespace
requested 15.9 cores and used about 0.5:

| | pods | default request | used per pod | here |
|---|---|---|---|---|
| store | 3 | 2 | under 10m | 100m |
| query | 2 | 1 | under 15m | 100m |
| query-frontend | 2 | 500m | under 5m | 100m |

With `receive` at 3 replicas, that frees about 9.8 cores of requests. It makes
room for node drains; it does **not** noticeably lower CPU use. No CPU limits are
set, so queries can still burst. Raise these when a spoke is added.

> Separately, ACM's default of **three store shards** triggers an upstream defect:
> once the shards' block label sets converge, `thanos-query` returns HTTP 500 for
> its whole `/metrics` page and Prometheus cannot scrape it, while
> `MultiClusterObservability` still reports `Ready=True`.
>
> Tracked as [OCPBUGS-111077](https://redhat.atlassian.net/browse/OCPBUGS-111077).
> Deliberately **not** worked around here — `spec.advanced.store.replicas: 1`
> would sidestep it, but carrying that in git would hide a defect affecting every
> default ACM observability install. Check the tracker before changing this: if it
> is fixed upstream, the fix is an operator upgrade rather than a manifest change.

## Perses dashboards, via `capabilities` (Tech Preview)

```yaml
spec:
  capabilities:
    platform:
      metrics:
        default: {enabled: true}   # collect and forward from managed clusters
        ui:      {enabled: true}   # fleet-wide Perses dashboards, through COO
```

These drive the `multicluster-observability-addon`, which is how ACM delivers
fleet-wide Perses dashboards. **Treat the shape as unstable** across ACM releases
— the ACM channel is pinned precisely so an upgrade that changes them is a
deliberate step.

### It depends on the Cluster Observability Operator

`metrics.ui` needs COO on the hub, installed by the separate
[cluster-observability](../cluster-observability) component. The CRD says so
directly, and the addon's own config confirms the wiring:

```
platformMetricsUI=uiplugins.v1alpha1.observability.openshift.io
```

That is COO's API. Two Applications, so ordering is by retry — and the failure
mode is quiet: with COO absent the capability stays `true` and nothing renders.

> This is a **different mechanism** from the `UIPlugin` in
> [cluster-observability](../cluster-observability). That plugin serves the
> console's own dashboards; these capabilities drive the ACM addon's fleet-wide
> Perses instance. Both need COO, and they are not alternatives.

### Declaring a value another manager already set is safe

`spec.capabilities` was set by hand before it was committed, so `kubectl-edit`
owned it. Declaring the **same** value does not conflict — server-side apply
makes a second manager a *co-owner* when values match, and only conflicts when
they differ. Verified with a dry-run as `argocd-controller` before committing.

That is the opposite of the [image registry](../image-registry) Config, where the
values genuinely differed and `ServerSideApply` had to be disabled.

### What is deliberately not declared

`spec.capabilities.platform.analytics` — both right-sizing recommendation fields
are `true` on this cluster, but they belong to `mco-operator`:

| field | manager | when |
|---|---|---|
| `analytics.*RightSizingRecommendation` | `mco-operator` | 2026-08-13T23:14:02Z (install) |
| `metrics.default`, `metrics.ui` | `kubectl-edit` | 2026-08-17T17:58:35Z |

They are **operator defaults**, not a decision anyone made. Restating them would
pin a value the operator chose and silently override a future ACM release that
changed it — the same argument `clusters/hub/config.yaml` makes about CRD
defaults generally.

Their being `true` is also not evidence the feature is active: the addon reports
`platformNamespaceRightSizing=disabled` and
`platformVirtualizationRightSizing=disabled`, and the
`grafana-dashboard-acm-right-sizing-*` ConfigMaps predate the fields by three
days. Tracked in `homelab-2026-4pq.36`.

## The setup Job is deliberately not adopted

The [redhat-cop catalog](https://github.com/redhat-cop/gitops-catalog/tree/main/advanced-cluster-management)
ships `instance/observability/02-install-observability.yaml`: a `batch/v1` Job
running `ose-cli:latest`, which polls in a bash `while` loop for the OBC-generated
Secret and pipes interpolated YAML into `oc create -f -`.

Objections, in order:

1. **Not declarative.** It runs once. If the OBC is recreated and credentials
   rotate, nothing re-runs and the drift is invisible. Everything else in this
   repo reconciles continuously.
2. Jobs are immutable, so re-running needs deletion or ArgoCD hook plumbing.
3. It creates Secrets imperatively, so ArgoCD never manages or diffs them.
4. **RBAC far too broad** — a ClusterRole granting secrets `get/list/create/patch`
   at *cluster* scope to a helper ServiceAccount is effectively read-any-secret.
5. `ose-cli:latest` is a floating tag.

The replacement uses machinery already working here: an `ObjectBucketClaim`
provisions the bucket, and an `ExternalSecret` composes `thanos.yaml` from the
credentials the OBC generates. Continuous, ArgoCD-visible, no Job, and the RBAC
is a namespaced Role limited by `resourceNames` to one Secret.

## Why `bucketName` is pinned

The OBC publishes its bucket name in the generated **ConfigMap**, never in the
generated Secret. ESO's kubernetes provider reads Secrets only — its provider
schema is `auth`/`authRef`/`remoteNamespace`/`server`, with no resource selector.
A generated name would therefore be unreadable by the ExternalSecret that builds
`thanos.yaml`.

Pinning it makes the name a constant that both git and the ExternalSecret rely
on. Verified with a throwaway OBC on 2026-08-13: a pinned `bucketName` on this
StorageClass reaches `Bound` and reports `BUCKET_NAME` unchanged.

## RGW rather than NooBaa

Both StorageClasses exist on this cluster. The OBC API is identical either way —
the StorageClass only decides which provisioner services the claim — so this is
purely about what sits in the data path. RGW keeps the NooBaa core and endpoint
pods out of it.

> The bucket sits on the **same Ceph cluster** as the PVCs holding the metrics it
> backs. One failure domain, not two. Worth stating rather than implying
> resilience that is not there.

## `insecure` does not mean what it looks like

The single most miscopyable field here. In Thanos:

- `insecure: true` → **speak plain HTTP instead of HTTPS**
- `http_config.insecure_skip_verify: true` → skip certificate checks (and see
  below — the *nested* spelling of this is a trap)

They are different settings. The catalog sets `insecure: true`, so the catalog
talks **plaintext** to its S3 endpoint.

This cluster does better. Checked from inside the cluster on 2026-08-13, the RGW
service does serve TLS on `:443`:

```
subject=CN=rook-ceph-rgw-ocs-storagecluster-cephobjectstore.openshift-storage.svc
issuer=CN=openshift-service-serving-signer@1785106755
```

So `insecure: false` here and traffic is encrypted. Verification is skipped only
because that issuer is the service-serving CA, published as a ConfigMap, and ESO
cannot read ConfigMaps to turn it into the Secret a `ca_file` would need.

### The skip-verify field is the flat one

Thanos 0.41 accepts both spellings, but the S3 provider's transport only honours
the flat one:

| | |
|---|---|
| `http_config.insecure_skip_verify` | **honoured** |
| `http_config.tls_config.insecure_skip_verify` | parsed, then ignored |

The nested form produces no parse error and no warning — it simply does nothing,
and every component then fails with `x509: certificate signed by unknown
authority` while the config on screen looks right.

This was shipped wrong in #28. `thanos-store` crashlooped; `compact` hit the
identical error but only logged retries, so the store shards were the visible
symptom rather than the cause. If you see that x509 error, check this field
before suspecting the bucket, the credentials or the OBC — all three were
healthy the whole time.

Confirmed by running `thanos tools bucket ls` inside a running pod against both
forms: flat succeeds, nested fails.

**To verify properly later:** put the service CA in a Secret, point
`storageConfig.metricObjectStorage.tlsSecretName` / `tlsSecretMountPath` at it,
set `http_config.tls_config.ca_file` to the mounted path, and drop
`insecure_skip_verify`.

## No pull secret

The catalog's Job also copies the cluster pull secret into
`multiclusterhub-operator-pull-secret`. Not needed here: `MultiClusterHub` on
this cluster runs with `imagePullSecret` unset, there is no pull secret in
`open-cluster-management`, and all 23 components deployed. The cluster-wide pull
secret already covers image pulls.

## Verifying

Check the chain in order — each link explains the next one's failure:

```bash
oc get obc -n open-cluster-management-observability
```

```bash
oc get secretstore,externalsecret -n open-cluster-management-observability
```

A `SecretStore` stuck not-Ready is usually RBAC: ESO validates a
kubernetes-provider store with a `SelfSubjectRulesReview`, and the failure
message does not mention RBAC.

```bash
oc get secret thanos-object-storage -n open-cluster-management-observability \
  -o jsonpath='{.data.thanos\.yaml}' | base64 -d
```

```bash
oc get mco observability
```

Then confirm the PVCs match the sizes above rather than the CRD defaults:

```bash
oc get pvc -n open-cluster-management-observability
```
