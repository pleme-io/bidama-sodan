@moduledoc """
sodan-session: mint one short session for the Bedrock invoke role and hand it to the model socket.

A base identity (an access key pair read from files, never from argv) assumes `SODAN_ROLE_ARN` through STS. The session lands as one file per name in `SODAN_SESSION_DIR` (AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_SESSION_TOKEN, AWS_REGION, written beside and renamed, so a reader never sees half a session), and, when `SODAN_SECRET` names `<namespace>/<name>`, as a Kubernetes Secret with the same keys, applied through kubectl on stdin. Only the role, the expiry and the sinks are printed; a refusal raises with its reason, so the run exits non-zero.

Settings: SODAN_BASE_ACCESS_KEY_FILE, SODAN_BASE_SECRET_KEY_FILE, SODAN_REGION (us-east-2), SODAN_ROLE_ARN, SODAN_SESSION_NAME (sodan), SODAN_SESSION_SECONDS (3600), SODAN_SESSION_DIR, SODAN_SECRET, KUBECTL (kubectl), KUBECONFIG.
"""

use("retsu", %i[first size])
use("shinsuu", [:bytes_base64])
use("sodan/bedrock", [:assume_role])
use("sodan/core", [:refusal?])

@doc """
KEYS: The names a program reads a session from.
"""
KEYS = %w[AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_REGION]

@doc """
settings: what one run reads from the environment.

    settings((_n, d) -> d)[:session_name] #=> "sodan"
"""
def settings(env)
  {
    access_key_file: env("SODAN_BASE_ACCESS_KEY_FILE", nil),
    secret_key_file: env("SODAN_BASE_SECRET_KEY_FILE", nil),
    region: env("SODAN_REGION", "us-east-2"),
    role_arn: env("SODAN_ROLE_ARN", nil),
    session_name: env("SODAN_SESSION_NAME", "sodan"),
    seconds: to_int(env("SODAN_SESSION_SECONDS", "3600")),
    dir: env("SODAN_SESSION_DIR", nil),
    target: env("SODAN_SECRET", nil),
    kubectl: env("KUBECTL", "kubectl")
  }
end

@doc """
problems: why a run cannot start: every missing setting, by name.

    problems({access_key_file: "a", secret_key_file: "b", role_arn: "r", dir: nil, target: nil}) #=> ["SODAN_SESSION_DIR or SODAN_SECRET"]
"""
def when_nil(v, name)
  if v.nil?
    [name]
  else
    []
  end
end

@doc """
problems: The settings that are missing.
"""
def problems(s)
  append(
    when_nil(s[:access_key_file], "SODAN_BASE_ACCESS_KEY_FILE"),
    when_nil(s[:secret_key_file], "SODAN_BASE_SECRET_KEY_FILE"),
    when_nil(s[:role_arn], "SODAN_ROLE_ARN"),
    if s[:dir].nil? and s[:target].nil?
      ["SODAN_SESSION_DIR or SODAN_SECRET"]
    else
      []
    end
  )
end

@doc """
entries: the session as [name, value] pairs, one per key the socket reads.

    first(first(entries({access_key: "a", secret_key: "s", session_token: "t", region: "r"}))) #=> "AWS_ACCESS_KEY_ID"
"""
def entries(c)
  [
    ["AWS_ACCESS_KEY_ID", c[:access_key]],
    ["AWS_SECRET_ACCESS_KEY", c[:secret_key]],
    ["AWS_SESSION_TOKEN", c[:session_token]],
    ["AWS_REGION", c[:region]]
  ]
end

@doc """
secret_manifest: the Kubernetes Secret holding the session, for `<namespace>/<name>`; the expiry is an annotation, so a reader sees when to expect the next one.

    secret_manifest("factory/s", [["AWS_REGION", "r"]], "1")["metadata"]["namespace"] #=> "factory"
"""
def secret_manifest(target, pairs, expires_at)
  parts = split(target, "/")
  {
    "apiVersion" => "v1",
    "kind" => "Secret",
    "type" => "Opaque",
    "metadata" => {
      "name" => parts[1],
      "namespace" => parts[0],
      "labels" => {"app.kubernetes.io/managed-by" => "sodan-session"},
      "annotations" => {"sodan.pleme.io/expires-at" => to_s(expires_at)}
    },
    "data" => reduce(
      (acc, kv) -> assoc(acc, first(kv), bytes_base64(text_bytes(kv[1]))),
      {},
      pairs
    )
  }
