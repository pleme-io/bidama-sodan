@moduledoc """
sodan-contract: the BLAKE3 of every model-socket contract file, written to `spec/CONTRACT.b3` (one `<hex>  <path>` line per file, b3sum's format) so each generated library can record the contract it was built from. `--check` writes nothing and exits 1 when the file differs from the spec, so a spec edit without a regeneration fails. Exit 0 fresh or written, 1 stale, 2 error; a JSON receipt on stdout.

Usage: `sodan-contract [--check] [--spec DIR]` (DIR defaults to `spec`).
"""

use("retsu", %i[first last])

@doc """
contract_files: the contract files under a spec directory, as paths relative to it: the schema, then every vector file by name.

    contract_files("/sodan-contract-absent") #=> ["model-socket.schema.yaml"]
"""
def contract_files(spec_dir)
  vectors = path_join(spec_dir, "vectors")
  found = if is_dir?(vectors)
    filter((p) -> ends_with?(p, ".json"), ls(vectors))
  else
    []
  end
  append(
    ["model-socket.schema.yaml"],
    sort_keyed((p) -> p, map((p) -> "vectors/#{last(split(p, "/"))}", found))
  )
end

@doc """
digest: the CONTRACT.b3 text for a spec directory: one `<blake3 hex>  <path>` line per contract file. A missing file raises.

    starts_with?(to_s(digest("/sodan-contract-absent") rescue "raised"), "raised") #=> true
"""
def digest(spec_dir)
  unlines(
    map(
      (p) -> "#{blake3_hex(read_bytes(path_join(spec_dir, p)))}  #{p}",
      contract_files(spec_dir)
    )
  )
end

@doc """
receipt_files: the receipt's file rows for a digest text.

    receipt_files(unlines(["ab  x"])) #=> [{"path" => "x", "b3" => "ab"}]
"""
def receipt_files(text)
  map(
    fn(line)
      parts = split(line, "  ")
      {"path" => parts[1], "b3" => first(parts)}
    end,
    filter((l) -> l != "", split(text, line_break))
  )
end

@doc """
contract: one run over a spec directory, as {code:, receipt:}. In `:write` mode it writes CONTRACT.b3; in `:check` mode it compares and writes nothing. code is 0 fresh or written, 1 stale, 2 error.

    contract("/sodan-contract-absent", :check)[:code] #=> 2
"""
def contract(spec_dir, mode)
  target = path_join(spec_dir, "CONTRACT.b3")
  base = {"tool" => "sodan-contract", "mode" => to_s(mode), "spec" => spec_dir}
  text = digest(spec_dir) rescue nil
  if text.nil?
    {
      code: 2,
      receipt: assoc(
        assoc(base, "outcome", "error"),
        "why",
        "a contract file under #{spec_dir} is missing or unreadable"
      )
    }
  else
    done = assoc(
      assoc(base, "files", receipt_files(text)),
      "contract_b3",
      blake3_hex(text)
    )
    if mode == :write
      write_file(target, text)
      {code: 0, receipt: assoc(done, "outcome", "written")}
    else
      held = read_file(target) rescue nil
      if held == text
        {code: 0, receipt: assoc(done, "outcome", "fresh")}
      else
        {
          code: 1,
          receipt: assoc(
            assoc(done, "outcome", "stale"),
            "why",
            "#{target} differs from the spec; run sodan-contract"
          )
        }
      end
    end
  end
end

@doc """
options: the run a command line asks for: {mode:, spec:}, or {error:} for an argument it does not take.

    options(["--check"])[:mode] #=> :check
"""
def options(args)
  walk = fn(rest, acc)
    if empty?(rest)
      acc
    elsif first(rest) == "--check"
      walk(drop(1, rest), assoc(acc, :mode, :check))
    elsif first(rest) == "--spec" and length(rest) > 1
      walk(drop(2, rest), assoc(acc, :spec, rest[1]))
    else
      {error: "sodan-contract takes [--check] [--spec DIR], not #{first(rest)}"}
    end
  end
  walk(args, {mode: :write, spec: "spec"})
end

@doc """
main: Checks the contract of a model route, prints a receipt, and exits by it.
"""
def main()
  o = options(argv)
  r = if o[:error] != nil
    {
      code: 2,
      receipt: {
        "tool" => "sodan-contract",
        "outcome" => "error",
        "why" => o[:error]
      }
    }
  else
    contract(o[:spec], o[:mode])
  end
  write_stdout(unlines([json_stringify(r[:receipt])]))
  exit_with(r[:code])
end

test "the committed CONTRACT.b3 is fresh against the spec", {
  kind: :integration,
  allow: %i[environment filesystem]
}
  r = contract(path_join(getenv("GEN_ROOT", "."), "spec"), :check)
  assert r[:receipt]["why"].nil?
  assert r[:code] == 0
  assert r[:receipt]["outcome"] == "fresh"
  assert map((f) -> f["path"], r[:receipt]["files"]) ==
    %w[
      model-socket.schema.yaml
      vectors/gate.json
      vectors/presence.json
      vectors/provider.json
      vectors/request.json
      vectors/roundtrip.json
    ]
end

test "a spec edit without a regeneration is stale, a regeneration is fresh, and a missing spec is an error", {
  kind: :integration,
  allow: [:filesystem]
}
  d = temp_dir("sodan-contract")
  mkdir_p(path_join(d, "vectors"))
  write_file(path_join(d, "model-socket.schema.yaml"), "title: x")
  write_file(path_join(d, "vectors", "a.json"), "{}")
  write_file(path_join(d, "vectors", "notes.txt"), "not a vector")
  assert contract(d, :check)[:code] == 1
  written = contract(d, :write)
  assert written[:code] == 0
  assert written[:receipt]["outcome"] == "written"
  assert contract(d, :check)[:code] == 0
  assert read_file(path_join(d, "CONTRACT.b3")) ==
    unlines(
      [
        "#{blake3_hex("title: x")}  model-socket.schema.yaml",
        "#{blake3_hex("{}")}  vectors/a.json"
      ]
    )
  write_file(path_join(d, "vectors", "a.json"), "{\"x\":1}")
  stale = contract(d, :check)
  assert stale[:code] == 1
  assert stale[:receipt]["outcome"] == "stale"
  rm_rf(path_join(d, "model-socket.schema.yaml"))
  assert contract(d, :check)[:code] == 2
  rm_rf(d)
end

test "options read --check and --spec, and refuse anything else"
  assert options([]) == {mode: :write, spec: "spec"}
  assert options(%w[--spec s --check]) == {mode: :check, spec: "s"}
  assert options(["--spec"])[:error] != nil
  assert options(["-x"])[:error] ==
    "sodan-contract takes [--check] [--spec DIR], not -x"
end
