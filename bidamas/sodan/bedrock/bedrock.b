@moduledoc """
sodan::bedrock — the real transport: one consultation over Amazon Bedrock.

SigV4 lives here in blue, not behind a Rust seam, because blue can express
all of it: `hmac_hex` and `digest_hex` over sha256 carry the signing-key
chain and the canonical request, pinned against AWS's published get-vanilla
vector. `converse` speaks the Converse API — one shape for every model
family — and answers a `sodan::response` on 200 or a `sodan::refusal` as
data on anything else. Credentials arrive from the environment, never from
this file.

    sign(vanilla)[:headers][0][0] #=> "x-amz-date"
"""

use("hizuke", [:rfc3339_of_ms])
use("moji", %i[includes slice_chars])
use("retsu", %i[find_first first is_empty size])
use("settei", %i[env_of knob settle settled])
use("sodan/core", %i[refusal refusal? response response?])

@doc """
amz_now: the two spellings of one instant SigV4 needs, from epoch
milliseconds: {ymd: "20261207", iso: "20261207T234512Z"}.

    amz_now(0)[:ymd] #=> "19700101"
"""
def amz_now(ms)
  r = rfc3339_of_ms(ms)
  iso = "#{slice_chars(r, 0, 4)}#{slice_chars(r, 5, 2)}#{slice_chars(r, 8, 2)}T#{slice_chars(r, 11, 2)}#{slice_chars(r, 14, 2)}#{slice_chars(r, 17, 2)}Z"
  {ymd: slice_chars(iso, 0, 8), iso:}
end

@doc """
signing_key: the SigV4 key chain for one date, region and service, as a byte
list for the next `hmac_hex`. Each hex step decodes back to bytes because the
chain keys on bytes, not text.

    size(signing_key("20150830", "us-east-1", "service", "secret")) #=> 32
"""
def signing_key(ymd, region, service, secret_key)
  hex_decode(
    hmac_hex(
      "sha256",
      hex_decode(
        hmac_hex(
          "sha256",
          hex_decode(
            hmac_hex(
              "sha256",
              hex_decode(hmac_hex("sha256", "AWS4#{secret_key}", ymd)),
              region
            )
          ),
          service
        )
      ),
      "aws4_request"
    )
  )
end

@doc """
vanilla: the AWS Signature Version 4 test suite get-vanilla vector — GET /
against example.amazonaws.com, service "service", us-east-1, 20150830T123600Z,
empty body, minimal signed set. The port's anchor: its signature is the
published suite value.

    vanilla[:iso] #=> "20150830T123600Z"
"""
def vanilla()
  {
    method: "GET",
    host: "example.amazonaws.com",
    path: "/",
    query: "",
    payload: "",
    region: "us-east-1",
    service: "service",
    access_key: "AKIDEXAMPLE",
    secret_key: "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY",
    session_token: nil,
    ymd: "20150830",
    iso: "20150830T123600Z"
  }
end

@doc """
sign: one SigV4 signing. `s` carries method, host, path, query, payload,
region, service, access_key, secret_key, session_token (nil or text), ymd and
iso (from `amz_now`). Answers {headers:, authorization:, signature:} — the
headers to attach, host folded into the signature but not returned, the HTTP
client sets it. The signed set is host, x-amz-date and, when present,
x-amz-security-token; construction order is already their sorted order.

    starts_with?(sign(vanilla)[:authorization], "AWS4-HMAC-SHA256 ") #=> true
"""
def sign(s)
  payload_hash = digest_hex("sha256", s[:payload] or "")
  base = [["host", s[:host]], ["x-amz-date", s[:iso]]]
  signed = if s[:session_token].nil?
    base
  else
    append(base, [["x-amz-security-token", s[:session_token]]])
  end
  canonical_headers = join(
    map((h) -> unlines(["#{first(h)}:#{second(h)}"]), signed),
    ""
  )
  signed_names = join(map((h) -> first(h), signed), ";")
  canonical_request = join(
    [
      s[:method],
      s[:path],
      s[:query],
      canonical_headers,
      signed_names,
      payload_hash
    ],
    line_break
  )
  scope = "#{s[:ymd]}/#{s[:region]}/#{s[:service]}/aws4_request"
  string_to_sign = join(
    [
      "AWS4-HMAC-SHA256",
      s[:iso],
      scope,
      digest_hex("sha256", canonical_request)
    ],
    line_break
  )
  signature = hmac_hex(
    "sha256",
    signing_key(s[:ymd], s[:region], s[:service], s[:secret_key]),
    string_to_sign
  )
  {
    headers: append(
      [["x-amz-date", s[:iso]]],
      if s[:session_token].nil?
        []
      else
        [["x-amz-security-token", s[:session_token]]]
      end
    ),
    authorization: "AWS4-HMAC-SHA256 Credential=#{s[:access_key]}/#{scope}, SignedHeaders=#{signed_names}, Signature=#{signature}",
    signature:
  }
end

@doc """
credentials: the AWS facts the environment carries, as data: access_key,
secret_key, session_token (nil when the environment has none) and region
(us-east-2 when unset). A missing key or secret answers the refusal, never a
nil dereference.

    credentials({"AWS_ACCESS_KEY_ID" => nil})[:reason] #=> :no_credentials
"""
def credentials(env)
  key = env[:AWS_ACCESS_KEY_ID]
  secret = env[:AWS_SECRET_ACCESS_KEY]
  if key.nil? or secret.nil?
    refusal(
      :no_credentials,
      "the environment carries no AWS access key or secret"
    )
  else
    {
      access_key: key,
      secret_key: secret,
      session_token: env[:AWS_SESSION_TOKEN],
      region: env[:AWS_REGION] or "us-east-2"
    }
  end
end

@doc """
settings: the AWS settings a consultation reads, as a settei core model under
the app `aws`, so each knob is set by the name AWS gives it: AWS_ACCESS_KEY_ID,
AWS_SECRET_ACCESS_KEY, AWS_SESSION_TOKEN and AWS_REGION. Every knob is unset
until a layer sets it.

    settings[:region][:type] #=> :text
"""
def settings()
  {
    access_key_id: knob(
      nil,
      {type: :text, secret: true, doc: "the AWS access key id"}
    ),
    secret_access_key: knob(
      nil,
      {type: :text, secret: true, doc: "the AWS secret access key"}
    ),
    session_token: knob(
      nil,
      {type: :text, secret: true, doc: "the AWS session token, when one"}
    ),
    region: knob(nil, {type: :text, doc: "the AWS region of the Bedrock plane"})
  }
end

@doc """
env_from: the map `credentials` reads, from a settled `settings`.

    env_from({access_key_id: "k", secret_access_key: "s", session_token: nil, region: nil})[:AWS_ACCESS_KEY_ID] #=> "k"
"""
def env_from(config)
  {
    AWS_ACCESS_KEY_ID: config[:access_key_id],
    AWS_SECRET_ACCESS_KEY: config[:secret_access_key],
    AWS_SESSION_TOKEN: config[:session_token],
    AWS_REGION: config[:region]
  }
end

@doc """
env: the AWS settings this process carries, settled through settei from the
config file and the environment, as the map `credentials` reads. One word, so
tests inject their own.

    map?(env) #=> true
"""
def env()
  env_from(settled("aws", settings))
end

