#!/usr/bin/env bash
# checks that every sops-encrypted file is encrypted 2 exactly th age recipients its .sops.yaml
# creation rule asks 4, nd that .sops.yaml has no key aliases 4 hosts that r gone. only reads public
# metadata, so it needs no network nd no private keys. exits 1 if it finds anything.
#
# usage: check-sops-recipients.sh [repo root]
# needs jq nd yq-go, which r both in th devshell
set -euo pipefail

root=$(cd "${1:-$(dirname "${BASH_SOURCE[0]}")/../..}" && pwd)
config=$root/.sops.yaml

# aliases that r allowed 2 not be a machine
non_host_aliases='["1password"]'

aliases=$(yq -o json -I0 '[.keys[] | {"name": anchor, "recipient": .}]' "$config")
rules=$(yq -o json -I0 '.creation_rules' "$config")
hosts=$(find "$root/nix/machines/nixos" -mindepth 1 -maxdepth 1 -type d -exec basename {} \; | jq -Rsc 'split("\n") - [""]')

# grep is only a first pass, a yaml or json file counts as encrypted if it has a sops mac. dotenv nd
# ini keep their metadata in sops_* lines we cant read here, so those get reported instead of skipped
files=$(
  {
    grep -rIlE --exclude-dir=.jj --exclude-dir=.git --exclude-dir=.direnv --exclude-dir=.terragrunt-cache \
      '^sops:|^[[:space:]]*"sops"[[:space:]]*:|^sops_mac=' "$root" || true
  } | sort | while IFS= read -r file; do
    path=${file#"$root"/}
    if ! grep -q '^sops_mac=' "$file" &&
      parsed=$(yq -p yaml -o json -I0 '{"mac": .sops.mac, "recipients": [.sops.age[].recipient]}' "$file" 2>/dev/null); then
      jq -c --arg path "$path" '{$path} + .' <<<"$parsed"
    else
      jq -nc --arg path "$path" '{$path, unreadable: true}'
    fi
  done | jq -sc 'map(select(.unreadable or .mac != null))'
)

findings=$(
  jq -nr \
    --argjson aliases "$aliases" \
    --argjson rules "$rules" \
    --argjson hosts "$hosts" \
    --argjson files "$files" \
    --argjson non_host "$non_host_aliases" '
    def who:
      . as $r
      | ([$aliases[] | select(.recipient == $r) | .name] | first // "unknown")
        + " (" + $r[0:12] + "..." + $r[-6:] + ")";

    def recipients:
      [(.key_groups // [])[].age[]?]
        + ((.age // "") | if type == "string" then split(",") else . end)
      | map(gsub("\\s"; "")) - [""] | unique;

    # same as sops: first rule wins, th regex is unanchored, nd a rule w no regex matches everything.
    # paths r relative 2 th dir .sops.yaml is in, so these look like nix/modules/...
    def rule_for($path):
      [$rules[] | select((.path_regex // "") as $re | $path | test($re))] | first;

    ($files[] as $f
      | if $f.unreadable then
          "unreadable: \($f.path)"
        else
          rule_for($f.path) as $rule
          | if $rule == null then
              "no-rule: \($f.path)"
            else
              ($rule | recipients) as $want
              | (($f.recipients - $want | unique)[] | "not-in-rule: \($f.path): \(who)"),
                (($want - $f.recipients)[] | "missing-from-file: \($f.path): \(who)")
            end
        end),
    ($aliases[]
      | select((.name as $n | $hosts + $non_host | index($n)) == null)
      | .recipient as $r
      | "stale-alias: \(.recipient | who): no nix/machines/nixos/\(.name), still in \([$rules[] | select(recipients | index($r))] | length) rule(s), on files: \([$files[] | select(.recipients // [] | index($r)) | .path] | join(" "))")
  '
)

file_count=$(jq length <<<"$files")
if [[ -n $findings ]]; then
  printf '%s\n' "$findings"
  echo "checked $file_count encrypted files: $(grep -c '' <<<"$findings") finding(s)"
  exit 1
fi
echo "checked $file_count encrypted files: all recipients match .sops.yaml"
