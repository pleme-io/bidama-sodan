@moduledoc """
sodan-serve: the model socket as a NATS responder. Every request on `<SODAN_SUBJECT>.<task class>` is an MSS v1 envelope; the answer goes back on its reply subject, and the one ledger row the attempt writes is published on `<SODAN_LEDGER_SUBJECT>.<task class>` with a JetStream acknowledgement, so it lands on the FACTORY stream.

The route for a class is a row of the routes file (`SODAN_ROUTES`, JSON `{"routes": {"<class>" | "*": {"provider": "bedrock" | "anthropic", "model": "<model id>"}}}`), priced by sodan's price table (an Anthropic model it does not list is priced as an estimate). A row marked `test_only` or routed `via` direct is never served: those exist for adapter conformance runs alone. Bedrock credentials are read on every call from `SODAN_AWS_DIR`, one file per AWS name, so a session that `sodan-session` replaces is picked up with no restart; a missing session answers refused, never a stale call.

The Anthropic key is read on every call from the file `SODAN_ANTHROPIC_KEY_FILE` names; unset or unreadable, the Anthropic routes answer blind and the Bedrock routes are unaffected.

Settings: SODAN_NATS_URL (nats://127.0.0.1:4222), SODAN_SUBJECT (socket.call), SODAN_QUEUE (sodan), SODAN_LEDGER_SUBJECT (factory.socket.ledger), SODAN_ROUTES, SODAN_AWS_DIR, SODAN_ANTHROPIC_KEY_FILE.
"""

use("sodan", %i[listed price_table row_for])
use("sodan/bedrock", [:credentials])
use("sodan/socket", %i[anthropic bedrock call refused])

@doc """
settings: what the responder reads from the environment.

    settings((_n, d) -> d)[:subject] #=> "socket.call"
"""
def settings(env)
  {
    nats: env("SODAN_NATS_URL", "nats://127.0.0.1:4222"),
    subject: env("SODAN_SUBJECT", "socket.call"),
    queue: env("SODAN_QUEUE", "sodan"),
    ledger: env("SODAN_LEDGER_SUBJECT", "factory.socket.ledger"),
    routes: env("SODAN_ROUTES", nil),
    aws_dir: env("SODAN_AWS_DIR", nil),
    anthropic_key: env("SODAN_ANTHROPIC_KEY_FILE", nil)
  }
end

@doc """
row_of: the socket's price row for a model, from sodan's price table.

    row_of("global.amazon.ergo-1.0")[:output_micros] #=> 3_000_000
"""
def row_of(model)
  r = row_for(price_table(listed), model)
  {
    model:,
    input_micros: r.input_micros,
    output_micros: r.output_micros,
    cache_read_micros: r.cache_read_micros
  }
end

@doc """
route_row: the routes-file row for a task class: its own, else the wildcard, else nil.

    route_row({"routes" => {"*" => {"model" => "m"}}}, "x")["model"] #=> "m"
"""
def route_row(table, task_class)
  t = table or {}
  rs = t["routes"] or {}
  own = get(rs, task_class)
  if own.nil?
    rs["*"]
  else
    own
  end
end

@doc """
aws_env: the AWS names a session directory holds, as the map `credentials` reads; an absent directory or file reads as unset.

    aws_env(nil)[:AWS_ACCESS_KEY_ID] #=> nil
"""
def aws_env(dir)
  read = fn(name)
    if dir.nil?
      nil
    else
      p = path_join(dir, name)
      if is_file?(p)
        trim(read_file(p))
      end
    end
  end
  {
    AWS_ACCESS_KEY_ID: read("AWS_ACCESS_KEY_ID"),
    AWS_SECRET_ACCESS_KEY: read("AWS_SECRET_ACCESS_KEY"),
    AWS_SESSION_TOKEN: read("AWS_SESSION_TOKEN"),
    AWS_REGION: read("AWS_REGION")
  }
end

@doc """
route_for: the socket route a row names, with the credentials settled now and the Anthropic key read from `key_file` at each call; nil for no row or a provider this responder does not speak, and a refusing route for a row routed via direct.

    route_for(nil, {}, nil) #=> nil
"""
def route_for(row, creds, wire, key_file?)
  if row.nil?
    nil
  elsif row["via"] == "direct"
    {refuse: "a route via direct is never served; the socket is the one path"}
  elsif row["provider"] == "bedrock"
    bedrock(
      creds,
      row["model"],
      row_of(row["model"]),
      wire,
      {stream: row["stream"] != false, test_only: row["test_only"] == true}
    )
  elsif row["provider"] == "anthropic"
    anthropic(
      key_file,
      row["model"],
      row_of(row["model"]) rescue nil,
      wire,
      {test_only: row["test_only"] == true}
    )
  end