@doc """
converse_body: the Converse API request body for one consultation's messages:
system messages fold into the top-level system list, user and assistant stay
messages. A map, ready for `json_write`.

    converse_body([[:user, "hi"]])[:messages][0][:role] #=> "user"
"""
def converse_body(messages, max_tokens?)
  system = map(
    (m) -> {text: second(m)},
    filter((m) -> first(m) == :system, messages)
  )
  turns = map(
    (m) -> {role: to_s(first(m)), content: [{text: second(m)}]},
    filter((m) -> first(m) != :system, messages)
  )
  body = if is_empty(system)
    {messages: turns}
  else
    {messages: turns, system:}
  end
  if max_tokens.nil?
    body
  else
    assoc(body, :inferenceConfig, {maxTokens: max_tokens})
  end
end

@doc """
read_converse: one Converse API answer body, as text, into a
`sodan::response` (200) or a `sodan::refusal` carrying the status, its usage
read by `converse_usage`.

    refusal?(read_converse(500, "{}")) #=> true
"""
def read_converse(status, body_text)
  if status == 200
    b = json_read(body_text)
    u = b["usage"] or {}
    content = ((b["output"] or {})["message"] or {content: []})["content"] or []
    text_block = find_first(
      (block) -> map?(block) and not block["text"].nil?,
      content
    )
    used = converse_usage(u)
    response(
      (text_block or {text: ""})["text"] or "",
      used[:input],
      used[:output],
      used[:cache_read],
      nil
    )
  else
    refusal("http_#{to_s(status)}", slice_chars(body_text or "", 0, 400))
  end
end

@doc """
converse_usage: the tokens a Converse usage block reports, as sodan counts them:
input is every prompt token not read from the cache (inputTokens plus
cacheWriteInputTokens, or totalTokens less output and cache reads when that is
larger), cache_read is cacheReadInputTokens. A long prompt reports only its
uncached tail as inputTokens, so reading inputTokens alone priced a 35 KB
prompt as 4 tokens.

    converse_usage({"inputTokens" => 4, "outputTokens" => 2, "cacheWriteInputTokens" => 9000})[:input] #=> 9004
    converse_usage({"inputTokens" => 4, "outputTokens" => 2, "totalTokens" => 9006})[:input] #=> 9004
    converse_usage({"inputTokens" => 3, "outputTokens" => 2})[:input] #=> 3
"""
def converse_usage(u)
  inp = u["inputTokens"] or 0
  out = u["outputTokens"] or 0
  read = u["cacheReadInputTokens"] or 0
  written = u["cacheWriteInputTokens"] or 0
  rest = (u["totalTokens"] or 0) - out - read
  {
    input: if rest > inp + written
      rest
    else
      inp + written
    end,
    output: out,
    cache_read: read
  }
end

@doc """
converse: one consultation through the real Bedrock plane. `creds` from
`credentials`, `messages` as `sodan::call` takes them, `transport` injectable
for tests (a `(method, url, headers, body, timeout_ms) -> {status:, body:}`
function; nil uses `http_request`). Answers a `sodan::response` or a
`sodan::refusal`, never raises for an HTTP status.

    r = converse(credentials(env), "global.amazon.ergo-1.0", [[:user, "hi"]])
    response?((r rescue r)) or refusal?(r) #=> true
"""
def converse(creds, model, messages, opts?)
  if refusal?(creds)
    creds
  else
    q = signed_post(
      creds,
      model,
      "converse",
      "application/json",
      messages,
      (opts or {})[:max_tokens]
    )
    wire = (opts or {})[:transport] or http_request
    started = now_ms
    r = wire("POST", q[:url], q[:headers], q[:payload], 300_000)
    answered = read_converse(r[:status], r[:body])
    if response?(answered)
      response(
        answered.text,
        answered.input_tokens,
        answered.output_tokens,
        answered.cache_read_tokens,
        now_ms - started
      )
    else
      answered
    end
  end
end

@doc """
signed_post: a SigV4-signed POST of messages to a model's Converse operation (`converse` or `converse-stream`): {url:, headers:, payload:}.

    signed_post({region: "us-east-2", access_key: "a", secret_key: "s", session_token: nil}, "m", "converse-stream", "application/vnd.amazon.eventstream", [[:user, "hi"]])[:url] #=> "https://bedrock-runtime.us-east-2.amazonaws.com/model/m/converse-stream"
"""
def signed_post(creds, model, op, accept, messages, max_tokens?)
  signed_payload(
    creds,
    model,
    op,
    accept,
    json_write(converse_body(messages, max_tokens))
  )
end

@doc """
signed_payload: a SigV4-signed POST of a ready JSON payload to a model's Converse operation: {url:, headers:, payload:}.

    signed_payload({region: "eu-west-1", access_key: "a", secret_key: "s", session_token: nil}, "m", "converse", "application/json", "{}")[:payload] #=> "{}"
"""
def signed_payload(creds, model, op, accept, payload)
  amz = amz_now(now_ms)
  s = {
    method: "POST",
    host: "bedrock-runtime.#{creds[:region]}.amazonaws.com",
    path: "/model/#{model}/#{op}",
    query: "",
    payload:,
    region: creds[:region],
    service: "bedrock",
    access_key: creds[:access_key],
    secret_key: creds[:secret_key],
    session_token: creds[:session_token],
    ymd: amz[:ymd],
    iso: amz[:iso]
  }
  signed = sign(s)
  {
    url: "https://#{s[:host]}#{s[:path]}",
    payload: s[:payload],
    headers: append(
      signed[:headers],
      [
        ["authorization", signed[:authorization]],
        %w[content-type application/json],
        ["accept", accept]
      ]
    )
  }
end

@doc """
be_int: a big-endian unsigned integer from n bytes of a byte list at an offset.

    be_int([0, 0, 1, 2], 0, 4) #=> 258
"""
def be_int(bytes, at, n)
  reduce((acc, b) -> acc * 256 + b, 0, take(n, drop(at, bytes)))
end

@doc """
stream_headers: the headers of one event-stream message (the bytes between the prelude and the payload) as a map of name to value; string values are text, every other type is skipped by its width.

    stream_headers(append([11], text_bytes(":event-type"), [7, 0, 4], text_bytes("ping")))[":event-type"] #=> "ping"
"""
def stream_headers(bytes)
  widths = {0 => 0, 1 => 0, 2 => 1, 3 => 2, 4 => 4, 5 => 8, 8 => 8, 9 => 16}
  walk = fn(at, acc)
    if at >= size(bytes)
      acc
    else
      n = bytes[at]
      name = bytes_text(take(n, drop(at + 1, bytes))) or ""
      kind = bytes[at + 1 + n]
      v_at = at + 2 + n
      if kind == 6 or kind == 7
        len = be_int(bytes, v_at, 2)
        value = if kind == 7
          bytes_text(take(len, drop(v_at + 2, bytes)))
        end
        walk(v_at + 2 + len, assoc(acc, name, value))
      else
        walk(v_at + (get(widths, kind) or 0), acc)
      end
    end
  end
  walk(0, {})
end

@doc """
stream_events: the messages of an AWS event stream (`application/vnd.amazon.eventstream`) as {headers:, payload:} with the payload as text; each frame is a 12-byte prelude (total length, headers length, prelude CRC), the headers, the payload and a 4-byte message CRC. The CRCs are not checked: TLS carries integrity.

    size(stream_events([])) #=> 0
"""
def stream_events(bytes)
  walk = fn(at, acc)
    if at + 16 > size(bytes)
      acc
    else
      total = be_int(bytes, at, 4)
      hlen = be_int(bytes, at + 4, 4)
      if total < 16
        acc
      else
        frame = take(total, drop(at, bytes))
        headers = stream_headers(take(hlen, drop(12, frame)))
        payload = bytes_text(take(total - 16 - hlen, drop(12 + hlen, frame))) or
          ""
        walk(at + total, append(acc, [{headers:, payload:}]))
      end
    end
  end
  walk(0, [])
