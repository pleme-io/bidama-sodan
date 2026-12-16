@moduledoc """
sodan::anthropic — the Anthropic Messages API transport, beside sodan::bedrock. It maps one socket request and its route to a Messages request and maps the provider's answer back to the socket's outcome set; every provider difference stays here. The wire is injected, so tests spend nothing. The key is read from a file at the wire and goes only into the request headers: never into a body, a response, a ledger row or an error.

    body_of({"messages" => [], "budget" => {"max_output_tokens" => 8}}, {model: "m"})["max_tokens"] #=> 8
"""

use("moji", [:slice_chars])
use("retsu", %i[find_first first flat_map is_empty])

@doc """
ENDPOINT: the Messages API URL every request posts to.

    ENDPOINT #=> "https://api.anthropic.com/v1/messages"
"""
ENDPOINT = "https://api.anthropic.com/v1/messages"

@doc """
API_VERSION: the `anthropic-version` header the adapter sends.

    API_VERSION #=> "2023-06-01"
"""
API_VERSION = "2023-06-01"

@doc """
FALLBACK_BETA: the `anthropic-beta` header a provider-default fallback needs.

    FALLBACK_BETA #=> "server-side-fallback-2026-07-01"
"""
FALLBACK_BETA = "server-side-fallback-2026-07-01"

@doc """
ADAPTER: the adapter name and version a response's provenance names.

    ADAPTER #=> "sodan/anthropic@1.2"
"""
ADAPTER = "sodan/anthropic@1.2"

@doc """
DEPTHS: the reasoning depths `ext.provider.depth` may name, each sent as `output_config.effort`.

    DEPTHS #=> %w[low medium high max]
"""
DEPTHS = %w[low medium high max]

@doc """
NOT_PROVISIONED: why a call is blind when no key file is readable.

    NOT_PROVISIONED #=> "anthropic key not provisioned"
"""
NOT_PROVISIONED = "anthropic key not provisioned"

@doc """
provider_ext: the `ext.provider` map of a request, {} when it carries none.

    provider_ext({"ext" => {"provider" => {"depth" => "high"}}})["depth"] #=> "high"
"""
def provider_ext(env)
  e = env["ext"]
  if map?(e) and map?(e["provider"])
    e["provider"]
  else
    {}
  end
end

@doc """
depth_of: the effort a request asks for, `medium` when it names none.

    depth_of({}) #=> "medium"
"""
def depth_of(env)
  provider_ext(env)["depth"] or "medium"
end

@doc """
block_of: one socket content block as a Messages content block: text, tool_use and tool_result keep their fields.

    block_of({"type" => "text", "text" => "hi"}) #=> {"type" => "text", "text" => "hi"}
"""
def block_of(b)
  case b["type"]
  when "tool_use"
    {
      "type" => "tool_use",
      "id" => b["id"],
      "name" => b["name"],
      "input" => b["input"] or {}
    }
  when "tool_result"
    {
      "type" => "tool_result",
      "tool_use_id" => b["tool_use_id"],
      "content" => b["text"] or "",
      "is_error" => b["is_error"] == true
    }
  else
    {"type" => "text", "text" => b["text"] or ""}
  end
end

@doc """
system_of: the top-level `system` array for a request's system messages, the last block marked for the prompt cache; nil when there is none.

    system_of([{"role" => "system", "content" => [{"type" => "text", "text" => "s"}]}])[0]["cache_control"] #=> {"type" => "ephemeral"}
"""
def system_of(messages)
  blocks = flat_map(
    filter((m) -> m["role"] == "system", messages),
    fn(m)
      map(
        (b) -> {"type" => "text", "text" => b["text"] or ""},
        m["content"] or []
      )
    end
  )
  if is_empty(blocks)
    nil
  else
    n = length(blocks) - 1
    map(
      fn(i)
        if i == n
          assoc(blocks[i], "cache_control", {"type" => "ephemeral"})
        else
          blocks[i]
        end
      end,
      range(0, length(blocks))
    )
  end
end

