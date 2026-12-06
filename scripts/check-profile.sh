#!/usr/bin/env bash
# Validate sing-box routing profile (schema, sha256, and sing-box check).
# Usage: check-profile.sh [path/to/t2h-route.json]
# If no profile path is given, generates one into a temp dir from $SRS_DIR (default $OUT/sing-box).
# Optional env: OUT (default ./out), SRS_DIR (default $OUT/sing-box), SINGBOX (default sing-box),
#               REPO (default try2hideme/t2h-geo), TAG (default check).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=${OUT:-$ROOT/out}
SRS_DIR=${SRS_DIR:-$OUT/sing-box}
SINGBOX=${SINGBOX:-sing-box}
PROFILE=${1:-${PROFILE:-}}
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

fail() { echo "PROFILE CHECK FAILED: $*" >&2; exit 1; }

[ -d "$SRS_DIR" ] || fail "SRS_DIR not found: $SRS_DIR"

if [ -z "$PROFILE" ]; then
  REPO=${REPO:-try2hideme/t2h-geo}
  TAG=${TAG:-check}
  SRS_DIR="$SRS_DIR" OUT_DIR="$TMP/singbox" \
    "$ROOT/scripts/singbox-profile.sh" "$REPO" "$TAG"
  PROFILE="$TMP/singbox/t2h-route.json"
  URL_FILE="$TMP/singbox/t2h-route.url"
  [ -s "$URL_FILE" ] || fail "missing generated t2h-route.url"
  EXPECTED_URL="https://cdn.jsdelivr.net/gh/$REPO@$TAG/singbox/t2h-route.json"
  ACTUAL_URL=$(cat "$URL_FILE")
  [ "$ACTUAL_URL" = "$EXPECTED_URL" ] || fail "t2h-route.url mismatch: $ACTUAL_URL"
  # Ensure t2h-route.url has no trailing newline
  [ "$(wc -c < "$URL_FILE")" -eq "${#EXPECTED_URL}" ] || fail "t2h-route.url must not have a trailing newline"
else
  [ -s "$PROFILE" ] || fail "profile not found or empty: $PROFILE"
fi

