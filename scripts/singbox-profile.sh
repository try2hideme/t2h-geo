#!/usr/bin/env bash
# Generate singbox/t2h-route.json and singbox/t2h-route.url for a release tag.
# Usage: singbox-profile.sh <owner/repo> <tag>
# Optional env: SRS_DIR (default release/sing-box), OUT_DIR (default singbox),
#               TEMPLATE (default tests/xray-template.json), UPDATED (unix ts).
set -euo pipefail
[ "$#" -eq 2 ] || { echo "Usage: $0 <owner/repo> <tag>" >&2; exit 2; }
ROOT=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck disable=SC1091
. "$ROOT/scripts/profile-common.sh"

REPO=$1
TAG=$2
SRS_DIR=${SRS_DIR:-$ROOT/release/sing-box}
OUT_DIR=${OUT_DIR:-$ROOT/singbox}
TEMPLATE=${TEMPLATE:-$ROOT/tests/xray-template.json}
UPDATED=${UPDATED:-$(date -u +%s)}
PROFILE_URL="https://cdn.jsdelivr.net/gh/$REPO@$TAG/singbox/t2h-route.json"

fail() { echo "singbox-profile FAILED: $*" >&2; exit 1; }
[ -s "$TEMPLATE" ] || fail "template not found: $TEMPLATE"
[ -d "$SRS_DIR" ] || fail "SRS_DIR not found: $SRS_DIR"