@doc """
body_of: the Messages request body for a socket request and its route: the route's model, `max_tokens` from the budget, adaptive thinking always, `output_config.effort` from the depth, a `json_schema` format for JSON output, the system blocks, tools and the provider-default fallback. It never carries temperature, top_p, top_k, tool_choice or budget_tokens.

    body_of({"messages" => []}, {model: "m"})["thinking"] #=> {"type" => "adaptive"}
"""
def body_of(env, route)
  messages = env["messages"] or []
  output = env["output"] or {}
  config = if output["format"] == "json"
    {
      "effort" => depth_of(env),
      "format" => {"type" => "json_schema", "schema" => output["schema"] or {}}
    }
  else
    {"effort" => depth_of(env)}
  end
  turns = map(
    fn(m)
      {"role" => m["role"], "content" => map(block_of, m["content"] or [])}
    end,
    filter((m) -> m["role"] != "system", messages)
  )
  base = {
    "model" => route[:model],
    "max_tokens" => (env["budget"] or {})["max_output_tokens"] or 4096,
    "thinking" => {"type" => "adaptive"},
    "output_config" => config,
    "messages" => turns
  }
  sys = system_of(messages)
  tools = env["tools"] or []
  with_system = if sys.nil?
    base
  else
    assoc(base, "system", sys)
  end
  with_tools = if is_empty(tools)
    with_system
  else
    assoc(with_system, "tools", tools)
  end
  if fallback?(env)
    assoc(with_tools, "fallbacks", "default")
  else
    with_tools
  end
end

@doc """
fallback?: whether a request asks for the provider's own fallback (`ext.provider.fallback` is `provider_default`).

    fallback?({"ext" => {"provider" => {"fallback" => "provider_default"}}}) #=> true
"""
def fallback?(env)
  provider_ext(env)["fallback"] == "provider_default"
end

@doc """
headers_of: the request headers, without the key: the API version, the content type and the fallback beta when asked.

    length(headers_of({})) #=> 2
"""
def headers_of(env)
  base = [["anthropic-version", API_VERSION], %w[content-type application/json]]
  if fallback?(env)
    append(base, [["anthropic-beta", FALLBACK_BETA]])
  else
    base
  end
end

@doc """
stop_of: the socket stop for a provider stop_reason; a turn that ended any other way is `end`.

    stop_of("max_tokens") #=> "max_tokens"
"""
def stop_of(reason)
  case reason
  when "max_tokens"
    "max_tokens"
  when "tool_use"
    "tool_use"
  else
    "end"
  end
end

@doc """
has_key?: whether a map holds a key, even with a null value.

    has_key?({"a" => nil}, "a") #=> true
"""
def has_key?(m, k)
  map?(m) and member?(k, map(first, map_entries(m)))
end

@doc """
usage_of: the socket usage for a provider usage block, each cache count marked reported only when the provider sent it.

    usage_of({"input_tokens" => 3})["reported"] #=> {"cache_read" => false, "cache_creation" => false}
"""
def usage_of(u)
  m = u or {}
  {
    "input" => m["input_tokens"] or 0,
    "output" => m["output_tokens"] or 0,
    "cache_read" => m["cache_read_input_tokens"] or 0,
    "cache_creation" => m["cache_creation_input_tokens"] or 0,
    "reported" => {
      "cache_read" => has_key?(m, "cache_read_input_tokens"),
      "cache_creation" => has_key?(m, "cache_creation_input_tokens")
    }
  }
end

@doc """
content_of: the answer blocks a caller reads: text and tool_use kept, thinking dropped.

    content_of([{"type" => "thinking", "thinking" => ""}, {"type" => "text", "text" => "ok"}]) #=> [{"type" => "text", "text" => "ok"}]
"""
def content_of(blocks)
  flat_map(
    blocks or [],
    fn(b)
      case b["type"]
      when "text"
        [{"type" => "text", "text" => b["text"] or ""}]
      when "tool_use"
        [
          {
            "type" => "tool_use",
            "id" => b["id"],
            "name" => b["name"],
            "input" => b["input"] or {}
          }
        ]
      else
        []
      end
    end
  )
end

@doc """
provenance_of: who answered: the provider, the model it reports (the route's when it reports none), the adapter and the depth applied.

    provenance_of({}, {model: "m"}, {})["model"] #=> "m"
"""
def provenance_of(env, route, provider)
  {
    "provider" => "anthropic",
    "model" => (provider or {})["model"] or route[:model],
    "adapter" => ADAPTER,
    "depth_applied" => depth_of(env)
  }
