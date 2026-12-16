@moduledoc """
sodan::socket — the blue client of the Model Socket Standard v1: one
module every caller reaches a model through. It builds the native
envelope, refuses a malformed one locally (MSS-1), admits the budget before
the call (MSS-3), enforces egress (MSS-4), maps every transport answer onto
the closed outcome set answered | refused | blind (MSS-2), normalizes usage
(MSS-6), prices it in integer micro-dollars from a named row or marks it
estimated (MSS-7), and writes exactly one ledger row per attempt (MSS-13).
Context providers (a skill loader, a retriever) fill a typed slot,
`ext.context`, without reshaping the envelope, and the ledger records what
each one loaded.

The transport is injected: `bedrock` reaches Bedrock directly through
sodan::bedrock (an embedded socket), and a socket service plugs in as
another route with the same shape. The ledger is injected too, so the caller
decides where a row lands.

    size(problems(envelope("resolve.gate_red", [[:user, "hi"]], {}))) #=> 0
"""

use("kousei", [:overlay])
use("moji", [:take_chars])

use("retsu", %i[first size])
use("shomei", [:blake3])
use("sodan/anthropic", [:exchange])
use("sodan/bedrock")
use("sodan/core", %i[refusal? response? usage])

@doc """
TOP: every top-level field an MSS v1 envelope may carry; `problems` refuses any other.

    member?("budget", TOP) #=> true
"""
TOP = %w[
  socket
  call_id
  task
  cache_key
  messages
  tools
  output
  route
  budget
  egress
  data_class
  trace
  ext
]

@doc """
REQUIRED: the top-level fields an MSS v1 envelope must carry.

    REQUIRED #=> %w[socket call_id task budget egress]
"""
REQUIRED = %w[socket call_id task budget egress]

@doc """
EGRESS: the egress values the socket speaks, from none to remote.

    EGRESS #=> %w[none local remote]
"""
EGRESS = %w[none local remote]

@doc """
ROLES: the message roles the socket speaks.

    member?("tool", ROLES) #=> false
"""
ROLES = %w[system user assistant]

@doc """
DEPTHS: the reasoning depths `ext.provider.depth` may name (MSS v1.2).

    DEPTHS #=> %w[low medium high max]
"""
DEPTHS = %w[low medium high max]

@doc """
EXT: the fields `ext` may carry; `problems` refuses any other.

    EXT #=> %w[context provider]
"""
EXT = %w[context provider]

@doc """
EXT_PROVIDER: the fields `ext.provider` may carry.

    EXT_PROVIDER #=> %w[depth fallback]
"""
EXT_PROVIDER = %w[depth fallback]

@doc """
FALLBACKS: the values `ext.provider.fallback` may take.

    FALLBACKS #=> %w[none provider_default]
"""
FALLBACKS = %w[none provider_default]

@doc """
REFUSAL_KINDS: the closed set a refusal's kind is one of; `safety` is a provider's own refusal (MSS v1.2).

    member?("safety", REFUSAL_KINDS) #=> true
"""
REFUSAL_KINDS = %w[over_budget egress no_route bad_request bad_output safety]

@doc """
call_id_for: a call id for one envelope's content at one instant, stable for equal content and time.

    size(split(call_id_for("resolve.x", "abc", 7), "")) #=> 32
"""
def call_id_for(task_class, canonical, at_ms)
  take_chars(to_s(blake3("#{task_class}|#{canonical}|#{at_ms}")), 32)
end

@doc """
content_of: MSS message content for a [role, text] pair.

    content_of([:user, "hi"])["role"] #=> "user"
"""
def content_of(m)
  {
    "role" => to_s(first(m)),
    "content" => [{"type" => "text", "text" => to_s(m[1])}]
  }
end

@doc """
envelope: a native MSS v1 request for one task class and its messages. opts may carry op, flow, flow_version, words, scope, max_micros, max_output_tokens, deadline_ms, egress, data_class, grades (the model grades of the route, cheapest first; ladder is its deprecated MSS v1.0 alias), format, schema, caller, app, traceparent and at_ms.

    envelope("resolve.gate_red", [[:user, "hi"]], {max_micros: 5})["budget"]["max_micros"] #=> 5
"""
def envelope(task_class, messages, opts)
  o = opts or {}
  canonical = to_s(blake3(json_stringify(map(content_of, messages))))
  {
    "socket" => "1",
    "call_id" => o[:call_id] or
      call_id_for(task_class, canonical, o[:at_ms] or now_ms),
    "task" => {
      "class" => task_class,
      "op" => o[:op] or "generate",
      "flow" => o[:flow] or "resolve",
      "flow_version" => o[:flow_version] or 1
    },
    "cache_key" => {
      "canonical_b3" => canonical,
      "words" => o[:words] or [],
      "scope" => o[:scope] or "local"
    },
    "messages" => map(content_of, messages),
    "output" => {
      "format" => o[:format] or "text",
      "schema" => o[:schema] or {}
    },
    "route" => {"grades" => o[:grades] or o[:ladder] or ["ergo"], "pin" => nil},
    "budget" => {
      "max_micros" => o[:max_micros] or 50000,
      "max_output_tokens" => o[:max_output_tokens] or 4096,
      "deadline_ms" => o[:deadline_ms] or 60000,
      "bound_output" => o[:bound_output] == true
    },
    "egress" => o[:egress] or "remote",
    "data_class" => o[:data_class] or "internal",
    "trace" => {
      "traceparent" => o[:traceparent] or "",
      "caller" => o[:caller] or "",
      "app" => o[:app] or ""
    },
    "ext" => {"context" => []}
  }
