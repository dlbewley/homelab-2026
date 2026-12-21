#!/usr/bin/env bash
# Point the repo's 1Password references at the current vault and item UUIDs.
#
# The 1password-sdk ClusterSecretStore and the ExternalSecrets that read it
# name the vault and each item by UUID, which saves the SDK a name lookup on
# every refresh. The human-readable name rides along in a trailing comment:
#
#   vault: 7l6mbq3socznmvprfssyi5vpme # eso
#   key: c6fk442rm7xys53pgeslvawdxi/admin-password # keycloak-homelab/admin-password
#   remoteRef: {key: uiuwmutewb6qv3ecdj7wwpfege/private key} # acm/private key
#
# The comment is the source of truth. A UUID changes when an item is deleted
# and re-created, or moved to another vault, and the ExternalSecret then fails.
# This script looks every name up again and rewrites any UUID that no longer
# matches. It also converts a key still written by title (`key: OpenAI/token`)
# into the UUID form, so a new ExternalSecret can be written by title and
# converted here.
#
# It makes two 1Password calls in all (`op vault get`, `op item list`), not
# one per reference, so it is cheap to run against a rate-limited account.
# Only YAML under manifests/ is read, and only lines whose name resolves in the
# vault are touched: keys for other stores are left alone.
#
# Usage:
#   scripts/sync-1password-ids.sh            # rewrite files in place
#   scripts/sync-1password-ids.sh --dry-run  # report only; exit 1 on drift
#
# Override with env: STORE (default 1password-sdk).
set -euo pipefail

STORE="${STORE:-1password-sdk}"
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *)         echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

for c in op jq perl; do
  command -v "$c" >/dev/null || { echo "ERROR: $c is required" >&2; exit 1; }
done

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# --- the store and its vault ------------------------------------------------

store_file=""
while IFS= read -r f; do
  grep -qE "^  name: ${STORE}\$" "$f" && store_file+="${store_file:+$'\n'}$f"
done < <(grep -rl --include='*.yaml' -e 'onepasswordSDK:' manifests)
case $(printf '%s' "$store_file" | grep -c .) in
  0) echo "ERROR: no onepasswordSDK store named $STORE under manifests/" >&2; exit 1 ;;
  1) ;;
  *) echo "ERROR: more than one store named $STORE:" >&2; echo "$store_file" >&2; exit 1 ;;
esac

vault_line=$(grep -E '^[[:space:]]*vault:' "$store_file" | head -1)
vault_ref=$(sed -E 's/^[[:space:]]*vault:[[:space:]]*([^ #]+).*/\1/' <<<"$vault_line")
vault_name=$(sed -nE 's/.*#[[:space:]]*(.*[^[:space:]])[[:space:]]*$/\1/p' <<<"$vault_line")
# A store still written by name (`vault: eso`) has no comment; the value is it.
[[ -n "$vault_name" ]] || vault_name="$vault_ref"

vault_id=$(op vault get "$vault_name" --format json | jq -r .id)
[[ -n "$vault_id" && "$vault_id" != null ]] \
  || { echo "ERROR: cannot resolve vault \"$vault_name\"" >&2; exit 1; }

# --- every item in the vault, by title ------------------------------------

op item list --vault "$vault_id" --format json \
  | jq -r '.[] | [.title, .id] | @tsv' > "$tmp/items.tsv"

dupes=$(cut -f1 "$tmp/items.tsv" | sort | uniq -d)
if [[ -n "$dupes" ]]; then
  echo "WARNING: these titles name more than one item in vault \"$vault_name\";" >&2
  echo "references to them are left alone. Rename one of each pair:" >&2
  sed 's/^/  /' <<<"$dupes" >&2
fi

# --- rewrite ----------------------------------------------------------------

# ExternalSecrets that read the store (and any other YAML naming it, such as
# docs-only examples; lines that do not resolve are left alone).
es_files=()
while IFS= read -r f; do es_files+=("$f"); done < <(
  grep -rlE --include='*.yaml' "name: ${STORE}\$" manifests | grep -vxF "$store_file" | sort)

