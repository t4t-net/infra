#!/usr/bin/env bash
# push tailscale/policy.hujson.enc 2 th tailnet, from ellie's laptop:
#   decrypt -> validate -> diff against live -> type "apply" -> post w If-Match
#
# edit th policy w `sops tailscale/policy.hujson.enc` from th repo root. every host
# trusts tailscale0, so this acl is th only network boundary between them.
#
# overrides: POLICY_FILE, TS_API_KEY_FILE
set -euo pipefail
umask 077

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
policy_file=${POLICY_FILE:-$repo_root/tailscale/policy.hujson.enc}
token_file=${TS_API_KEY_FILE:-$HOME/.secrets/ts-api-key}
api_base=https://api.tailscale.com/api/v2/tailnet/-

die() {
  echo "apply.sh: $*" >&2
  exit 1
}

for tool in sops curl jq diff cmp; do
  command -v "$tool" >/dev/null || die "missing $tool"
done
[[ -r $policy_file ]] || die "cant read $policy_file"
[[ -r $token_file ]] || die "cant read $token_file"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

token=$(tr -d '\r\n' <"$token_file")

# th token goes in on stdin so it never shows up in argv
api() {
  printf 'user = "%s:"\n' "$token" | curl --silent --show-error --config - "$@"
}

sops decrypt --input-type binary --output-type binary "$policy_file" >"$work/new.hujson"

# validate answers 200 even when th policy's tests fail, th failure is in .message
code=$(api -X POST -H 'Content-Type: application/hujson' \
  --data-binary "@$work/new.hujson" \
  -o "$work/validate.json" -w '%{http_code}' "$api_base/acl/validate")
if [[ $code != 200 ]]; then
  cat "$work/validate.json" >&2
  die "validate returned http $code"
fi
# assigned on its own line so a jq failure trips set -e instead of reading as a pass
failure=$(jq -r '.message // empty' "$work/validate.json")
if [[ -n $failure ]]; then
  jq . "$work/validate.json" >&2
  die "policy failed validation"
fi
echo "validated ok"

code=$(api -H 'Accept: application/hujson' -D "$work/live.headers" \
  -o "$work/live.hujson" -w '%{http_code}' "$api_base/acl")
[[ $code == 200 ]] || die "fetching th live policy returned http $code"

etag=$(tr -d '\r' <"$work/live.headers" | awk 'tolower($1) == "etag:" { print $2 }')
[[ -n $etag ]] || die "live policy came back without an etag"

if cmp -s "$work/live.hujson" "$work/new.hujson"; then
  echo "live policy already matches, nothing 2 do"
  exit 0
fi

diff -u --label live --label repo "$work/live.hujson" "$work/new.hujson" || [[ $? -eq 1 ]]

[[ -t 0 ]] || die "not a terminal, refusing 2 apply"
read -r -p "type apply 2 push this 2 th tailnet: " answer
[[ $answer == apply ]] || die "not applied"

# If-Match makes this fail if someone changed th policy since th diff above
code=$(api -X POST -H 'Content-Type: application/hujson' -H "If-Match: $etag" \
  --data-binary "@$work/new.hujson" \
  -o "$work/apply.json" -w '%{http_code}' "$api_base/acl")
case $code in
200) echo "applied" ;;
412) die "live policy changed since th diff, rerun 2 see th new diff" ;;
*)
  cat "$work/apply.json" >&2
  die "apply returned http $code"
  ;;
esac
