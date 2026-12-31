@moduledoc """
sodan::access — how the programs of one person reach a model: an ordered list of doors, the first that opens wins.

A door that never prompts is a provisioned key (`key`) or a sign-in that is
still good (`sign_in`). A door that prompts asks the person: a fingerprint for
a key in 1Password (`onepassword`), or the browser (`sign_in_again`). The
program asks by itself, and only when somebody is there: inside the hours, at
the machine, not again too soon, not after a no, never two programs at once.

A session minted from a key is kept in `home` until ten minutes before it
ends, in a file only its owner reads, and every program of the person uses it,
so one fingerprint serves them all. The key itself is never written down, and
no reason, record or command line carries a secret.

    open([], {})[:creds] #=> nil
"""

use("hizuke", [:rfc3339_of_ms])
use("kousei", [:overlay])
use("moji", %i[slice_chars strip_suffix])
use("retsu", %i[find_first first size])
use("sodan/bedrock", %i[assume_role credentials])
use("sodan/core", %i[refusal refusal?])

KINDS = {
  "key" => false,
  "sign_in" => false,
  "onepassword" => true,
  "sign_in_again" => true
}

EARLY_MS = 600_000

@doc """
asking: when a program may ask the person, unless `opts` says otherwise: `hours` are the local hours from and up to, `idle_seconds` is how long the keyboard and mouse may have been still.

    asking["every_minutes"] #=> 30
"""
def asking()
  {
    "enable" => true,
    "every_minutes" => 30,
    "after_no_minutes" => 240,
    "hours" => [8, 22],
    "idle_seconds" => 120
  }
end

@doc """
limits: how long, in milliseconds, each program may take: the sign-in, a fingerprint, the browser, and a look at the machine.

    limits["sign_in"] #=> 20000
"""
def limits()
  {
    "sign_in" => 20000,
    "onepassword" => 90000,
    "sign_in_again" => 180_000,
    "look" => 5000
  }
end

@doc """
settled: the options with what nobody set filled in.

    settled({"ask" => {"every_minutes" => 5}})["ask"]["after_no_minutes"] #=> 240
"""
def settled(opts)
  o = overlay({"region" => "us-east-2", "prompt" => false, "by" => ""}, opts)
  overlay(
    o,
    {
      "home" => if (o["home"] or "") == ""
        path_join(getenv("HOME", "."), ".local/state/sodan/access")
      else
        o["home"]
      end,
      "ask" => overlay(asking, o["ask"] or {}),
      "limits" => overlay(limits, o["limits"] or {})
    }
  )
end

@doc """
hands: what the doors do to the machine, each a function a test replaces: `run` a program for at most some milliseconds, the clock, the local hour, how long the person has been still (nil when that cannot be known), and the wire to AWS.
"""
def hands(o)
  look = o["limits"]["look"]
  {
    run: ran,
    now_ms: () -> now_ms,
    hour: () -> hour_of(ran(look, %w[date +%H])),
    idle_s: () -> idle_of(ran(look, idle_words)),
    wire: http_request
  }
end

def ran(ms, words)
  out = exec_within(ms, *words) rescue nil
  if out.nil?
    {status: 127, stdout: "", stderr: "", late: false}
  else
    {
      status: out.status,
      stdout: out.stdout,
      stderr: out.stderr,
      late: out.timed_out
    }
  end
end

@doc """
hour_of: the hour a clock program said, or nil.

    hour_of({status: 0, stdout: "08"}) #=> 8
    hour_of({status: 1, stdout: ""}) #=> nil
"""
def hour_of(out)
  if out[:status] == 0
    to_int(trim(out[:stdout]))
  end
end

def idle_words()
  %w[/usr/sbin/ioreg -c IOHIDSystem -d 4 -r -k HIDIdleTime]
end

@doc """
idle_of: how many seconds the person has been still, from what `ioreg` said; nil when it said nothing of the kind, which reads as nobody there.

    idle_of({status: 0, stdout: "\"HIDIdleTime\" = 5000000000"}) #=> 5
    idle_of({status: 127, stdout: ""}) #=> nil
"""
def idle_of(out)
  parts = split(out[:stdout] or "", "\"HIDIdleTime\" = ")
  if out[:status] == 0 and size(parts) > 1
    ns = to_int(trim(first(split(parts[1], line_break))))
    if ns != nil
      floor(ns / 1_000_000_000)
    end
  end
end

@doc """
not_now: why the person is not asked now, or nil when they may be. `seen` is {now_ms, hour, idle_s, asked}, where `asked` are the lines of what was asked before.

    not_now(asking, {now_ms: 0, hour: 12, idle_s: 1, asked: []}) #=> nil
    not_now(asking, {now_ms: 0, hour: 12, idle_s: nil, asked: []}) #=> "nobody is at the machine"
"""
def not_now(ask, seen)
  within = (r, minutes) -> seen[:now_ms] - r["at_ms"] < minutes * 60000
  recent = any?((r) -> within(r, ask["every_minutes"]), seen[:asked])
  declined = any?(
    fn(r)
      member?(r["outcome"], %w[no late]) and within(r, ask["after_no_minutes"])
    end,
    seen[:asked]
  )
  if ask["enable"] != true
    "asking is turned off"
  elsif seen[:hour].nil? or
      seen[:hour] < ask["hours"][0] or
      seen[:hour] >= ask["hours"][1]
    "it is outside the hours for asking"
  elsif seen[:idle_s].nil? or seen[:idle_s] > ask["idle_seconds"]
    "nobody is at the machine"
  elsif declined
    "the last ask was turned down"
  elsif recent
    "it asked a short while ago"
  end