end

@doc """
with_context: the envelope with one context provider's contribution in the typed slot ext.context: what the provider is, what it loaded (refs, such as skill names) and the text it adds, appended as a system message.

    size(with_context(envelope("c", [[:user, "hi"]], {}), "skills", ["s1"], "use s1")["messages"]) #=> 2
"""
def with_context(env, provider, refs, text)
  slot = {"provider" => provider, "refs" => refs or []}
  ext = assoc(
    env["ext"] or {},
    "context",
    append((env["ext"] or {})["context"] or [], [slot])
  )
  messages = if text.nil? or text == ""
    env["messages"]
  else
    append([content_of([:system, text])], env["messages"])
  end
  assoc(assoc(env, "ext", ext), "messages", messages)
end

@doc """
route_grades: the model grades an envelope's route names, cheapest first: `route.grades` (MSS v1.1), else its deprecated alias `route.ladder` (MSS v1.0), else none.

    route_grades({"route" => {"ladder" => ["ergo"]}}) #=> ["ergo"]
"""
def route_grades(env)
  r = if map?(env) and map?(env["route"])
    env["route"]
  else
    {}
  end
  r["grades"] or r["ladder"] or []
end

@doc """
deprecated_fields: the deprecated MSS fields an envelope carries, so the ledger counts every caller still on one: `route.ladder`, the alias of `route.grades`.

    deprecated_fields({"route" => {"grades" => ["ergo"]}}) #=> []
"""
def deprecated_fields(env)
  if map?(env) and map?(env["route"]) and env["route"]["ladder"] != nil
    ["route.ladder"]
  else
    []
  end
end

@doc """
problems: why the socket refuses an envelope before any provider call (MSS-1): a missing required field, an unknown top-level field, a bad egress, a message with no text or a role the socket does not speak, or a route whose grades and deprecated ladder disagree.

    problems({"socket" => "1"}) == [] #=> false
"""
def problems(env)
  if not map?(env)
    ["the request is not an object"]
  else
    keys = map((kv) -> kv[0], map_entries(env))
    append(
      map((k) -> "missing #{k}", filter((k) -> get(env, k).nil?, REQUIRED)),
      map(
        (k) -> "unknown field #{k}",
        filter((k) -> not member?(k, TOP), keys)
      ),
      if env["egress"] != nil and not member?(env["egress"], EGRESS)
        ["egress is one of none, local, remote"]
      else
        []
      end,
      if env["task"] != nil and
          (not map?(env["task"]) or env["task"]["class"].nil?)
        ["missing task.class"]
      else
        []
      end,
      if env["socket"] != nil and env["socket"] != "1"
        ["socket version #{env["socket"]} is not served; legal: 1"]
      else
        []
      end,
      if list?(env["messages"]) and
          any?((m) -> not member?(m["role"], ROLES), env["messages"])
        ["a message role is one of system, user, assistant"]
      else
        []
      end,
      ext_problems(env["ext"]),
      if map?(env["route"]) and
          env["route"]["grades"] != nil and
          env["route"]["ladder"] != nil and
          env["route"]["grades"] != env["route"]["ladder"]
        ["route.grades and its deprecated alias route.ladder disagree; send route.grades alone"]
      else
        []
      end
    )
  end
end

@doc """
keys_of: the keys of a map, [] for anything else.

    keys_of({"a" => 1}) #=> ["a"]
"""
def keys_of(m)
  if map?(m)
    map(first, map_entries(m))
  else
    []
  end
end

@doc """
ext_problems: why an `ext` slot is refused (MSS v1.2): a field outside context and provider, a provider field outside depth and fallback, or a depth or fallback outside its closed set.

    ext_problems({"provider" => {"depth" => "extreme"}}) #=> ["ext.provider.depth is one of low, medium, high, max"]
"""
def ext_problems(ext)
  if ext.nil?
    []
  elsif not map?(ext)
    ["ext is an object"]
  else
    p = ext["provider"]
    append(
      map(
        (k) -> "unknown field ext.#{k}",
        filter((k) -> not member?(k, EXT), keys_of(ext))
      ),
      if p != nil and not map?(p)
        ["ext.provider is an object"]
      else
        []
      end,
      map(
        (k) -> "unknown field ext.provider.#{k}",
        filter((k) -> not member?(k, EXT_PROVIDER), keys_of(p))
      ),
      if map?(p) and p["depth"] != nil and not member?(p["depth"], DEPTHS)
        ["ext.provider.depth is one of low, medium, high, max"]
      else
        []
      end,
      if map?(p) and
          p["fallback"] != nil and
          not member?(p["fallback"], FALLBACKS)
        ["ext.provider.fallback is one of none, provider_default"]
      else
        []
      end
    )
  end
