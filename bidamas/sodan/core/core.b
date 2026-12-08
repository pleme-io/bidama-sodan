@moduledoc """
sodan::core — the shapes one consultation is made of, shared by the root
vocabulary and the transports. Records only: a level both can `use`, so the
package's root and its transports never import each other.

    response("hi", 1, 1, 0, 1).text #=> "hi"
"""

record request(model, messages, opts)

record response(
  text,
  input_tokens,
  output_tokens,
  cache_read_tokens,
  latency_ms
)

record usage(input_tokens, output_tokens, cache_read_tokens)

record price_row(model, input_micros, output_micros, cache_read_micros)

record result(text, model, usage, cost_micros, latency_ms)

record refusal(reason, detail)