end

@doc """
read_stream: a ConverseStream answer into a `sodan::response`: the text deltas joined in order (reasoning deltas are not answer text) and the usage from the metadata event through `converse_usage`; a status other than 200 is a `sodan::refusal` with the body, and an exception event is one with its type (a server, availability, model-stream or throttling exception as `http_5xx_<type>`, so the socket reads it as blind).

    refusal?(read_stream(403, [])) #=> true
"""
def read_stream(status, bytes)
  if status != 200
    refusal(
      "http_#{to_s(status)}",
      slice_chars(bytes_text(bytes) or "", 0, 400)
    )
  else
    events = stream_events(bytes)
    failed = find_first(
      (e) -> e[:headers][":message-type"] == "exception",
      events
    )
    if failed != nil
      kind = failed[:headers][":exception-type"] or "exception"
      transient = any?(
        (k) -> starts_with?(kind, k),
        %w[internalServer serviceUnavailable modelStreamError throttling]
      )
      refusal(
        if transient
          "http_5xx_#{kind}"
        else
          "stream_#{kind}"
        end,
        slice_chars(failed[:payload], 0, 400)
      )
    else
      docs = filter(map?, map((e) -> json_read(e[:payload]) rescue nil, events))
      texts = map(
        fn(d)
          if map?(d["delta"])
            d["delta"]["text"]
          end
        end,
        docs
      )
      text = join(filter((t) -> string?(t), texts), "")
      meta = find_first((d) -> d["usage"] != nil, docs)
      used = converse_usage(
        if meta != nil
          meta["usage"]
        else
          {}
        end
      )
      response(text, used[:input], used[:output], used[:cache_read], nil)
    end
  end
end

@doc """
converse_stream: one consultation through Bedrock's ConverseStream: the request `converse` makes, answered as an event stream the host spools to a file (`http_pipe`, whose deadline resets with each chunk), so an answer slower than a silent connection may live still arrives whole. The request spools in a directory the run owns (`temp_dir`), removed once the answer is read. `opts[:pipe]` is injectable for tests (a `(method, url, headers, body_file, timeout_ms) -> {status:, body_file:}` function; nil uses `http_pipe`). Answers a `sodan::response` or a `sodan::refusal`; a broken exchange raises, as `converse` does.

    refusal?(converse_stream(refusal("no_credentials", "x"), "m", [[:user, "hi"]])) #=> true
"""
def converse_stream(creds, model, messages, opts?)
  if refusal?(creds)
    creds
  else
    q = signed_post(
      creds,
      model,
      "converse-stream",
      "application/vnd.amazon.eventstream",
      messages,
      (opts or {})[:max_tokens]
    )
    pipe = (opts or {})[:pipe] or http_pipe
    spool = temp_dir("sodan-stream")
    body = path_join(spool, "request.json")
    write_file(body, q[:payload])
    started = now_ms
    r = begin
      pipe("POST", q[:url], q[:headers], body, 300_000)
    rescue e
      discard(spool)
      raise(e)
    end
    discard(spool)
    bytes = if r[:body_file] != nil
      read_bytes(r[:body_file])
    else
      []
    end
    if r[:body_file] != nil
      discard(r[:body_file])
    end
    answered = read_stream(r[:status], bytes)
    if response?(answered)
      response(
        answered.text,
        answered.input_tokens,
        answered.output_tokens,
        answered.cache_read_tokens,
        now_ms - started
      )
    else
      answered
    end
  end
end

@doc """
discard: a spooled file or directory removed, nil whether or not the removal took: a cleanup never masks the answer or the error it follows.

    discard(path_join(temp_dir("sodan-discard-doc"), "absent")) #=> nil
"""
def discard(path)
  rm_rf(path) rescue nil
end

@doc """
uri_part: one query component percent-encoded as SigV4 canonicalizes it: unreserved characters stay, every other byte is %XX in upper case.

    uri_part("arn:aws:iam::1:role/r") #=> "arn%3Aaws%3Aiam%3A%3A1%3Arole%2Fr"
"""
def uri_part(s)
  join(
    map(
      fn(c)
        if includes(
          "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~",
          c
        )
          c
        else
          join(
            map(
              (h) -> "%#{upcase(h)}",
              map(
                (i) -> slice_chars(hex_encode(c), i * 2, 2),
                range(0, floor(size(hex_encode(c)) / 2))
              )
            ),
            ""
          )
        end
      end,
      chars(s)
    ),
    ""
  )
end

@doc """
sts_query: the canonical AssumeRole query: its parameters in name order, each value percent-encoded.

    starts_with?(sts_query("arn", "s", 900), "Action=AssumeRole&DurationSeconds=900&") #=> true
"""
def sts_query(role_arn, session_name, seconds)
  join(
    map(
      (kv) -> "#{first(kv)}=#{uri_part(second(kv))}",
      [
        %w[Action AssumeRole],
        ["DurationSeconds", to_s(seconds)],
        ["RoleArn", role_arn],
        ["RoleSessionName", session_name],
        %w[Version 2011-06-15]
      ]
    ),
    "&"
  )
end

@doc """
read_assumed: one STS AssumeRole answer body into the credentials map `converse` signs with, carrying the session's expiry in epoch seconds, or a `sodan::refusal` with the status.

    refusal?(read_assumed(403, "{}", "us-east-2")) #=> true
"""
def read_assumed(status, body_text, region)
  if status == 200
    c = get(
      (
        get(
          (json_read(body_text)["AssumeRoleResponse"] or {}),
          "AssumeRoleResult"
        ) or {}
      ),
      "Credentials"
    ) or {}
    if c["AccessKeyId"].nil? or
        c["SecretAccessKey"].nil? or
        c["SessionToken"].nil?
      refusal(:no_credentials, "the STS answer carries no session credentials")
    else
      {
        access_key: c["AccessKeyId"],
        secret_key: c["SecretAccessKey"],
        session_token: c["SessionToken"],
        region:,
        expires_at: c["Expiration"]
      }
    end
  else
    refusal("http_#{to_s(status)}", slice_chars(body_text or "", 0, 400))
  end
end

@doc """
assume_role: session credentials for a role, from STS AssumeRole in the caller's region signed with `creds`. opts may carry seconds (default 3600) and transport (as for `converse`). Answers the credentials map `converse` takes, or a `sodan::refusal`; a credentials refusal comes back untouched. The URL names port 443 and the signed host carries it: `http_request` sends the port in Host, and STS, unlike Bedrock, refuses a signature over a host without it (measured 2026-12-10).

    refusal?(assume_role(refusal(:no_credentials, "none"), "arn", "s")) #=> true
"""
def assume_role(creds, role_arn, session_name, opts?)
  if refusal?(creds)
    creds
  else
    o = opts or {}
    amz = amz_now(now_ms)
    query = sts_query(role_arn, session_name, o[:seconds] or 3600)
    host = "sts.#{creds[:region]}.amazonaws.com:443"
    signed = sign(
      {
        method: "GET",
        host:,
        path: "/",
        query:,
        payload: "",
        region: creds[:region],
        service: "sts",
        access_key: creds[:access_key],
        secret_key: creds[:secret_key],
        session_token: creds[:session_token],
        ymd: amz[:ymd],
        iso: amz[:iso]
      }
    )
    headers = append(
      signed[:headers],
      [["authorization", signed[:authorization]], %w[accept application/json]]
    )
    wire = o[:transport] or http_request
    r = wire("GET", "https://#{host}/?#{query}", headers, nil, 30000)
    read_assumed(r[:status], r[:body], creds[:region])
  end
