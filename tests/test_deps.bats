#!/usr/bin/env bats
# Dependency scan status handling.

setup() {
  SCRIPT="$BATS_TEST_DIRNAME/../skills/smokejumper/scripts/sj-deps-check.sh"
  MANIFEST="$BATS_TEST_DIRNAME/../skills/smokejumper/references/dependencies.json"
  export TMPDIR="$BATS_TEST_TMPDIR"
  mkdir -p "$TMPDIR/sj-deps-cache"
  python3 - "$MANIFEST" "$TMPDIR/sj-deps-cache" <<'PY'
import json, pathlib, sys
manifest, cache = sys.argv[1:]
for dep in json.load(open(manifest))["dependencies"]:
    source = dep.get("source", {})
    if source.get("type") == "github-release" and dep.get("pin"):
        path = pathlib.Path(cache, source["repo"].replace("/", "_"))
        path.write_text(dep["pin"])
PY
}

@test "strict dependency scan passes when every version is cached" {
  run bash "$SCRIPT" --strict --verbose
  [ "$status" -eq 0 ]
  [[ "$output" == *"codex — v0.175.0 (current)"* ]]
  [[ "$output" == *"gh — v2.106.1 (current)"* ]]
}

@test "strict dependency scan fails when upstream checks cannot be reached" {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/curl" <<'SH'
#!/bin/sh
exit 22
SH
  chmod +x "$BATS_TEST_TMPDIR/bin/curl"
  rm -rf "$TMPDIR/sj-deps-cache"

  run env PATH="$BATS_TEST_TMPDIR/bin:/opt/homebrew/bin:/usr/bin:/bin" bash "$SCRIPT" --strict
  [ "$status" -ne 0 ]
  [[ "$output" == *"Could not verify all dependency versions"* ]]
}

@test "strict dependency scan fails when the manifest is invalid" {
  fixture="$BATS_TEST_TMPDIR/manifest-fixture"
  mkdir -p "$fixture/scripts" "$fixture/references"
  cp "$SCRIPT" "$fixture/scripts/sj-deps-check.sh"
  printf '{invalid json\n' > "$fixture/references/dependencies.json"

  run bash "$fixture/scripts/sj-deps-check.sh" --strict
  [ "$status" -ne 0 ]
  [[ "$output" == *"Unable to read dependency manifest"* ]]
}