end

@doc """
may_ask?: whether the person may be asked now.

    may_ask?(asking, {now_ms: 0, hour: 3, idle_s: 1, asked: []}) #=> false
"""
def may_ask?(ask, seen)
  not_now(ask, seen).nil?
end

@doc """
kept_name: the name of the file a role's session is kept in, the same for every door to that role.

    kept_name("arn:x") == kept_name("arn:y") #=> false
"""
def kept_name(role)
  "session-#{slice_chars(blake3_hex(role), 0, 16)}.json"
end

@doc """
still_good?: whether a kept session may be used at an instant.

    still_good?({"until_ms" => 1000000}, 399999) #=> true
    still_good?({"until_ms" => 1000000}, 400000) #=> false
"""
def still_good?(held, now)
  map?(held) and
    integer?(held["until_ms"]) and
    held["until_ms"] - EARLY_MS > now
end

@doc """
session_of: a session in the shape the signer reads.

    session_of("a", "s", "t", "r")[:region] #=> "r"
"""
def session_of(access_key, secret_key, session_token, region)
  {access_key:, secret_key:, session_token:, region:}
end

@doc """
kept: the session of a role that a program of this person minted before, when it may still be used.
"""
def kept(o, role, now)
  held = json_read(read_file(path_join(o["home"], kept_name(role)))) rescue nil
  if still_good?(held, now)
    {
      creds: session_of(
        held["access_key"],
        held["secret_key"],
        held["session_token"],
        o["region"]
      ),
      until: rfc3339_of_ms(held["until_ms"])
    }
  end
end

@doc """
closed: a path of ours closed to everybody else, answered back; one that cannot be closed raises `:not_closed`, so nothing is ever written where others read.
"""
def closed(o, mode, path)
  if ran(o["limits"]["look"], ["chmod", mode, path])[:status] != 0
    raise(:not_closed, "#{path} could not be closed to others")
  end
  path
end

def closed_home(o)
  mkdir_p(o["home"])
  closed(o, "700", o["home"])
end

@doc """
keep: a session written where the next program finds it. The file is closed to others before a word is in it.
"""
def keep(o, role, creds, until_ms)
  path = path_join(closed_home(o), kept_name(role))
  mine = "#{path}.#{nonce}"
  write_file(mine, "")
  write_file(
    closed(o, "600", mine),
    json_stringify(
      {
        "until_ms" => until_ms,
        "access_key" => creds[:access_key],
        "secret_key" => creds[:secret_key],
        "session_token" => creds[:session_token]
      }
    )
  )
  rename_file(mine, path)
end

def nonce()
  slice_chars(blake3_hex(temp_dir("access")), 0, 16)
end

@doc """
forget: every kept session put away, for when AWS no longer takes one before its end. The next open mints again.
"""
def forget(opts)
  home = settled(opts or {})["home"]
  if is_dir?(home)
    map(
      (n) -> rm(path_join(home, n)),
      filter((n) -> starts_with?(n, "session-"), map(path_basename, ls(home)))
    )
  end
  nil
end

@doc """
asked_before: the lines of what was asked, oldest first; a torn line loses only itself.
"""
def asked_before(home)
  path = path_join(home, "asked.jsonl")
  if is_file?(path)
    filter(
      (r) -> map?(r) and integer?(r["at_ms"]),
      map((l) -> json_read(l) rescue nil, split(read_file(path), line_break))
    )
  else
    []
  end
end

@doc """
noted: one ask and how it ended, written down as one line, with no secret in it.
"""
def noted(o, kind, at, outcome)
  append_file(
    path_join(o["home"], "asked.jsonl"),
    unlines(
      [
        json_stringify(
          {
            "at" => rfc3339_of_ms(at),
            "at_ms" => at,
            "door" => kind,
            "by" => o["by"],
            "outcome" => outcome
          }
        )
      ]
    )
  )
end

def lock_path(o)
  path_join(o["home"], "asking")
end

def owner_of(path)
  json_read(read_file(path_join(path, "owner"))) rescue nil
end

@doc """
clear_dead: a lock older than the longest ask was left by a program that died asking: it is put aside under the name of its own holder, and written down as an ask nobody answered. That name can be taken once, so of two programs that find the same dead lock one puts it aside, and neither ever moves a living one.
"""
def clear_dead(o, now)
  held = owner_of(lock_path(o))
  longest = o["limits"]["onepassword"] + o["limits"]["sign_in_again"]
  if held != nil and now - held["at_ms"] > longest
    aside = rename_file(lock_path(o), "#{lock_path(o)}.#{held["id"]}") rescue
      :taken
    if aside != :taken
      noted(o, held["door"], held["at_ms"], "late")
    end
  end
end

@doc """
take_lock: the one right to ask, as the name it is held under, or nil; taken by moving a directory of our own into place, which the system refuses while another is there.
"""
def take_lock(o, kind, now)
  id = nonce
  mine = "#{lock_path(o)}.#{id}"
  clear_dead(o, now)
  mkdir_p(mine)
  write_file(
    path_join(mine, "owner"),
    json_stringify({"id" => id, "at_ms" => now, "door" => kind})
  )
  rename_file(mine, lock_path(o)) rescue rm_rf(mine)
  if holds?(o, id)
    id
  end