end

@doc """
estimate: the most a call can cost before it is made, in micro-dollars: its text at four characters a token as input and its whole output budget, at the row's prices.

    estimate({"messages" => [], "budget" => {"max_output_tokens" => 1_000_000}}, {input_micros: 1, output_micros: 3_000_000}) #=> 3000000
"""
def estimate(env, row)
  chars = reduce(
    fn(acc, m)
      acc + reduce((a, c) -> a + length(to_s(c["text"])), 0, m["content"] or [])
    end,
    0,
    env["messages"] or []
  )
  input_tokens = floor((chars + 3) / 4)
  out_tokens = (env["budget"] or {})["max_output_tokens"] or 0
  floor(
    (input_tokens * row[:input_micros] + out_tokens * row[:output_micros]) /
      1_000_000
  )
end

@doc """
priced: the cost of a usage at a row, in micro-dollars, and whether it is an estimate (no row).

    priced({input_tokens: 1_000_000, output_tokens: 0, cache_read_tokens: 0}, nil)["estimated"] #=> true
"""
def priced(u, row)
  if row.nil?
    {"micros" => 0, "price_row" => "", "estimated" => true}
  else
    {
      "micros" => floor(
        (
          u[:input_tokens] * row[:input_micros] +
          u[:output_tokens] * row[:output_micros] +
          u[:cache_read_tokens] * row[:cache_read_micros]
        ) / 1_000_000
      ),
      "price_row" => row[:model],
      "estimated" => false
    }
  end
end

@doc """
outcome_of: an MSS response for an envelope with an outcome: zero usage, zero cost and one attempt, with the body's fields laid over them.

    outcome_of({"call_id" => "c"}, "blind", {"why" => "503"})["usage"]["input"] #=> 0
"""
def outcome_of(env, outcome, body)
  overlay(
    {
      "socket" => "1",
      "call_id" => env["call_id"],
      "outcome" => outcome,
      "usage" => {
        "input" => 0,
        "output" => 0,
        "cache_read" => 0,
        "cache_creation" => 0,
        "reported" => {"cache_read" => false}
      },
      "cost" => {"micros" => 0, "price_row" => "", "estimated" => false},
      "attempts" => 1
    },
    body
  )
end

@doc """
refused: a refusal response with its kind, why and what would be legal.

    refused({"call_id" => "c"}, "egress", "no route", "local")["refusal"]["kind"] #=> "egress"
"""
def refused(env, kind, why, legal)
  outcome_of(
    env,
    "refused",
    {"refusal" => {"kind" => kind, "why" => why, "legal" => legal}}
  )
end

@doc """
blind: a response that says conclude nothing: the provider failed, timed out or raised.

    blind({"call_id" => "c"}, "503")["outcome"] #=> "blind"
"""
def blind(env, why)
  outcome_of(env, "blind", {"why" => why})
end

@doc """
ledger_row: the one row an attempt writes: call, class, the route's model grades, the deprecated fields the envelope used, outcome, usage, cost, provenance and every context provider with what it loaded.

    ledger_row({"call_id" => "c", "task" => {"class" => "k"}, "ext" => {"context" => []}}, {"outcome" => "blind"}, 3)["class"] #=> "k"
"""
def ledger_row(env, resp, at)
  {
    "call_id" => env["call_id"],
    "class" => (env["task"] or {})["class"],
    "grades" => route_grades(env),
    "deprecated" => deprecated_fields(env),
    "outcome" => resp["outcome"],
    "refusal" => resp["refusal"],
    "usage" => resp["usage"],
    "cost" => resp["cost"],
    "provenance" => resp["provenance"],
    "context" => (env["ext"] or {})["context"] or [],
    "at" => at
  }
end

