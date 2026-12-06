#!/usr/bin/env bash
# Shared routing profile settings for Happ (happ.sh) and sing-box (singbox-profile.sh).
# Keep DNS endpoints and static hosts here so both profiles stay in sync.
# shellcheck disable=SC2034
PROFILE_NAME="t2h"
# shellcheck disable=SC2034
REMOTE_DNS_IP="8.8.8.8"
# shellcheck disable=SC2034
REMOTE_DNS_DOH="https://8.8.8.8/dns-query"
# shellcheck disable=SC2034
DOMESTIC_DNS_IP="77.88.8.8"
# shellcheck disable=SC2034
DOMESTIC_DNS_DOH="https://77.88.8.8/dns-query"
# shellcheck disable=SC2034
DNS_HOSTS_JSON='{
  "lkfl2.nalog.ru": ["213.24.64.175"],
  "lknpd.nalog.ru": ["213.24.64.181"]
}'