end

def holds?(o, id)
  held = owner_of(lock_path(o))
  held != nil and held["id"] == id
end

def shut(why)
  {why:}
end

@doc """
refused_code: the short code of an AWS refusal, and nothing else of what it said.

    refused_code(refusal("http_403", "{\"Error\":{\"Code\":\"AccessDenied\",\"Message\":\"m\"}}")) #=> "http_403 AccessDenied"
    refused_code(refusal("http_500", "x")) #=> "http_500"
"""
def refused_code(r)
  said = json_read(r.detail) rescue nil
  code = if map?(said)
    dig(said, "Error", "Code")
  end
  if string?(code)
    "#{r.reason} #{slice_chars(code, 0, 60)}"
  else
    to_s(r.reason)
  end
end

def filled?(row, name)
  not member?(get(row, name), [nil, ""])
end

@doc """
minted: a session for the row's role from a key pair, kept for the next program; with no role, the pair itself, which is never kept.
"""
def minted(o, h, row, access_key, secret_key)
  base = credentials(
    {
      AWS_ACCESS_KEY_ID: access_key,
      AWS_SECRET_ACCESS_KEY: secret_key,
      AWS_REGION: o["region"]
    }
  )
  if not filled?(row, "role")
    {creds: base, until: nil}
  else
    got = assume_role(
      base,
      row["role"],
      row["session"] or "sodan-access",
      {seconds: row["seconds"] or 3600, transport: h[:wire]}
    ) rescue
      refusal(:unreachable, "")
    if refusal?(got)
      shut("AWS did not give the role: #{refused_code(got)}")
    else
      ends = floor((got[:expires_at] or 0) * 1000)
      keep(o, row["role"], got, ends) rescue nil
      {creds: dissoc(got, :expires_at), until: rfc3339_of_ms(ends)}
    end
  end
end

def file_text(path)
  trim(read_file(path)) rescue ""
end

@doc """
by_key: the door of a provisioned key, read from the two files that hold it.
"""
def by_key(o, h, row)
  missing = find_first(
    (k) -> file_text(get(row, k) or "") == "",
    %w[access_key_file secret_key_file]
  )
  if missing != nil
    shut("nothing to read at #{missing} (#{get(row, missing) or "not set"})")
  else
    minted(
      o,
      h,
      row,
      file_text(row["access_key_file"]),
      file_text(row["secret_key_file"])
    )
  end
end

@doc """
utc: an instant as AWS writes it, in the one spelling this module answers.

    utc("2026-12-31T10:00:00+00:00") #=> "2026-12-31T10:00:00Z"
"""
def utc(text)
  if string?(text) and ends_with?(text, "+00:00")
    "#{strip_suffix(text, "+00:00")}Z"
  else
    text
  end
end

@doc """
by_sign_in: the door of a sign-in that is still good. AWS's own tools keep it, for every program alike, so nothing is kept here.
"""
def by_sign_in(o, h, row)
  run = h[:run]
  out = run(
    o["limits"]["sign_in"],
    [
      row["aws"] or "aws",
      "configure",
      "export-credentials",
      "--profile",
      row["profile"],
      "--format",
      "process"
    ]
  )
  held = if out[:status] == 0
    json_read(out[:stdout]) rescue nil
  end
  creds = if map?(held)
    credentials(
      {
        AWS_ACCESS_KEY_ID: held["AccessKeyId"],
        AWS_SECRET_ACCESS_KEY: held["SecretAccessKey"],
        AWS_SESSION_TOKEN: held["SessionToken"],
        AWS_REGION: o["region"]
      }
    )
  end
  if out[:late]
    shut("the sign-in did not answer in #{o["limits"]["sign_in"]} ms")
  elsif creds.nil? or refusal?(creds)
    shut("there is no good sign-in for #{row["profile"]}")
  else
    {creds:, until: utc(held["Expiration"])}
  end
end

@doc """
outcome_of: how an ask ended: `yes`, `no` when the person turned it down, `late` when nobody answered, `failed` for anything else.

    outcome_of({status: 0, late: false}) #=> "yes"
    outcome_of({status: 1, late: false, stderr: "authorization prompt dismissed"}) #=> "no"
    outcome_of({status: 1, late: false, stderr: "no such item"}) #=> "failed"
    outcome_of({status: -1, late: true}) #=> "late"
"""
def outcome_of(out)
  said = downcase(out[:stderr] or "")
  if out[:late]
    "late"
  elsif out[:status] == 0
    "yes"
  elsif any?((w) -> contains?(said, w), %w[dismissed denied cancel rejected])
    "no"
  else
    "failed"
  end
end

def unopened(outcome, what)
  why = case outcome
  when "no"
    "#{what} was turned down"
  when "late"
    "nobody answered #{what}"
  else
    "#{what} could not be asked for"
  end
  {why:, outcome:}
end

@doc """
blank_for: the blank in a form that 1Password's program fills with what a reference names.

    blank_for("op://v/i/f") #=> "{{ op://v/i/f }}"
"""
def blank_for(reference)
  "{{ #{reference} }}"
end