@doc """
call: one admitted, ledgered consultation. route is {provider, model, egress_tag, row} with either `exchange` (a provider adapter: the request in, its outcome map out) or `transport` (takes a sodan::request-shaped map {model, messages} and answers a sodan::response, a sodan::refusal, or raises). A route with `refuse` set, or a `test_only` route outside a conformance run (`opts[:conformance]`), is refused no_route. ledger takes one row. Every path writes exactly one row; only an admitted envelope reaches the provider.

    call({"socket" => "1"}, nil, (_r) -> nil)["outcome"] #=> "refused"
"""
def call(env, route, ledger, opts?)
  found = problems(env)
  resp = if found != []
    refused(env, "bad_request", join(found, "; "), "MSS v1 native envelope")
  elsif route.nil?
    refused(
      env,
      "no_route",
      "no provider is configured for #{(env["task"] or {})["class"]}",
      "a route row"
    )
  elsif route[:refuse] != nil
    refused(env, "no_route", route[:refuse], "a route row this socket serves")
  elsif route[:test_only] == true and (opts or {})[:conformance] != true
    refused(
      env,
      "no_route",
      "route #{route[:model]} is test-only; it serves conformance runs alone",
      "a route row without test_only"
    )
  elsif env["egress"] == "none" or
      env["egress"] == "local" and route[:egress_tag] != "local"
    refused(
      env,
      "egress",
      "egress #{env["egress"]} forbids provider #{route[:provider]}",
      "egress remote, or a local route"
    )
  elsif route[:row] != nil and
      estimate(env, route[:row]) > env["budget"]["max_micros"]
    refused(
      env,
      "over_budget",
      "the call may cost #{estimate(env, route[:row])} micros; the budget is #{env["budget"]["max_micros"]}",
      "a larger budget or a shorter call"
    )
  elsif route[:exchange] != nil
    started = now_ms
    mapped = begin
      route[:exchange](env)
    rescue e
      {"outcome" => "blind", "why" => "the adapter raised #{to_s(e.kind)}"}
    end
    settled(env, route, mapped, now_ms - started)
  else
    started = now_ms
    answer = begin
      get(
        route,
        :transport
      )(
        {
          model: route[:model],
          messages: map(
            (m) -> [m["role"], first(m["content"])["text"]],
            env["messages"]
          ),
          max_tokens: if (env["budget"] or {})["bound_output"] == true
            (env["budget"] or {})["max_output_tokens"]
          end
        }
      )
    rescue e
      e
    end
    if response?(answer)
      u = usage(
        answer.input_tokens,
        answer.output_tokens,
        answer.cache_read_tokens
      )
      outcome_of(
        env,
        "answered",
        {
          "answer" => {
            "content" => [{"type" => "text", "text" => answer.text}],
            "stop" => "end"
          },
          "provenance" => {
            "provider" => route[:provider],
            "model" => route[:model],
            "adapter" => "sodan/socket@1",
            "route" => route[:provider],
            "cache" => "miss",
            "egress_used" => env["egress"],
            "shadow" => false
          },
          "usage" => {
            "input" => u[:input_tokens],
            "output" => u[:output_tokens],
            "cache_read" => u[:cache_read_tokens],
            "cache_creation" => 0,
            "reported" => {"cache_read" => false}
          },
          "cost" => priced(u, route[:row]),
          "latency_ms" => now_ms - started
        }
      )
    elsif refusal?(answer)
      if starts_with?(to_s(answer.reason), "http_5")
        blind(env, "#{answer.reason}: #{answer.detail}")
      else
        refused(env, "bad_request", "#{answer.reason}: #{answer.detail}", "")
      end
    else
      blind(
        env,
        "the transport raised or answered no response: #{to_s(answer)}"
      )
    end
  end
  ledger(ledger_row(env, resp, now_ms))
  resp
end

@doc """
settled: the socket response for an adapter's outcome map: the outcome and its fields over a zero response, the route's provenance under the adapter's, and an answered call priced from its usage by the route's row.

    settled({"call_id" => "c"}, {provider: "p", model: "m"}, {"outcome" => "blind", "why" => "x"}, 1)["provenance"]["provider"] #=> "p"
"""
def settled(env, route, mapped, latency_ms)
  m = if map?(mapped) and member?(mapped["outcome"], %w[answered refused blind])
    mapped
  else
    {"outcome" => "blind", "why" => "the adapter answered no outcome"}
  end
  provenance = overlay(
    {
      "provider" => route[:provider],
      "model" => route[:model],
      "adapter" => "sodan/socket@1",
      "route" => route[:provider],
      "cache" => "miss",
      "egress_used" => env["egress"],
      "shadow" => false
    },
    m["provenance"] or {}
  )
  u = m["usage"] or {}
  priced_body = if m["outcome"] == "answered"
    {
      "cost" => priced(
        usage(u["input"] or 0, u["output"] or 0, u["cache_read"] or 0),
        route[:row]
      ),
      "latency_ms" => latency_ms
    }
  else
    {}
  end
  outcome_of(
    env,
    m["outcome"],
    overlay(
      overlay(dissoc(m, "outcome"), {"provenance" => provenance}),
      priced_body
    )
  )
end

@doc """
role_of: the sodan role keyword for an MSS role name.

    role_of("system") #=> :system
"""
def role_of(name)
  if name == "system"
    :system
  elsif name == "assistant"
    :assistant
  else
    :user
  end
end

@doc """
bedrock: a route to a Bedrock model through sodan::bedrock, with the AWS credentials the caller settled, priced by the row; wire is the HTTP function (nil is the real one). With no wire the call streams (ConverseStream), so an answer slower than a silent connection may live still arrives; `opts[:stream]` false keeps the single Converse request.

    bedrock({}, "global.amazon.ergo-1.0", nil, nil)[:provider] #=> "bedrock"
"""
def bedrock(creds, model, row, wire, opts?)
  {
    provider: "bedrock",
    model:,
    egress_tag: "remote",
    row:,
    test_only: (opts or {})[:test_only] == true,
    exchange: sodan::bedrock::exchange(
      creds,
      model,
      {transport: wire, stream: (opts or {})[:stream]}
    )
  }
