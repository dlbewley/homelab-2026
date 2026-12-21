# rhokp

Red Hat Offline Knowledge Portal (RHOKP): a local, searchable copy of Red Hat
product documentation, solutions and articles, served at
<https://docs.apps.hub.lab.bewley.net>.

## Pieces

| What | Namespace | Why |
|---|---|---|
| `Namespace/rhokp` | — | Holds nothing else |
| `ExternalSecret/access-key` | `rhokp` | The RHOKP access key, from 1Password |
| `ImageStream/rhokp` | `rhokp` | Follows the upstream `latest` tag and moves the Deployment to each new build |
| `CronJob/image-import` (+ ServiceAccount, Role, RoleBinding) | `rhokp` | Re-checks that tag once a day, 10:00 UTC |
| `Deployment/rhokp` | `rhokp` | The portal, `registry.redhat.io/offline-knowledge-portal/rhokp-rhel9`, by digest |
| `Service/rhokp` | `rhokp` | Port 8080 |
| `Route/rhokp` (hub overlay) | `rhokp` | `docs.apps.<cluster domain>`, edge TLS with the router's wildcard |

## MCP endpoint

The image also runs an MCP server (`mimcp`, one `search` tool over the
documentation, errata and CVEs), reachable through the same Route at
<https://docs.apps.hub.lab.bewley.net/mcp> (streamable HTTP, POST). It has no
authentication of its own, like the portal itself.

### Stale documentation links

The links in the search results are dead ends for OpenShift 4.20 and later.
Red Hat moved those docs from books to one page per topic, but the
`online_source_url` the `search` tool returns still has the old book form
(`/html-single/<book>/index#<anchor>`). It redirects to the version's landing
page with a 200, so it looks fine to a status check but loses the topic. Links
for 4.19 and earlier still work.

The workaround is in the client, not in this deployment: tell the agent to
find the current page before it hands out a link. For Claude Code, add this to
`~/.claude/CLAUDE.md` (all projects) or to a project's `CLAUDE.md`:

````markdown
# OpenShift documentation links

Red Hat moved the OpenShift Container Platform docs for 4.20 and later (including 5.0) from books to one page per topic. Old book URLs (`.../<version>/html/...` and `.../<version>/html-single/<book>/index#<anchor>`) now redirect to the version's landing page and lose the topic. Docs search tools, such as the `rhokp` MCP server, may still return the old URLs.

Before giving me a docs.redhat.com link for OpenShift 4.20 or later:

1. Do not pass on a `/html/` or `/html-single/` URL, and do not guess the new page name from the old anchor.
2. Look up the section title on the version's landing page, which links to every topic. In a `rhokp` result, the title is the last part of `headings`, without its section number. Set the version and title:

   ```bash
   v=5.0 t='canary rollout'
   curl -sL --compressed "https://docs.redhat.com/en/documentation/openshift_container_platform/$v" | tr '\n' ' ' | perl -ne 'while (m{<a[^>]*href="(/en/documentation/[^"]+)"[^>]*>(.*?)</a>}g) { ($u,$t)=($1,$2); $t=~s/<[^>]+>//g; $t=~s/\s+/ /g; print "$t => https://docs.redhat.com$u\n" }' | grep -iF -- "$t" | sort -u
   ```

   If nothing matches, run it again in case the fetch failed, then try fewer words: titles can change between versions.
3. Check the link. A 200 is not enough, because old URLs also end in a 200 on the landing page. The final URL must be the one you asked for, and the page title must name the topic:

   ```bash
   curl -sL --compressed -w '\n%{http_code} %{url_effective}\n' '<url>' | grep -oE '<title[^>]*>[^<]*|^[0-9]{3} http.*'
   ```

4. If you cannot find or check the topic page, say so instead of giving me an unchecked deep link.

Book URLs for 4.19 and earlier still worked as of 2026-12-21. If one redirects to a landing page, use the steps above.
````

## Manual step: the access key

Generate a key at <https://access.redhat.com/offline/access> and store it in
1Password, vault `eso`, item `RHOKP`, field `credential`. Until it exists the
ExternalSecret reports `SecretSyncedError` and the pod waits in
`CreateContainerConfigError`.

## Updating the content

The documentation ships inside the image, so new content means a new image.
Red Hat publishes one about weekly, and the cluster follows it on its own:

1. `CronJob/image-import` runs `oc import-image rhokp:latest` once a day at
   10:00 UTC, which has `ImageStream/rhokp` re-check the upstream `latest`
   tag. Only the manifest is read. (The ImageStream's own scheduled import is
   off: its interval is cluster-wide, 15 minutes, and not settable per stream.)
2. When the digest changes, the `image.openshift.io/triggers` annotation on the
   Deployment has the cluster write the new digest into it.
3. The Deployment rolls. The old pod keeps serving until the new one is Ready,
   so there is no downtime, but the new pod first pulls about 10 GB (almost 14
   minutes, measured). The outage that long only happens when the pod moves to
   a node that does not have the current image.

So the digest in `base/deployment.yaml` is only the value the Deployment is
created with. ArgoCD ignores that one field and leaves it alone on sync
(`ignoreDifferences` and `RespectIgnoreDifferences` for this component in
`clusters/hub/config.yaml`); there is no need to bump it.

```bash
# What is running, and what the ImageStream last imported and when
oc get deploy rhokp -n rhokp -o jsonpath='{..containers[0].image}{"\n"}'
oc get imagestreamtag rhokp:latest -n rhokp \
  -o jsonpath='{.image.dockerImageReference} {.image.metadata.creationTimestamp}{"\n"}'

# Check upstream now instead of waiting for the next daily run
oc import-image rhokp:latest -n rhokp
```

To stop following upstream, set `suspend: true` on the CronJob in
`base/cronjob-import.yaml`; the Deployment then stays on whatever digest it
has. The CronJob pulls `oc` from the cluster's own `openshift/cli` ImageStream,
so it needs the internal image registry to be enabled.

To pin a particular build (a bad upstream release, say), remove the
`image.openshift.io/triggers` annotation from `base/deployment.yaml`, merge,
then set the digest by hand with `oc set image deployment/rhokp -n rhokp
rhokp=registry.redhat.io/offline-knowledge-portal/rhokp-rhel9@sha256:...`.
While the annotation is present the cluster puts the image back to `latest`,
so `oc rollout undo` does not stick.

## Verify

```bash
oc get externalsecret,imagestream,cronjob,pod,route -n rhokp
curl -sI https://docs.apps.hub.lab.bewley.net | head -1
```