end

@doc """
answer: the socket's answer to one request payload: a malformed payload is refused as a bad request; a well-formed one runs through `call` with the route its class names, and the row goes to `ledger`.

    answer("not json", nil, {}, (_r) -> nil, nil)["outcome"] #=> "refused"
"""
def answer(payload, table, creds, ledger, wire, key_file?)
  env = json_read(payload) rescue nil
  if not map?(env)
    refused(
      {"call_id" => nil},
      "bad_request",
      "the request is not JSON",
      "MSS v1 native envelope"
    )
  else
    task_class = at(env["task"], "class")
    call(
      env,
      route_for(route_row(table, task_class), creds, wire, key_file),
      ledger
    )
  end
end

@doc """
at: one field of a map that may be nil.

    at(nil, "k") #=> nil
"""
def at(m, k)
  if m.nil?
    nil
  else
    get(m, k)
  end
end

@doc """
ledger_to: A way to write a row of the ledger, kept when the stream is there and sent when it is not.
"""
def ledger_to(c, prefix)
  fn(row)
    subject = "#{prefix}.#{row["class"] or "unclassed"}"
    nats_request(c, subject, json_stringify(row), 5000) rescue
      nats_publish(c, subject, json_stringify(row))
  end
end

@doc """
serve: Answers questions one after another, without end.
"""
def serve(c, sub, s)
  m = nats_next_message(sub, 30000)
  if m != nil and m[:reply] != nil
    table = json_read(read_file(s[:routes])) rescue {}
    creds = credentials(aws_env(s[:aws_dir]))
    resp = answer(
      m[:payload],
      table,
      creds,
      ledger_to(c, s[:ledger]),
      nil,
      s[:anthropic_key]
    )
    nats_publish(c, m[:reply], json_stringify(resp))
    write_stdout(
      unlines(
        [
          "sodan-serve: #{m[:subject]} #{resp["outcome"]} tokens #{at(resp["usage"], "input") or 0}+#{at(resp["usage"], "output") or 0} micros #{at(resp["cost"], "micros") or 0}"
        ]
      )
    )
  end
  serve(c, sub, s)
end

@doc """
main: Connects to the queue, and serves it.
"""
def main()
  s = settings(getenv)
  c = nats_connect(s[:nats])
  sub = nats_subscribe(c, "#{s[:subject]}.>", s[:queue])
  write_stdout(
    unlines(["sodan-serve: #{s[:subject]}.> queue #{s[:queue]} on #{s[:nats]}"])
  )
  serve(c, sub, s)
end

test "a class with no row and no wildcard is refused no_route, and the refusal is ledgered"
  rows = cell([])
  env = {
    "socket" => "1",
    "call_id" => "c1",
    "task" => {"class" => "k"},
    "messages" => [
      {"role" => "user", "content" => [{"type" => "text", "text" => "hi"}]}
    ],
    "budget" => {
      "max_micros" => 1000,
      "max_output_tokens" => 10,
      "deadline_ms" => 1
    },
    "egress" => "remote"
  }
  r = answer(
    json_stringify(env),
    {"routes" => {}},
    {},
    (row) -> cell_put(rows, append(cell_get(rows), [row])),
    nil
  )
  assert r["refusal"]["kind"] == "no_route"
  assert cell_get(rows)[0]["class"] == "k"
end

test "the wildcard routes a class to Bedrock ergo and the answer carries tokens and a priced cost", {
  kind: :integration,
  allow: %i[clock network]
}
  rows = cell([])
  wire = fn(_m, _u, _h, _b, _t)
    {
      status: 200,
      body: "{\"output\":{\"message\":{\"content\":[{\"text\":\"ok\"}]}},\"usage\":{\"inputTokens\":1000,\"outputTokens\":2000}}"
    }
  end
  env = {
    "socket" => "1",
    "call_id" => "c2",
    "task" => {"class" => "kikkake.classify.jira-search"},
    "messages" => [
      {"role" => "user", "content" => [{"type" => "text", "text" => "hi"}]}
    ],
    "route" => {"grades" => %w[ergo frontier], "pin" => nil},
    "budget" => {
      "max_micros" => 20000,
      "max_output_tokens" => 512,
      "deadline_ms" => 1
    },
    "egress" => "remote",
    "data_class" => "private",
    "ext" => {}
  }
  creds = {
    access_key: "AKIDEXAMPLE",
    secret_key: "s",
    session_token: "t",
    region: "us-east-2"
  }
  r = answer(
    json_stringify(env),
    {
      "routes" => {
        "*" => {"provider" => "bedrock", "model" => "global.amazon.ergo-1.0"}
      }
    },
    creds,
    (row) -> cell_put(rows, append(cell_get(rows), [row])),
    wire
  )
  assert r["outcome"] == "answered"
  assert r["usage"]["input"] == 1000
  assert r["usage"]["output"] == 2000
  assert r["cost"]["micros"] == 7000
  assert cell_get(rows)[0]["cost"]["micros"] == 7000
