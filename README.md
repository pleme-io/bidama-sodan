# bidama-sodan

sodan (相談): consultation — one call to one model: request, response, usage,
cost, latency; provider-neutral, Bedrock-first. The package is pure: the wire
never appears, a caller injects the transport.

## Use

In a project's Bluefile:

```
source("bidama-sodan", "github:pleme-io/bidama-sodan", "bidamas")
```

Then run `blue lock .` and load it from a `.b` file:

```
use("sodan", %i[call cost listed usage])
```

## The words

- `sodan::call(transport, model, messages, opts?)` — one consultation through
  an injected `(request) -> response` transport; `cost_micros` when opts carry
  `price:`, a `sodan::price_row`.
- `sodan::usage(input_tokens, output_tokens, cache_read_tokens)` — what the
  model reports.
- `sodan::cost(usage, price_row)` — micro-dollars, floored per token kind.
- `sodan::listed()` — the price rows known today (rows, not law).
- `sodan::table_problems(rows)` / `sodan::message_problems(messages)` — every
  refusal as data; `price_table` / `call` raise one error at the boundary.
- `sodan::socket::call(env, route, ledger, opts?)` — one model-socket call:
  admitted, routed, ledgered; `problems` checks a request (contract 1.2).
- `sodan::socket::bedrock(...)` / `sodan::socket::anthropic(key_file, model,
  row, wire, opts?)` — the two routes; a `test_only` route serves only a call
  with `{conformance: true}`.
- `sodan::anthropic::{body_of, headers_of, answer_of, exchange}` — the
  Messages API adapter; the key is read from a file at the wire and never
  leaves the request headers.
- `sodan::bedrock::{body_of, answer_of, stream_reply, exchange}` — the
  Converse adapter on the same table.
- `sodan::presence::gate(feature, presence)` — `open` or `closed`.
- `sodan::access::open(doors, opts)` — how the programs of one person reach a
  model: an ordered list of doors, the first that opens wins.
- `sodan::conformance::run(doc, key_file)` — the contract vectors as a runner.

## The doors

| `kind` | What opens it | Asks the person |
|---|---|---|
| `key` | a key pair in two files, then the role when one is named | ➖ |
| `sign_in` | a sign-in of `profile` that is still good | ➖ |
| `onepassword` | a key pair named by two `op://` references, then the role | ✅ a fingerprint |
| `sign_in_again` | a new sign-in of `profile`, in the browser | ✅ the browser |

A session minted from a key is kept in `home` (`~/.local/state/sodan/access`,
closed to others) until ten minutes before it ends, and every program of the
person uses it: one fingerprint serves them all. A key read from 1Password is
never written down, so that door needs a `role`.

A door that asks is tried only when `opts` says `"prompt" => true` and
`may_ask?` agrees: inside the hours, with somebody at the machine, not again
too soon, not after a no, and never two programs at once. Otherwise the answer
names the door in `ask`, so the program can say what it waits for. Every ask
is one line in `home`/asked.jsonl. A row with `"enable" => false` is passed over.

## Contract

`spec/` holds the model-socket contract; `spec/README.md` is normative.

| Command | What |
|---|---|
| `sodan-contract [--check]` | writes `spec/CONTRACT.b3`; `--check` exits 1 when stale |
| `sodan-gate [--baseline FILE] ROOT...` | provider SDKs, endpoints or direct `via` outside the adapters |
| `blue test gen/conformance.b` | every vector against both adapters |
