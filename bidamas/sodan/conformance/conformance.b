@moduledoc """
sodan::conformance — the contract's vectors as a runner: every case of `spec/vectors/request.json`, `provider.json`, `gate.json` and `roundtrip.json` run against the socket, both adapters over stub wires, and the gate. The provider file is the provider-difference table as a test: the request direction compares the body an adapter sends, the response direction feeds the raw provider answer and compares the socket response. Routes are test-only, so the runner sets the conformance flag the socket asks of them.

    subset?({"a" => 1}, {"a" => 1, "b" => 2}) #=> true
"""

use("retsu", %i[find_first first])
use("sodan/contract", [:problems_ledger_row])
use("sodan/presence", [:gate])
use("sodan/socket", %i[anthropic bedrock call cell_ledger problems])

@doc """
CANARY: the string planted as the key in every run; no response or ledger row may carry it.

    CANARY #=> "planted-canary-not-a-key"
"""
CANARY = "planted-canary-not-a-key"

@doc """
merge_patch: a base with a patch laid over it, maps merged key by key and every other value replaced.

    merge_patch({"a" => {"b" => 1}}, {"a" => {"c" => 2}}) #=> {"a" => {"b" => 1, "c" => 2}}
"""
def merge_patch(base, patch)
  if map?(base) and map?(patch)
    reduce(
      (acc, kv) -> assoc(acc, kv[0], merge_patch(get(acc, kv[0]), kv[1])),
      base,
      map_entries(patch)
    )
  else
    patch
  end
end

@doc """
patched: a case's request: the base with the case's patch laid over it and its `remove` fields taken out.

    patched({"a" => 1, "b" => 2}, {"remove" => ["b"]}) #=> {"a" => 1}
"""
def patched(base, c)
  reduce(
    (acc, k) -> dissoc(acc, k),
    merge_patch(base, c["patch"] or {}),
    c["remove"] or []
  )
end

@doc """
keys_of: the keys of a map, [] for anything else.

    keys_of({"a" => nil}) #=> ["a"]
"""
def keys_of(m)
  if map?(m)
    map(first, map_entries(m))
  else
    []
  end
end

@doc """
subset?: whether `got` holds everything `expect` lists: each key of a map present with a matching value, a list of the same length matching element by element, any other value equal.

    subset?([{"a" => 1}], [{"a" => 1, "b" => 2}, {}]) #=> false
"""
def subset?(expect, got)
  if map?(expect)
    map?(got) and
      every?(
        fn(kv)
          member?(kv[0], keys_of(got)) and subset?(kv[1], get(got, kv[0]))
        end,
        map_entries(expect)
      )
  elsif list?(expect)
    list?(got) and
      length(expect) == length(got) and
      every?((i) -> subset?(expect[i], got[i]), range(0, length(expect)))
  else
    expect == got
  end
end

@doc """
fake_creds: the AWS credentials a stub Bedrock wire is signed with; no real key.

    fake_creds[:region] #=> "us-east-2"
"""
def fake_creds()
  {
    access_key: "AKIDEXAMPLE",
    secret_key: "not-a-secret",
    session_token: nil,
    region: "us-east-2"
  }
end

@doc """
route_of: the test-only socket route a vector route row names, over a stub wire: `anthropic` reads its key from `key_file`, `bedrock` signs with `fake_creds`.

    route_of({"kind" => "bedrock", "model" => "m"}, nil, nil)[:test_only] #=> true
"""
def route_of(row, key_file, wire)
  if row["kind"] == "anthropic"
    anthropic(key_file, row["model"], nil, wire, {test_only: true})
  else
    bedrock(fake_creds, row["model"], nil, wire, {test_only: true})
  end
end