@doc """
by_onepassword: the door of a key in 1Password. Both halves are read by one program run, so there is one fingerprint; the file it reads holds the two references and no secret.
"""
def by_onepassword(o, h, row)
  form = path_join(o["home"], "references.#{nonce}.json")
  write_file(
    form,
    json_stringify(
      {
        "access_key" => blank_for(row["access_key"]),
        "secret_key" => blank_for(row["secret_key"])
      }
    )
  )
  account = if filled?(row, "account")
    ["--account", row["account"]]
  else
    []
  end
  run = h[:run]
  out = run(
    o["limits"]["onepassword"],
    append([row["op"] or "op", "inject", "--in-file", form], account)
  )
  rm(form)
  pair = json_read(out[:stdout]) rescue nil
  outcome = outcome_of(out)
  if outcome != "yes"
    unopened(outcome, "the fingerprint")
  elsif not map?(pair) or
      not filled?(pair, "access_key") or
      not filled?(pair, "secret_key")
    {why: "the item in 1Password holds no key pair", outcome:}
  else
    assoc(
      minted(o, h, row, trim(pair["access_key"]), trim(pair["secret_key"])),
      :outcome,
      outcome
    )
  end
end

@doc """
by_browser: the door of a new sign-in: the browser opens, 1Password fills it, and the sign-in is read as `by_sign_in` reads it.
"""
def by_browser(o, h, row)
  run = h[:run]
  out = run(
    o["limits"]["sign_in_again"],
    [row["aws"] or "aws", "sso", "login", "--profile", row["profile"]]
  )
  outcome = outcome_of(out)
  if outcome != "yes"
    unopened(outcome, "the sign-in")
  else
    assoc(by_sign_in(o, h, row), :outcome, outcome)
  end
end

@doc """
unfit: why a row is no door at all, or nil.

    unfit({"kind" => "window"}) #=> "there is no door of this kind"
    unfit({"kind" => "onepassword", "access_key" => "op://a", "secret_key" => "op://b"}) #=> "a key from 1Password needs a role: only a session is ever kept"
"""
def unfit(row)
  if not map?(row) or get(KINDS, row["kind"]).nil?
    "there is no door of this kind"
  elsif row["kind"] == "onepassword" and not filled?(row, "role")
    "a key from 1Password needs a role: only a session is ever kept"
  elsif row["kind"] == "onepassword" and
      any?(
        (k) -> not starts_with?(get(row, k) or "", "op://"),
        %w[access_key secret_key]
      )
    "a key from 1Password is named by two op:// references"
  elsif member?(row["kind"], %w[sign_in sign_in_again]) and
      not filled?(row, "profile")
    "no profile is set"
  end
end

def seen_by(o, h, now)
  hour = h[:hour]
  idle = h[:idle_s]
  {now_ms: now, hour: hour(), idle_s: idle(), asked: asked_before(o["home"])}
end

def waits(why)
  {why:, waits: true}
end

def kept_for(o, row, now)
  if filled?(row, "role")
    kept(o, row["role"], now)
  end
end

@doc """
asked_for: a door that prompts, when this program may ask and the person may be asked. What was asked and what was kept are looked at again once the right to ask is held, so of two programs the second uses what the first was given.
"""
def asked_for(o, h, row, now)
  early = if o["prompt"] != true
    "this program does not ask"
  else
    not_now(o["ask"], seen_by(o, h, now))
  end
  if early != nil
    waits(early)
  elsif (closed_home(o) rescue nil).nil?
    waits("the shared directory could not be closed to others")
  else
    id = take_lock(o, row["kind"], now)
    if id.nil?
      waits("another program is asking")
    else
      under_lock(o, h, row, now, id)
    end
  end
end

def under_lock(o, h, row, now, id)
  held = kept_for(o, row, now)
  again = not_now(o["ask"], seen_by(o, h, now))
  if held != nil
    held
  elsif again != nil
    waits(again)
  else
    out = if row["kind"] == "onepassword"
      by_onepassword(o, h, row)
    else
      by_browser(o, h, row)
    end
    noted(o, row["kind"], now, out[:outcome])
    out
  end
ensure
  if holds?(o, id)
    rm_rf(lock_path(o))
  end
end

def tried(o, h, row, now)
  wrong = unfit(row)
  held = if wrong.nil?
    kept_for(o, row, now)
  end
  if wrong != nil
    shut(wrong)
  elsif held != nil
    held
  elsif row["kind"] == "key"
    by_key(o, h, row)
  elsif row["kind"] == "sign_in"
    by_sign_in(o, h, row)
  else
    asked_for(o, h, row, now)
  end
end

def on?(row)
  not (map?(row) and row["enable"] == false)
end

@doc """
open: the first of the doors that opens: {door:, creds:, until:}, with `creds` as `sodan::bedrock::credentials` answers them. When none does: {creds: nil, why: [[kind, why], …], ask:}, where `ask` names the first door that would have asked the person, had it been the time to.

`opts` are `home`, `region`, `prompt` (whether this program may ask at all), `by` (its name in the record of asks), `ask` (see `asking`) and `limits` (see `limits`). A row with `enable` false is passed over. `with` replaces the hands that touch the machine.

    open([{"kind" => "sign_in", "enable" => false}], {})[:why] #=> []
"""
def open(doors, opts, with?)
  o = settled(opts or {})
  h = overlay(hands(o), with or {})
  clock = h[:now_ms]
  now = clock()
  reduce(
    fn(acc, row)
      if acc[:creds] != nil
        acc
      else
        kind = if map?(row)
          to_s(row["kind"])
        else
          ""
        end
        got = tried(o, h, row, now)
        if got[:creds] != nil
          {door: kind, creds: got[:creds], until: got[:until]}
        else
          {
            creds: nil,
            why: append(acc[:why], [[kind, got[:why]]]),
            ask: if acc[:ask].nil? and got[:waits] == true
              kind
            else
              acc[:ask]
            end
          }
        end
      end
    end,
    {creds: nil, why: [], ask: nil},
    filter(on?, doors or [])
  )
