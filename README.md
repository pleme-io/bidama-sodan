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