end

@doc """
error_type: the provider's error type in an error answer, `error` when it names none.

    error_type({"error" => {"type" => "api_error"}}) #=> "api_error"
"""
def error_type(provider)
  e = (provider or {})["error"]
  if map?(e) and string?(e["type"])
    e["type"]
  else
    "error"
  end
end

@doc """
answer_of: the socket outcome for one provider answer: 200 is answered, or refused with kind safety on a refusal stop; 429, 5xx, 529 and 401 are blind; 400 and every other status are refused bad_request. A blind why names the status and error type only, so no provider text, and no key it may echo, reaches the caller.

    answer_of({}, {model: "m"}, 529, {})["outcome"] #=> "blind"
"""
def answer_of(env, route, status, provider)
  p = provider or {}
  prov = provenance_of(env, route, p)
  if status == 200 and p["stop_reason"] == "refusal"
    category = (p["stop_details"] or {})["category"] or ""
    {
      "outcome" => "refused",
      "refusal" => {
        "kind" => "safety",
        "why" => "the model refused (#{category})",
        "legal" => "a request inside the provider's usage policy",
        "provider_category" => category
      },
      "usage" => usage_of(p["usage"]),
      "provenance" => prov
    }
  elsif status == 200
    {
      "outcome" => "answered",
      "answer" => {
        "content" => content_of(p["content"]),
        "stop" => stop_of(p["stop_reason"])
      },
      "usage" => usage_of(p["usage"]),
      "provenance" => prov
    }
  elsif status == 429 or status == 401 or status >= 500
    {
      "outcome" => "blind",
      "why" => "anthropic http #{to_s(status)} #{error_type(p)}",
      "provenance" => prov
    }
  else
    message = (p["error"] or {})["message"] or ""
    {
      "outcome" => "refused",
      "refusal" => {
        "kind" => "bad_request",
        "why" => "anthropic http #{to_s(status)} #{error_type(p)}: #{slice_chars(to_s(message), 0, 200)}",
        "legal" => "a request the Messages API accepts"
      },
      "provenance" => prov
    }
  end
end

@doc """
read_key: the key a key file holds, trimmed; nil when the path is unset, the file is missing or unreadable, or it is empty.

    read_key(nil) #=> nil
"""
def read_key(path)
  if path.nil? or path == "" or not is_file?(path)
    nil
  else
    k = trim(read_file(path)) rescue ""
    if k == ""
      nil
    else
      k
    end
  end
end

@doc """
scrub: a value with every occurrence of a secret replaced, so a provider that echoes it cannot carry it out.

    scrub({"why" => "bad k1"}, "k1") #=> {"why" => "bad [redacted]"}
"""
def scrub(value, secret)
  text = json_stringify(value)
  if secret.nil? or secret == "" or not contains?(text, secret)
    value
  else
    json_read(replace(text, secret, "[redacted]"))
  end
end

@doc """
exchange: the socket exchange for an Anthropic route: a function from a socket request to its outcome. It reads the key from `key_file` on every call (an unreadable or unset file is blind, never refused), posts the body through `wire` (a `(method, url, headers, body, timeout_ms) -> {status:, body:}` function; nil is `http_request`) and maps the answer back. A raising wire is blind and names only the error kind.

    exchange(nil, {model: "m"}, nil)({})["why"] #=> "anthropic key not provisioned"
"""
def exchange(key_file, route, wire)
  fn(env)
    key = read_key(key_file)
    if key.nil?
      {"outcome" => "blind", "why" => NOT_PROVISIONED}
    else
      send = wire or http_request
      headers = append(headers_of(env), [["x-api-key", key]])
      r = begin
        send(
          "POST",
          ENDPOINT,
          headers,
          json_write(body_of(env, route)),
          (env["budget"] or {})["deadline_ms"] or 300_000
        )
      rescue e
        {status: 0, raised: to_s(e.kind)}
      end
      answered = if r[:status] == 0
        {
          "outcome" => "blind",
          "why" => "anthropic wire raised #{r[:raised]}",
          "provenance" => provenance_of(env, route, {})
        }
      else
        parsed = json_read(r[:body] or "") rescue {}
        answer_of(
          env,
          route,
          r[:status],
          if map?(parsed)
            parsed
          else
            {}
          end
        )
      end
      scrub(answered, key)
    end
  end