end

@doc """
namespace_manifest: The namespace a secret is kept in.
"""
def namespace_manifest(target)
  {
    "apiVersion" => "v1",
    "kind" => "Namespace",
    "metadata" => {"name" => first(split(target, "/"))}
  }
end

@doc """
write_dir: Writes each value as a file, whole, so a reader never sees half of it.
"""
def write_dir(dir, pairs)
  mkdir_p(dir)
  map(
    fn(kv)
      tmp = path_join(dir, ".#{first(kv)}.new")
      write_file(tmp, kv[1])
      rename_file(tmp, path_join(dir, first(kv)))
    end,
    pairs
  )
  dir
end

@doc """
kubectl_apply: one manifest applied server-side, so no last-applied-configuration annotation copies a Secret's data into its metadata; a Secret also loses any such annotation an earlier client-side apply left.

    kubectl_apply("false", {"kind" => "Namespace"}) rescue :refused #=> :refused
"""
def kubectl_apply(kubectl, doc)
  cap = exec_with_stdin(
    json_stringify(doc),
    kubectl,
    "apply",
    "--server-side",
    "--field-manager=sodan-session",
    "--force-conflicts",
    "-f",
    "-"
  )
  if cap.status != 0
    raise(:kubectl, "kubectl apply #{doc["kind"]}: #{cap.stderr}")
  end
  if doc["kind"] == "Secret"
    exec_capture(
      kubectl,
      "annotate",
      "secret",
      doc["metadata"]["name"],
      "--namespace",
      doc["metadata"]["namespace"],
      "kubectl.kubernetes.io/last-applied-configuration-"
    )
  end
end

@doc """
main: Gets a short session for a role, and puts it where the programs read it.
"""
def main()
  s = settings(getenv)
  missing = problems(s)
  if missing != []
    raise(:unset, "sodan-session: unset: #{join(missing, ", ")}")
  end
  sk = trim(read_file(s[:secret_key_file]))
  base = {
    access_key: trim(read_file(s[:access_key_file])),
    secret_key: sk,
    session_token: nil,
    region: s[:region]
  }
  c = assume_role(base, s[:role_arn], s[:session_name], {seconds: s[:seconds]})
  if refusal?(c)
    raise(:refused, "sodan-session: refused: #{c.reason}: #{c.detail}")
  end
  pairs = entries(c)
  sinks = append(
    if s[:dir].nil?
      []
    else
      [write_dir(s[:dir], pairs)]
    end,
    if s[:target].nil?
      []
    else
      kubectl_apply(s[:kubectl], namespace_manifest(s[:target]))
      kubectl_apply(
        s[:kubectl],
        secret_manifest(s[:target], pairs, c[:expires_at])
      )
      ["secret/#{s[:target]}"]
    end
  )
  write_stdout(
    unlines(
      [
        "sodan-session: #{s[:role_arn]} until #{to_s(c[:expires_at])} -> #{join(sinks, ", ")}"
      ]
    )
  )
end

test "a run with no base identity, role or sink names each missing setting"
  assert problems(settings((_n, d) -> d)) ==
    [
      "SODAN_BASE_ACCESS_KEY_FILE",
      "SODAN_BASE_SECRET_KEY_FILE",
      "SODAN_ROLE_ARN",
      "SODAN_SESSION_DIR or SODAN_SECRET"
    ]
end

test "the session reaches the socket under the four AWS names, and the Secret carries them base64 with the expiry"
  c = {access_key: "a", secret_key: "s", session_token: "t", region: "r"}
  assert map((kv) -> first(kv), entries(c)) == KEYS
  m = secret_manifest(
    "factory/factory-bedrock-session",
    entries(c),
    1700000000.0
  )
  assert m["metadata"]["name"] == "factory-bedrock-session"
  assert m["data"]["AWS_SESSION_TOKEN"] == bytes_base64(text_bytes("t"))
  assert size(map_entries(m["data"])) == 4
  assert namespace_manifest("factory/x")["metadata"]["name"] == "factory"
end
