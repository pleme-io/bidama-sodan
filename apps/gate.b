@moduledoc """
sodan-gate: the model-socket contract gate. Every program reaches a model through the socket, so outside the adapters a provider SDK import, a provider endpoint literal or a `via` set to direct is a finding. It scans source files (.b .rs .go .py .ts .nix .yaml .toml .json) under each root, and allows the adapters, tests and vectors, and the sites a baseline file lists by path and kind. The baseline is a ratchet: an entry that no longer matches a finding is stale and fails the run, so the baseline only shrinks. Exit 0 clean, 1 findings or stale entries, 2 error; a JSON receipt on stdout.

Usage: `sodan-gate [--baseline FILE] ROOT...`; the baseline is JSON `{"sites": [{"path": "<root name>/<path>", "kind": "sdk" | "endpoint" | "direct"}]}`.
"""

use("retsu", %i[first last])

@doc """
EXTENSIONS: the file kinds the gate reads.

    member?(".b", EXTENSIONS) #=> true
"""
EXTENSIONS = %w[.b .rs .go .py .ts .nix .yaml .toml .json]

@doc """
SKIPPED: the directory names the gate never enters: version control, build output and vendored trees.

    member?("node_modules", SKIPPED) #=> true
"""
SKIPPED = %w[.git .direnv node_modules target vendor dist result]

@doc """
NEEDLES: each finding kind with the text that marks it: a provider SDK import or dependency, a provider endpoint, and a direct `via`.

    first(first(NEEDLES)) #=> "sdk"
"""
NEEDLES = [
  ["sdk", "import anthropic"],
  ["sdk", "from anthropic import"],
  ["sdk", "from anthropic."],
  %w[sdk @anthropic-ai/],
  %w[sdk anthropic-sdk-go],
  ["sdk", "\"anthropic>="],
  ["sdk", "\"anthropic=="],
  ["sdk", "anthropic = \""],
  %w[sdk bedrockruntime],
  %w[sdk client-bedrock-runtime],
  ["sdk", "import openai"],
  ["sdk", "from openai import"],
  %w[sdk github.com/openai/openai-go],
  ["sdk", "\"openai\":"],
  ["sdk", "\"openai>="],
  ["sdk", "openai = \""],
  %w[sdk async-openai],
  %w[endpoint api.anthropic.com],
  %w[endpoint bedrock-runtime],
  %w[endpoint api.openai.com],
  ["direct", "via: direct"],
  ["direct", "via: \"direct\""],
  ["direct", "via = \"direct\""],
  ["direct", "\"via\": \"direct\""],
  ["direct", "\"via\" => \"direct\""]
]

@doc """
ADAPTERS: the paths, relative to a root, where provider names belong: the adapters, the vectors, and this gate's own needle table.

    member?("spec/vectors/", ADAPTERS) #=> true
"""
ADAPTERS = %w[
  bidamas/sodan/anthropic/
  bidamas/sodan/bedrock/
  spec/vectors/
  apps/gate.b
]

@doc """
test_path?: whether a root-relative path is a test: a tests or testdata directory, or a test file by its name.

    test_path?("pkg/client_test.go") #=> true
"""
def test_path?(rel)
  parts = split(rel, "/")
  name = last(parts)
  any?((p) -> member?(p, %w[test tests __tests__ testdata]), parts) or
    any?(
      (s) -> ends_with?(name, s),
      %w[_test.go _test.py _test.b .test.ts .spec.ts _spec.rb]
    ) or
    starts_with?(name, "test_")
end

@doc """
allowed_path?: whether a root-relative path may name a provider: an adapter or a test.

    allowed_path?("bidamas/sodan/anthropic/anthropic.b") #=> true
"""
def allowed_path?(rel)
  any?((a) -> starts_with?(rel, a), ADAPTERS) or test_path?(rel)
end

@doc """
source?: whether a path is a file kind the gate reads.

    source?("a/b.nix") #=> true
"""
def source?(path)
  any?((e) -> ends_with?(path, e), EXTENSIONS)
end

@doc """
files_under: every source file under a directory, root-relative and in name order, skipping the SKIPPED directories, `result` links and every hidden directory but `.github`.

    files_under("/sodan-gate-absent") #=> []
"""
def files_under(root)
  walk = fn(dir, rel)
    if not is_dir?(dir)
      []
    else
      retsu::flat_map(
        ls(dir),
        fn(p)
          name = last(split(p, "/"))
          r = if rel == ""
            name
          else
            "#{rel}/#{name}"
          end
          if is_dir?(p)
            if member?(name, SKIPPED) or
                starts_with?(name, "result") or
                starts_with?(name, ".") and name != ".github"
              []
            else
              walk(p, r)
            end
          elsif source?(name)
            [r]
          else
            []
          end
        end
      )
    end
  end
  walk(root, "")
end