end

test "the get-vanilla vector pins the signer to the published signature"
  v = sign(vanilla)
  assert v[:signature] ==
    "5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31"
  assert v[:signature] ==
    "5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31"
  assert v[:authorization] ==
    "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/service/aws4_request, SignedHeaders=host;x-amz-date, Signature=5fa00fa31553b73ebf1942676e86291e8372ff2a2260956d9b8aae1d763fbf31"
end

test "a session token joins the signed set in sorted order"
  v = sign(
    assoc(assoc(vanilla, :session_token, "TOKEN"), :iso, "20150830T123600Z")
  )
  assert includes(
    v[:authorization],
    "SignedHeaders=host;x-amz-date;x-amz-security-token"
  )
  assert member?("x-amz-security-token", map((h) -> first(h), v[:headers]))
end

test "amz_now reads both spellings of one instant"
  a = amz_now(1_751_000_000_000)
  assert a[:ymd] == slice_chars(a[:iso], 0, 8)
  assert size(a[:iso]) == 16
  assert amz_now(0)[:ymd] == "19700101"
end

test "credentials refuse as data when the environment is empty"
  r = credentials({})
  assert refusal?(r)
  assert r.reason == :no_credentials
  ok = credentials(
    {
      AWS_ACCESS_KEY_ID: "k",
      AWS_SECRET_ACCESS_KEY: "s",
      AWS_SESSION_TOKEN: nil,
      AWS_REGION: nil
    }
  )
  assert ok[:region] == "us-east-2"
end

test "converse folds system messages and reads a 200 body"
  b = converse_body([[:system, "be brief"], [:user, "hi"]])
  assert b[:system] == [{text: "be brief"}]
  assert b[:messages] == [{role: "user", content: [{text: "hi"}]}]
  good = json_write(
    {
      output: {
        message: {
          content: [
            {reasoningContent: {redactedContent: "cmVhc29uaW5n"}},
            {text: "pong"}
          ]
        }
      },
      usage: {inputTokens: 3, outputTokens: 2}
    }
  )
  r = read_converse(200, good)
  assert response?(r)
  assert r.text == "pong"
  assert r.input_tokens == 3
  assert r.output_tokens == 2
  cached = read_converse(
    200,
    json_write(
      {
        output: {message: {content: [{text: "ok"}]}},
        usage: {
          inputTokens: 4,
          outputTokens: 2,
          cacheReadInputTokens: 500,
          cacheWriteInputTokens: 8000,
          totalTokens: 8506
        }
      }
    )
  )
  assert cached.input_tokens == 8004
  assert cached.cache_read_tokens == 500
  bad = read_converse(403, "{\"message\":\"denied\"}")
  assert refusal?(bad)
  assert bad.reason == "http_403"
end

test "converse over an injected wire signs and never touches the network", {
  kind: :integration,
  allow: %i[clock network]
}
  creds = {
    access_key: "k",
    secret_key: "s",
    session_token: nil,
    region: "us-east-2"
  }
  seen = [[]]
  wire = fn(_m, _u, hs, body, _t)
    set!(seen, [[hs, body]])
    {
      status: 200,
      body: json_write({output: {message: {content: [{text: "x"}]}}, usage: {}})
    }
  end
  r = converse(creds, "m", [[:user, "hi"]], {transport: wire})
  assert response?(r)
  assert r.text == "x"
  assert r.latency_ms != nil
  sent = first(seen)[0]
  sent_body = first(seen)[1]
  assert member?("authorization", map((h) -> first(h), sent))
  assert member?("authorization", map((h) -> first(h), sent))
  assert includes(to_s(sent_body), "hi")
end

test "signing_key derives AWS's published key for the iam example"
  secret = "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"
  key = signing_key("20150830", "us-east-1", "iam", secret)
  assert key ==
    hex_decode("c4afb1cc5771d871763a393e44b703571b55cc28424d1a5e86da6ed3c154a4b9")
  assert signing_key("20150831", "us-east-1", "iam", secret) != key
  assert signing_key("20150830", "us-east-1", "iam", "") != key
end

test "env reads each AWS name through the settings, and an empty environment sets nothing"
  set = env_of(
    {
      "AWS_ACCESS_KEY_ID" => "k",
      "AWS_SECRET_ACCESS_KEY" => "s",
      "AWS_REGION" => "eu-west-1"
    }
  )
  c = credentials(env_from(settle("aws", settings, nil, set)[:config]))
  assert c[:access_key] == "k"
  assert c[:secret_key] == "s"
  assert c[:session_token].nil?
  assert c[:region] == "eu-west-1"
  none = env_from(settle("aws", settings, nil, env_of({}))[:config])
  assert refusal?(credentials(none))
  assert map(first, map_entries(env)) == map(first, map_entries(none))
end

test "converse with no options hands a credentials refusal back untouched"
  r = converse(credentials({}), "global.amazon.ergo-1.0", [[:user, "hi"]])
  assert refusal?(r)
  assert r.reason == :no_credentials
end

test "converse answers what the wire answers: a timed response on 200, a refusal on 403", {
  allow: [:clock]
}
  creds = credentials({AWS_ACCESS_KEY_ID: "k", AWS_SECRET_ACCESS_KEY: "s"})
  ok = converse(
    creds,
    "m",
    [[:user, "hi"]],
    {
      transport: fn(_m, _u, _h, _b, _t)
        {
          status: 200,
          body: json_write(
            {
              output: {message: {content: [{text: "pong"}]}},
              usage: {inputTokens: 4, outputTokens: 1}
            }
          )
        }
      end
    }
  )
  assert response?(ok)
  assert ok.text == "pong"
  assert ok.input_tokens == 4
  assert ok.latency_ms >= 0
  denied = converse(
    creds,
    "m",
    [[:user, "hi"]],
    {transport: (_m, _u, _h, _b, _t) -> {status: 403, body: "denied"}}
  )
  assert refusal?(denied)
  assert denied.reason == "http_403"
  assert denied.detail == "denied"
end

test "assume_role signs one GET to STS in the caller's region and answers the session it returns", {
  kind: :integration,
  allow: %i[clock network]
}
  seen = cell([])
  wire = fn(m, u, h, _b, _t)
    cell_put(seen, [m, u, h])
    {
      status: 200,
      body: "{\"AssumeRoleResponse\":{\"AssumeRoleResult\":{\"Credentials\":{\"AccessKeyId\":\"ASIA1\",\"SecretAccessKey\":\"s1\",\"SessionToken\":\"t1\",\"Expiration\":1.7e9}}}}"
    }
  end
  base = {
    access_key: "AKIDEXAMPLE",
    secret_key: "s",
    session_token: nil,
    region: "us-east-2"
  }
  c = assume_role(
    base,
    "arn:aws:iam::1:role/r",
    "factory",
    {seconds: 900, transport: wire}
  )
  assert c[:access_key] == "ASIA1"
  assert c[:session_token] == "t1"
  assert c[:region] == "us-east-2"
  sent = cell_get(seen)
  assert sent[0] == "GET"
  assert sent[1] ==
    "https://sts.us-east-2.amazonaws.com:443/?Action=AssumeRole&DurationSeconds=900&RoleArn=arn%3Aaws%3Aiam%3A%3A1%3Arole%2Fr&RoleSessionName=factory&Version=2011-06-15"
  assert starts_with?(
    second(find_first((kv) -> first(kv) == "authorization", sent[2])),
    "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/"
  )
  assert includes(
    second(find_first((kv) -> first(kv) == "authorization", sent[2])),
    "/us-east-2/sts/aws4_request"
  )