end

@doc """
anthropic: a route to an Anthropic model through sodan::anthropic, its key read from `key_file` at each call, priced by the row (nil marks the cost estimated); wire is the HTTP function (nil is the real one). opts may carry test_only.

    anthropic(nil, "claude-opus-5-5", nil, nil)[:provider] #=> "anthropic"
"""
def anthropic(key_file, model, row, wire, opts?)
  {
    provider: "anthropic",
    model:,
    egress_tag: "remote",
    row:,
    test_only: (opts or {})[:test_only] == true,
    exchange: exchange(key_file, {model:}, wire)
  }
end

@doc """
cell_ledger: a ledger that appends each row it takes to a cell, so a test reads back every row a call wrote.

    rows = cell([])
    cell_ledger(rows)({"call_id" => "c"})
    cell_get(rows) #=> [{"call_id" => "c"}]
"""
def cell_ledger(c)
  (row) -> cell_put(c, append(cell_get(c), [row]))
end

@doc """
stub: a local route whose transport answers `text` with 1000 input and 500 output tokens and counts its calls in a cell, priced by a row at 1 and 3 dollars a million tokens.

    stub("pong", cell(0))[:egress_tag] #=> "local"
"""
def stub(text, calls)
  {
    provider: "stub",
    model: "stub-1",
    egress_tag: "local",
    row: {
      model: "stub-1",
      input_micros: 1_000_000,
      output_micros: 3_000_000,
      cache_read_micros: 0
    },
    transport: fn(_q)
      cell_put(calls, cell_get(calls) + 1)
      sodan::core::response(text, 1000, 500, 0, 3)
    end
  }
end

test "MSS-1: a missing field, an unknown field and a bad egress are refused before any provider call"
  calls = cell(0)
  rows = cell([])
  e = envelope("resolve.gate_red", [[:user, "hi"]], {})
  assert problems(e) == []
  r = call(dissoc(e, "budget"), stub("x", calls), cell_ledger(rows))
  assert r["outcome"] == "refused"
  assert r["refusal"]["kind"] == "bad_request"
  assert contains?(r["refusal"]["why"], "missing budget")
  assert get(
    get(
      call(assoc(e, "budgte", {}), stub("x", calls), cell_ledger(rows)),
      "refusal"
    ),
    "why"
  ) == "unknown field budgte"
  assert get(
    call(assoc(e, "egress", "everywhere"), stub("x", calls), cell_ledger(rows)),
    "outcome"
  ) == "refused"
  assert cell_get(calls) == 0
  assert size(cell_get(rows)) == 3
end

test "MSS-3 and MSS-4: over budget and forbidden egress reach no provider; at budget it calls once"
  calls = cell(0)
  rows = cell([])
  small = envelope(
    "resolve.gate_red",
    [[:user, "hi"]],
    {max_micros: 10, max_output_tokens: 1000}
  )
  assert call(small, stub("x", calls), cell_ledger(rows))["refusal"]["kind"] ==
    "over_budget"
  assert get(
    get(
      call(
        envelope("c", [[:user, "hi"]], {egress: "none"}),
        stub("x", calls),
        cell_ledger(rows)
      ),
      "refusal"
    ),
    "kind"
  ) == "egress"
  remote_only = assoc(stub("x", calls), :egress_tag, "remote")
  assert get(
    get(
      call(
        envelope("c", [[:user, "hi"]], {egress: "local"}),
        remote_only,
        cell_ledger(rows)
      ),
      "refusal"
    ),
    "kind"
  ) == "egress"
  fits = envelope(
    "c",
    [[:user, "hi"]],
    {max_micros: 3001, max_output_tokens: 1000}
  )
  assert call(fits, stub("ok", calls), cell_ledger(rows))["outcome"] ==
    "answered"
  assert cell_get(calls) == 1
  assert size(cell_get(rows)) == 4
end

test "MSS-2, 5, 6, 7: an answer carries provenance, normalized usage and an exact price; a raise is blind; no row is estimated"
  calls = cell(0)
  rows = cell([])
  r = call(
    envelope("c", [[:user, "hi"]], {}),
    stub("pong", calls),
    cell_ledger(rows)
  )
  assert r["answer"]["content"][0]["text"] == "pong"
  assert r["provenance"]["provider"] == "stub"
  assert r["usage"] ==
    {
      "input" => 1000,
      "output" => 500,
      "cache_read" => 0,
      "cache_creation" => 0,
      "reported" => {"cache_read" => false}
    }
  assert r["cost"]["micros"] == 2500
  assert r["cost"]["estimated"] == false
  raising = assoc(stub("x", calls), :transport, (_q) -> raise(:boom, "503"))
  assert get(
    call(envelope("c", [[:user, "hi"]], {}), raising, cell_ledger(rows)),
    "outcome"
  ) == "blind"
  unpriced = assoc(stub("x", calls), :row, nil)
  assert get(
    get(
      call(envelope("c", [[:user, "hi"]], {}), unpriced, cell_ledger(rows)),
      "cost"
    ),
    "estimated"
  ) == true
  assert get(
    call(envelope("c", [[:user, "hi"]], {}), nil, cell_ledger(rows))["refusal"],
    "kind"
  ) == "no_route"
  assert size(cell_get(rows)) == 4
