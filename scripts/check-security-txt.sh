#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Check the repository's published contact format and RFC 9116 expiry.
set -euo pipefail
fail() { echo "::error::$*" >&2; exit 1; }

file=${1:-www/.well-known/security.txt}
[[ -f $file ]] || fail "Missing security.txt in www/.well-known"
grep -Eiq '^Contact:[[:blank:]]*(https://[^[:space:]]+|mailto:[^@[:space:]]+@[^[:space:]]+)[[:space:]]*$' "$file" ||
  fail "Expected an HTTPS or mailto disclosure contact"
mapfile -t expiry < <(sed -nE 's/^Expires:[[:blank:]]*([^[:space:]]*)[[:space:]]*$/\1/Ip' "$file")
[[ $(grep -ic '^Expires:' "$file") == 1 && ${#expiry[@]} == 1 ]] ||
  fail "Expected exactly one Expires field"
stamp=${expiry[0]}
timestamp='^[0-9]{4}-[0-9]{2}-[0-9]{2}[Tt]([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]([.][0-9]+)?([Zz]|[+-]([01][0-9]|2[0-3]):[0-5][0-9])$'
[[ $stamp =~ $timestamp ]] || fail "Expected an RFC 3339 timestamp with time zone"
deadline=$(date -u -d "$stamp" +%s) || fail "Invalid calendar date"
now=$(date -u +%s)
remaining=$((deadline - now))
if (( remaining <= 0 )); then
  fail "security.txt expired on $stamp"
elif (( remaining < 30 * 86400 )); then
  echo "::warning::Renew security.txt before $stamp"
else
  echo "security.txt is valid until $stamp"
fi