@doc """
ok_answer: the 200 answer a stub wire gives for a route kind, so a request-direction case completes.

    ok_answer("anthropic", "m")["stop_reason"] #=> "end_turn"
"""
def ok_answer(kind, model)
  if kind == "anthropic"
    {
      "content" => [{"type" => "text", "text" => "ok"}],
      "stop_reason" => "end_turn",
      "model" => model,
      "usage" => {"input_tokens" => 1, "output_tokens" => 1}
    }
  else
    {
      "output" => {"message" => {"content" => [{"text" => "ok"}]}},
      "stopReason" => "end_turn",
      "usage" => {"inputTokens" => 1, "outputTokens" => 1}
    }
  end
end

@doc """
verdict: one case's result: its id, whether it passed, and the failures when it did not.

    verdict("c", [])["ok"] #=> true
"""
def verdict(id, failures)
  {"id" => id, "ok" => empty?(failures), "why" => failures}
end

@doc """
fail_unless: a failure list of one message when a condition does not hold, else none.

    fail_unless(false, "x") #=> ["x"]
"""
def fail_unless(holds, message)
  if holds
    []
  else
    [message]
  end
end

@doc """
request_vector: one request.json case: the socket's problems for the patched request against the case's verdict, in any order.

    request_vector({}, {"id" => "c", "expect" => {"valid" => false, "problems" => ["the request is not an object"]}})["ok"] #=> false
"""
def request_vector(base, c)
  found = problems(patched(base, c))
  want = if c["expect"]["valid"] == true
    []
  else
    c["expect"]["problems"] or []
  end
  verdict(
    c["id"],
    fail_unless(
      length(found) == length(want) and every?((p) -> member?(p, found), want),
      "problems #{json_stringify(found)}, want #{json_stringify(want)}"
    )
  )
end

@doc """
provider_vector: one provider.json case run through the socket with a stub wire. The request direction checks the body the adapter sent (subset, `absent` keys, headers, no credential header named in it) and the provenance; the response direction feeds the raw answer and status and checks the socket response, and `never_contains` over the response and its ledger rows. The stub echoes the key it was sent into an error answer, so an adapter that passes provider text through is caught.

    provider_vector({}, {}, {"id" => "c", "route" => "none", "direction" => "request"}, nil)["ok"] #=> false
"""
def provider_vector(doc_base, routes, c, key_file)
  row = get(routes, c["route"])
  if row.nil?
    verdict(c["id"], ["no route row #{c["route"]}"])
  else
    sent = cell(nil)
    wire = fn(_m, _u, h, b, _t)
      cell_put(sent, {headers: h, body: b})
      if c["direction"] == "request"
        {status: 200, body: json_write(ok_answer(row["kind"], row["model"]))}
      else
        key = find_first((kv) -> first(kv) == "x-api-key", h)
        answer = if c["never_contains"] != nil and key != nil
          merge_patch(
            c["provider"],
            {"error" => {"message" => "invalid x-api-key #{key[1]}"}}
          )
        else
          c["provider"]
        end
        {status: c["status"], body: json_write(answer)}
      end
    end
    rows = cell([])
    env = patched(doc_base, c)
    resp = call(
      env,
      route_of(row, key_file, wire),
      cell_ledger(rows),
      {conformance: true}
    )
    if c["direction"] == "request"
      s = cell_get(sent)
      body = if s.nil?
        nil
      else
        json_read(s[:body])
      end
      verdict(
        c["id"],
        append(
          fail_unless(
            not s.nil?,
            "the adapter sent nothing: #{json_stringify(resp)}"
          ),
          fail_unless(
            subset?(c["expect"] or {}, body),
            "body #{json_stringify(body)}"
          ),
          map(
            (k) -> "body carries #{k}",
            filter((k) -> member?(k, keys_of(body)), c["absent"] or [])
          ),
          map(
            (kv) -> "header #{kv[0]} is not #{kv[1]}",
            filter(
              (kv) -> s.nil? or not member?([kv[0], kv[1]], s[:headers]),
              map_entries(c["headers"] or {})
            )
          ),
          fail_unless(
            s.nil? or
              not contains?(downcase(s[:body]), "x-api-key") and
                not contains?(downcase(s[:body]), "authorization"),
            "a credential header is named in the body"
          ),
          fail_unless(
            subset?(c["provenance"] or {}, resp["provenance"]),
            "provenance #{json_stringify(resp["provenance"])}"
          )
        )
      )
    else
      seen = json_stringify([resp, cell_get(rows)])
      verdict(
        c["id"],
        append(
          fail_unless(
            subset?(c["expect"], resp),
            "response #{json_stringify(resp)}"
          ),
          map(
            (n) -> "the response or ledger carries #{n}",
            filter((n) -> contains?(seen, n), c["never_contains"] or [])
          ),
          fail_unless(
            length(cell_get(rows)) == 1,
            "the call wrote #{length(cell_get(rows))} ledger rows"
          )
        )
      )
    end
  end