end

test "the context slot carries each provider's refs to the ledger without reshaping the envelope"
  calls = cell(0)
  rows = cell([])
  e = with_context(
    with_context(
      envelope("resolve.gate_red", [[:user, "fix it"]], {}),
      "skills",
      ["a-skill"],
      "skill text"
    ),
    "retrieval",
    ["iac-forge/src/type_map.rs"],
    nil
  )
  assert problems(e) == []
  assert e["messages"][0]["role"] == "system"
  call(e, stub("ok", calls), cell_ledger(rows))
  row = first(cell_get(rows))
  assert map((c) -> c["provider"], row["context"]) == %w[skills retrieval]
  assert row["context"][0]["refs"] == ["a-skill"]
  assert row["class"] == "resolve.gate_red"
end

test "the Bedrock route answers through the Converse wire and prices ergo by its row", {
  kind: :integration,
  allow: %i[clock network]
}
  rows = cell([])
  wire = fn(_m, _u, _h, _b, _t)
    {
      status: 200,
      body: "{\"output\":{\"message\":{\"content\":[{\"text\":\"ok\"}]}},\"usage\":{\"inputTokens\":2000000,\"outputTokens\":1000000}}"
    }
  end
  creds = {
    access_key: "AKIDEXAMPLE",
    secret_key: "s",
    session_token: nil,
    region: "us-east-2"
  }
  ergo = {
    model: "global.amazon.ergo-1.0",
    input_micros: 1_000_000,
    output_micros: 3_000_000,
    cache_read_micros: 30000
  }
  r = call(
    envelope("resolve.gate_red", [[:user, "hi"]], {max_micros: 100_000}),
    bedrock(creds, "global.amazon.ergo-1.0", ergo, wire),
    cell_ledger(rows)
  )
  assert r["outcome"] == "answered"
  assert r["answer"]["content"][0]["text"] == "ok"
  assert r["cost"]["micros"] == 5_000_000
  assert r["provenance"]["model"] == "global.amazon.ergo-1.0"
  down = (_m, _u, _h, _b, _t) -> {status: 503, body: "busy"}
  assert get(
    call(
      envelope("c", [[:user, "hi"]], {}),
      bedrock(creds, "global.amazon.ergo-1.0", ergo, down),
      cell_ledger(rows)
    ),
    "outcome"
  ) == "blind"
end

test "an envelope that bounds its output sends the bound to Bedrock as inferenceConfig.maxTokens; one that does not sends none", {
  kind: :integration,
  allow: %i[clock network]
}
  bodies = cell([])
  wire = fn(_m, _u, _h, b, _t)
    cell_put(bodies, append(cell_get(bodies), [json_read(b)]))
    {
      status: 200,
      body: "{\"output\":{\"message\":{\"content\":[{\"text\":\"ok\"}]}},\"usage\":{\"inputTokens\":1,\"outputTokens\":1}}"
    }
  end
  creds = {
    access_key: "A",
    secret_key: "s",
    session_token: nil,
    region: "us-east-2"
  }
  route = bedrock(creds, "m", nil, wire)
  call(
    envelope(
      "k",
      [[:user, "hi"]],
      {max_output_tokens: 4000, bound_output: true}
    ),
    route,
    (_r) -> nil
  )
  call(
    envelope("k", [[:user, "hi"]], {max_output_tokens: 4000}),
    route,
    (_r) -> nil
  )
  sent = cell_get(bodies)
  assert first(sent)["inferenceConfig"]["maxTokens"] == 4000
  assert retsu::last(sent)["inferenceConfig"].nil?
end

test "the field sets: the required fields are top-level fields, and egress and roles are closed"
  assert filter((k) -> not member?(k, TOP), REQUIRED) == []
  assert size(TOP) == 13
  e = envelope("c", [[:user, "hi"]], {})
  assert map((k) -> get(e, k).nil?, REQUIRED) ==
    [false, false, false, false, false]
  assert member?(e["egress"], EGRESS)
  assert problems(assoc(e, "egress", "lan")) ==
    ["egress is one of none, local, remote"]
  assert map((m) -> member?(m["role"], ROLES), e["messages"]) == [true]
  assert problems(
    assoc(e, "messages", [{"role" => "tool", "content" => []}])
  ) == ["a message role is one of system, user, assistant"]
end

test "call_id_for is stable for equal content and time and moves with either; content_of shapes one message"
  a = call_id_for("k", "abc", 7)
  assert a == call_id_for("k", "abc", 7)
  assert a != call_id_for("k", "abc", 8)
  assert a != call_id_for("k", "abd", 7)
  assert length(a) == 32
  assert content_of([:system, "be brief"]) ==
    {
      "role" => "system",
      "content" => [{"type" => "text", "text" => "be brief"}]
    }
  assert role_of("assistant") == :assistant
  assert role_of("system") == :system
  assert role_of("anything else") == :user