end

def trial_secret()
  "trial-long-lived"
end

def trial_minted()
  "trial-minted"
end

def trial_reference(field)
  "op://vault/item/#{field}"
end

def trial_role()
  "arn:aws:iam::123456789012:role/trial"
end

def trial_item()
  {
    "kind" => "onepassword",
    "op" => "op",
    "access_key" => trial_reference("id"),
    "secret_key" => trial_reference("secret"),
    "role" => trial_role,
    "seconds" => 43200,
    "session" => "trial"
  }
end

def trial_key(dir)
  write_file(path_join(dir, "id"), unlines(["AKIATRIAL"]))
  write_file(path_join(dir, "secret"), unlines([trial_secret]))
  {
    "kind" => "key",
    "access_key_file" => path_join(dir, "id"),
    "secret_key_file" => path_join(dir, "secret"),
    "role" => trial_role
  }
end

def trial_opts(dir, more?)
  overlay(
    {
      "home" => path_join(dir, "home"),
      "prompt" => true,
      "by" => "trial",
      "limits" => {"look" => 600_000}
    },
    more or {}
  )
end

def trial_pair()
  {
    status: 0,
    stdout: json_stringify(
      {"access_key" => "AKIATRIAL", "secret_key" => trial_secret}
    ),
    stderr: "",
    late: false
  }
end

@doc """
trial_hands: hands with a person at the machine at noon, programs that answer `out`, and an AWS that gives the role for an hour. `log` is the file each program run and each call to AWS is written to, one line each.
"""
def trial_hands(log, now, out)
  {
    now_ms: () -> now,
    hour: () -> 12,
    idle_s: () -> 1,
    run: fn(_ms, words)
      append_file(log, unlines([join(words, " ")]))
      out
    end,
    wire: fn(_method, _url, _headers, _body, _ms)
      append_file(log, unlines(["sts"]))
      {
        status: 200,
        body: json_stringify(
          {
            "AssumeRoleResponse" => {
              "AssumeRoleResult" => {
                "Credentials" => {
                  "AccessKeyId" => "ASIATRIAL",
                  "SecretAccessKey" => trial_minted,
                  "SessionToken" => "trial-token",
                  "Expiration" => now / 1000 + 3600
                }
              }
            }
          }
        )
      }
    end
  }
end

def trial_log(log)
  if is_file?(log)
    filter((l) -> l != "", split(read_file(log), line_break))
  else
    []
  end
end

test "a provisioned key opens without a prompt, and its session serves the next program", {
  kind: :integration,
  allow: %i[clock environment filesystem network process]
}
  dir = temp_dir("access")
  log = path_join(dir, "log")
  row = trial_key(dir)
  quiet = trial_opts(dir, {"prompt" => false})
  now = 1_798_700_000_000
  first_time = open([row], quiet, trial_hands(log, now, trial_pair))
  assert [first_time[:door], first_time[:until]] ==
    %w[key 2026-12-31T07:53:20.000Z]
  assert first_time[:creds][:session_token] == "trial-token"
  assert first_time[:creds][:region] == "us-east-2"
  assert trial_log(log) == ["sts"]
  again = open([row], quiet, trial_hands(log, now + 49 * 60000, trial_pair))
  assert again[:creds][:access_key] == "ASIATRIAL"
  assert trial_log(log) == ["sts"]
  open([row], quiet, trial_hands(log, now + 51 * 60000, trial_pair))
  assert trial_log(log) == %w[sts sts]
  rm_rf(dir)
end

test "one fingerprint serves two programs, and the second never asks", {
  kind: :integration,
  allow: %i[clock environment filesystem network process]
}
  dir = temp_dir("access")
  log = path_join(dir, "log")
  now = 1_798_700_000_000
  one = open([trial_item], trial_opts(dir), trial_hands(log, now, trial_pair))
  two = open(
    [trial_item],
    trial_opts(dir, {"prompt" => false, "by" => "other"}),
    trial_hands(log, now + 1000, trial_pair)
  )
  assert [one[:door], two[:door]] == %w[onepassword onepassword]
  assert one[:creds] == two[:creds]
  assert size(filter((l) -> starts_with?(l, "op "), trial_log(log))) == 1
  assert map(
    (r) -> [r["door"], r["by"], r["outcome"]],
    asked_before(path_join(dir, "home"))
  ) == [%w[onepassword trial yes]]
  rm_rf(dir)
end

