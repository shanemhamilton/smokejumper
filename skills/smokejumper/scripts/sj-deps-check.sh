#!/usr/bin/env bash
# sj-deps-check.sh — notify-only check that SmokeJumper's declared dependencies are current.
#
# Reads references/dependencies.json (the single source of truth) and, for every dependency
# with a `github-release` source, compares the pinned/tested version against the latest
# upstream tag. Prints a one-line notice per dependency that has moved ahead of its pin.
#
# Discipline (same as sj-version-check.sh): normal mode NEVER fails the caller and NEVER auto-upgrades.
# In normal mode, missing python3/curl, no network, API errors, rate limits, and `manual`
# sources exit 0 silently. `--strict` is for automation that must distinguish a complete scan
# from an unreachable or malformed source. Safe to run at the start of every sprint.
#
# Usage:
#   sj-deps-check.sh            # notify-only: report dependencies behind their pin
#   sj-deps-check.sh --update   # opt-in: bump pins to the detected latest + print upgrade cmds
#   sj-deps-check.sh --verbose  # also report up-to-date and manually-tracked dependencies
#   sj-deps-check.sh --strict   # fail if any pinned upstream version could not be checked
set -uo pipefail

MODE="check"; VERBOSE=0; STRICT=0
for a in "$@"; do
  case "$a" in
    --update) MODE="update" ;;
    --verbose|-v) VERBOSE=1 ;;
    --strict) STRICT=1 ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MANIFEST="$SCRIPT_DIR/../references/dependencies.json"