end

test "a session directory reads as the AWS names, and no session reads as unset"
  d = temp_dir("sodan-serve")
  write_file(path_join(d, "AWS_ACCESS_KEY_ID"), unlines(["a"]))
  write_file(path_join(d, "AWS_SECRET_ACCESS_KEY"), "s")
  e = aws_env(d)
  assert e[:AWS_ACCESS_KEY_ID] == "a"
  assert e[:AWS_SESSION_TOKEN].nil?
  assert credentials(aws_env(nil))[:reason] == :no_credentials
end

test "an Anthropic row is blind with no key file and answers with one; a test-only row and a row via direct are never served", {
  kind: :integration,
  allow: %i[clock filesystem network]
}
  rows = cell([])
  ledger = (row) -> cell_put(rows, append(cell_get(rows), [row]))
  env = {
    "socket" => "1",
    "call_id" => "c3",
    "task" => {"class" => "k"},
    "messages" => [
      {"role" => "user", "content" => [{"type" => "text", "text" => "hi"}]}
    ],
    "budget" => {"max_micros" => 1000, "max_output_tokens" => 10},
    "egress" => "remote"
  }
  wire = fn(_m, _u, _h, _b, _t)
    {
      status: 200,
      body: "{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}],\"stop_reason\":\"end_turn\",\"model\":\"claude-opus-5-5\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}"
    }
  end
  table = (row) -> {"routes" => {"*" => row}}
  claude = {"provider" => "anthropic", "model" => "claude-opus-5-5"}
  payload = json_stringify(env)
  none = answer(payload, table(claude), {}, ledger, wire, nil)
  assert none["outcome"] == "blind"
  assert none["why"] == "anthropic key not provisioned"
  d = temp_dir("sodan-serve-anthropic")
  key = path_join(d, "anthropic_key")
  write_file(key, "planted-canary-not-a-key")
  ok = answer(payload, table(claude), {}, ledger, wire, key)
  assert ok["outcome"] == "answered"
  assert ok["cost"]["estimated"] == false
  only = answer(
    payload,
    table(assoc(claude, "test_only", true)),
    {},
    ledger,
    wire,
    key
  )
  assert only["refusal"]["kind"] == "no_route"
  direct = answer(
    payload,
    table(assoc(claude, "via", "direct")),
    {},
    ledger,
    wire,
    key
  )
  assert contains?(direct["refusal"]["why"], "never served")
  assert route_for({"provider" => "other"}, {}, nil).nil?
  assert length(cell_get(rows)) == 4
  assert not contains?(
    json_stringify(cell_get(rows)),
    "planted-canary-not-a-key"
  )
  rm_rf(d)
end

test "an Anthropic answer is priced by the first-party row: 1000 in, 500 out and 2000 cache reads cost 14400 micros", {
  kind: :integration,
  allow: %i[clock filesystem network]
}
  d = temp_dir("sodan-serve-priced")
  key = path_join(d, "anthropic_key")
  write_file(key, "planted-canary-not-a-key")
  env = {
    "socket" => "1",
    "call_id" => "c4",
    "task" => {"class" => "k"},
    "messages" => [
      {"role" => "user", "content" => [{"type" => "text", "text" => "hi"}]}
    ],
    "budget" => {"max_micros" => 100_000, "max_output_tokens" => 10},
    "egress" => "remote"
  }
  wire = fn(_m, _u, _h, _b, _t)
    {
      status: 200,
      body: json_write(
        {
          "content" => [{"type" => "text", "text" => "ok"}],
          "stop_reason" => "end_turn",
          "model" => "claude-opus-5-5",
          "usage" => {
            "input_tokens" => 1000,
            "output_tokens" => 500,
            "cache_read_input_tokens" => 2000
          }
        }
      )
    }
  end
  r = answer(
    json_stringify(env),
    {
      "routes" => {
        "*" => {"provider" => "anthropic", "model" => "claude-opus-5-5"}
      }
    },
    {},
    (_row) -> nil,
    wire,
    key
  )
  assert r["cost"] ==
    {"micros" => 14400, "price_row" => "claude-opus-5-5", "estimated" => false}
  assert row_of("claude-opus-5-5")[:cache_read_micros] == 200_000
  rm_rf(d)
end