test "nothing kept, recorded or run carries the key, and what is kept is closed to others", {
  kind: :integration,
  allow: %i[clock environment filesystem network process]
}
  dir = temp_dir("access")
  log = path_join(dir, "log")
  home = path_join(dir, "home")
  open(
    [trial_item],
    trial_opts(dir),
    trial_hands(log, 1_798_700_000_000, trial_pair)
  )
  names = map(path_basename, ls(home))
  assert size(names) == 2 and
    member?("asked.jsonl", names) and
    member?(kept_name(trial_role), names)
  said = join(
    append(map((n) -> read_file(path_join(home, n)), names), [read_file(log)]),
    ""
  )
  assert not contains?(said, trial_secret)
  assert not contains?(read_file(path_join(home, "asked.jsonl")), "trial-")
  shown = ran(
    600_000,
    ["ls", "-ld", home, path_join(home, kept_name(trial_role))]
  )
  modes = map(
    (l) -> slice_chars(l, 0, 10),
    filter((l) -> l != "", split(shown[:stdout], line_break))
  )
  assert size(modes) == 2 and
    member?("-rw-------", modes) and
    member?("drwx------", modes)
  rm_rf(dir)
end

test "a fingerprint turned down is not asked for again until the wait is over", {
  kind: :integration,
  allow: %i[clock environment filesystem network process]
}
  dir = temp_dir("access")
  log = path_join(dir, "log")
  now = 1_798_700_000_000
  no = {
    status: 1,
    stdout: "",
    stderr: "authorization prompt dismissed",
    late: false
  }
  at = fn(minutes, out)
    open(
      [trial_item],
      trial_opts(dir),
      trial_hands(log, now + minutes * 60000, out)
    )
  end
  refused = at(0, no)
  assert refused[:creds].nil?
  assert refused[:why] == [["onepassword", "the fingerprint was turned down"]]
  assert refused[:ask].nil?
  later = at(239, trial_pair)
  assert [later[:ask], later[:why][0][1]] ==
    ["onepassword", "the last ask was turned down"]
  assert size(trial_log(log)) == 1
  assert at(241, trial_pair)[:door] == "onepassword"
  rm_rf(dir)
end

test "two programs at once ask once", {
  kind: :integration,
  allow: %i[clock environment filesystem network process]
}
  dir = temp_dir("access")
  log = path_join(dir, "log")
  now = 1_798_700_000_000
  calm = trial_hands(log, now, trial_pair)
  inner = path_join(dir, "inner")
  busy = assoc(
    calm,
    :run,
    fn(ms, words)
      other = open([trial_item], trial_opts(dir, {"by" => "other"}), calm)
      write_file(inner, json_stringify([other[:ask], other[:why][0][1]]))
      run = calm[:run]
      run(ms, words)
    end
  )
  assert open([trial_item], trial_opts(dir), busy)[:door] == "onepassword"
  assert json_read(read_file(inner)) ==
    ["onepassword", "another program is asking"]
  assert size(filter((l) -> starts_with?(l, "op "), trial_log(log))) == 1
  assert not is_dir?(path_join(path_join(dir, "home"), "asking"))
  rm_rf(dir)
end

test "a program that died asking holds the right to ask only so long, and counts as no answer", {
  kind: :integration,
  allow: %i[clock environment filesystem network process]
}
  dir = temp_dir("access")
  o = settled(trial_opts(dir))
  now = 1_798_700_000_000
  closed_home(o)
  assert take_lock(o, "onepassword", now) != nil
  assert take_lock(o, "onepassword", now + 270_000).nil?
  assert take_lock(o, "onepassword", now + 270_001) != nil
  assert map((r) -> [r["at_ms"], r["outcome"]], asked_before(o["home"])) ==
    [[now, "late"]]
  rm_rf(dir)
end

test "the doors are tried in order, a row turned off is passed over, and a door that waits is named", {
  kind: :integration,
  allow: %i[clock environment filesystem network process]
}
  dir = temp_dir("access")
  log = path_join(dir, "log")
  gone = {status: 255, stdout: "", stderr: "the token has expired", late: false}
  doors = [
    assoc(trial_key(dir), "enable", false),
    {
      "kind" => "key",
      "access_key_file" => path_join(dir, "nowhere"),
      "role" => trial_role
    },
    {"kind" => "sign_in", "aws" => "aws", "profile" => "trial"},
    assoc(trial_item, "role", ""),
    trial_item,
    {"kind" => "sign_in_again", "aws" => "aws", "profile" => "trial"}
  ]
  out = open(
    doors,
    trial_opts(dir, {"prompt" => false}),
    trial_hands(log, 1_798_700_000_000, gone)
  )
  assert map(first, out[:why]) ==
    %w[key sign_in onepassword onepassword sign_in_again]
  assert starts_with?(out[:why][0][1], "nothing to read at access_key_file")
  assert out[:why][1][1] == "there is no good sign-in for trial"
  assert out[:why][2][1] ==
    "a key from 1Password needs a role: only a session is ever kept"
  assert out[:ask] == "onepassword"
  assert trial_log(log) ==
    ["aws configure export-credentials --profile trial --format process"]
  rm_rf(dir)
end

test "a new sign-in opens the browser once and is then read as any sign-in", {
  kind: :integration,
  allow: %i[clock environment filesystem network process]
}
  dir = temp_dir("access")
  log = path_join(dir, "log")
  held = {
    status: 0,
    stdout: json_stringify(
      {
        "AccessKeyId" => "ASIATRIAL",
        "SecretAccessKey" => trial_minted,
        "SessionToken" => "trial-token",
        "Expiration" => "2026-12-31T18:00:00+00:00"
      }
    ),
    stderr: "",
    late: false
  }
  row = {"kind" => "sign_in_again", "aws" => "aws", "profile" => "trial"}
  out = open([row], trial_opts(dir), trial_hands(log, 1_798_700_000_000, held))
  assert [out[:door], out[:until]] == %w[sign_in_again 2026-12-31T18:00:00Z]
  assert trial_log(log) ==
    [
      "aws sso login --profile trial",
      "aws configure export-credentials --profile trial --format process"
    ]
  rm_rf(dir)