@doc """
test_lines: for the lines of a blue file, whether each sits inside a top-level `test` block, which is a test beside the code.

    test_lines(["def f()", "end"]) #=> [false, false]
"""
def test_lines(lines)
  first(
    reduce(
      fn(acc, line)
        inside = acc[1] or starts_with?(line, "test \"")
        [append(acc[0], [inside]), inside and line != "end"]
      end,
      [[], false],
      lines
    )
  )
end

@doc """
findings_in: the findings in one file's text: each line that carries a needle, as {path, line, kind, needle}, with lines in a blue file's test blocks left out.

    findings_in("a.py", "x#{line_break}import openai") #=> [{"path" => "a.py", "line" => 2, "kind" => "sdk", "needle" => "import openai"}]
"""
def findings_in(rel, text)
  present = filter((n) -> contains?(text, n[1]), NEEDLES)
  if empty?(present)
    []
  else
    lines = split(text, line_break)
    in_test = if ends_with?(rel, ".b")
      test_lines(lines)
    else
      map((_l) -> false, lines)
    end
    retsu::flat_map(
      range(0, length(lines)),
      fn(i)
        if in_test[i]
          []
        else
          map(
            fn(n)
              {"path" => rel, "line" => i + 1, "kind" => n[0], "needle" => n[1]}
            end,
            filter((n) -> contains?(lines[i], n[1]), present)
          )
        end
      end
    )
  end
end

@doc """
scan_root: the findings under one root and the count of files read, each path prefixed with the root's name; allowed paths are read but never reported.

    scan_root("/sodan-gate-absent")[:files] #=> 0
"""
def scan_root(root)
  name = last(filter((p) -> p != "" and p != ".", split(root, "/"))) or "."
  files = files_under(root)
  found = retsu::flat_map(
    filter((rel) -> not allowed_path?(rel), files),
    fn(rel)
      text = read_file(path_join(root, rel)) rescue ""
      map(
        (f) -> assoc(f, "path", "#{name}/#{f["path"]}"),
        findings_in(rel, text)
      )
    end
  )
  {files: length(files), findings: found}
end

@doc """
judged: a scan against a baseline: findings the baseline lists by path and kind are baselined, the rest are open, and a baseline entry that matches no finding is stale. code 0 when nothing is open or stale, else 1.

    judged([], [{"path" => "r/a", "kind" => "sdk"}])[:code] #=> 1
"""
def judged(findings, baseline)
  listed? = fn(f)
    any?((b) -> b["path"] == f["path"] and b["kind"] == f["kind"], baseline)
  end
  open = filter((f) -> not listed?(f), findings)
  stale = filter(
    fn(b)
      not any?(
        (f) -> f["path"] == b["path"] and f["kind"] == b["kind"],
        findings
      )
    end,
    baseline
  )
  {
    code: if empty?(open) and empty?(stale)
      0
    else
      1
    end,
    open:,
    baselined: length(findings) - length(open),
    stale:
  }
end

@doc """
gate_run: one run over roots with a baseline path (nil for none), as {code:, receipt:}; a root that is not a directory or an unreadable baseline is an error, code 2.

    gate_run([], nil)[:code] #=> 2
"""
def gate_run(roots, baseline_path)
  base = {
    "tool" => "sodan-gate",
    "contract" => "model-socket",
    "roots" => roots
  }
  baseline = if baseline_path.nil?
    []
  else
    json_read(read_file(baseline_path))["sites"] rescue nil
  end
  missing = filter((r) -> not is_dir?(r), roots)
  if empty?(roots) or not empty?(missing) or not list?(baseline)
    {
      code: 2,
      receipt: overlay_why(
        base,
        if empty?(roots)
          "no root given"
        elsif not empty?(missing)
          "not a directory: #{join(missing, ", ")}"
        else
          "the baseline #{baseline_path} is not JSON with a sites list"
        end
      )
    }
  else
    scans = map(scan_root, roots)
    all = retsu::flat_map(scans, (s) -> s[:findings])
    j = judged(all, baseline)
    {
      code: j[:code],
      receipt: assoc(
        assoc(
          assoc(
            assoc(
              assoc(
                base,
                "files_scanned",
                reduce((a, s) -> a + s[:files], 0, scans)
              ),
              "findings",
              j[:open]
            ),
            "baselined",
            j[:baselined]
          ),
          "stale",
          j[:stale]
        ),
        "outcome",
        if j[:code] == 0
          "clean"
        else
          "findings"
        end
      )
    }
  end
end

@doc """
overlay_why: an error receipt: the base with outcome error and why.

    overlay_why({}, "x")["outcome"] #=> "error"
"""
def overlay_why(base, why)
  assoc(assoc(base, "outcome", "error"), "why", why)
end

