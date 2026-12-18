use(
  "sodan/conformance",
  %i[CANARY failures gate_vector provider_vector request_vector run_file]
)

@doc """
vector: the path of one contract vector file: under `$GEN_ROOT` when a nix check runs this file, else under the working directory.

    ends_with?(vector("gate.json"), "spec/vectors/gate.json") #=> true
"""
def vector(name)
  path_join(getenv("GEN_ROOT", "."), "spec", "vectors", name)
end

test "every request vector holds: the socket refuses exactly the problems each case names", {
  kind: :integration,
  allow: %i[environment filesystem]
}
  results = run_file(vector("request.json"))
  assert length(results) == 13
  assert failures(results) == []
end

test "every provider vector holds on both adapters: the provider-difference table as a test", {
  kind: :integration,
  allow: %i[clock environment filesystem network]
}
  results = run_file(vector("provider.json"))
  assert length(results) == 17
  assert failures(results) == []
  assert length(filter((r) -> contains?(r["id"], "bedrock"), results)) == 6
end

test "every roundtrip vector holds: a missing list and an empty list stay apart", {
  kind: :integration,
  allow: %i[environment filesystem]
}
  results = run_file(vector("roundtrip.json"))
  assert length(results) == 2
  assert failures(results) == []
end

test "every gate vector holds", {
  kind: :integration,
  allow: %i[environment filesystem]
}
  results = run_file(vector("gate.json"))
  assert length(results) == 14
  assert failures(results) == []
end

test "the runner says no: a wrong body, a present absent key, a leaked canary and a wrong gate each fail", {
  kind: :integration,
  allow: %i[clock environment filesystem network]
}
  doc = json_read(read_file(vector("provider.json")))
  d = temp_dir("sodan-conformance-red")
  key_file = path_join(d, "api-key")
  write_file(key_file, CANARY)
  first_case = doc["cases"][0]
  wrong = assoc(first_case, "expect", {"model" => "other"})
  assert not provider_vector(doc["base"], doc["routes"], wrong, key_file)["ok"]
  present = assoc(first_case, "absent", ["thinking"])
  assert get(
    provider_vector(doc["base"], doc["routes"], present, key_file),
    "why"
  ) == ["body carries thinking"]
  header = assoc(first_case, "headers", {"anthropic-beta" => "x"})
  assert not provider_vector(doc["base"], doc["routes"], header, key_file)["ok"]
  leaky = {
    "id" => "leak",
    "direction" => "response",
    "route" => "claude",
    "status" => 400,
    "provider" => {
      "error" => {"type" => "invalid_request_error", "message" => "x"}
    },
    "expect" => {"outcome" => "refused"},
    "never_contains" => ["[redacted]"]
  }
  assert provider_vector(doc["base"], doc["routes"], leaky, key_file)["why"] ==
    ["the response or ledger carries [redacted]"]
  assert not get(
    gate_vector(
      {
        "id" => "g",
        "feature" => {"needs" => "none"},
        "presence" => {
          "enabled" => true,
          "probes" => {"passive" => true, "active" => false},
          "hosts" => []
        },
        "expect" => "closed"
      }
    ),
    "ok"
  )
  assert not get(
    request_vector(
      doc["base"],
      {"id" => "r", "patch" => {"egress" => "x"}, "expect" => {"valid" => true}}
    ),
    "ok"
  )
  rm_rf(d)
end