# 1. Schema and invariant assertions
jq -e '
  def fail($msg): error($msg);

  # format version == 1 (integer)
  if (.format | type) != "number" or .format != 1 then
    fail("format must be integer 1, got: \(.format|tojson)")
  else . end
  | if (.name | type) != "string" or (.name | length) == 0 then fail("name missing") else . end
  | if (.tag | type) != "string" or (.tag | length) == 0 then fail("tag missing") else . end
  | if (.updated | type) != "number" or .updated <= 0 then fail("updated must be positive integer") else . end

  # rule_sets declared, unique tags, embedded base64 data and 64-hex sha256
  | if (.rule_sets | type) != "array" or (.rule_sets | length) == 0 then
      fail("rule_sets must be non-empty array")
    else . end
  | (.rule_sets | map(.tag)) as $declared
  | if ($declared | length) != ($declared | unique | length) then
      fail("duplicate tag in rule_sets")
    else . end
  | (reduce .rule_sets[] as $rs (true;
      if ($rs.tag | type) != "string" or ($rs.tag | length) == 0 then fail("invalid rule_set tag")
      elif ($rs.data | type) != "string" or ($rs.data | test("^[A-Za-z0-9+/]+=*$") | not) then fail("invalid base64 data for \($rs.tag)")
      elif ($rs | has("url")) then fail("rule_set must embed data, not url: \($rs.tag)")
      elif ($rs.sha256 | type) != "string" or ($rs.sha256 | test("^[0-9a-f]{64}$") | not) then fail("invalid sha256 for \($rs.tag)")
      else true end
    )) as $_rs

  # rules non-empty, allowed keys/actions, all referenced rule_set tags declared
  | if (.rules | type) != "array" or (.rules | length) == 0 then
      fail("rules must be non-empty array")
    else . end
  | (reduce .rules[] as $r (true;
      (($r | keys) - ["rule_set", "domain_suffix", "protocol", "action"]) as $extra
      | if ($extra | length) > 0 then fail("disallowed keys in rule: \($extra|tojson)")
        elif ($r.action == "proxy" or $r.action == "direct" or $r.action == "reject") | not then
          fail("invalid rule action: \($r.action|tojson)")
        elif ((($r.rule_set // []) | length) + (($r.domain_suffix // []) | length) + (($r.protocol // []) | length)) == 0 then
          fail("rule has no matchers: \($r|tojson)")
        else
          reduce ($r.rule_set // [])[] as $t (true;
            if ($declared | index($t)) == null then fail("undeclared rule_set in rules: \($t)") else true end
          )
        end
    )) as $_rules

  # final is proxy|direct
  | if (.final != "proxy" and .final != "direct") then
      fail("final must be proxy or direct, got: \(.final|tojson)")
    else . end

  # dns checks
  | if (.dns | type) != "object" then fail("dns missing") else . end
  | if (.dns.remote | type) != "string" or (.dns.remote | startswith("https://") | not) then fail("invalid dns.remote") else . end
  | if (.dns.domestic | type) != "string" or (.dns.domestic | startswith("https://") | not) then fail("invalid dns.domestic") else . end
  | (reduce (.dns.domestic_rule_sets // [])[] as $t (true;
      if ($declared | index($t)) == null then fail("undeclared rule_set in dns.domestic_rule_sets: \($t)") else true end
    )) as $_drs
  | if (.dns.hosts | type) != "object" then fail("dns.hosts must be object") else . end
  | (reduce (.dns.hosts | to_entries[]) as $h (true;
      if ($h.value | type) != "array" or ($h.value | length) == 0 or any($h.value[]; type != "string" or length == 0) then
        fail("invalid dns.hosts entry for \($h.key)")
      else true end
    )) as $_hosts
  | true
' "$PROFILE" >/dev/null || fail "schema assertion failed"
echo "profile schema OK"

# 2. Decode embedded rule-sets, verify sha256 and that they are byte-identical to the released .srs
mkdir -p "$TMP/srs"
while IFS=$'\t' read -r tag expected_sha data; do
  srs="$TMP/srs/$tag.srs"
  printf '%s' "$data" | base64 -d > "$srs" || fail "base64 decode failed for $tag"
  [ -s "$srs" ] || fail "embedded rule-set empty: $tag"
  actual_sha=$(sha256sum "$srs" | awk '{print $1}')
  [ "$actual_sha" = "$expected_sha" ] || fail "sha256 mismatch for $tag: expected $expected_sha, got $actual_sha"
  if [ -s "$SRS_DIR/$tag.srs" ]; then
    cmp -s "$srs" "$SRS_DIR/$tag.srs" || fail "embedded $tag differs from $SRS_DIR/$tag.srs"
  fi
done < <(jq -r '.rule_sets[] | "\(.tag)\t\(.sha256)\t\(.data)"' "$PROFILE")
echo "rule-set sha256 OK"
SRS_DIR="$TMP/srs"   # sing-box check below runs against the decoded embedded files

# 3. Build full tun-less sing-box 1.12 config from the profile and run sing-box check
jq --arg srs_dir "$SRS_DIR" '
  def parse_doh($url; $tag; $detour):
    ($url | capture("^https://(?<host>[^/:]+)(?::(?<port>[0-9]+))?(?<path>/.*)?$")) as $p
    | {
        type: "https",
        tag: $tag,
        server: $p.host,
        path: ($p.path // "/dns-query"),
        detour: $detour
      }
    + (if $p.port != null then {server_port: ($p.port | tonumber)} else {} end);

  def to_sb_rule($r):
    ([
      (if ($r.rule_set // [] | length) > 0 then {rule_set: $r.rule_set} else empty end),
      (if ($r.domain_suffix // [] | length) > 0 then {domain_suffix: $r.domain_suffix} else empty end),
      (if ($r.protocol // [] | length) > 0 then {protocol: $r.protocol} else empty end)
    ]) as $matchers
    | (if $r.action == "reject" then {action: "reject"} else {outbound: $r.action} end) as $target
    | if ($matchers | length) == 1 then
        $matchers[0] + $target
      else
        {type: "logical", mode: "or", rules: $matchers} + $target
      end;

  (.dns.hosts // {}) as $hosts
  | ($hosts | keys) as $host_keys
  | ([
      (if (.dns.domestic_rule_sets // [] | length) > 0 then {rule_set: .dns.domestic_rule_sets} else empty end),
      (if (.dns.domestic_domain_suffix // [] | length) > 0 then {domain_suffix: .dns.domestic_domain_suffix} else empty end)
    ]) as $dom_matchers
  | {
      log: {level: "warn"},
      dns: {
        servers: ([
          parse_doh(.dns.remote; "dns-remote"; "proxy"),
          parse_doh(.dns.domestic; "dns-domestic"; "direct")
        ] + (if ($host_keys | length) > 0 then [{type: "hosts", tag: "dns-hosts", predefined: $hosts}] else [] end)),
        rules: (
          (if ($host_keys | length) > 0 then [{domain: $host_keys, server: "dns-hosts"}] else [] end)
          + (if ($dom_matchers | length) == 1 then
               [$dom_matchers[0] + {server: "dns-domestic"}]
             elif ($dom_matchers | length) > 1 then
               [{type: "logical", mode: "or", rules: $dom_matchers, server: "dns-domestic"}]
             else [] end)
        ),
        final: "dns-remote"
      },
      inbounds: [
        {type: "mixed", tag: "mixed-in", listen: "127.0.0.1", listen_port: 10809}
      ],
      outbounds: [
        {type: "direct", tag: "direct"},
        {type: "block", tag: "block"},
        {type: "socks", tag: "proxy", server: "127.0.0.1", server_port: 10808}
      ],
      route: {
        default_domain_resolver: "dns-domestic",
        rule_set: [
          .rule_sets[] | {
            type: "local",
            tag: .tag,
            format: "binary",
            path: ($srs_dir + "/" + .tag + ".srs")
          }
        ],
        rules: ([{action: "sniff"}] + [.rules[] | to_sb_rule(.)]),
        final: .final
      }
    }
' "$PROFILE" > "$TMP/sb-profile.json"

"$SINGBOX" check -c "$TMP/sb-profile.json" || fail "sing-box check failed"
echo "sing-box profile check OK"