end

test "the body carries the route's model, the budget's max_tokens, adaptive thinking and medium effort, and no sampling knob"
  env = {
    "messages" => [
      {"role" => "system", "content" => [{"type" => "text", "text" => "a"}]},
      {"role" => "system", "content" => [{"type" => "text", "text" => "b"}]},
      {"role" => "user", "content" => [{"type" => "text", "text" => "hi"}]}
    ],
    "budget" => {"max_output_tokens" => 9}
  }
  b = body_of(env, {model: "claude-opus-5-5"})
  assert b["model"] == "claude-opus-5-5"
  assert b["max_tokens"] == 9
  assert b["output_config"] == {"effort" => "medium"}
  assert b["system"] ==
    [
      {"type" => "text", "text" => "a"},
      {
        "type" => "text",
        "text" => "b",
        "cache_control" => {"type" => "ephemeral"}
      }
    ]
  assert b["messages"] ==
    [{"role" => "user", "content" => [{"type" => "text", "text" => "hi"}]}]
  keys = map(first, map_entries(b))
  assert every?(
    (k) -> not member?(k, keys),
    %w[temperature top_p top_k tool_choice budget_tokens fallbacks tools]
  )
  assert body_of({}, {model: "m"})["max_tokens"] == 4096
  assert body_of({}, {model: "m"})["system"].nil?
end

test "a depth, a JSON schema, tools and the provider fallback each reach the body, and the fallback adds its beta header"
  env = {
    "messages" => [
      {
        "role" => "assistant",
        "content" => [
          {
            "type" => "tool_use",
            "id" => "t",
            "name" => "f",
            "input" => {"a" => 1}
          }
        ]
      },
      {
        "role" => "user",
        "content" => [
          {"type" => "tool_result", "tool_use_id" => "t", "text" => "r"}
        ]
      }
    ],
    "output" => {"format" => "json", "schema" => {"type" => "object"}},
    "tools" => [{"name" => "f", "input_schema" => {"type" => "object"}}],
    "ext" => {
      "provider" => {"depth" => "max", "fallback" => "provider_default"}
    }
  }
  b = body_of(env, {model: "m"})
  assert b["output_config"] ==
    {
      "effort" => "max",
      "format" => {"type" => "json_schema", "schema" => {"type" => "object"}}
    }
  assert b["fallbacks"] == "default"
  assert b["tools"] == env["tools"]
  assert b["messages"][1]["content"][0] ==
    {
      "type" => "tool_result",
      "tool_use_id" => "t",
      "content" => "r",
      "is_error" => false
    }
  assert member?(["anthropic-beta", FALLBACK_BETA], headers_of(env))
  assert not member?("anthropic-beta", map(first, headers_of({})))
  assert depth_of({"ext" => "x"}) == "medium"
end

test "an answer drops thinking, maps each stop, and reports cache counts only when sent"
  a = answer_of(
    {},
    {model: "r"},
    200,
    {
      "content" => [
        {"type" => "redacted_thinking", "data" => "x"},
        {"type" => "text", "text" => "ok"}
      ],
      "stop_reason" => "end_turn",
      "usage" => {
        "input_tokens" => 2,
        "output_tokens" => 1,
        "cache_read_input_tokens" => 0
      }
    }
  )
  assert a["outcome"] == "answered"
  assert a["answer"] ==
    {"content" => [{"type" => "text", "text" => "ok"}], "stop" => "end"}
  assert a["usage"]["reported"] ==
    {"cache_read" => true, "cache_creation" => false}
  assert a["provenance"]["model"] == "r"
  assert a["provenance"]["depth_applied"] == "medium"
  assert stop_of("tool_use") == "tool_use"
  assert stop_of("stop_sequence") == "end"
  assert stop_of(nil) == "end"
  assert usage_of(nil)["input"] == 0
end