end

test "a role AWS refuses is told by its code alone", {
  kind: :integration,
  allow: %i[clock environment filesystem network process]
}
  dir = temp_dir("access")
  hands_of = trial_hands(path_join(dir, "log"), 1_798_700_000_000, trial_pair)
  said = assoc(
    hands_of,
    :wire,
    fn(_method, _url, _headers, _body, _ms)
      {
        status: 403,
        body: "{\"Error\":{\"Code\":\"AccessDenied\",\"Message\":\"#{trial_secret}\"}}"
      }
    end
  )
  out = open([trial_key(dir)], trial_opts(dir), said)
  assert out[:why] ==
    [["key", "AWS did not give the role: http_403 AccessDenied"]]
  rm_rf(dir)
end

test "a session put away is minted again", {
  kind: :integration,
  allow: %i[clock environment filesystem network process]
}
  dir = temp_dir("access")
  log = path_join(dir, "log")
  calm = trial_hands(log, 1_798_700_000_000, trial_pair)
  open([trial_key(dir)], trial_opts(dir), calm)
  forget(trial_opts(dir))
  open([trial_key(dir)], trial_opts(dir), calm)
  assert trial_log(log) == %w[sts sts]
  rm_rf(dir)
end

test "this machine answers the hour and a program that is not there is a plain no", {
  kind: :integration,
  allow: %i[clock environment filesystem network process]
}
  h = hands(settled({"limits" => {"look" => 600_000}}))
  hour = h[:hour]
  assert hour() >= 0 and hour() < 24
  assert ran(600_000, ["no-such-program-here"])[:status] == 127
end

test "when the person may be asked"
  seen = {now_ms: 100 * 60000, hour: 12, idle_s: 1, asked: []}
  yes = [{"at_ms" => 80 * 60000, "outcome" => "yes"}]
  failed = [{"at_ms" => 60 * 60000, "outcome" => "failed"}]
  assert may_ask?(asking, seen)
  assert not_now(asking, assoc(seen, :asked, yes)) ==
    "it asked a short while ago"
  assert may_ask?(asking, assoc(seen, :asked, failed))
  assert not may_ask?(asking, assoc(seen, :hour, 22))
  assert may_ask?(asking, assoc(seen, :hour, 8))
  assert not may_ask?(asking, assoc(seen, :hour, nil))
  assert not may_ask?(asking, assoc(seen, :idle_s, 121))
  assert not may_ask?(assoc(asking, "enable", false), seen)
end

test "a program's clock, idle time or words that cannot be read are no answer", {
  kind: :integration,
  allow: %i[clock environment filesystem network process]
}
  assert hour_of({status: 0, stdout: "x"}).nil?
  assert idle_of({status: 0, stdout: "\"HIDIdleTime\" = x"}).nil?
  idle = hands(settled({"limits" => {"look" => 600_000}}))[:idle_s]
  still = idle()
  assert still.nil? or still >= 0
  dir = temp_dir("access")
  row = {"kind" => "sign_in", "profile" => "trial"}
  said = fn(out)
    get(
      open(
        [row],
        trial_opts(dir),
        trial_hands(path_join(dir, "log"), 1_798_700_000_000, out)
      ),
      :why
    )
  end
  assert said({status: 0, stdout: "x", stderr: "", late: false}) ==
    [["sign_in", "there is no good sign-in for trial"]]
  assert said({status: -1, stdout: "", stderr: "", late: true}) ==
    [["sign_in", "the sign-in did not answer in 20000 ms"]]
  assert utc("2026-12-31T10:00:00Z") == "2026-12-31T10:00:00Z"
  rm_rf(dir)
end

test "a row that is no door is told, and the rows after a door that opens are left alone", {
  kind: :integration,
  allow: %i[clock environment filesystem network process]
}
  dir = temp_dir("access")
  log = path_join(dir, "log")
  bare = dissoc(trial_key(dir), "role")
  calm = trial_hands(log, 1_798_700_000_000, trial_pair)
  out = open(
    [
      "x",
      {"kind" => "window"},
      assoc(trial_item, "secret_key", "typed-in"),
      {"kind" => "sign_in"},
      bare,
      trial_item
    ],
    trial_opts(dir),
    calm
  )
  assert out ==
    {
      door: "key",
      creds: {
        access_key: "AKIATRIAL",
        secret_key: trial_secret,
        session_token: nil,
        region: "us-east-2"
      },
      until: nil
    }
  assert trial_log(log) == []
  assert not is_dir?(path_join(dir, "home"))
  assert map(unfit, ["x", {"kind" => "window"}]) ==
    ["there is no door of this kind", "there is no door of this kind"]
  assert unfit(assoc(trial_item, "secret_key", "typed-in")) ==
    "a key from 1Password is named by two op:// references"
  assert unfit({"kind" => "sign_in"}) == "no profile is set"
  rm_rf(dir)
end

