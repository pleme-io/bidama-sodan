@moduledoc """
sodan (相談, consultation) — one call to one model.

The package is pure: the wire never appears. A caller injects the transport,
a function from a `sodan::request` to a `sodan::response`, so tests and the
Bedrock client alike decide what reaching the model means. What sodan owns
is the shape of one consultation: the messages, the usage the model reports,
the price that usage costs, and the refusal a transport returns as data.

    cost(usage(1_000_000, 0, 0), first(listed)) #=> 1_000_000
"""

use("kyohi", [:or_raise])
use("retsu", %i[first is_empty size])

use(
  "sodan/core",
  %i[price_row price_row? request response response? result usage usage?]
)

use("tesuto", [:raises?])

@doc """
ROLES is the roles a message may carry, in the order a consultation reads
them.

    ROLES #=> %i[system user assistant]
"""
ROLES = %i[system user assistant]

@doc """
listed: the price rows known today, per million tokens, in micro-dollars. Rows,
not law: a price changes and the row changes with it. Bedrock's cross-region
profiles report the model id with its `global.` or `us.` prefix, so each model
carries a row under every id a response can name — one price, spelled the ways
the wire spells it. `claude-opus-5-5` is the first-party Anthropic API row,
apart from the Bedrock-hosted rows.

    size(listed) #=> 5
"""
def listed()
  [
    price_row("amazon.ergo-1.0", 1_000_000, 3_000_000, 30000, 1_250_000),
    price_row("global.amazon.ergo-1.0", 1_000_000, 3_000_000, 30000, 1_250_000),
    price_row(
      "anthropic.claude-opus-5-5",
      10_000_000,
      40_000_000,
      100_000,
      nil
    ),
    price_row(
      "global.anthropic.claude-opus-5-5",
      10_000_000,
      40_000_000,
      100_000,
      nil
    ),
    price_row("claude-opus-5-5", 4_000_000, 20_000_000, 200_000, nil)
  ]
end

@doc """
row_for: the price row a model's usage costs, from a checked table. An unknown
model raises :unknown_model naming what the table does carry — it never answers
nil, because a caller that swallows a nil prices every consultation at zero
(the round-1 receipt: `global.amazon.ergo-1.0` looked up in a table keyed
`amazon.ergo-1.0`, `or 0`, cost read 0 for twelve real calls).

    row_for(price_table(listed), "global.amazon.ergo-1.0").input_micros #=> 1_000_000
"""
def row_for(table, model)
  found = retsu::find_first((r) -> r.model == model, table)
  if found.nil?
    raise(
      :unknown_model,
      "row_for: no price row names #{to_s(model)}: the table carries #{join(map((r) -> r.model, table), ", ")}"
    )
  end
  found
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
raises one error at this boundary naming every one of them, through
kyohi::or_raise — the one word that owns raise-at-the-boundary.

    size(price_table(listed)) #=> 5
"""
def price_table(rows)
  or_raise(rows, table_problems(rows), :bad_table)
end

@doc """
cost: what a usage costs at one price row, in micro-dollars: every token kind
times its per-million rate, summed first and floored once, so sub-micro
precision survives across kinds instead of dying per term. A usage of exactly
one million input tokens costs exactly the input row. The round-1 pilot's real
totals (1,355 in / 11,223 out at ergo's $1/$3 per M) price at 35,024
micro-dollars — the number the pilot's swallowed nil reported as 0.

    cost(usage(1_000_000, 0, 0), first(listed)) #=> 1_000_000
    cost(usage(1355, 11223, 0), row_for(price_table(listed), "global.amazon.ergo-1.0")) #=> 35024
"""
def cost(u, row)
  if not usage?(u)
    raise(:bad_usage, "cost: a sodan::usage, got #{to_s(u)}")
  elsif not price_row?(row)
    raise(:bad_row, "cost: a sodan::price_row, got #{to_s(row)}")
  end
  floor(
    (
      u.input_tokens * row.input_micros +
      u.output_tokens * row.output_micros +
      u.cache_read_tokens * row.cache_read_micros
    ) / 1_000_000
  )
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
    table_problems([first(listed), price_row("amazon.ergo-1.0", 1, 1, 1, nil)])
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
  assert r.cost_micros == cost(usage(1_000_000, 500_000, 250_000), row)
  assert r.latency_ms == 812
  bare = call((_req) -> response("pong", 1, 1, 0, 1), "m", [[:user, "hi"]])
  assert bare.cost_micros.nil?
end

test "round-1 receipt: the global-prefixed id prices, and an unknown model raises, never nil"
  row = row_for(price_table(listed), "global.amazon.ergo-1.0")
  assert row.input_micros == 1_000_000
  assert cost(usage(1355, 11223, 0), row) == 35024
  assert (row_for(price_table(listed), "ergo") rescue :caught) == :caught
end

test "ROLES names each role message_problems accepts, and no other"
  assert ROLES == %i[system user assistant]
  map((role) -> assert message_problems([[role, "hi"]]) == [], ROLES)
  assert first(first(message_problems([[:tool, "hi"]]))) == :bad_role
end

test "each refusal raises its own tag"
  table = price_table(listed)
  assert raises?(:unknown_model, () -> row_for(table, "ergo"))
  assert raises?(:unknown_model, () -> row_for([], "amazon.ergo-1.0"))
  assert raises?(:bad_usage, () -> cost({input_tokens: 1}, first(listed)))
  assert raises?(:bad_row, () -> cost(usage(1, 0, 0), {model: "m"}))
  assert raises?(:bad_option, () -> call((r) -> r, "m", []))
  assert raises?(:bad_option, () -> call((r) -> r, "m", [[:wizard, "hi"]]))
  assert raises?(:bad_transport, () -> call((r) -> r, "m", [[:user, "hi"]]))
end