end

@doc """
gate_vector: one gate.json case: the gate over the case's presence against its verdict.

    gate_vector({"id" => "g", "feature" => {"needs" => "none"}, "presence" => {"enabled" => true, "probes" => {"passive" => true, "active" => false}, "hosts" => []}, "expect" => "open"})["ok"] #=> true
"""
def gate_vector(c)
  got = gate(c["feature"], c["presence"])
  verdict(
    c["id"],
    fail_unless(got == c["expect"], "gate #{got}, want #{c["expect"]}")
  )
end

@doc """
roundtrip_vector: one roundtrip.json case: the value checked as its $def, written as JSON and read back, must equal itself key for key, so a missing list and an empty list stay apart.

    roundtrip_vector({"id" => "r", "def" => "LedgerRow", "value" => {"call_id" => "c", "class" => "k", "grades" => [], "outcome" => "answered", "at" => 1}})["ok"] #=> true
"""
def roundtrip_vector(c)
  value = c["value"]
  if c["def"] != "LedgerRow"
    verdict(c["id"], ["this runner does not round-trip #{to_s(c["def"])}"])
  else
    found = problems_ledger_row(value)
    if found != []
      verdict(c["id"], found)
    else
      back = json_read(json_write(value))
      verdict(
        c["id"],
        fail_unless(back == value, "round trip gives #{json_write(back)}")
      )
    end
  end
end

@doc """
run: every case of one vector document, by its kind (request, provider, gate or roundtrip), each a verdict; any other kind answers one failing verdict naming it.

    run({"kind" => "presence", "cases" => []}, nil)[0]["ok"] #=> false
"""
def run(doc, key_file)
  cases = doc["cases"] or []
  case doc["kind"]
  when "request"
    map((c) -> request_vector(doc["base"], c), cases)
  when "provider"
    map(
      (c) -> provider_vector(doc["base"], doc["routes"] or {}, c, key_file),
      cases
    )
  when "gate"
    map(gate_vector, cases)
  when "roundtrip"
    map(roundtrip_vector, cases)
  else
    [
      verdict(
        to_s(doc["kind"]),
        ["this runner does not run #{to_s(doc["kind"])} vectors"]
      )
    ]
  end
end

@doc """
run_file: every case of a vector file, with a key file holding the canary written beside the run and removed after it.

    (run_file("/sodan-conformance-absent.json") rescue :absent) #=> :absent
"""
def run_file(path)
  d = temp_dir("sodan-conformance")
  key_file = path_join(d, "api-key")
  write_file(key_file, CANARY)
  results = run(json_read(read_file(path)), key_file)
  rm_rf(d)
  results
end

@doc """
failures: the verdicts that did not pass.

    failures([{"ok" => true}, {"ok" => false}]) #=> [{"ok" => false}]
"""
def failures(results)
  filter((r) -> r["ok"] != true, results)
end

