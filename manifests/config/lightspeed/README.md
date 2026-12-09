# lightspeed

OpenShift Lightspeed's configuration: the `OLSConfig` that turns the installed
operator into an assistant in the web console, and the credentials for the LLM
providers it can call.

Config-only, and `overlays/<cluster>` only. Which providers a cluster can
reach, and with whose keys, cannot be made cluster-agnostic. The operator is
[`manifests/olm/lightspeed`](../../olm/lightspeed).

## Providers

Every provider is configured at once. One is the default, and that is the one
the console assistant uses.

| Provider | Type | Where | Model | Default |
|---|---|---|---|---|
| `anthropic` | `anthropic` | Anthropic's API, in the cloud | `claude-haiku-5-5` | **yes** |
| `lmstudio` | `openai` | LM Studio on the Mac `blackout`, plain HTTP on 1234 | `zai-org/glm-4.7-flash`, 202,752-token context | no |

### Switching

Two fields in [`overlays/hub/olsconfig.yaml`](overlays/hub/olsconfig.yaml),
changed together:

```yaml
  ols:
    defaultProvider: lmstudio
    defaultModel: zai-org/glm-4.7-flash
```

The CRD rejects a default that does not name a configured provider and one of
that provider's models, so a mismatch fails at sync.

### Adding one

1. An `ExternalSecret` beside the others, producing a Secret in
   `openshift-lightspeed` with the data key `apitoken`.
2. An entry under `spec.llm.providers` naming that Secret.
3. Both in `kustomization.yaml`.

| Kind of provider | `type` | `url` |
|---|---|---|
| Anthropic | `anthropic` | not needed |
| OpenAI | `openai` | not needed |
| Anything OpenAI-compatible: LM Studio, Ollama, llama.cpp, vLLM, this cluster's Models-as-a-Service gateway | `openai` | required, `http://` or `https://` |
| Azure OpenAI, Bedrock, Vertex, watsonx | `azure_openai`, `bedrock`, `google_vertex`, `google_vertex_anthropic`, `watsonx` | each has extra required fields; see the CRD |

Keep provider names to lowercase words. The operator passes each credential to
the service as an environment variable named after the provider.

A provider on HTTPS with a certificate from `homelab-ca` additionally needs
`spec.ols.additionalCAConfigMapRef`.

## Credentials

| Secret | 1Password reference | Shared with |
|---|---|---|
| `llm-anthropic` | `op://eso/Anthropic/rhoai` | Models-as-a-Service |
| `llm-lmstudio` | `op://eso/LM Studio/tokens/blackout` | Models-as-a-Service |

Both items already exist for [`maas-models`](../maas-models/README.md), which
explains the `eso` vault and how the store resolves a key.

**The Anthropic key is not behind the MaaS token budget here.** Lightspeed
calls Anthropic directly. The spending cap is the cluster token quota in the
`OLSConfig`: 1,000,000 tokens a day across every user and provider, at most
about 50 cents a day on Haiku 5.5.

## Choices made here

- **Transcript and feedback collection are off.** Lightspeed collects both for
  Red Hat by default. Delete `userDataCollection` to opt back in.
- **LM Studio is reached over plain HTTP**, so its token crosses the LAN in
  clear text. LM Studio offers nothing else. That is also why the same model
  is unreachable through MaaS: RHOAI's gateway insists on TLS.
- **`contextWindowSize: 202752` on the local model**, matching what LM Studio
  loads it with, which is that model's maximum. The two must change together.
  Lightspeed keeps half the window for tool results and about 4,100 tokens for
  the reply, and its tool definitions, about 13,600 tokens, must fit in the
  rest. That takes roughly 38,000 tokens before any conversation history. Both
  smaller sizes tried on 2026-12-09 failed: 8,192 with LM Studio's
  `exceed_context_size_error`, 32,000 with Lightspeed's own
  `413 Prompt is too long`.

## Verifying

Accepted by a server-side dry run against the hub's CRD (lightspeed-operator
v2.0.1) on 2026-11-30. Repeat it after an operator upgrade:

```bash
oc apply --dry-run=server -k manifests/config/lightspeed/overlays/hub
```

```bash
oc get externalsecret -n openshift-lightspeed
```

Both should be `SecretSynced`. Then the object's own conditions, and the pods:

```bash
oc get olsconfig cluster -o jsonpath='{range .status.conditions[*]}{.type}={.status} {.message}{"\n"}{end}'
```

```bash
oc get pods -n openshift-lightspeed
```

The assistant appears as a button in the bottom corner of the console once the
console plugin has rolled out.

`anthropic` has been exercised from this cluster: on 2026-12-01, as the
default, it answered console questions with every call to `api.anthropic.com`
returning 200, and the token quota counted down as expected. `lmstudio` has
not been exercised yet; make it the default and ask something to test it.

The service log shows which provider answered and what it cost in tokens:

```bash
oc logs -n openshift-lightspeed deploy/lightspeed-app-server | grep -E 'HTTP Request: POST|Consuming'
```

Until the first question is asked, the quota scheduler logs
`relation "quota_limits" does not exist` every five minutes. The first
question sets up the limiter.