end

test "estimate prices the text at four characters a token and the whole output budget; priced reads a row or marks an estimate"
  row = {
    model: "r",
    input_micros: 1_000_000,
    output_micros: 2_000_000,
    cache_read_micros: 100_000
  }
  env = {
    "messages" => [{"content" => [{"text" => "abcdefghi"}]}],
    "budget" => {"max_output_tokens" => 10}
  }
  assert estimate(env, row) == 23
  assert estimate({}, row) == 0
  u = {input_tokens: 3, output_tokens: 1, cache_read_tokens: 10}
  assert priced(u, row) ==
    {"micros" => 6, "price_row" => "r", "estimated" => false}
  assert priced(u, nil) ==
    {"micros" => 0, "price_row" => "", "estimated" => true}
end

test "outcome_of lays the body over a zero response; refused and blind are its two failure shapes"
  env = {"call_id" => "c1"}
  r = outcome_of(env, "answered", {"attempts" => 2, "extra" => true})
  assert r["call_id"] == "c1"
  assert r["outcome"] == "answered"
  assert r["attempts"] == 2
  assert r["extra"] == true
  assert r["cost"] == {"micros" => 0, "price_row" => "", "estimated" => false}
  no = refused(env, "egress", "why", "legal")
  assert no["outcome"] == "refused"
  assert no["refusal"] ==
    {"kind" => "egress", "why" => "why", "legal" => "legal"}
  b = blind(env, "503")
  assert b["outcome"] == "blind"
  assert b["why"] == "503"
  assert b["attempts"] == 1
end

test "ledger_row carries the call, its class, the response's facts and the context, and survives a bare envelope"
  env = with_context(
    envelope("k.x", [[:user, "hi"]], {call_id: "c9"}),
    "skills",
    ["s"],
    nil
  )
  resp = blind(env, "down")
  row = ledger_row(env, resp, 42)
  assert row["call_id"] == "c9"
  assert row["class"] == "k.x"
  assert row["outcome"] == "blind"
  assert row["usage"] == resp["usage"]
  assert row["at"] == 42
  assert map((c) -> c["provider"], row["context"]) == ["skills"]
  bare = ledger_row({}, {}, 1)
  assert bare["class"].nil?
  assert bare["context"] == []
end

test "a Bedrock route with options set keeps its shape, and hands a credentials refusal back as a refused call"
  none = sodan::core::refusal(:no_credentials, "none")
  single = bedrock(none, "m", nil, nil, {stream: false})
  assert single[:provider] == "bedrock"
  assert single[:egress_tag] == "remote"
  assert single[:model] == "m"
  r = call(envelope("c", [[:user, "hi"]], {}), single, (_r) -> nil)
  assert r["outcome"] == "refused"
  assert starts_with?(r["refusal"]["why"], "no_credentials")
end

test "problems refuses what is not an object, a task with no class and a socket version not served"
  e = envelope("c", [[:user, "hi"]], {})
  assert problems("text") == ["the request is not an object"]
  assert problems(assoc(e, "task", {})) == ["missing task.class"]
  assert problems(assoc(e, "socket", "2")) ==
    ["socket version 2 is not served; legal: 1"]
end

test "a Bedrock route with no wire streams by default, and hands a credentials refusal back as a refused call"
  none = sodan::core::refusal(:no_credentials, "none")
  r = call(
    envelope("c", [[:user, "hi"]], {}),
    bedrock(none, "m", nil, nil),
    (_r) -> nil
  )
  assert r["outcome"] == "refused"
  assert starts_with?(r["refusal"]["why"], "no_credentials")
end

test "a route names its model grades in route.grades, and the deprecated route.ladder still reads, is ledgered as deprecated, and is refused only when it disagrees"
  assert route_grades(envelope("k", [[:user, "hi"]], {})) == ["ergo"]
  assert route_grades(
    envelope("k", [[:user, "hi"]], {grades: %w[ergo frontier]})
  ) == %w[ergo frontier]
  assert route_grades(envelope("k", [[:user, "hi"]], {ladder: ["frontier"]})) ==
    ["frontier"]
  assert envelope("k", [[:user, "hi"]], {})["route"]["ladder"].nil?
  old = {"route" => {"ladder" => %w[ergo frontier]}}
  assert route_grades(old) == %w[ergo frontier]
  assert route_grades({"route" => {"grades" => ["a"], "ladder" => ["b"]}}) ==
    ["a"]
  assert route_grades({}) == []
  assert route_grades({"route" => "x"}) == []
  assert route_grades(nil) == []
  assert deprecated_fields(old) == ["route.ladder"]
  assert deprecated_fields({"route" => {"grades" => ["a"]}}) == []
  assert deprecated_fields(nil) == []
  base = envelope("k", [[:user, "hi"]], {})
  assert problems(assoc(base, "route", {"ladder" => %w[ergo frontier]})) == []
  assert problems(
    assoc(base, "route", {"grades" => ["ergo"], "ladder" => ["ergo"]})
  ) == []
  assert problems(
    assoc(base, "route", {"grades" => ["ergo"], "ladder" => ["frontier"]})
  ) ==
    ["route.grades and its deprecated alias route.ladder disagree; send route.grades alone"]
  row = ledger_row(assoc(base, "route", {"ladder" => ["ergo"]}), {}, 1)
  assert row["grades"] == ["ergo"]
  assert row["deprecated"] == ["route.ladder"]
  assert ledger_row(base, {}, 1)["deprecated"] == []
