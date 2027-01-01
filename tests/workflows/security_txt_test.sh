#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
check() {
  local label=$1 expected=$2 contact=$3 expiration=$4 result=fail
  printf '%s\n%s\n' "$contact" "$expiration" > "$tmp/security.txt"
  if bash scripts/check-security-txt.sh "$tmp/security.txt" > "$tmp/log" 2>&1; then
    result=pass
    if grep -q '^::warning::' "$tmp/log"; then result=warn; fi
  fi
  if [[ $expected != "$result" ]]; then
    cat "$tmp/log" >&2
    echo "$label expected $expected, got $result" >&2
    exit 1
  fi
  echo "ok $label"
}
contact='Contact: https://example.org/report'
future="Expires: $(date -u -d '+90 days' +%FT%T.000Z)"
check valid pass "$contact" "$future"
check near warn 'Contact: mailto:reports@example.org' "Expires: $(date -u -d '+2 days' +%FT%T%:z)"
check expired_today fail "$contact" "Expires: $(date -u -d '1 minute ago' +%FT%TZ)"
check no_contact fail '' "$future"
check empty_contact fail 'Contact: ' "$future"
check no_expiry fail "$contact" ''
check duplicate_expiry fail "$contact" "$future"$'\n'"$future"
check invalid_date fail "$contact" 'Expires: 2099-02-31T00:00:00Z'
check no_timezone fail "$contact" 'Expires: 2099-10-07T08:05:05'
check relative_date fail "$contact" 'Expires: tomorrow'