end

test "assume_role answers a refusal for a denied call and for an answer with no session"
  denied = (_m, _u, _h, _b, _t) -> {status: 403, body: "AccessDenied"}
  empty = (_m, _u, _h, _b, _t) -> {status: 200, body: "{}"}
  base = {access_key: "k", secret_key: "s", session_token: nil, region: "r"}
  assert refusal?(assume_role(base, "arn", "s", {transport: denied}))
  assert refusal?(assume_role(base, "arn", "s", {transport: empty}))
end

@doc """
frame: one AWS event-stream message as bytes, from its string headers and its payload text: the prelude, the headers, the payload and a zero message CRC, which `stream_events` reads back.

    stream_events(frame([[":event-type", "ping"]], "{}"))[0][:payload] #=> "{}"
"""
def frame(headers, payload)
  hb = retsu::flat_map(
    headers,
    fn(kv)
      append(
        [size(text_bytes(kv[0]))],
        text_bytes(kv[0]),
        [7, 0, size(text_bytes(kv[1]))],
        text_bytes(kv[1])
      )
    end
  )
  pb = text_bytes(payload)
  total = 16 + size(hb) + size(pb)
  append([0, 0, 0, total, 0, 0, 0, size(hb), 0, 0, 0, 0], hb, pb, [0, 0, 0, 0])
end

@doc """
event: one event-stream message of an event type, the frame a Bedrock stream sends for each delta.

    stream_events(event("messageStart", "{}"))[0][:headers][":event-type"] #=> "messageStart"
"""
def event(kind, payload)
  frame([[":event-type", kind], %w[:message-type event]], payload)
end

test "read_stream joins the text deltas, skips reasoning, and reads the usage from the metadata event"
  bytes = append(
    event("messageStart", "{\"role\":\"assistant\"}"),
    event(
      "contentBlockDelta",
      "{\"delta\":{\"reasoningContent\":{\"text\":\"hm\"}}}"
    ),
    event("contentBlockDelta", "{\"delta\":{\"text\":\"po\"}}"),
    event("contentBlockDelta", "{\"delta\":{\"text\":\"ng\"}}"),
    event(
      "metadata",
      "{\"usage\":{\"inputTokens\":4,\"outputTokens\":2,\"cacheReadInputTokens\":90}}"
    )
  )
  r = read_stream(200, bytes)
  assert response?(r)
  assert r.text == "pong"
  assert r.input_tokens == 4
  assert r.cache_read_tokens == 90
  assert r.output_tokens == 2
end

test "an exception event is a refusal, transient ones under http_5xx so the socket reads them as blind"
  ex = fn(kind)
    frame(
      [[":exception-type", kind], %w[:message-type exception]],
      "{\"message\":\"x\"}"
    )
  end
  t = read_stream(
    200,
    append(event("messageStart", "{}"), ex("modelStreamErrorException"))
  )
  assert refusal?(t)
  assert starts_with?(t.reason, "http_5")
  v = read_stream(200, ex("validationException"))
  assert v.reason == "stream_validationException"
  assert read_stream(403, text_bytes("denied")).reason == "http_403"
end

test "converse_stream posts to converse-stream and answers from the spooled event stream", {
  kind: :integration,
  allow: %i[clock environment filesystem network]
}
  dir = path_join(getenv("TMPDIR", "/tmp"), "sodan-stream-test")
  mkdir_p(dir)
  seen = cell(nil)
  pipe = fn(_method, url, _headers, body_file, timeout)
    cell_put(seen, {url:, body: read_file(body_file), timeout:})
    out = path_join(dir, "reply")
    write_bytes(
      out,
      append(
        event("contentBlockDelta", "{\"delta\":{\"text\":\"ok\"}}"),
        event("metadata", "{\"usage\":{\"inputTokens\":7,\"outputTokens\":1}}")
      )
    )
    {status: 200, body_file: out}
  end
  creds = {
    region: "us-east-2",
    access_key: "a",
    secret_key: "s",
    session_token: "t"
  }
  r = converse_stream(creds, "m", [[:user, "hi"]], {pipe:})
  assert response?(r)
  assert r.text == "ok"
  assert r.input_tokens == 7
  assert ends_with?(cell_get(seen)[:url], "/model/m/converse-stream")
  assert contains?(cell_get(seen)[:body], "hi")
  assert cell_get(seen)[:timeout] == 300_000
  assert not is_file?(path_join(dir, "reply"))
  rm_rf(dir)
end

test "converse_body bounds the answer when a max is given, and sends no inferenceConfig when none is"
  bound = converse_body([[:user, "hi"]], 256)
  assert bound[:inferenceConfig] == {maxTokens: 256}
  assert bound[:messages] == [{role: "user", content: [{text: "hi"}]}]
  assert converse_body([[:user, "hi"]])[:inferenceConfig].nil?
  assert converse_body([[:user, "hi"]], nil)[:inferenceConfig].nil?
end

test "converse_stream and assume_role with no options hand a credentials refusal back untouched"
  none = credentials({})
  s = converse_stream(none, "m", [[:user, "hi"]])
  assert refusal?(s)
  assert s.reason == :no_credentials
  a = assume_role(none, "arn:aws:iam::1:role/r", "factory")
  assert refusal?(a)
  assert a == none
end

test "converse_usage counts cache writes and the total's remainder as input, and reads cache hits apart"
  assert converse_usage({}) == {input: 0, output: 0, cache_read: 0}
  assert converse_usage(
    {"inputTokens" => 4, "outputTokens" => 2, "cacheWriteInputTokens" => 10}
  ) == {input: 14, output: 2, cache_read: 0}
  assert converse_usage(
    {
      "inputTokens" => 4,
      "outputTokens" => 2,
      "cacheReadInputTokens" => 5,
      "totalTokens" => 100
    }
  ) == {input: 93, output: 2, cache_read: 5}
end

test "signed_post signs the operation's URL, carries the accept type and bounds the body when asked", {
  allow: [:clock]
}
  creds = {
    region: "eu-west-1",
    access_key: "AK",
    secret_key: "s",
    session_token: nil
  }
  q = signed_post(
    creds,
    "m1",
    "converse",
    "application/json",
    [[:user, "hi"]],
    8
  )
  assert q[:url] ==
    "https://bedrock-runtime.eu-west-1.amazonaws.com/model/m1/converse"
  assert json_read(q[:payload])["inferenceConfig"]["maxTokens"] == 8
  names = map(first, q[:headers])
  assert member?("authorization", names)
  assert member?("x-amz-date", names)
  assert second(find_first((h) -> first(h) == "accept", q[:headers])) ==
    "application/json"
  plain = signed_post(
    creds,
    "m1",
    "converse",
    "application/json",
    [[:user, "hi"]]
  )
  assert json_read(plain[:payload])["inferenceConfig"].nil?
end

test "be_int reads big-endian widths at an offset"
  assert be_int([0, 0, 1, 2], 0, 4) == 258
  assert be_int([9, 1, 0], 1, 2) == 256
  assert be_int([7], 0, 1) == 7
  assert be_int([], 0, 4) == 0
end

test "stream_headers reads string headers and skips other types by their width"
  bytes = append(
    [1],
    text_bytes("a"),
    [2, 5],
    [1],
    text_bytes("b"),
    [7, 0, 2],
    text_bytes("ok")
  )
  assert stream_headers(bytes) == {"b" => "ok"}
  assert stream_headers([]) == {}