test "an ask that nobody answers, that cannot be made or that gives no key says which", {
  kind: :integration,
  allow: %i[clock environment filesystem network process]
}
  said = fn(row, out)
    dir = temp_dir("access")
    log = path_join(dir, "log")
    got = open([row], trial_opts(dir), trial_hands(log, 1_798_700_000_000, out))
    noted_as = asked_before(path_join(dir, "home"))[0]["outcome"]
    rm_rf(dir)
    [got[:why][0][1], noted_as]
  end
  browser = {"kind" => "sign_in_again", "profile" => "trial"}
  quiet = {status: -1, stdout: "", stderr: "", late: true}
  broken = {status: 1, stdout: "", stderr: "no such item", late: false}
  other = {status: 0, stdout: "x", stderr: "", late: false}
  half = {status: 0, stdout: "{\"access_key\":\"a\"}", stderr: "", late: false}
  assert said(trial_item, quiet) == ["nobody answered the fingerprint", "late"]
  assert said(assoc(trial_item, "account", "a"), broken) ==
    ["the fingerprint could not be asked for", "failed"]
  assert said(trial_item, other) ==
    ["the item in 1Password holds no key pair", "yes"]
  assert said(trial_item, half) ==
    ["the item in 1Password holds no key pair", "yes"]
  assert said(browser, quiet) == ["nobody answered the sign-in", "late"]
end

test "a session that cannot be kept still opens the door, and nobody is asked where nothing can be kept", {
  kind: :integration,
  allow: %i[clock environment filesystem network process]
}
  dir = temp_dir("access")
  log = path_join(dir, "log")
  row = trial_key(dir)
  nowhere = trial_opts(dir, {"home" => path_join(path_join(dir, "id"), "home")})
  calm = trial_hands(log, 1_798_700_000_000, trial_pair)
  assert open([row], nowhere, calm)[:creds][:session_token] == "trial-token"
  out = open([trial_item], nowhere, calm)
  assert [out[:ask], out[:why][0][1]] ==
    ["onepassword", "the shared directory could not be closed to others"]
  assert trial_log(log) == ["sts"]
  assert (closed(settled(nowhere), "600", path_join(dir, "gone")) rescue
    "raised") == "raised"
  assert forget(nowhere).nil?
  rm_rf(dir)
end

test "AWS that cannot be reached is told as that", {
  kind: :integration,
  allow: %i[clock environment filesystem network process]
}
  dir = temp_dir("access")
  calm = trial_hands(path_join(dir, "log"), 1_798_700_000_000, trial_pair)
  far = assoc(
    calm,
    :wire,
    (_method, _url, _headers, _body, _ms) -> raise(:io, "far")
  )
  assert open([trial_key(dir)], trial_opts(dir), far)[:why] ==
    [["key", "AWS did not give the role: unreachable"]]
  rm_rf(dir)
end

test "what changed while a program waited for its turn to ask is seen: a session given, or a person gone", {
  kind: :integration,
  allow: %i[clock environment filesystem network process]
}
  dir = temp_dir("access")
  log = path_join(dir, "log")
  now = 1_798_700_000_000
  calm = trial_hands(log, now, trial_pair)
  looks = cell(0)
  leaves = assoc(
    calm,
    :idle_s,
    fn()
      cell_put(looks, cell_get(looks) + 1)
      if cell_get(looks) == 1
        1
      end
    end
  )
  gone = open([trial_item], trial_opts(dir), leaves)
  assert [gone[:ask], gone[:why][0][1]] ==
    ["onepassword", "nobody is at the machine"]
  given = assoc(
    calm,
    :idle_s,
    fn()
      o = settled(trial_opts(dir))
      keep(
        o,
        trial_role,
        {access_key: "a", secret_key: "s", session_token: "other"},
        now + 3_600_000
      )
      1
    end
  )
  assert open([trial_item], trial_opts(dir), given)[:creds][:session_token] ==
    "other"
  assert trial_log(log) == []
  rm_rf(dir)
end

test "a program that breaks while it asks lets the next one ask", {
  kind: :integration,
  allow: %i[clock environment filesystem network process]
}
  dir = temp_dir("access")
  o = settled(trial_opts(dir))
  breaks = assoc(
    trial_hands(path_join(dir, "log"), 1_798_700_000_000, trial_pair),
    :run,
    (_ms, _words) -> raise(:io, "broken")
  )
  assert (open([trial_item], trial_opts(dir), breaks) rescue "raised") ==
    "raised"
  assert not is_dir?(lock_path(o))
  rm_rf(dir)
end

test "a program never lets go of a right to ask that is no longer its own, and a dead one is put aside once", {
  kind: :integration,
  allow: %i[clock environment filesystem network process]
}
  dir = temp_dir("access")
  now = 1_798_700_000_000
  o = settled(trial_opts(dir))
  calm = trial_hands(path_join(dir, "log"), now, trial_pair)
  robbed = assoc(
    calm,
    :run,
    fn(_ms, _words)
      write_file(
        path_join(lock_path(o), "owner"),
        json_stringify({"id" => "other", "at_ms" => now, "door" => "d"})
      )
      trial_pair
    end
  )
  open([trial_item], trial_opts(dir), robbed)
  assert owner_of(lock_path(o))["id"] == "other"
  mkdir_p("#{lock_path(o)}.other")
  write_file(path_join("#{lock_path(o)}.other", "owner"), "{}")
  clear_dead(o, now + 300_000)
  assert owner_of(lock_path(o))["id"] == "other"
  assert size(asked_before(o["home"])) == 1
  rm_rf(dir)
end
