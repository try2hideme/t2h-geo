#!/usr/bin/env bash
# Generate happ/t2h.json and happ/t2h.deeplink for a release tag.
# Usage: happ.sh <owner/repo> <tag>
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck disable=SC1091
. "$ROOT/scripts/profile-common.sh"
REPO=$1; TAG=$2
BASE="https://cdn.jsdelivr.net/gh/$REPO@$TAG/release"
jq -n \
  --arg name "$PROFILE_NAME" \
  --arg rip "$REMOTE_DNS_IP" \
  --arg rdoh "$REMOTE_DNS_DOH" \
  --arg dip "$DOMESTIC_DNS_IP" \
  --arg ddoh "$DOMESTIC_DNS_DOH" \
  --argjson hosts "$DNS_HOSTS_JSON" \
  --arg ip "$BASE/geoip.dat" \
  --arg site "$BASE/geosite.dat" \
  --arg ts "$(date -u +%s)" '{
  Name: $name,
  GlobalProxy: "true",
  UseChunkFiles: "false",
  RemoteDns: $rip,
  DomesticDns: $dip,
  RemoteDNSType: "DoH",
  RemoteDNSDomain: $rdoh,
  RemoteDNSIP: $rip,
  DomesticDNSType: "DoH",
  DomesticDNSDomain: $ddoh,
  DomesticDNSIP: $dip,
  Geoipurl: $ip,
  Geositeurl: $site,
  LastUpdated: $ts,
  DnsHosts: ($hosts | map_values(.[0])),
  RouteOrder: "block-proxy-direct",
  DirectSites: [], DirectIp: [], ProxySites: [], ProxyIp: [], BlockSites: [], BlockIp: [],
  DomainStrategy: "IPIfNonMatch",
  FakeDNS: "true"
}' > "$ROOT/happ/t2h.json"
printf 'happ://routing/add/%s' "$(jq -c . "$ROOT/happ/t2h.json" | base64 -w0)" > "$ROOT/happ/t2h.deeplink"
echo "happ profile -> tag $TAG"
