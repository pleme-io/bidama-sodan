@moduledoc """
sodan (相談, consultation) — one call to one model.

The package is pure: the wire never appears. A caller injects the transport,
a function from a `sodan::request` to a `sodan::response`, so tests and the
Bedrock client alike decide what reaching the model means. What sodan owns
is the shape of one consultation: the messages, the usage the model reports,
the price that usage costs, and the refusal a transport returns as data.

    cost(usage(1_000_000, 0, 0), first(listed)) #=> 1_000_000
"""

use("retsu", %i[first is_empty size])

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

ROLES = %i[system user assistant]

@doc """
listed: the price rows known today, per million tokens, in micro-dollars. Rows,
not law: a price changes and the row changes with it.

    first(listed).model #=> "amazon.ergo-1.0"
"""
def listed()
  [
    price_row("amazon.ergo-1.0", 1_000_000, 3_000_000, 30000),
    price_row("anthropic.claude-opus-5-5", 10_000_000, 40_000_000, 100_000)
  ]
end

@doc """
table_problems: every reason `price_table` would refuse these rows, as data:
a row that is not a `sodan::price_row`, or two rows naming one model. A sound
table answers [].

    table_problems(listed) #=> []
"""
def table_problems(rows)
  not_rows = filter((r) -> not price_row?(r), rows)
  seen = []
  dupes = []
  map(
    fn(r)
      if price_row?(r)
        if member?(r.model, seen)
          set!(dupes, append(dupes, [r.model]))
        else
          set!(seen, append(seen, [r.model]))
        end
      end
    end,
    rows
  )
  append(
    map(
      (r) -> [:not_a_row, "a table row is a sodan::price_row: #{to_s(r)}"],
      not_rows
    ),
    map((m) -> [:duplicate, "two rows name the model #{to_s(m)}"], dupes)
  )
end

@doc """
price_table: rows as a table, checked: a table whose problems are not empty
raises one error at this boundary naming every one of them.

    size(price_table(listed)) #=> 2
"""
def price_table(rows)
  found = table_problems(rows)
  if is_empty(found)
    rows
  else
    raise(
      :bad_table,
      join(map((p) -> "#{to_s(first(p))}: #{to_s(second(p))}", found), "; ")
    )
  end
end

@doc """
cost: what a usage costs at one price row, in micro-dollars: each token kind
times its per-million rate, floored per kind. A usage of exactly one million
input tokens costs exactly the input row.

    cost(usage(1_000_000, 0, 0), first(listed)) #=> 1_000_000
"""
def cost(u, row)
  if not usage?(u)
    raise(:bad_usage, "cost: a sodan::usage, got #{to_s(u)}")
  elsif not price_row?(row)
    raise(:bad_row, "cost: a sodan::price_row, got #{to_s(row)}")
  end
  floor(u.input_tokens * row.input_micros / 1_000_000) +
    floor(u.output_tokens * row.output_micros / 1_000_000) +
    floor(u.cache_read_tokens * row.cache_read_micros / 1_000_000)
end

@doc """
message_problems: every reason `call` would refuse these messages, as data:
none at all, or a pair that is not [role, text], or a role sodan does not speak.

    message_problems([[:user, "hello"]]) #=> []
"""
def message_problems(messages)
  if is_empty(messages)
    [[:no_message, "a consultation carries at least one message"]]
  else
    retsu::flat_map(
      messages,
      fn(m)
        if not list?(m) or size(m) != 2
          [[:not_a_pair, "a message is [role, text]: #{to_s(m)}"]]
        elsif not member?(first(m), ROLES)
          [
            [
              :bad_role,
              "a role is one of system, user, assistant: #{to_s(first(m))}"
            ]
          ]
        else
          []
        end
      end
    )
  end
end

@doc """
call: one consultation with one model through an injected transport. The
transport takes a `sodan::request` and answers a `sodan::response`; anything
else raises :bad_transport. `cost_micros` is nil unless opts carry :price, a
`sodan::price_row`.

    r = call((_req) -> response("hi", 1, 1, 0, 1), "m", [[:user, "hi"]])
    r.text #=> "hi"
"""
def call(transport, model, messages, opts?)
  found = message_problems(messages)
  if not is_empty(found)
    raise(
      :bad_option,
      join(map((p) -> "#{to_s(first(p))}: #{to_s(second(p))}", found), "; ")
    )
  end
  r = transport(request(model, messages, opts or {}))
  if not response?(r)
    raise(
      :bad_transport,
      "a transport answers a sodan::response, got #{to_s(r)}"
    )
  end
  u = usage(r.input_tokens, r.output_tokens, r.cache_read_tokens)
  price = if opts.nil?
    nil
  else
    opts[:price]
  end
  result(
    r.text,
    model,
    u,
    if price.nil?
      nil
    else
      cost(u, price)
    end,
    r.latency_ms
  )
end

test "an empty price table and a zero usage cost nothing"
  assert table_problems([]) == []
  assert cost(usage(0, 0, 0), first(listed)) == 0
end

test "one million tokens of each kind costs exactly its row"
  map(
    fn(row)
      assert cost(usage(1_000_000, 0, 0), row) == row.input_micros
      assert cost(usage(0, 1_000_000, 0), row) == row.output_micros
      assert cost(usage(0, 0, 1_000_000), row) == row.cache_read_micros
    end,
    listed
  )
end

test "ergo prices check by hand: two million in and one million out is five dollars"
  assert cost(usage(2_000_000, 1_000_000, 0), first(listed)) == 5_000_000
  assert cost(usage(0, 0, 10_000_000), first(listed)) == 300_000
end

test "a bad table, a bad message and a bad transport are each refused by name"
  assert not is_empty(table_problems([1, 2]))
  assert not is_empty(
    table_problems([first(listed), price_row("amazon.ergo-1.0", 1, 1, 1)])
  )
  assert not is_empty(message_problems([]))
  assert not is_empty(message_problems([[:wizard, "hi"]]))
  assert not is_empty(message_problems([[:user]]))
  assert (price_table([first(listed), first(listed)]) rescue :caught) == :caught
  assert (call((r) -> r, "m", [[:user, "hi"]]) rescue :caught) == :caught
end

test "a full consultation through an injected transport carries every field"
  row = first(listed)
  r = call(
    (_req) -> response("pong", 1_000_000, 500_000, 250_000, 812),
    "amazon.ergo-1.0",
    [[:system, "be brief"], [:user, "ping"]],
    {price: row}
  )
  assert r.text == "pong"
  assert r.model == "amazon.ergo-1.0"
  assert r.usage == usage(1_000_000, 500_000, 250_000)
  assert r.cost_micros ==
    1_000_000 +
      floor(500_000 * 3_000_000 / 1_000_000) +
      floor(250_000 * 30000 / 1_000_000)
  assert r.latency_ms == 812
  bare = call((_req) -> response("pong", 1, 1, 0, 1), "m", [[:user, "hi"]])
  assert bare.cost_micros.nil?
end