end

test "stream_events splits frames, reads each payload, and stops where less than a prelude is left"
  two = append(event("a", "one"), event("b", "two"))
  es = stream_events(two)
  assert map((e) -> e[:payload], es) == %w[one two]
  assert map((e) -> e[:headers][":event-type"], es) == %w[a b]
  first_size = size(event("a", "one"))
  assert size(stream_events(take(first_size + 15, two))) == 1
  assert stream_events([0, 0, 0, 1]) == []
end

test "uri_part keeps unreserved characters and percent-encodes every other byte"
  assert uri_part("Az09-_.~") == "Az09-_.~"
  assert uri_part("a b/c") == "a%20b%2Fc"
  assert uri_part("é") == "%C3%A9"
end

test "sts_query orders the AssumeRole parameters by name and encodes each value"
  assert sts_query("arn:aws:iam::1:role/r", "s n", 900) ==
    "Action=AssumeRole&DurationSeconds=900&RoleArn=arn%3Aaws%3Aiam%3A%3A1%3Arole%2Fr&RoleSessionName=s%20n&Version=2011-06-15"
end

test "read_assumed answers the session credentials, and refuses a denied call or an answer without a session"
  ok = read_assumed(
    200,
    "{\"AssumeRoleResponse\":{\"AssumeRoleResult\":{\"Credentials\":{\"AccessKeyId\":\"A\",\"SecretAccessKey\":\"S\",\"SessionToken\":\"T\",\"Expiration\":5}}}}",
    "us-east-2"
  )
  assert ok ==
    {
      access_key: "A",
      secret_key: "S",
      session_token: "T",
      region: "us-east-2",
      expires_at: 5
    }
  denied = read_assumed(403, "AccessDenied", "r")
  assert denied.reason == "http_403"
  assert denied.detail == "AccessDenied"
  assert read_assumed(200, "{}", "r").reason == :no_credentials
end

test "converse_stream refuses a status without a body, and a raising pipe raises after its spool is gone", {
  kind: :integration,
  allow: %i[clock filesystem network]
}
  creds = {
    region: "us-east-2",
    access_key: "a",
    secret_key: "s",
    session_token: nil
  }
  spooled = cell(nil)
  denied = converse_stream(
    creds,
    "m",
    [[:user, "hi"]],
    {
      pipe: fn(_m, _u, _h, body_file, _t)
        cell_put(spooled, body_file)
        {status: 403, body_file: nil}
      end
    }
  )
  assert refusal?(denied)
  assert denied.reason == "http_403"
  assert not is_file?(cell_get(spooled))
  raised = begin
    converse_stream(
      creds,
      "m",
      [[:user, "hi"]],
      {
        pipe: fn(_m, _u, _h, body_file, _t)
          cell_put(spooled, body_file)
          raise(:broken, "the exchange broke")
        end
      }
    )
  rescue _
    :raised
  end
  assert raised == :raised
  assert not is_file?(cell_get(spooled))
end

test "a byte-array header carries no text value and is passed by its length, and a frame shorter than its prelude ends the stream"
  bytes = append(
    [1],
    text_bytes("a"),
    [6, 0, 3, 9, 9, 9],
    [1],
    text_bytes("b"),
    [7, 0, 2],
    text_bytes("ok")
  )
  assert stream_headers(bytes) == {"a" => nil, "b" => "ok"}
  assert stream_events(append([0, 0, 0, 8], take(12, range(0, 12)))) == []
end

test "read_stream skips a payload that is not JSON, and a stream with no metadata event reports no usage"
  r = read_stream(
    200,
    append(
      event("contentBlockDelta", "not json"),
      event("contentBlockDelta", "{\"delta\":{\"text\":\"hi\"}}")
    )
  )
  assert response?(r)
  assert r.text == "hi"
  assert r.input_tokens == 0
  assert r.output_tokens == 0
end

test "discard removes what is there, and answers nil where the removal is refused", {
  allow: [:filesystem]
}
  d = temp_dir("sodan-discard")
  f = path_join(d, "spooled.json")
  write_file(f, "{}")
  assert discard(f).nil?
  assert not is_file?(f)
  assert discard("/sodan-discard-outside-the-run/x").nil?
end

@doc """
ADAPTER: the adapter name and version a Bedrock response's provenance names.

    ADAPTER #=> "sodan/bedrock@1.2"
"""
ADAPTER = "sodan/bedrock@1.2"

@doc """
SAFETY_STOPS: the Converse stop reasons that are a safety refusal, each kept as the refusal's provider_category.

    SAFETY_STOPS #=> %w[guardrail_intervened content_filtered]
"""
SAFETY_STOPS = %w[guardrail_intervened content_filtered]

@doc """
converse_block: one socket content block as a Converse content block: text, toolUse or toolResult.

    converse_block({"type" => "text", "text" => "hi"}) #=> {"text" => "hi"}
"""
def converse_block(b)
  case b["type"]
  when "tool_use"
    {
      "toolUse" => {
        "toolUseId" => b["id"],
        "name" => b["name"],
        "input" => b["input"] or {}
      }
    }
  when "tool_result"
    {
      "toolResult" => {
        "toolUseId" => b["tool_use_id"],
        "content" => [{"text" => b["text"] or ""}],
        "status" => if b["is_error"] == true
          "error"
        else
          "success"
        end
      }
    }
  else
    {"text" => b["text"] or ""}
  end
end

@doc """
body_of: the Converse request body for a socket request: system messages fold into the top-level system list, tools into toolConfig, and the budget's max_output_tokens becomes inferenceConfig.maxTokens unless the request sets bound_output false. Reasoning depth is not sent: Converse has no one field for it. With `cache` each system message is a layer closed by a cache point: a later request that begins with the same layers reads them at the cache price, so the layer that changes least stands first. Bedrock takes at most four.

    body_of({"messages" => [], "budget" => {"max_output_tokens" => 64}})["inferenceConfig"] #=> {"maxTokens" => 64}
"""
def body_of(env, cache?)
  messages = env["messages"] or []
  budget = env["budget"] or {}
  system = retsu::flat_map(
    filter((m) -> m["role"] == "system", messages),
    fn(m)
      append(
        map((b) -> {"text" => b["text"] or ""}, m["content"] or []),
        if cache == true
          [{"cachePoint" => {"type" => "default"}}]
        else
          []
        end
      )
    end
  )
  turns = map(
    fn(m)
      {
        "role" => m["role"],
        "content" => map(converse_block, m["content"] or [])
      }
    end,
    filter((m) -> m["role"] != "system", messages)
  )
  tools = env["tools"] or []
  base = if is_empty(system)
    {"messages" => turns}
  else
    {"messages" => turns, "system" => system}
  end
  with_tools = if is_empty(tools)
    base
  else
    assoc(
      base,
      "toolConfig",
      {
        "tools" => map(
          fn(t)
            {
              "toolSpec" => {
                "name" => t["name"],
                "description" => t["description"] or "",
                "inputSchema" => {"json" => t["input_schema"] or {}}
              }
            }
          end,
          tools
        )
      }
    )
  end
  if budget["bound_output"] == false or budget["max_output_tokens"].nil?
    with_tools
  else
    assoc(
      with_tools,
      "inferenceConfig",
      {"maxTokens" => budget["max_output_tokens"]}
    )
  end
end

