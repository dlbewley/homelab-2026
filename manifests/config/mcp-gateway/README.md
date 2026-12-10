# mcp-gateway

Red Hat Connectivity Link's MCP gateway: one endpoint that aggregates the tools
of every MCP server registered with it.

On the hub: `https://mcp.apps.hub.lab.bewley.net/mcp`

> **No authentication yet.** No `AuthPolicy` targets the Gateway, so anyone who
> can reach that hostname can list and call every registered tool. OVN Recon
> runs in `gateway` auth mode and trusts whatever the gateway lets through.
> Acceptable while the name only resolves on the lab network; decide on auth
> before exposing it any further.

## What this creates

| Object | Where | Purpose |
|---|---|---|
| `Namespace/mcp-gateway` | `base/namespace.yaml` | One `MCPGatewayExtension` is allowed per namespace, so the namespace is the gateway instance |
| `ConfigMap/mcp-gateway-options` | `base/gateway-options.yaml` | Makes the generated Service ClusterIP instead of LoadBalancer |
| `Gateway/mcp-gateway` | `base/gateway.yaml` | Class `openshift-default`, two HTTP listeners on 8080 |
| `MCPGatewayExtension/mcp-gateway` | `base/mcpgatewayextension.yaml` | Has the controller deploy the broker and router and wire them into the Gateway |
| `Route/mcp-gateway` | `overlays/hub/route.yaml` | `mcp.apps.hub.lab.bewley.net`, edge |

The hub overlay also puts the public hostname on the `mcp` listener.

The `openshift-default` GatewayClass is not created here. It is shared and
comes from [maas-gateway](../maas-gateway). The operator and the `Kuadrant` CR
come from [connectivity-link](../connectivity-link).

## What the controllers create (do not add these to git)

The `mcp-gateway-controller` in `kuadrant-system`, in `mcp-gateway`:

- `Deployment/mcp-gateway`, the broker and router
- `HTTPRoute/mcp-gateway-route`, `/mcp` on the `mcp` listener to the broker
- `NetworkPolicy/mcp-gateway` and an `EnvoyFilter` on the Gateway

OVN Recon's operator, in `ovn-recon`, once an extension exists:

- `HTTPRoute/ovn-recon-mcp`, hostname `ovn-recon.mcp.local`, on the `mcps` listener
- `MCPServerRegistration/ovn-recon-mcp`, tool prefix `ovnrecon_`

## The two listeners

| Listener | Hostname | Routes from | Purpose |
|---|---|---|---|
| `mcp` | `mcp.apps.hub.lab.bewley.net` (overlay) | Same namespace | Public. Clients connect here; the extension targets it |
| `mcps` | `*.mcp.local` | All namespaces | Backend. Each registered server's HTTPRoute attaches here under a made-up name that never needs to resolve |

Three things that are easy to get wrong:

**`mcps` must admit other namespaces.** OVN Recon's operator does not check
`allowedRoutes`. A listener that admits only its own namespace refuses the
route and the OvnRecon CR does not say why.

**The name `mcps` matters.** OVN Recon looks for a listener with exactly that
name, else the first wildcard listener that is not the public one.

**`targetRef.namespace` must be set on the extension.** The CRD says it
defaults to the extension's namespace. With RHCL 1.5.1 it does not: without it
the extension stays `Ready=False` with
`invalid: gateway target /mcp-gateway not found`.

## Why plain HTTP behind an edge Route

[maas-gateway](../maas-gateway) uses an HTTPS listener and a reencrypt Route.
This does not, because Red Hat's
[Install the MCP gateway](https://docs.redhat.com/en/documentation/red_hat_connectivity_link/1.5)
guide uses an HTTP listener on 8080 behind an edge Route, and because HTTPS
here would add two problems: a listener with a hostname only accepts TLS that
names it, and the broker would need the listener's CA (`spec.caCertBundleRef`)
for the requests it sends back through the gateway.

The cost: the hop from the router to the gateway pod is unencrypted inside the
cluster network.

## Verifying

```bash
oc get mcpgatewayextensions.mcp.kuadrant.io -n mcp-gateway
oc get mcpserverregistrations.mcp.kuadrant.io -A
oc get ovnrecon ovn-recon -o jsonpath='{.status.mcp}'
```

The extension and each registration should be Ready, and OVN Recon should show
`registered: true`.

End to end, from a machine that trusts homelab-ca:

```bash
U=https://mcp.apps.hub.lab.bewley.net/mcp
H=(-H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream')
sid=$(curl -s -D - -o /dev/null "${H[@]}" -X POST $U -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"curl","version":"0"}}}' \
  | awk 'tolower($1)=="mcp-session-id:"{print $2}' | tr -d '\r')
curl -s "${H[@]}" -H "Mcp-Session-Id: $sid" -X POST $U -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
  | sed 's/^data: //' | jq -r '.result.tools[].name'
```

Verified on hub 2026-12-09: 12 `ovnrecon_` tools plus the gateway's own
`discover_tools` and `select_tools`.

## Known gaps

- No `AuthPolicy`; see the note at the top.
- OVN Recon reports its endpoint as `http://mcp.apps.hub.lab.bewley.net:8080/mcp`,
  built from the listener's protocol and port. It cannot see the Route. The
  address clients use is the `https` one above.
- Registered with zero tools means the broker cannot reach the server: read the
  broker's log (`oc logs -n mcp-gateway deploy/mcp-gateway`). Red Hat's
  Troubleshoot guide also says to restart the broker after changing a
  registration.
