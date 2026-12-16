@moduledoc """
sodan::presence — feature gates over a model presence value, as the contract's "Gate semantics" states them. Data in, `open` or `closed` out; no probe, no host call. Both inputs are checked by the contract's generated checkers, and a gate over input they refuse is closed.

    gate({"needs" => "none"}, {"enabled" => true, "probes" => {"passive" => true, "active" => false}, "hosts" => []}) #=> "open"
"""

use("sodan/contract", %i[problems_feature_gate problems_model_presence])

@doc """
SESSION: the host `needs: any` never counts.

    SESSION #=> "claude-code-session"
"""
SESSION = "claude-code-session"

@doc """
meets?: whether a host state meets a trust level: `reachable` always, `declared` only under trust `declared`; `over-budget`, `blind` and every other state never.

    meets?("declared", "reachable") #=> false
"""
def meets?(state, trust)
  state == "reachable" or trust == "declared" and state == "declared"
end

@doc """
candidates: the hosts that could satisfy one requirement: for `:any` every host but the session, otherwise each host whose name, grades or models contain it.

    candidates("ergo", [{"host" => "socket", "grades" => ["ergo"]}]) #=> [{"host" => "socket", "grades" => ["ergo"]}]
"""
def candidates(req, hosts)
  if req == :any
    filter((h) -> h["host"] != SESSION, hosts)
  else
    filter(
      fn(h)
        member?(req, append([h["host"]], h["grades"] or [], h["models"] or []))
      end,
      hosts
    )
  end
end

@doc """
gate_problems: why a feature gate or a presence value is not one the contract admits, each problem at its path.

    gate_problems({"needs" => "none"}, {"enabled" => true, "probes" => {"passive" => true, "active" => false}, "hosts" => []}) #=> []
"""
def gate_problems(feature, presence)
  append(
    problems_feature_gate(feature, "feature"),
    problems_model_presence(presence, "presence")
  )
end

@doc """
gate: `open` or `closed` for a feature over a presence value: input `gate_problems` refuses is closed; presence off takes whenOff; a closeWhen host that is declared or reachable closes; `needs: none` opens; otherwise every requirement (`match: all`) or one (`match: any`) must be met at the trust level, and an unmet gate where a candidate host is blind takes whenBlind.

    gate({"needs" => "any"}, {"enabled" => false}) #=> "closed"
"""
def gate(feature, presence)
  f = feature or {}
  p = presence or {}
  hosts = p["hosts"] or []
  trust = f["trust"] or "reachable"
  needs = f["needs"]
  reqs = if needs == "any"
    [:any]
  elsif list?(needs)
    needs
  else
    []
  end
  met? = (req) -> any?((h) -> meets?(h["state"], trust), candidates(req, hosts))
  closing = any?(
    fn(h)
      member?(h["host"], f["closeWhen"] or []) and
        member?(h["state"], %w[declared reachable])
    end,
    hosts
  )
  if gate_problems(feature, presence) != []
    "closed"
  elsif p["enabled"] == false
    f["whenOff"] or "closed"
  elsif closing
    "closed"
  elsif needs == "none"
    "open"
  elsif not empty?(reqs) and
      (
        f["match"] == "any" and any?(met?, reqs) or
        f["match"] != "any" and every?(met?, reqs)
      )
    "open"
  elsif any?(
    fn(req)
      not met?(req) and
        any?((h) -> h["state"] == "blind", candidates(req, hosts))
    end,
    reqs
  )
    f["whenBlind"] or "closed"
  else
    "closed"
  end
end

test "presence off takes whenOff, a closing host closes, and needs none opens"
  off = {
    "enabled" => false,
    "probes" => {"passive" => true, "active" => false},
    "hosts" => []
  }
  assert gate({"needs" => "any"}, off) == "closed"
  assert gate({"needs" => "any", "whenOff" => "open"}, off) == "open"
  session = {
    "enabled" => true,
    "probes" => {"passive" => true, "active" => false},
    "hosts" => [{"host" => SESSION, "state" => "declared"}]
  }
  assert gate({"needs" => "none", "closeWhen" => [SESSION]}, session) ==
    "closed"
  assert gate({"needs" => "none"}, session) == "open"
  assert gate({"needs" => "any", "trust" => "declared"}, session) == "closed"
  assert gate(nil, nil) == "closed"
end

test "a requirement is met by name, grade or model at the trust level; match any needs one; blind takes whenBlind"
  hosts = {
    "enabled" => true,
    "probes" => {"passive" => true, "active" => false},
    "hosts" => [
      {"host" => "socket", "state" => "reachable", "grades" => ["ergo"]},
      {"host" => "claude", "state" => "blind", "models" => ["claude-opus-5-5"]}
    ]
  }
  assert gate({"needs" => ["ergo"]}, hosts) == "open"
  assert gate({"needs" => %w[ergo claude-opus-5-5]}, hosts) == "closed"
  assert gate({"needs" => %w[ergo claude], "match" => "any"}, hosts) == "open"
  assert gate({"needs" => ["claude"], "whenBlind" => "open"}, hosts) == "open"
  assert gate({"needs" => ["frontier"], "whenBlind" => "open"}, hosts) ==
    "closed"
  assert meets?("over-budget", "declared") == false
  assert meets?("declared", "declared")
end

test "input the contract refuses closes the gate, and the problems name their paths"
  presence = {
    "enabled" => true,
    "probes" => {"passive" => true, "active" => false},
    "hosts" => []
  }
  assert gate_problems({"needs" => "none"}, presence) == []
  assert gate({"needs" => "none", "match" => "most"}, presence) == "closed"
  assert gate_problems({"needs" => "none", "match" => "most"}, presence) ==
    ["feature.match is one of all, any"]
  assert gate(
    {"needs" => "none"},
    assoc(presence, "hosts", [{"host" => "x", "state" => "declared"}])
  ) == "closed"
end