test "the runner runs an inline provider document over both adapters and reads a vector file", {
  kind: :integration,
  allow: %i[clock filesystem network]
}
  doc = {
    "kind" => "provider",
    "base" => {
      "socket" => "1",
      "call_id" => "c",
      "task" => {"class" => "k"},
      "messages" => [
        {"role" => "user", "content" => [{"type" => "text", "text" => "hi"}]}
      ],
      "budget" => {"max_micros" => 1000, "max_output_tokens" => 8},
      "egress" => "remote"
    },
    "routes" => {
      "claude" => {"kind" => "anthropic", "model" => "claude-opus-5-5"},
      "ergo" => {"kind" => "bedrock", "model" => "ergo"}
    },
    "cases" => [
      {
        "id" => "a",
        "direction" => "request",
        "route" => "claude",
        "expect" => {"max_tokens" => 8},
        "absent" => ["temperature"],
        "provenance" => {"depth_applied" => "medium"}
      },
      {
        "id" => "b",
        "direction" => "response",
        "route" => "ergo",
        "status" => 429,
        "provider" => {"message" => "slow"},
        "expect" => {"outcome" => "blind"}
      },
      {
        "id" => "c",
        "direction" => "response",
        "route" => "claude",
        "status" => 401,
        "provider" => {"error" => {"type" => "authentication_error"}},
        "expect" => {"outcome" => "blind"},
        "never_contains" => [CANARY]
      },
      {"id" => "d", "direction" => "request", "route" => "none"}
    ]
  }
  d = temp_dir("sodan-conformance-inline")
  f = path_join(d, "provider.json")
  write_file(f, json_stringify(doc))
  results = run_file(f)
  assert map((r) -> r["ok"], results) == [true, true, true, false]
  assert results[3]["why"] == ["no route row none"]
  assert failures(run({"kind" => "gate", "cases" => []}, nil)) == []
  rm_rf(d)
end

test "merge_patch and patched lay a case over its base; subset? reads maps, lists and values"
  assert merge_patch({"a" => 1}, {"a" => [2]}) == {"a" => [2]}
  assert merge_patch(nil, {"a" => 1}) == {"a" => 1}
  assert patched({"a" => 1}, {}) == {"a" => 1}
  assert subset?({"a" => nil}, {}) == false
  assert subset?({"a" => nil}, {"a" => nil})
  assert subset?([1], [1])
  assert not subset?([1], [1, 2])
  assert not subset?({"a" => 1}, "x")
  assert keys_of(nil) == []
  assert verdict("x", ["y"])["why"] == ["y"]
end

test "the runner checks a request document, a Bedrock request and a response with no secret to hide", {
  kind: :integration,
  allow: %i[clock filesystem network]
}
  base = {
    "socket" => "1",
    "call_id" => "c",
    "task" => {"class" => "k"},
    "messages" => [
      {"role" => "user", "content" => [{"type" => "text", "text" => "hi"}]}
    ],
    "budget" => {"max_micros" => 1000, "max_output_tokens" => 8},
    "egress" => "remote"
  }
  requests = run(
    {
      "kind" => "request",
      "base" => base,
      "cases" => [
        {"id" => "ok", "patch" => {}, "expect" => {"valid" => true}},
        {
          "id" => "no",
          "remove" => ["egress"],
          "expect" => {"valid" => false, "problems" => ["missing egress"]}
        }
      ]
    },
    nil
  )
  assert failures(requests) == []
  provider = run(
    {
      "kind" => "provider",
      "base" => base,
      "routes" => {"ergo" => {"kind" => "bedrock", "model" => "ergo"}},
      "cases" => [
        {
          "id" => "r",
          "direction" => "request",
          "route" => "ergo",
          "expect" => {"inferenceConfig" => {"maxTokens" => 8}}
        },
        {
          "id" => "unsent",
          "direction" => "request",
          "route" => "ergo",
          "patch" => {"egress" => "nowhere"},
          "expect" => {}
        },
        {
          "id" => "n",
          "direction" => "response",
          "route" => "ergo",
          "status" => 500,
          "provider" => {"message" => "x"},
          "expect" => {"outcome" => "blind"},
          "never_contains" => [CANARY]
        }
      ]
    },
    nil
  )
  assert map((r) -> r["id"], failures(provider)) == ["unsent"]
  assert starts_with?(
    first(failures(provider)[0]["why"]),
    "the adapter sent nothing"
  )
end
