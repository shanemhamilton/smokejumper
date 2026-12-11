#!/usr/bin/env bats
# Dependency scan status handling.

setup() {
  SCRIPT="$BATS_TEST_DIRNAME/../skills/smokejumper/scripts/sj-deps-check.sh"
  MANIFEST="$BATS_TEST_DIRNAME/../skills/smokejumper/references/dependencies.json"
  export TMPDIR="$BATS_TEST_TMPDIR"
  export CURL_COUNT_FILE="$BATS_TEST_TMPDIR/curl-count"
  CACHE="$TMPDIR/sj-deps-stable-cache"
  mkdir -p "$CACHE"
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/curl" <<'SH'
#!/bin/sh
printf 'called\n' >> "$CURL_COUNT_FILE"
[ "${CURL_FAIL:-0}" = 1 ] && exit 22
case "$*" in
  */tags) printf '%s\n' "${CURL_TAGS_RESPONSE:-${CURL_RESPONSE:-}}" ;;
  *)      printf '%s\n' "${CURL_RESPONSE:-}" ;;
esac
exit "${CURL_EXIT:-0}"
SH
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"
  python3 - "$MANIFEST" "$CACHE" <<'PY'
import json, pathlib, sys
manifest, cache = sys.argv[1:]
for dep in json.load(open(manifest))["dependencies"]:
    source = dep.get("source", {})
    if source.get("type") == "github-release":
        path = pathlib.Path(cache, source["repo"].replace("/", "_"))
        path.write_text(dep.get("pin") or "0.0.0")
PY
}

run_strict_manifest() {
  fixture="$BATS_TEST_TMPDIR/manifest-fixture"
  mkdir -p "$fixture/scripts" "$fixture/references"
  cp "$SCRIPT" "$fixture/scripts/sj-deps-check.sh"
  printf '%s\n' "$1" > "$fixture/references/dependencies.json"
  shift
  run env PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash "$fixture/scripts/sj-deps-check.sh" --strict "$@"
}

@test "strict dependency scan passes when every version is cached" {
  run env PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash "$SCRIPT" --strict --verbose
  [ "$status" -eq 0 ]
  [[ "$output" == *"codex — v0.175.0 (current)"* ]]
  [[ "$output" == *"gh — v2.106.1 (current)"* ]]
  [ -f "$CACHE/shanemhamilton_product-pilot" ]
  [ ! -s "$CURL_COUNT_FILE" ]
}

@test "strict dependency scan fails when upstream checks cannot be reached" {
  rm -rf "$CACHE"

  run env CURL_FAIL=1 PATH="$BATS_TEST_TMPDIR/bin:/opt/homebrew/bin:/usr/bin:/bin" bash "$SCRIPT" --strict
  [ "$status" -ne 0 ]
  [[ "$output" == *"Could not verify all dependency versions"* ]]
}

@test "strict dependency scan rejects malformed upstream JSON with an apparent tag" {
  rm -f "$CACHE/openai_codex"

  run env CURL_RESPONSE='garbage "tag_name": "v1.0.0"' PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash "$SCRIPT" --strict
  [ "$status" -ne 0 ]
  [[ "$output" == *"Could not verify all dependency versions"* ]]
  [ "$(wc -l < "$CURL_COUNT_FILE" | tr -d ' ')" -eq 2 ]
}

@test "strict dependency scan refetches an invalid cached version" {
  printf '1.0.0 garbage\n' > "$CACHE/openai_codex"

  run env CURL_RESPONSE='{"tag_name":"rust-v0.175.0"}' CURL_TAGS_RESPONSE='[{"name":"rust-v0.176.0"}]' PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash "$SCRIPT" --strict --verbose
  [ "$status" -eq 0 ]
  [[ "$output" == *"codex — v0.175.0 (current)"* ]]
  [ "$(wc -l < "$CURL_COUNT_FILE" | tr -d ' ')" -eq 1 ]
  [ "$(cat "$CACHE/openai_codex")" = "0.175.0" ]
}

@test "strict dependency scan fails when the manifest is invalid" {
  run_strict_manifest '{invalid json'
  [ "$status" -ne 0 ]
  [[ "$output" == *"Unable to read dependency manifest"* ]]
}

@test "strict dependency scan rejects an invalid dependency object" {
  run_strict_manifest '{"dependencies":[{}]}'
  [ "$status" -ne 0 ]
  [[ "$output" == *"invalid id or kind"* ]]
}

@test "strict dependency scan rejects an unknown dependency kind" {
  run_strict_manifest '{"dependencies":[{"id":"sample","kind":"mystery","source":{"type":"manual"}}]}'
  [ "$status" -ne 0 ]
  [[ "$output" == *"invalid id or kind"* ]]
}

@test "strict dependency scan rejects an unknown source type" {
  run_strict_manifest '{"dependencies":[{"id":"sample","kind":"backend","source":{"type":"github-releases","repo":"sample/project"}}]}'
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown source type"* ]]
}

@test "strict dependency scan rejects TSV delimiters in serialized fields" {
  run_strict_manifest '{"dependencies":[{"id":"sample","kind":"backend","source":{"type":"github-release","repo":"sample\tproject"}}]}'
  [ "$status" -ne 0 ]
  [[ "$output" == *"invalid source repository"* ]]
}

@test "strict dependency scan rejects an invalid version pin before lookup" {
  run_strict_manifest '{"dependencies":[{"id":"codex","kind":"backend","pin":"latest","source":{"type":"github-release","repo":"openai/codex"}}]}'
  [ "$status" -ne 0 ]
  [[ "$output" == *"invalid pin"* ]]
  [ ! -s "$CURL_COUNT_FILE" ]
}

@test "strict dependency scan discards JSON from a failed transfer" {
  rm -f "$CACHE/openai_codex"
  run env CURL_EXIT=18 CURL_RESPONSE='{"tag_name":"rust-v0.175.0"}' PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash "$SCRIPT" --strict
  [ "$status" -ne 0 ]
  [[ "$output" == *"Could not verify all dependency versions"* ]]
  [ ! -e "$CACHE/openai_codex" ]
}

@test "strict dependency update skips prereleases and pins an actual stable tag" {
  mkdir "$TMPDIR/sj-deps-cache"
  printf '2.0.0' > "$TMPDIR/sj-deps-cache/sample_project"
  export CURL_RESPONSE='{"tag_name":"v3.0.0-preview.1"}'
  export CURL_TAGS_RESPONSE='[{"name":"v2.0.0-rc.1"},{"name":"sample--v1.1.0"},{"name":"v1.0.0"}]'
  run_strict_manifest '{"dependencies":[{"id":"sample","kind":"backend","pin":"1.0.0","source":{"type":"github-release","repo":"sample/project"}}]}' --update
  [ "$status" -eq 0 ]
  [[ "$output" == *"sample -> 1.1.0"* ]]
  grep -Fq '"pin": "1.1.0"' "$fixture/references/dependencies.json"
  grep -Fq '"tested": "1.1.0"' "$fixture/references/dependencies.json"
}

@test "strict dependency update fails when tags contain only prereleases" {
  export CURL_TAGS_RESPONSE='[{"name":"v2.0.0-rc.1"},{"name":"v1.1.0-alpha.2"}]'
  manifest='{"dependencies":[{"id":"sample","kind":"backend","pin":"1.0.0","source":{"type":"github-release","repo":"sample/project"}}]}'
  run_strict_manifest "$manifest" --update
  [ "$status" -ne 0 ]
  [[ "$output" == *"Could not verify all dependency versions"* ]]
  [ "$(cat "$fixture/references/dependencies.json")" = "$manifest" ]
}