test "a refusal is safety with the provider's category; overload, server, rate and auth errors are blind; a bad request is refused"
  r = answer_of(
    {},
    {model: "m"},
    200,
    {
      "content" => [],
      "stop_reason" => "refusal",
      "stop_details" => {"category" => "cyber"}
    }
  )
  assert r["refusal"]["kind"] == "safety"
  assert r["refusal"]["provider_category"] == "cyber"
  assert get(
    answer_of({}, {model: "m"}, 200, {"stop_reason" => "refusal"})["refusal"],
    "provider_category"
  ) == ""
  assert map(
    (s) -> answer_of({}, {model: "m"}, s, {})["outcome"],
    [429, 401, 500, 529]
  ) == %w[blind blind blind blind]
  auth = answer_of(
    {},
    {model: "m"},
    401,
    {
      "error" => {
        "type" => "authentication_error",
        "message" => "invalid x-api-key k"
      }
    }
  )
  assert auth["why"] == "anthropic http 401 authentication_error"
  bad = answer_of(
    {},
    {model: "m"},
    400,
    {"error" => {"type" => "invalid_request_error", "message" => "bad"}}
  )
  assert bad["refusal"]["kind"] == "bad_request"
  assert contains?(bad["refusal"]["why"], "bad")
  assert answer_of({}, {model: "m"}, 404, nil)["outcome"] == "refused"
  assert error_type({"error" => "x"}) == "error"
end

test "the exchange reads the key file at the wire, sends it only as a header, and never lets it out", {
  kind: :integration,
  allow: [:filesystem]
}
  d = temp_dir("sodan-anthropic")
  key_file = path_join(d, "api-key")
  write_file(key_file, unlines(["planted-canary-not-a-key"]))
  seen = cell(nil)
  wire = fn(m, u, h, b, _t)
    cell_put(seen, {m:, u:, h:, b:})
    {
      status: 400,
      body: json_write(
        {
          "error" => {
            "type" => "invalid_request_error",
            "message" => "echo #{second(find_first((kv) -> first(kv) == "x-api-key", h))}"
          }
        }
      )
    }
  end
  r = exchange(key_file, {model: "m"}, wire)({"messages" => []})
  sent = cell_get(seen)
  assert sent[:m] == "POST"
  assert sent[:u] == ENDPOINT
  assert member?(%w[x-api-key planted-canary-not-a-key], sent[:h])
  assert not contains?(sent[:b], "planted-canary-not-a-key")
  assert not contains?(json_stringify(r), "planted-canary-not-a-key")
  assert contains?(r["refusal"]["why"], "[redacted]")
  raising = exchange(
    key_file,
    {model: "m"},
    (_m, _u, _h, _b, _t) -> raise(:down, "planted-canary-not-a-key")
  )({})
  assert raising["why"] == "anthropic wire raised down"
  empty = path_join(d, "empty")
  write_file(empty, "")
  assert exchange(empty, {model: "m"}, wire)({})["why"] == NOT_PROVISIONED
  assert exchange(path_join(d, "absent"), {model: "m"}, wire)({})["outcome"] ==
    "blind"
  assert read_key("").nil?
  assert scrub({"a" => 1}, nil) == {"a" => 1}
  rm_rf(d)
end

test "tool use is kept, an unset key path reads as none, and an answer that is not a JSON object is read as empty", {
  kind: :integration,
  allow: [:filesystem]
}
  assert content_of([{"type" => "tool_use", "id" => "t", "name" => "f"}]) ==
    [{"type" => "tool_use", "id" => "t", "name" => "f", "input" => {}}]
  assert read_key(nil).nil?
  binary = path_join(temp_dir("sodan-anthropic-binary"), "k")
  write_bytes(binary, [255, 254, 0])
  assert read_key(binary).nil?
  d = temp_dir("sodan-anthropic-body")
  key_file = path_join(d, "k")
  write_file(key_file, "k1")
  text = exchange(
    key_file,
    {model: "m"},
    (_m, _u, _h, _b, _t) -> {status: 400, body: "not json"}
  )({})
  assert text["refusal"]["why"] == "anthropic http 400 error: "
  list = exchange(
    key_file,
    {model: "m"},
    (_m, _u, _h, _b, _t) -> {status: 500, body: "[1]"}
  )({})
  assert list["why"] == "anthropic http 500 error"
  rm_rf(d)
end