# One perl pass over every file. It prints the rewritten file to stdout, which
# -i turns into an in-place edit; in dry-run mode stdout is discarded instead.
# Findings go to stderr, and "changed"/"missing" flags to marker files.
inplace=(-i); (( DRY_RUN )) && inplace=()
export VAULT_ID="$vault_id" VAULT_NAME="$vault_name" ITEMS="$tmp/items.tsv" \
  STORE_FILE="$store_file" MARK="$tmp/mark"

perl "${inplace[@]}" -ne '
  BEGIN {
    open my $f, "<", $ENV{ITEMS} or die "$ENV{ITEMS}: $!";
    while (<$f>) { chomp; my ($t, $i) = split /\t/; $n{$t}++; $id{$t} = $i; $title{$i} = $t }
    $uuid = qr/[a-z0-9]{26}/;
  }
  sub note { print STDERR "$ARGV:$.: $_[0]\n" }
  sub mark { open my $f, ">>", "$ENV{MARK}.$_[0]" or die; close $f }
  sub resolve {  # title -> id; undef if unknown or ambiguous
    my $t = shift; return (exists $id{$t} && $n{$t} == 1) ? $id{$t} : undef;
  }

  if ($ARGV eq $ENV{STORE_FILE}) {
    if (!$vault_done{$ARGV} && /^(\s*vault:\s*)([^\s#]+)/) {
      $vault_done{$ARGV} = 1;
      my ($lead, $old) = ($1, $2);
      if ($old ne $ENV{VAULT_ID}) {
        note("vault $old -> $ENV{VAULT_ID} ($ENV{VAULT_NAME})");
        $_ = "$lead$ENV{VAULT_ID} # $ENV{VAULT_NAME}\n"; mark("changed");
      }
    }
  }
  # remoteRef keys, block (key: x/y) or flow ({key: x/y}) form, optionally
  # quoted, with an optional trailing "# title/field" comment.
  elsif (!/^\s*#/ && /^(.*?\bkey:\s*)("?)([^"#,}\n]+?)\2(\s*[,}][^#\n]*?|)\s*(?:#\s*(.*?\S))?\s*$/) {
    my ($pre, $q, $val, $post, $comment) = ($1, $2, $3, $4, $5);
    if (my ($item, $rest) = $val =~ m{^([^/]+)(/.+)$}) {
      if ($item =~ /^$uuid$/ && defined $comment && $comment =~ m{^([^/]+)/}) {
        my $t = $1;
        if (!defined(my $new = resolve($t))) {
          note("\"$t\" is not one item in vault $ENV{VAULT_NAME}; left as is");
          mark("missing");
        } elsif ($new ne $item) {
          note("$t: $item -> $new");
          $_ = "$pre$q$new$rest$q$post # $comment\n"; mark("changed");
        }
      } elsif ($item =~ /^$uuid$/) {
        if (!exists $title{$item}) {
          note("$item has no title comment and is not in the vault; fix by hand");
          mark("missing");
        }
      } elsif (defined(my $new = resolve($item))) {
        note("$item -> $new (was by title)");
        $_ = "$pre$q$new$rest$q$post # $item$rest\n"; mark("changed");
      }
    }
  }
  print;
  close ARGV if eof;  # reset $. per file
' "$store_file" "${es_files[@]}" > "$( (( DRY_RUN )) && echo /dev/null || echo /dev/stdout)"

status=0
if [[ -f "$tmp/mark.missing" ]]; then
  echo "Some references could not be resolved to one item; fix them by hand (see above)." >&2
  status=1
fi
if [[ -f "$tmp/mark.changed" ]]; then
  if (( DRY_RUN )); then
    echo "Drift found; run without --dry-run to fix." >&2
    status=1
  else
    echo "Updated. Review with: git diff" >&2
  fi
elif (( status == 0 )); then
  echo "All 1Password references match vault \"$vault_name\"." >&2
fi
exit $status
