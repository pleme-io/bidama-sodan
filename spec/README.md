# model-socket contract

The single interface every program uses to reach a model. Wire major `1`, revision `1.2` (2026-12-16).

| File | What |
|---|---|
| `model-socket.schema.yaml` | JSON Schema 2020-12: request, response, ext, refusal, ledger row, provider route, model presence, feature gate, presence config |
| `vectors/request.json` | request validation (MSS-1) |
| `vectors/provider.json` | the provider-difference table as cases: each adapter maps the same socket fields to its provider and back |
| `vectors/presence.json` | passive presence probes: config, env and files in, presence out |
| `vectors/gate.json` | feature gates over a presence value |
| `vectors/roundtrip.json` | decode then encode keeps every key: a missing list and an empty list stay apart |
| `CONTRACT.b3` | BLAKE3 of every file above; each generated library records it |

Implementations generate their types from the schema and run every vector. A generated library that drifts from the schema, or a hash that differs from `CONTRACT.b3`, fails its freshness gate.

## Provider differences

Callers speak only this contract. Each provider has one adapter; every difference stays inside it.

| Feature | bedrock adapter | anthropic adapter | Contract field |
|---|---|---|---|
| model | route row model id | route row model id | `route.grades`, `route.pin` |
| reasoning depth | not applied; `provenance.depth_applied: ignored` | adaptive thinking always; `output_config.effort` from depth, `medium` when unset | `ext.provider.depth` |
| typed output | the socket validates the answer against the schema (MSS-11) | `output_config.format` `json_schema`, then the socket validates | `output.format`, `output.schema` |
| caching | none applied | `cache_control` on the last system block | `cache_key`, message order |
| refusal | `stopReason` `guardrail_intervened` or `content_filtered` | `stop_reason: refusal` with `stop_details.category` | `outcome: refused`, `refusal.kind: safety`, `refusal.provider_category` |
| fallback | the next grade in `route.grades` | `fallbacks: "default"` when `ext.provider.fallback` is `provider_default` | `route.grades`, `ext.provider.fallback`, `provenance.fallback_from` |
| output length | `inferenceConfig.maxTokens` | `max_tokens` | `budget.max_output_tokens` |
| errors | 429 and 5xx are `blind` | 429, 5xx and 529 are `blind`; 401 is `blind`; 400 is `refused/bad_request` | `outcome` |
| credentials | settled by the adapter's host | a key file mounted into the socket process | never in the contract |

## Gate semantics

`gate(feature, presence)` returns `open` or `closed`:

1. presence `enabled: false`: `whenOff` (default `closed`).
2. a host in `closeWhen` that is `declared` or `reachable`: `closed`.
3. `needs: none`: `open`.
4. A requirement is a host name, a grade or a model id. A host satisfies it when its name, grades or models contain it and its state meets `trust` (default `reachable`; `declared` accepts `declared` or `reachable`). `over-budget` never satisfies. `needs: any` is satisfied by any host except `claude-code-session`.
5. `match: all` (default) needs every requirement; `match: any` needs one.
6. Not satisfied, and a host that could have satisfied it is `blind`: `whenBlind` (default `closed`). Otherwise `closed`.

## Lists

A list field that is missing and the same field as `[]` are different values. `grades` missing means not graded yet; `grades: []` means graded and none passed. Implementations keep them apart through decode and encode (`vectors/roundtrip.json`).

## Presence semantics

Passive probes read env and file metadata only. A key file is checked for existence and readability; its bytes are never read. `ANTHROPIC_API_KEY` in the environment is never a presence source. `claude.models` defaults to `["claude-opus-5-5"]`; `claude.via` defaults to `socket`. Active probes (off by default) make no inference call: the socket's health and routes reply, and the provider's model-list or model-retrieve call.

## Direct calls

`via: direct` and a route row with `test_only: true` exist only for adapter conformance tests. The contract gate fails any other code that imports a provider SDK, names a provider endpoint, or sets `via: direct`.