@doc """
answer_content: the answer blocks of a Converse message: text and toolUse kept, reasoningContent dropped.

    answer_content([{"reasoningContent" => {}}, {"text" => "ok"}]) #=> [{"type" => "text", "text" => "ok"}]
"""
def answer_content(blocks)
  retsu::flat_map(
    blocks or [],
    fn(b)
      if not map?(b)
        []
      elsif string?(b["text"])
        [{"type" => "text", "text" => b["text"]}]
      elsif map?(b["toolUse"])
        [
          {
            "type" => "tool_use",
            "id" => b["toolUse"]["toolUseId"],
            "name" => b["toolUse"]["name"],
            "input" => b["toolUse"]["input"] or {}
          }
        ]
      else
        []
      end
    end
  )
end

@doc """
socket_usage: the socket usage for a Converse usage block, counted as `converse_usage` counts it; each cache count is reported only when Bedrock sent it. `cache_creation` is the part of the input that was written to the cache.

    socket_usage({"inputTokens" => 1})["reported"] #=> {"cache_read" => false, "cache_creation" => false}
    socket_usage({"inputTokens" => 1, "cacheWriteInputTokens" => 5})["cache_creation"] #=> 5
"""
def socket_usage(u)
  m = u or {}
  used = converse_usage(m)
  {
    "input" => used[:input],
    "output" => used[:output],
    "cache_read" => used[:cache_read],
    "cache_creation" => m["cacheWriteInputTokens"] or 0,
    "reported" => {
      "cache_read" => m["cacheReadInputTokens"] != nil,
      "cache_creation" => m["cacheWriteInputTokens"] != nil
    }
  }
end

@doc """
answer_of: the socket outcome for one Converse answer: 200 is answered, or refused with kind safety when a guardrail or content filter stopped it; 429 and 5xx are blind; every other status is refused bad_request. Depth is never applied, and provenance says so.

    answer_of({}, "m", 429, {})["outcome"] #=> "blind"
"""
def answer_of(_env, model, status, provider)
  p = provider or {}
  prov = {
    "provider" => "bedrock",
    "model" => model,
    "adapter" => ADAPTER,
    "depth_applied" => "ignored"
  }
  stop = p["stopReason"]
  if status == 200 and member?(stop, SAFETY_STOPS)
    {
      "outcome" => "refused",
      "refusal" => {
        "kind" => "safety",
        "why" => "the provider stopped the answer (#{stop})",
        "legal" => "a request the guardrail admits",
        "provider_category" => stop
      },
      "usage" => socket_usage(p["usage"]),
      "provenance" => prov
    }
  elsif status == 200
    {
      "outcome" => "answered",
      "answer" => {
        "content" => answer_content(
          ((p["output"] or {})["message"] or {})["content"]
        ),
        "stop" => case stop
        when "max_tokens"
          "max_tokens"
        when "tool_use"
          "tool_use"
        else
          "end"
        end
      },
      "usage" => socket_usage(p["usage"]),
      "provenance" => prov
    }
  elsif status == 429 or status >= 500
    {
      "outcome" => "blind",
      "why" => "bedrock http #{to_s(status)}",
      "provenance" => prov
    }
  else
    {
      "outcome" => "refused",
      "refusal" => {
        "kind" => "bad_request",
        "why" => "bedrock http #{to_s(status)}: #{slice_chars(to_s(p["message"] or ""), 0, 200)}",
        "legal" => "a request Converse accepts"
      },
      "provenance" => prov
    }
  end
end

@doc """
stream_reply: a ConverseStream answer as the status and Converse-shaped answer `answer_of` reads: the text deltas joined, the stop reason from messageStop and the usage from metadata. A throttling exception reads as 429, any other transient one as 503, and the rest as 400.

    stream_reply(200, [])[:status] #=> 200
"""
def stream_reply(status, bytes)
  if status != 200
    {
      status:,
      provider: {"message" => slice_chars(bytes_text(bytes) or "", 0, 400)}
    }
  else
    events = stream_events(bytes)
    failed = find_first(
      (e) -> e[:headers][":message-type"] == "exception",
      events
    )
    if failed != nil
      kind = failed[:headers][":exception-type"] or "exception"
      code = if starts_with?(kind, "throttling")
        429
      elsif any?(
        (k) -> starts_with?(kind, k),
        %w[internalServer serviceUnavailable modelStreamError]
      )
        503
      else
        400
      end
      {
        status: code,
        provider: {
          "message" => "#{kind}: #{slice_chars(failed[:payload], 0, 200)}"
        }
      }
    else
      docs = filter(map?, map((e) -> json_read(e[:payload]) rescue nil, events))
      text = join(
        filter(
          string?,
          map(
            fn(d)
              if map?(d["delta"])
                d["delta"]["text"]
              end
            end,
            docs
          )
        ),
        ""
      )
      stopped = find_first((d) -> d["stopReason"] != nil, docs)
      meta = find_first((d) -> d["usage"] != nil, docs)
      {
        status: 200,
        provider: {
          "output" => {"message" => {"content" => [{"text" => text}]}},
          "stopReason" => (stopped or {})["stopReason"] or "end_turn",
          "usage" => (meta or {})["usage"] or {}
        }
      }
    end
  end
end

@doc """
exchange: the socket exchange for a Bedrock route: a function from a socket request to its outcome. With `opts[:transport]` (a wire as `converse` takes) or `opts[:stream]` false it makes one Converse request; otherwise it streams through `opts[:pipe]` (nil is `http_pipe`). A credentials refusal is refused, naming its reason; a broken exchange raises, and the socket reads that as blind.

    exchange(refusal(:no_credentials, "none"), "m", {})({})["refusal"]["kind"] #=> "bad_request"
"""
def exchange(creds, model, opts)
  o = opts or {}
  fn(env)
    if refusal?(creds)
      {
        "outcome" => "refused",
        "refusal" => {
          "kind" => "bad_request",
          "why" => "#{to_s(creds.reason)}: #{creds.detail}",
          "legal" => "settled AWS credentials"
        }
      }
    else
      payload = json_write(body_of(env, o[:cache]))
      if o[:transport] != nil or o[:stream] == false
        q = signed_payload(
          creds,
          model,
          "converse",
          "application/json",
          payload
        )
        wire = o[:transport] or http_request
        r = wire("POST", q[:url], q[:headers], q[:payload], 300_000)
        parsed = json_read(r[:body] or "") rescue nil
        answer_of(
          env,
          model,
          r[:status],
          if map?(parsed)
            parsed
          else
            {"message" => r[:body] or ""}
          end
        )
      else
        q = signed_payload(
          creds,
          model,
          "converse-stream",
          "application/vnd.amazon.eventstream",
          payload
        )
        pipe = o[:pipe] or http_pipe
        spool = temp_dir("sodan-stream")
        body = path_join(spool, "request.json")
        write_file(body, q[:payload])
        r = begin
          pipe("POST", q[:url], q[:headers], body, 300_000)
        rescue e
          discard(spool)
          raise(e)
        end
        discard(spool)
        bytes = if r[:body_file] != nil
          read_bytes(r[:body_file])
        else
          []
        end
        if r[:body_file] != nil
          discard(r[:body_file])
        end
        reply = stream_reply(r[:status], bytes)
        answer_of(env, model, reply[:status], reply[:provider])
      end
    end
  end
end