@doc """
options: the run a command line asks for: {roots:, baseline:}, or {error:} for a flag it does not take.

    options(["--baseline", "b.json", "r"]) #=> {roots: ["r"], baseline: "b.json"}
"""
def options(args)
  walk = fn(rest, acc)
    if empty?(rest)
      acc
    elsif first(rest) == "--baseline" and length(rest) > 1
      walk(drop(2, rest), assoc(acc, :baseline, rest[1]))
    elsif starts_with?(first(rest), "--")
      {error: "sodan-gate takes [--baseline FILE] ROOT..., not #{first(rest)}"}
    else
      walk(
        drop(1, rest),
        assoc(acc, :roots, append(acc[:roots], [first(rest)]))
      )
    end
  end
  walk(args, {roots: [], baseline: nil})
end

@doc """
main: Checks that no program reaches a model past the door, and exits by it.
"""
def main()
  o = options(argv)
  r = if o[:error] != nil
    {code: 2, receipt: overlay_why({"tool" => "sodan-gate"}, o[:error])}
  else
    gate_run(o[:roots], o[:baseline])
  end
  write_stdout(unlines([json_stringify(r[:receipt])]))
  exit_with(r[:code])
end

test "this repository is clean: provider names live only in the adapters, the tests and the vectors", {
  kind: :integration,
  allow: %i[environment filesystem]
}
  r = gate_run([getenv("GEN_ROOT", ".")], nil)
  assert r[:receipt]["findings"] == []
  assert r[:code] == 0
  assert r[:receipt]["files_scanned"] > 0
end

test "the gate finds an SDK import, an endpoint and a direct via outside the adapters, allows tests and adapters, and ratchets its baseline", {
  kind: :integration,
  allow: [:filesystem]
}
  d = temp_dir("sodan-gate")
  root = path_join(d, "repo")
  mkdir_p(path_join(root, "src"))
  mkdir_p(path_join(root, "tests"))
  mkdir_p(path_join(root, "bidamas", "sodan", "anthropic"))
  mkdir_p(path_join(root, "node_modules", "x"))
  write_file(
    path_join(root, "src", "a.py"),
    unlines(["import os", "import anthropic"])
  )
  write_file(
    path_join(root, "src", "b.ts"),
    unlines(["const u = \"https://api.openai.com/v1\""])
  )
  write_file(
    path_join(root, "src", "c.yaml"),
    unlines(["claude:", "  via: direct"])
  )
  write_file(path_join(root, "src", "d.md"), "import anthropic")
  write_file(path_join(root, "tests", "e.py"), "import anthropic")
  write_program(
    path_join(root, "bidamas", "sodan", "anthropic", "f.b"),
    "\"api.anthropic.com\""
  )
  write_file(
    path_join(root, "node_modules", "x", "g.json"),
    "\"@anthropic-ai/sdk\""
  )
  write_program(
    path_join(root, "src", "h.b"),
    unlines(["def f()", "end", "test \"t\"", "  \"api.anthropic.com\"", "end"])
  )
  r = gate_run([root], nil)
  assert r[:code] == 1
  assert map(
    (f) -> [f["path"], f["line"], f["kind"]],
    r[:receipt]["findings"]
  ) ==
    [
      ["repo/src/a.py", 2, "sdk"],
      ["repo/src/b.ts", 1, "endpoint"],
      ["repo/src/c.yaml", 2, "direct"]
    ]
  assert r[:receipt]["files_scanned"] == 6
  baseline = path_join(d, "baseline.json")
  write_file(
    baseline,
    json_stringify(
      {
        "sites" => [
          {"path" => "repo/src/a.py", "kind" => "sdk"},
          {"path" => "repo/src/b.ts", "kind" => "endpoint"},
          {"path" => "repo/src/c.yaml", "kind" => "direct"}
        ]
      }
    )
  )
  held = gate_run([root], baseline)
  assert held[:code] == 0
  assert held[:receipt]["baselined"] == 3
  rm_rf(path_join(root, "src", "a.py"))
  shrunk = gate_run([root], baseline)
  assert shrunk[:code] == 1
  assert shrunk[:receipt]["stale"] ==
    [{"path" => "repo/src/a.py", "kind" => "sdk"}]
  write_file(baseline, "not json")
  assert gate_run([root], baseline)[:code] == 2
  assert gate_run([path_join(d, "absent")], nil)[:receipt]["why"] ==
    "not a directory: #{path_join(d, "absent")}"
  rm_rf(d)
end

test "options read the baseline and the roots, and refuse an unknown flag; paths read as tests or adapters by name"
  assert options([]) == {roots: [], baseline: nil}
  assert options(%w[a b])[:roots] == %w[a b]
  assert options(["--x"])[:error] ==
    "sodan-gate takes [--baseline FILE] ROOT..., not --x"
  assert test_path?("x/test_y.py")
  assert test_path?("src/__tests__/a.ts")
  assert not test_path?("src/contest.py")
  assert allowed_path?("spec/vectors/provider.json")
  assert not allowed_path?("apps/serve.b")
  assert not source?("a.md")
  assert findings_in("a.b", "plain") == []
  assert judged([], [])[:code] == 0
end
