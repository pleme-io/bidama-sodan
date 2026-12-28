@moduledoc """
sodan::core — the shapes one consultation is made of, shared by the root
vocabulary and the transports. Records only: a level both can `use`, so the
package's root and its transports never import each other.

    response("hi", 1, 1, 0, 1).text #=> "hi"
"""

@doc """
request is what a transport receives: the model id, the messages as
[role, text] pairs and the options the caller passed.

    request("m", [[:user, "hi"]], {}).model #=> "m"
"""
record request(model, messages, opts)

@doc """
response is what a transport answers: the text, the tokens the model reports
by kind and the latency in milliseconds (nil when the wire did not time it).

    response("pong", 3, 2, 0, 812).output_tokens #=> 2
"""
record response(
  text,
  input_tokens,
  output_tokens,
  cache_read_tokens,
  latency_ms
)

@doc """
usage is the tokens one consultation spent, by kind: the input a price row
prices.

    usage(1355, 11223, 0).input_tokens #=> 1355
"""
record usage(input_tokens, output_tokens, cache_read_tokens)

@doc """
price_row is one model's price per million tokens of each kind, in
micro-dollars. `cache_write_micros` is nil when the provider writes its cache at
the input price, or when nobody has looked it up.

    price_row("amazon.ergo-1.0", 1_000_000, 3_000_000, 30000, 1_250_000).output_micros #=> 3_000_000
"""
record price_row(
  model,
  input_micros,
  output_micros,
  cache_read_micros,
  cache_write_micros
)

@doc """
result is one consultation as the caller reads it: the text, the model, the
usage, its cost in micro-dollars (nil when no price was given) and the
latency.

    result("hi", "m", usage(1, 1, 0), nil, 5).cost_micros #=> nil
"""
record result(text, model, usage, cost_micros, latency_ms)

@doc """
refusal is a transport's answer as data when the model was not reached: a
reason and the detail that names it.

    refusal(:no_credentials, "no key").reason #=> :no_credentials
"""
record refusal(reason, detail)

test "a request and a response carry every field they are built with"
  q = request("m", [[:system, "be brief"], [:user, "ping"]], {price: nil})
  assert q.model == "m"
  assert q.messages == [[:system, "be brief"], [:user, "ping"]]
  assert q.opts == {price: nil}
  assert request?(q)
  assert not response?(q)
  r = response("", 0, 0, 0, nil)
  assert response?(r)
  assert r.text == ""
  assert r.latency_ms.nil?
end

test "usage, price_row, result and refusal are each told apart by name"
  u = usage(0, 0, 0)
  assert usage?(u)
  assert u.cache_read_tokens == 0
  p = price_row("m", 1, 2, 3, nil)
  assert price_row?(p)
  assert not usage?(p)
  assert p.cache_read_micros == 3
  r = result("t", "m", u, 7, 9)
  assert result?(r)
  assert r.usage == usage(0, 0, 0)
  assert r.cost_micros == 7
  f = refusal("http_403", "")
  assert refusal?(f)
  assert not result?(f)
  assert f.detail == ""
end