[ -f "$MANIFEST" ] || { [ "$STRICT" = 0 ] && exit 0; echo "Dependency manifest missing: $MANIFEST" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { [ "$STRICT" = 0 ] && exit 0; echo "python3 is required for strict dependency checks" >&2; exit 1; }
command -v curl    >/dev/null 2>&1 || { [ "$STRICT" = 0 ] && exit 0; echo "curl is required for strict dependency checks" >&2; exit 1; }
PY="$(command -v python3)"

# Ignore cached versions from the old parser, which could strip prerelease suffixes.
CACHE_DIR="${TMPDIR:-/tmp}/sj-deps-stable-cache"
mkdir -p "$CACHE_DIR" 2>/dev/null || true

# Emit one TSV row per dependency: id \t kind \t source.type \t source.repo \t pin
deps_tsv() {
  "$PY" - "$MANIFEST" <<'PYEOF'
import json, os, re, sys
strict = os.environ.get("SJ_DEPS_STRICT") == "1"

def invalid(message):
    if strict:
        print(message, file=sys.stderr)
        sys.exit(1)
    sys.exit(0)

try:
    with open(sys.argv[1]) as manifest:
        data = json.load(manifest)
except Exception:
    invalid("Could not parse dependency manifest")

if not isinstance(data, dict):
    invalid("Dependency manifest must contain an object")
deps = data.get("dependencies")
if not isinstance(deps, list) or not deps:
    invalid("Dependency manifest has no dependency entries")

def safe_string(value, required=False):
    return (
        isinstance(value, str)
        and (not required or bool(value))
        and not any(char in value for char in "\t\r\n\0")
    )

for x in deps:
    if not isinstance(x, dict):
        invalid("Dependency manifest contains an invalid dependency entry")
    dep_id, kind, source = x.get("id"), x.get("kind"), x.get("source")
    valid_kinds = {"backend", "tracker", "skill", "vendored"}
    if not safe_string(dep_id, required=True) or not safe_string(kind, required=True) or kind not in valid_kinds:
        invalid("Dependency manifest contains an invalid id or kind")
    if not isinstance(source, dict):
        invalid("Dependency manifest contains an invalid source entry")
    source_type = source.get("type")
    valid_source_types = {"github-release", "manual"}
    if not safe_string(source_type, required=True) or source_type not in valid_source_types:
        invalid("Dependency manifest contains an unknown source type")
    repo = source.get("repo", "")
    if repo is None:
        repo = ""
    if not safe_string(repo) or (source_type == "github-release" and not repo):
        invalid("Dependency manifest contains an invalid source repository")
    pin = x.get("pin")
    if pin is None:
        pin = ""
    if not safe_string(pin) or (
        source_type == "github-release" and pin and not re.fullmatch(r"[0-9]+\.[0-9]+(?:\.[0-9]+)?", pin)
    ):
        invalid("Dependency manifest contains an invalid pin")
    print("\t".join([dep_id, kind, source_type, repo, pin]))
PYEOF
}

is_version() { [[ "$1" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; }

# Accept whole stable tags such as v1.2.3, rust-v1.2.3, or smokejumper--v1.2.3.
api_version() {
  "$PY" -c 'import json, re, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)

if sys.argv[1] == "release":
    if not isinstance(data, dict) or data.get("prerelease") or data.get("draft"):
        sys.exit(0)
    tags = [data.get("tag_name")]
else:
    tags = [entry.get("name") for entry in data if isinstance(entry, dict)] if isinstance(data, list) else []

for tag in tags:
    if isinstance(tag, str):
        match = re.fullmatch(r"(?:v|rust-v|[A-Za-z0-9._-]+--v)?([0-9]+\.[0-9]+(?:\.[0-9]+)?)", tag)
        if match:
            print(match.group(1))
            break' "$1"
}

# Latest upstream version for a github repo (releases/latest, then tags). 12h cache; normal
# mode fails open, while strict callers report missing or invalid results.
gh_latest() {
  local repo="$1" cache="$CACHE_DIR/${1//\//_}" v now cached
  if [ -f "$cache" ]; then
    now="$(date +%s 2>/dev/null || echo 0)"
    # GNU first: on Linux `stat -f %m` succeeds with filesystem info (mount point),
    # not an mtime — BSD `stat -c` fails cleanly, so this order is safe on both.
    local mtime; mtime="$(stat -c %Y "$cache" 2>/dev/null || stat -f %m "$cache" 2>/dev/null || echo 0)"
    case "$mtime" in (*[!0-9]*) mtime=0 ;; esac
    if [ "$((now - mtime))" -lt 43200 ]; then
      cached="$(cat "$cache")"
      if is_version "$cached"; then printf '%s' "$cached"; return 0; fi
    fi
  fi
  v="$(curl -fsS --max-time 5 "https://api.github.com/repos/$repo/releases/latest" 2>/dev/null | api_version release)" || v=""
  if [ -z "$v" ]; then
    v="$(curl -fsS --max-time 5 "https://api.github.com/repos/$repo/tags" 2>/dev/null | api_version tags)" || v=""
  fi
  [ -n "$v" ] && printf '%s' "$v" > "$cache" 2>/dev/null
  printf '%s' "$v"
}

# Is $2 strictly newer than $1 (SemVer)? returns 0 (true) / 1 (false).
is_newer() {
  [ -n "$2" ] || return 1
  [ "$1" = "$2" ] && return 1
  [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" = "$2" ]
}

upgrade_hint() { # upgrade_hint <id> <kind>
  case "$2" in
    backend|skill|vendored) printf '    claude plugin marketplace upgrade %s   (or: codex plugin marketplace upgrade %s)' "$1" "$1" ;;
    tracker)                printf '    upgrade %s via its own installer / package manager' "$1" ;;
    *)                      printf '    upgrade %s via its usual channel' "$1" ;;
  esac
}

behind_lines=""; update_pins=""; unverified_lines=""
deps_rows="$(SJ_DEPS_STRICT="$STRICT" deps_tsv)" || {
  if [ "$STRICT" = 1 ]; then echo "Unable to read dependency manifest" >&2; exit 1; fi
  deps_rows=""
}

while IFS=$'\t' read -r id kind stype repo pin; do
  [ -n "$id" ] || continue
  if [ "$stype" != "github-release" ] || [ -z "$repo" ]; then
    [ "$VERBOSE" = 1 ] && echo "  · $id — manually tracked (no auto version-check)"
    continue
  fi
  latest="$(gh_latest "$repo")"
  if [ -z "$latest" ]; then
    if [ "$STRICT" = 1 ]; then unverified_lines+="  ! $id — could not read upstream version for $repo"$'\n'; fi
    continue   # normal mode: network/API hiccup — stay silent
  fi
  if [ -z "$pin" ]; then
    behind_lines+="  ⬆️  $id — not pinned yet (latest upstream v$latest). Pin with: sj-deps-check.sh --update"$'\n'
    update_pins+="$id=$latest"$'\n'
  elif is_newer "$pin" "$latest"; then
    behind_lines+="  ⬆️  $id — v$pin → v$latest available"$'\n'"$(upgrade_hint "$id" "$kind")"$'\n'
    update_pins+="$id=$latest"$'\n'
  elif [ "$VERBOSE" = 1 ]; then
    echo "  ✓ $id — v$pin (current)"
  fi
done <<< "$deps_rows"

if [ "$STRICT" = 1 ] && [ -n "$unverified_lines" ]; then
  printf 'Could not verify all dependency versions:\n%s' "$unverified_lines" >&2
  exit 1
fi

if [ "$MODE" = "update" ]; then
  [ -z "$update_pins" ] && { echo "All pinned dependencies are current."; exit 0; }
  # Rewrite the manifest: set pin + tested to the detected latest for the listed ids.
  # Pins are passed via $SJ_PINS (env), NOT stdin — stdin here is the heredoc program.
  SJ_PINS="$update_pins" "$PY" - "$MANIFEST" <<'PYEOF'
import json, os, sys
manifest = sys.argv[1]
pins = {}
for line in os.environ.get("SJ_PINS", "").splitlines():
    line = line.strip()
    if "=" in line:
        k, v = line.split("=", 1); pins[k] = v
d = json.load(open(manifest))
changed = []
for x in d.get("dependencies", []):
    v = pins.get(x.get("id"))
    if v and str(x.get("pin") or "") != v:
        x["pin"] = v; x["tested"] = v; changed.append(f"{x['id']} -> {v}")
json.dump(d, open(manifest, "w"), indent=2)
open(manifest, "a").write("\n")
print("Pinned:", ", ".join(changed) if changed else "(none)")
PYEOF
  echo
  echo "Pins updated in references/dependencies.json. Upgrade the installed copies when ready:"
  printf '%s' "$behind_lines" | grep -E '^\s+(claude|upgrade)' || true
  exit 0
fi

if [ -n "$behind_lines" ]; then
  echo "SmokeJumper dependencies behind their pin:"
  printf '%s' "$behind_lines"
  echo "    Review + bump: sj-deps-check.sh --update   (notify-only; nothing was changed)"
fi
exit 0