# Derive rules, final action, referenced rule-set tags, and domestic DNS matchers
# directly from tests/xray-template.json without merging or reordering.
DERIVED=$(jq '
  def dedup: reduce .[] as $x ([]; if index($x) then . else . + [$x] end);

  def map_action($out):
    if   $out == "proxy"  then "proxy"
    elif $out == "direct" then "direct"
    elif $out == "block"  then "reject"
    else error("unsupported outboundTag: \($out)")
    end;

  def parse_domain($d):
    if ($d | type) != "string" then
      error("non-string domain entry: \($d|tojson)")
    elif ($d | test("^geosite:[A-Za-z0-9._-]+$")) then
      { kind: "rule_set", val: ("geosite-" + ($d | sub("^geosite:"; ""))) }
    elif ($d | test("^regexp:\\.\\*\\\\\\.[A-Za-z0-9-]+(\\\\\\.[A-Za-z0-9-]+)*\\$$")) then
      { kind: "domain_suffix",
        val: ($d | capture("^regexp:\\.\\*\\\\\\.(?<sfx>[A-Za-z0-9-]+(\\\\\\.[A-Za-z0-9-]+)*)\\$$").sfx
                 | gsub("\\\\\\."; ".")) }
    else
      error("unsupported domain rule entry: \($d)")
    end;

  def parse_ip($ip):
    if ($ip | type) != "string" then
      error("non-string ip entry: \($ip|tojson)")
    elif ($ip | test("^geoip:[A-Za-z0-9._-]+$")) then
      "geoip-" + ($ip | sub("^geoip:"; ""))
    else
      error("unsupported ip rule entry: \($ip)")
    end;

  def check_keys($allowed):
    (keys - $allowed) as $extra
    | if ($extra | length) > 0 then
        error("unsupported rule keys: \($extra|tojson)")
      else . end;

  (.routing.rules // error("missing routing.rules")) as $raw
  | if ($raw | type) != "array" or ($raw | length) < 2 then
      error("routing.rules must be a non-empty array with a catch-all final rule")
    else . end
  | ($raw[-1]) as $last
  | ($last | check_keys(["type", "network", "outboundTag"]))
  | if (($last.type // "field") != "field") or ($last.network != "tcp,udp") then
      error("last rule must be catch-all network=tcp,udp, got: \($last|tojson)")
    else . end
  | map_action($last.outboundTag) as $final
  | if ($final != "proxy" and $final != "direct") then
      error("final action must be proxy or direct, got: \($final)")
    else . end
  | [ $raw[0:-1][] |
      check_keys(["type", "domain", "ip", "protocol", "outboundTag"])
      | if ((.type // "field") != "field") then
          error("unsupported rule type: \(.type)")
        else . end
      | map_action(.outboundTag) as $act
      | ((.domain // []) | if type != "array" then error("domain must be array") else map(parse_domain(.)) end) as $doms
      | ((.ip // []) | if type != "array" then error("ip must be array") else map(parse_ip(.)) end) as $ips
      | ([$doms[] | select(.kind == "rule_set") | .val] + $ips) as $rs
      | [$doms[] | select(.kind == "domain_suffix") | .val] as $ds
      | (.protocol // []) as $proto
      | if ($proto | type) != "array" or any($proto[]; type != "string" or length == 0) then
          error("protocol must be array of non-empty strings")
        else . end
      | if (($rs | length) + ($ds | length) + ($proto | length)) == 0 then
          error("rule has no supported matchers: \(tojson)")
        else . end
      | (if ($rs | length) > 0 then {rule_set: $rs} else {} end)
      + (if ($ds | length) > 0 then {domain_suffix: $ds} else {} end)
      + (if ($proto | length) > 0 then {protocol: $proto} else {} end)
      + {action: $act}
    ] as $rules
  | ([ $rules[] | (.rule_set // [])[] ] | dedup) as $tags
  | ([ $rules[] | select(.action == "direct") | (.rule_set // [])[] | select(startswith("geosite-")) ] | dedup) as $dom_rs
  | ([ $rules[] | select(.action == "direct") | (.domain_suffix // [])[] ] | dedup) as $dom_sfx
  | if (($dom_rs | length) + ($dom_sfx | length)) == 0 then
      error("no domestic domain matchers found in direct rules")
    else . end
  | {
      rules: $rules,
      final: $final,
      tags: $tags,
      domestic_rule_sets: $dom_rs,
      domestic_domain_suffix: $dom_sfx
    }
' "$TEMPLATE")

# Embed every referenced .srs (base64) with its sha256: the client downloads ONE file (like Happ's single
# profile) instead of profile + N rule-sets — one point of failure, and the same file ships inside the APK.
RULE_SETS="[]"
while IFS= read -r tag; do
  [ -n "$tag" ] || continue
  srs="$SRS_DIR/$tag.srs"
  [ -s "$srs" ] || fail "referenced rule-set missing or empty: $srs"
  sha=$(sha256sum "$srs" | awk '{print $1}')
  RULE_SETS=$(jq -n --argjson cur "$RULE_SETS" --arg tag "$tag" \
    --arg sha "$sha" --arg data "$(base64 -w0 "$srs")" \
    '$cur + [{tag: $tag, sha256: $sha, data: $data}]')
done < <(jq -r '.tags[]' <<< "$DERIVED")

mkdir -p "$OUT_DIR"
jq -n \
  --arg name "$PROFILE_NAME" \
  --arg tag "$TAG" \
  --argjson updated "$UPDATED" \
  --argjson rule_sets "$RULE_SETS" \
  --argjson derived "$DERIVED" \
  --arg remote "$REMOTE_DNS_DOH" \
  --arg domestic "$DOMESTIC_DNS_DOH" \
  --argjson hosts "$DNS_HOSTS_JSON" '{
    format: 1,
    name: $name,
    tag: $tag,
    updated: $updated,
    rule_sets: $rule_sets,
    rules: $derived.rules,
    final: $derived.final,
    dns: {
      remote: $remote,
      domestic: $domestic,
      domestic_rule_sets: $derived.domestic_rule_sets,
      domestic_domain_suffix: $derived.domestic_domain_suffix,
      hosts: $hosts
    }
  }' > "$OUT_DIR/t2h-route.json"

printf '%s' "$PROFILE_URL" > "$OUT_DIR/t2h-route.url"
echo "sing-box profile -> tag $TAG"