end

test "an Anthropic route answers through its exchange, is blind with no key, and a test-only route serves conformance runs alone", {
  kind: :integration,
  allow: %i[clock filesystem network]
}
  d = temp_dir("sodan-socket-anthropic")
  key = path_join(d, "key")
  write_file(key, "planted-canary-not-a-key")
  rows = cell([])
  wire = fn(_m, _u, _h, _b, _t)
    {
      status: 200,
      body: "{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}],\"stop_reason\":\"end_turn\",\"model\":\"claude-opus-5-5\",\"usage\":{\"input_tokens\":1000000,\"output_tokens\":0}}"
    }
  end
  row = {
    model: "claude-opus-5-5",
    input_micros: 2,
    output_micros: 0,
    cache_read_micros: 0
  }
  e = envelope("k", [[:user, "hi"]], {max_micros: 100})
  r = call(e, anthropic(key, "claude-opus-5-5", row, wire), cell_ledger(rows))
  assert r["outcome"] == "answered"
  assert r["cost"]["micros"] == 2
  assert r["provenance"]["provider"] == "anthropic"
  assert r["provenance"]["depth_applied"] == "medium"
  assert r["provenance"]["egress_used"] == "remote"
  blind_r = call(
    e,
    anthropic(path_join(d, "absent"), "claude-opus-5-5", nil, wire),
    cell_ledger(rows)
  )
  assert blind_r["why"] == "anthropic key not provisioned"
  only = anthropic(key, "claude-opus-5-5", nil, wire, {test_only: true})
  assert call(e, only, cell_ledger(rows))["refusal"]["kind"] == "no_route"
  assert call(e, only, cell_ledger(rows), {conformance: true})["outcome"] ==
    "answered"
  assert get(
    get(
      call(e, {refuse: "via direct is never served"}, cell_ledger(rows)),
      "refusal"
    ),
    "why"
  ) == "via direct is never served"
  assert size(cell_get(rows)) == 5
  assert not contains?(
    json_stringify(cell_get(rows)),
    "planted-canary-not-a-key"
  )
  rm_rf(d)
end

test "ext carries context and provider alone, provider carries depth and fallback alone, each from its closed set"
  assert ext_problems(nil) == []
  assert ext_problems("x") == ["ext is an object"]
  assert ext_problems({"provider" => "x"}) == ["ext.provider is an object"]
  assert ext_problems(
    {"provider" => {"depth" => "low", "fallback" => "none"}}
  ) == []
  assert ext_problems(
    {"thinking" => {}, "provider" => {"temp" => 1, "fallback" => "x"}}
  ) ==
    [
      "unknown field ext.thinking",
      "unknown field ext.provider.temp",
      "ext.provider.fallback is one of none, provider_default"
    ]
  assert problems(
    assoc(
      envelope("k", [[:user, "hi"]], {}),
      "ext",
      {"provider" => {"depth" => "extreme"}}
    )
  ) == ["ext.provider.depth is one of low, medium, high, max"]
  assert keys_of(nil) == []
  assert size(REFUSAL_KINDS) == 6
end

test "settled reads an adapter that answers no outcome, or raises, as blind"
  route = {provider: "p", model: "m", egress_tag: "remote", row: nil}
  assert settled({}, route, nil, 0)["why"] == "the adapter answered no outcome"
  raising = assoc(route, :exchange, (_e) -> raise(:boom, "x"))
  assert get(
    call(envelope("k", [[:user, "hi"]], {}), raising, (_r) -> nil),
    "why"
  ) == "the adapter raised boom"
  answered = settled(
    {},
    route,
    {"outcome" => "answered", "usage" => {"input" => 1}},
    3
  )
  assert answered["cost"]["estimated"] == true
  assert answered["latency_ms"] == 3
end

test "a transport refusal is blind when the provider failed and refused otherwise, and a bounded envelope hands the transport its bound"
  seen = cell(nil)
  route = fn(answer)
    assoc(
      stub("x", cell(0)),
      :transport,
      fn(q)
        cell_put(seen, q[:max_tokens])
        answer
      end
    )
  end
  e = envelope("k", [[:user, "hi"]], {max_output_tokens: 7, bound_output: true})
  down = call(e, route(sodan::core::refusal("http_503", "busy")), (_r) -> nil)
  assert down["why"] == "http_503: busy"
  assert cell_get(seen) == 7
  no = call(e, route(sodan::core::refusal("http_403", "denied")), (_r) -> nil)
  assert no["refusal"]["why"] == "http_403: denied"
  odd = call(e, route(42), (_r) -> nil)
  assert odd["outcome"] == "blind"
end