test "body_of folds system text, maps tool blocks and bounds the output unless bound_output is false"
  env = {
    "messages" => [
      {"role" => "system", "content" => [{"type" => "text", "text" => "s"}]},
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
          {
            "type" => "tool_result",
            "tool_use_id" => "t",
            "text" => "r",
            "is_error" => true
          }
        ]
      }
    ],
    "tools" => [{"name" => "f", "input_schema" => {"type" => "object"}}],
    "budget" => {"max_output_tokens" => 7}
  }
  b = body_of(env)
  assert b["system"] == [{"text" => "s"}]
  assert b["messages"][0]["content"] ==
    [{"toolUse" => {"toolUseId" => "t", "name" => "f", "input" => {"a" => 1}}}]
  assert b["messages"][1]["content"][0]["toolResult"]["status"] == "error"
  assert b["toolConfig"]["tools"][0]["toolSpec"]["inputSchema"] ==
    {"json" => {"type" => "object"}}
  assert b["inferenceConfig"] == {"maxTokens" => 7}
  assert get(
    body_of(
      assoc(env, "budget", {"max_output_tokens" => 7, "bound_output" => false})
    ),
    "inferenceConfig"
  ).nil?
  assert body_of({})["system"].nil?
  assert get(
    get(
      converse_block({"type" => "tool_result", "tool_use_id" => "t"}),
      "toolResult"
    ),
    "status"
  ) == "success"
end

test "answer_of drops reasoning, maps stops, types guardrail and content-filter stops as safety, and reads 429 and 5xx as blind"
  ok = answer_of(
    {},
    "m",
    200,
    {
      "output" => {
        "message" => {
          "content" => [
            {"reasoningContent" => {}},
            {"text" => "ok"},
            {"toolUse" => {"toolUseId" => "t", "name" => "f"}},
            "x"
          ]
        }
      },
      "stopReason" => "tool_use",
      "usage" => {
        "inputTokens" => 2,
        "outputTokens" => 1,
        "cacheReadInputTokens" => 4
      }
    }
  )
  assert ok["answer"]["content"] ==
    [
      {"type" => "text", "text" => "ok"},
      {"type" => "tool_use", "id" => "t", "name" => "f", "input" => {}}
    ]
  assert ok["answer"]["stop"] == "tool_use"
  assert ok["usage"]["reported"] ==
    {"cache_read" => true, "cache_creation" => false}
  assert ok["provenance"]["depth_applied"] == "ignored"
  assert get(
    answer_of({}, "m", 200, {"stopReason" => "max_tokens"})["answer"],
    "stop"
  ) == "max_tokens"
  g = answer_of({}, "m", 200, {"stopReason" => "content_filtered"})
  assert g["refusal"] ==
    {
      "kind" => "safety",
      "why" => "the provider stopped the answer (content_filtered)",
      "legal" => "a request the guardrail admits",
      "provider_category" => "content_filtered"
    }
  assert map(
    (s) -> answer_of({}, "m", s, {})["outcome"],
    [429, 500, 503, 400, 403]
  ) == %w[blind blind blind refused refused]
end

test "stream_reply reads the stop and usage events, and types exceptions by status"
  bytes = append(
    event("contentBlockDelta", "{\"delta\":{\"text\":\"o\"}}"),
    event(
      "contentBlockDelta",
      "{\"delta\":{\"reasoningContent\":{\"text\":\"h\"}}}"
    ),
    event("contentBlockDelta", "{\"delta\":{\"text\":\"k\"}}"),
    event("messageStop", "{\"stopReason\":\"guardrail_intervened\"}"),
    event("metadata", "{\"usage\":{\"inputTokens\":3,\"outputTokens\":1}}")
  )
  r = stream_reply(200, bytes)
  assert r[:provider]["output"]["message"]["content"] == [{"text" => "ok"}]
  assert answer_of({}, "m", r[:status], r[:provider])["refusal"]["kind"] ==
    "safety"
  ex = fn(kind)
    frame([[":exception-type", kind], %w[:message-type exception]], "{}")
  end
  assert stream_reply(200, ex("throttlingException"))[:status] == 429
  assert stream_reply(200, ex("internalServerException"))[:status] == 503
  assert stream_reply(200, ex("validationException"))[:status] == 400
  assert stream_reply(403, text_bytes("no"))[:provider]["message"] == "no"
  assert stream_reply(200, [])[:provider]["stopReason"] == "end_turn"
end

test "exchange makes one Converse request through a wire, or streams through a pipe, and refuses unsettled credentials", {
  kind: :integration,
  allow: %i[clock filesystem network]
}
  creds = {
    region: "us-east-2",
    access_key: "a",
    secret_key: "s",
    session_token: nil
  }
  sent = cell(nil)
  wire = fn(_m, u, _h, b, _t)
    cell_put(sent, {u:, b:})
    {
      status: 200,
      body: "{\"output\":{\"message\":{\"content\":[{\"text\":\"ok\"}]}},\"stopReason\":\"end_turn\",\"usage\":{\"inputTokens\":1,\"outputTokens\":1}}"
    }
  end
  env = {
    "messages" => [
      {"role" => "user", "content" => [{"type" => "text", "text" => "hi"}]}
    ]
  }
  r = exchange(creds, "m", {transport: wire})(env)
  assert r["answer"]["content"] == [{"type" => "text", "text" => "ok"}]
  assert ends_with?(cell_get(sent)[:u], "/model/m/converse")
  text = exchange(
    creds,
    "m",
    {transport: (_m, _u, _h, _b, _t) -> {status: 400, body: "plain"}}
  )(env)
  assert text["refusal"]["why"] == "bedrock http 400: plain"
  piped = cell(nil)
  pipe = fn(_m, u, _h, body_file, _t)
    cell_put(piped, {u:, body: read_file(body_file)})
    out = path_join(temp_dir("sodan-exchange"), "reply")
    write_bytes(out, event("contentBlockDelta", "{\"delta\":{\"text\":\"s\"}}"))
    {status: 200, body_file: out}
  end
  s = exchange(creds, "m", {pipe:})(env)
  assert s["answer"]["content"] == [{"type" => "text", "text" => "s"}]
  assert ends_with?(cell_get(piped)[:u], "/converse-stream")
  assert contains?(cell_get(piped)[:body], "hi")
  none = exchange(
    creds,
    "m",
    {pipe: (_m, _u, _h, _b, _t) -> {status: 503, body_file: nil}}
  )(env)
  assert none["outcome"] == "blind"
  raised = exchange(
    creds,
    "m",
    {pipe: (_m, _u, _h, _b, _t) -> raise(:broken, "x")}
  )(env) rescue
    :raised
  assert raised == :raised
  assert exchange(credentials({}), "m", nil)(env)["refusal"]["why"] ==
    "no_credentials: the environment carries no AWS access key or secret"
end

test "stream_reply skips an event payload that is not JSON"
  r = stream_reply(
    200,
    append(
      event("contentBlockDelta", "not json"),
      event("contentBlockDelta", "{\"delta\":{\"text\":\"a\"}}")
    )
  )
  assert r[:provider]["output"]["message"]["content"] == [{"text" => "a"}]
end

test "each layer of a cached request is closed by a cache point, and an uncached one has none"
  env = {
    "messages" => [
      {"role" => "system", "content" => [{"type" => "text", "text" => "a"}]},
      {"role" => "system", "content" => [{"type" => "text", "text" => "b"}]},
      {"role" => "user", "content" => [{"type" => "text", "text" => "q"}]}
    ]
  }
  point = {"cachePoint" => {"type" => "default"}}
  assert body_of(env, true)["system"] ==
    [{"text" => "a"}, point, {"text" => "b"}, point]
  assert body_of(env)["system"] == [{"text" => "a"}, {"text" => "b"}]
  assert body_of(env, true)["messages"] == body_of(env)["messages"]
end
