#!/usr/bin/env bats
# sj validate-state and sj lane-check.

load helpers

setup() {
  REPO="$BATS_TEST_TMPDIR/repo"
  make_fixture_repo "$REPO"
  "$SJ" init "$REPO" >/dev/null
  LOG="$REPO/.smokejumper/sprint-log.jsonl"
}

@test "validate-state passes on empty fresh state" {
  run "$SJ" validate-state "$REPO"
  [ "$status" -eq 0 ]
}

@test "validate-state passes on well-formed events" {
  printf '{"ts":"2026-06-09T10:00:00Z","sprint":"s1","phase":"RECON","event":"leads_established","detail":"ok"}\n' >> "$LOG"
  run "$SJ" validate-state "$REPO"
  [ "$status" -eq 0 ]
}

@test "validate-state fails on malformed JSON line" {
  echo '{not json' >> "$LOG"
  run "$SJ" validate-state "$REPO"
  [ "$status" -ne 0 ]
}

@test "validate-state fails on a line missing required fields" {
  printf '{"ts":"2026-06-09T10:00:00Z","event":"orphan"}\n' >> "$LOG"
  run "$SJ" validate-state "$REPO"
  [ "$status" -ne 0 ]
  [[ "$output" == *"missing"* ]]
}

@test "validate-state --phase RECON fails without leads_established" {
  run "$SJ" validate-state "$REPO" --phase RECON
  [ "$status" -ne 0 ]
  [[ "$output" == *"leads_established"* ]]
}

@test "validate-state --phase RECON passes after the required event" {
  printf '{"ts":"2026-06-09T10:00:00Z","sprint":"sprint-%s","phase":"RECON","event":"leads_established","detail":"ok"}\n' "$(date -u +%Y-%m-%d)" >> "$LOG"
  run "$SJ" validate-state "$REPO" --phase RECON
  [ "$status" -eq 0 ]
}

@test "validate-state --phase REVIEW requires the adversarial review gate" {
  "$SJ" gate record plan-vetted --target "$REPO" --reviewers "lead"
  run "$SJ" validate-state "$REPO" --phase REVIEW
  [ "$status" -ne 0 ]
  [[ "$output" == *"no marker for gate 'adversarial-review'"* ]]

  "$SJ" gate record adversarial-review --target "$REPO" --reviewers "qc"
  run "$SJ" validate-state "$REPO" --phase REVIEW
  [ "$status" -eq 0 ]
  run env SJ_SPRINT=next "$SJ" validate-state "$REPO" --phase REVIEW
  [ "$status" -ne 0 ]
  [[ "$output" == *"no marker for sprint 'next'"* ]]

  commit_in "$REPO" "fixture: change source"
  run "$SJ" validate-state "$REPO" --phase REVIEW
  [ "$status" -ne 0 ]
  [[ "$output" == *"reviewed tree"* ]]
}

@test "validate-state --phase INTEGRATE requires evidence from that phase and the selected sprint" {
  cat >> "$LOG" <<'EOF'
{"ts":"2026-06-09T10:00:00Z","sprint":"previous","phase":"INTEGRATE","event":"push_completed","detail":"previous push"}
{"ts":"2026-06-09T10:00:00Z","sprint":"current","phase":"PLAN","event":"push_completed","detail":"wrong phase"}
EOF
  run env SJ_SPRINT=current "$SJ" validate-state "$REPO" --phase INTEGRATE
  [ "$status" -ne 0 ]
  [[ "$output" == *"push_completed"* ]]

  printf '%s\n' '{"ts": "2026-06-09T10:00:00Z", "sprint": "current", "phase": "INTEGRATE", "event": "push_completed", "detail": "current push"}' >> "$LOG"
  run env SJ_SPRINT=current "$SJ" validate-state "$REPO" --phase INTEGRATE
  [ "$status" -eq 0 ]
}

@test "validate-state defaults to the current UTC sprint and supports resuming another sprint" {
  unset SJ_SPRINT
  printf '%s\n' '{"ts":"2026-06-09T10:00:00Z","sprint":"previous","phase":"INTEGRATE","event":"push_completed","detail":"previous push"}' >> "$LOG"
  run "$SJ" validate-state "$REPO" --phase INTEGRATE
  [ "$status" -ne 0 ]
  export SJ_SPRINT=previous
  run "$SJ" validate-state "$REPO" --phase INTEGRATE
  [ "$status" -eq 0 ]
}

@test "gate check defaults to the current UTC sprint and supports resuming another sprint" {
  SJ_SPRINT=previous "$SJ" gate record adversarial-review --target "$REPO" --reviewers "qc"
  unset SJ_SPRINT
  run "$SJ" gate check adversarial-review --target "$REPO"
  [ "$status" -ne 0 ]
  [[ "$output" == *"no marker for sprint 'sprint-"* ]]
  export SJ_SPRINT=previous
  run "$SJ" gate check adversarial-review --target "$REPO"
  [ "$status" -eq 0 ]
}

@test "validate-state rejects unknown phase" {
  run "$SJ" validate-state "$REPO" --phase BOGUS
  [ "$status" -ne 0 ]
}

@test "lane-check is clear for innocuous work" {
  unit="$BATS_TEST_TMPDIR/unit.md"
  printf 'Refactor the README table of contents and tidy markdown lint warnings.\n' > "$unit"
  run "$SJ" lane-check "$REPO" "$unit"
  [ "$status" -eq 0 ]
  [[ "$output" == *"CLEAR"* ]]
  grep -q '"event":"lane_check"' "$LOG"
}

@test "lane-check trips on safety-critical patterns" {
  unit="$BATS_TEST_TMPDIR/unit.md"
  printf 'Add a database migration that alters the payments table and rotates the auth token.\n' > "$unit"
  run "$SJ" lane-check "$REPO" "$unit"
  [ "$status" -eq 2 ]
  [[ "$output" == *"DENY-ADVISORY"* ]]
}

@test "lane-check trips on paths listed under Gate locations" {
  cat >> "$REPO/.smokejumper/repo-knowledge.md" <<'EOF'
EOF
  # insert a gate location into the existing section
  awk '/^## Gate locations$/{print; print ""; print "- src/scoring/verdict.ts"; next} {print}' \
    "$REPO/.smokejumper/repo-knowledge.md" > "$REPO/.smokejumper/rk.tmp"
  mv "$REPO/.smokejumper/rk.tmp" "$REPO/.smokejumper/repo-knowledge.md"
  unit="$BATS_TEST_TMPDIR/unit.md"
  printf 'Tweak formatting in src/scoring/verdict.ts for readability.\n' > "$unit"
  run "$SJ" lane-check "$REPO" "$unit"
  [ "$status" -eq 2 ]
  [[ "$output" == *"gate locations"* ]]
}
