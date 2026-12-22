#!/usr/bin/env bash
# sj-adapter-scan.sh — deterministic lead / gate / capability detection for a target repo.
#
# This is the executable implementation of the adapter scan specified in prose in
# references/adapter.md. RECON (Phase 1) runs it so that "establishing the leads" is a
# concrete, reproducible action — not a step an orchestrator has to remember to perform.
# Any runtime that can run a shell command (Claude Code, a Codex agent, plain CI) gets the
# same visible result: a resolved lead/gate/capability mapping written to
# repo-knowledge.md, events appended to sprint-log.jsonl, and a banner printed to stdout.
#
# Usage: sj-adapter-scan.sh <target-repo-root>
#
# Resolution: a role resolves to the FIRST matching agent file found in the target repo's
# .claude/agents/ (most specific), then ~/.claude/agents/ (globally installed). If none
# matches, leads fall back to the BUNDLED smokejumper-*-lead persona; gates resolve to
# null (a gate is skipped, never fabricated with a bundled generic — per adapter.md).
# shellcheck source-path=SCRIPTDIR
set -euo pipefail

TARGET="${1:?usage: sj-adapter-scan.sh <target-repo-root>}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "$SCRIPT_DIR/lib/common.sh"

SJ_DIR="$(sj_state_dir "$TARGET")"
RK="$SJ_DIR/repo-knowledge.md"
LOG="$SJ_DIR/sprint-log.jsonl"
ADAPTER_JSON="$SJ_DIR/adapter-scan.json"
SPRINT="$(sj_sprint)"
TS() { sj_ts; }

# --- Ensure state dir exists (reuse sj init if present; else scaffold the minimum) -------
if [ ! -f "$RK" ]; then
  if [ -x "$SCRIPT_DIR/sj" ]; then
    "$SCRIPT_DIR/sj" init "$TARGET" >/dev/null
  else
    mkdir -p "$SJ_DIR"
    printf '# Repo Knowledge (SmokeJumper)\n\n## Lead & gate mapping\n\n## Capabilities\n' > "$RK"
    touch "$LOG" "$SJ_DIR/gaps.jsonl"
  fi
fi

# --- Agent search roots (only those that exist) ------------------------------------------
ROOTS=()
[ -d "$TARGET/.claude/agents" ] && ROOTS+=("$TARGET/.claude/agents")
[ -d "$HOME/.claude/agents" ] && ROOTS+=("$HOME/.claude/agents")

# _match_in_dir <dir> <regex> — echoes the basename of the first *.md whose name matches.
_match_in_dir() {
  local root="$1" pattern="$2" f base
  [ -d "$root" ] || return 0
  for f in "$root"/*.md; do
    [ -e "$f" ] || continue
    base="$(basename "$f" .md)"
    if grep -Eiq "$pattern" <<< "$base"; then printf '%s' "$base"; return 0; fi
  done
  return 0
}

# resolve_role <regex> — searches the target repo's .claude/agents first, then
# ~/.claude/agents (globally installed agents). For leads and generic implementers, where a
# globally installed agent is plausibly intentional and a safe bundled fallback exists.
resolve_role() {
  local pattern="$1" root match
  for root in "${ROOTS[@]:-}"; do
    match="$(_match_in_dir "$root" "$pattern")"
    [ -n "$match" ] && { printf '%s' "$match"; return 0; }
  done
  return 0
}

# resolve_role_target_only <regex> — searches ONLY the target repo's .claude/agents, never
# the global dir. Used for GATE ROLES and SAFETY/INVARIANT GUARDIANS: a gate or guardian
# must have this project's context. Pulling a foreign project's named gate/guardian out of
# ~/.claude/agents is misleading (adapter.md: a weak/foreign challenger is worse than none)
# and, for a guardian, unsafe — absent must mean "route to the human", not "borrow a
# stranger's guardian".
resolve_role_target_only() { _match_in_dir "$TARGET/.claude/agents" "$1"; }

# emit <phase> <event> <detail> [outcome] [ref] — thin wrapper over lib emit_event.
emit() { emit_event "$LOG" "$SPRINT" "$@"; }

# --- Resolve leads (always have a bundled fallback) --------------------------------------
PRODUCT_MATCH="$(resolve_role 'product-lead')"
ENG_MATCH="$(resolve_role 'engineering-lead')"
DESIGN_MATCH="$(resolve_role 'design-lead')"

PRODUCT_LEAD="${PRODUCT_MATCH:-smokejumper-product-lead}"
ENG_LEAD="${ENG_MATCH:-smokejumper-engineering-lead}"
DESIGN_LEAD="${DESIGN_MATCH:-smokejumper-design-lead}"
[ -n "$PRODUCT_MATCH" ] && PRODUCT_SRC="project-specific" || PRODUCT_SRC="BUNDLED"
[ -n "$ENG_MATCH" ] && ENG_SRC="project-specific" || ENG_SRC="BUNDLED"
[ -n "$DESIGN_MATCH" ] && DESIGN_SRC="project-specific" || DESIGN_SRC="BUNDLED"

emit RECON agent_resolved "product lead: $PRODUCT_LEAD ($PRODUCT_SRC)"
emit RECON agent_resolved "engineering lead: $ENG_LEAD ($ENG_SRC)"
emit RECON agent_resolved "design lead: $DESIGN_LEAD ($DESIGN_SRC)"

# --- Resolve implementation / specialist agents (bundled-generic fallback) ---------------
UI_IMPL="$(resolve_role 'ios|frontend|(^|-)ui(-|$)|web')"
BACKEND_IMPL="$(resolve_role 'backend|api|server')"
DATA_AUDIT="$(resolve_role 'audit|catalog|(^|-)data(-|$)')"
L10N_REVIEW="$(resolve_role 'localization|l10n|translation')"
# Guardians are target-only: a foreign guardian must NOT silence the safety routing.
SAFETY_GUARD="$(resolve_role_target_only 'safety|guardian|invariant')"

# --- Resolve gate roles (target-only; null = skip; gates are never fabricated) -----------
GATE_DESIGN="$(resolve_role_target_only 'design-reviewer')"
GATE_THESIS="$(resolve_role_target_only 'thesis')"
GATE_INTEGRITY="$(resolve_role_target_only 'review-integrity|sycophancy')"
GATE_FIRSTUSE="$(resolve_role_target_only 'first-impression|first-use')"
GATE_QC="$(resolve_role_target_only 'quality-control|(^|-)qc(-|$)')"

for pair in "designReviewer:$GATE_DESIGN" "thesisGuardian:$GATE_THESIS" \
            "reviewIntegrity:$GATE_INTEGRITY" "firstUseCritic:$GATE_FIRSTUSE" \
            "qualityControl:$GATE_QC"; do
  role="${pair%%:*}"; val="${pair#*:}"
  if [ -n "$val" ]; then emit RECON agent_resolved "gate.$role: $val" present
  else emit RECON agent_resolved "gate.$role: null (skipped)" skipped; fi
done

# --- Capability probes -------------------------------------------------------------------
cap() { # cap <label> <test-cmd...> ; sets CAP_RESULT=yes|no and emits an event
  local label="$1"; shift
  if "$@" >/dev/null 2>&1; then CAP_RESULT=yes; emit RECON capability_detected "$label"
  else CAP_RESULT=no; emit RECON capability_absent "$label"; fi
}
# plugin_present <name> — true if installed as a skill dir OR a plugin (cache/data/marketplaces,
# which nest as ~/.claude/plugins/<kind>/<name>-marketplace/<name>). Matches the EXACT
# directory name (or <name>-marketplace) — substring globs would detect stale copies like
# "<name>-old" and report a capability that is not actually usable.
plugin_present() {
  local n="$1"
  [ -d "$HOME/.claude/skills/$n" ] && return 0
  [ -d "$HOME/.claude/plugins" ] || return 1
  [ -n "$(find "$HOME/.claude/plugins" -maxdepth 3 -type d \( -name "$n" -o -name "$n-marketplace" \) -print -quit 2>/dev/null)" ]
}
has_ralph() { command -v ralph >/dev/null 2>&1 || plugin_present choo-choo-ralph; }
has_metaswarm() { plugin_present metaswarm; }
has_bugsweep() { plugin_present bugsweep; }
cap "async loop tool (choo-choo-ralph)" has_ralph;      ASYNC_LOOP="$CAP_RESULT"
cap "Codex CLI"                          command -v codex; CODEX="$CAP_RESULT"
cap "metaswarm (adversarial-gate backend)" has_metaswarm; METASWARM="$CAP_RESULT"
cap "bugsweep (deep bug-hunt backend)"   has_bugsweep; BUGSWEEP="$CAP_RESULT"
cap "issue tracker: beads (bd)"          command -v bd;    BD="$CAP_RESULT"
TRACKER="none"
[ "$BD" = "yes" ] && TRACKER="beads"
# gh must be probed IN the target repo — a global `gh issue list` would report whatever
# repo the current working directory happens to be in.
if [ "$TRACKER" = "none" ] && command -v gh >/dev/null 2>&1 \
   && (cd "$TARGET" && gh issue list --limit 1 >/dev/null 2>&1); then
  TRACKER="github"; emit RECON capability_detected "issue tracker: GitHub Issues"
fi

# --- Product context layer detection -----------------------------------------------------
# The Setup interview itself needs an agent, but DETECTION must be deterministic and visible
# so a Codex orchestrator that skims prose steps cannot silently skip product context. A
# MISSING result is a durable signal (banner + event + repo-knowledge) that Setup is owed —
# the same guarantee lead establishment gets.
PCL_PATH=""
for cand in "docs/product/PRODUCT_PILOT.md" "PRODUCT.md" ".smokejumper/product-context.md"; do
  if [ -f "$TARGET/$cand" ]; then PCL_PATH="$cand"; break; fi
done
if [ -z "$PCL_PATH" ] && [ -d "$TARGET/docs/product" ] && ls "$TARGET/docs/product"/*.md >/dev/null 2>&1; then
  PCL_PATH="docs/product/"
fi
if [ -n "$PCL_PATH" ]; then
  PCL_STATUS="present: $PCL_PATH (read it — Context mode)"
  emit RECON capability_detected "product context layer: $PCL_PATH"
else
  PCL_STATUS="MISSING — run Setup (references/product-context.md) before DECIDE"
  emit RECON capability_absent "product context layer MISSING — Setup required before DECIDE"
fi

# --- Design skills detection (capabilities, resolved globally) ---------------------------
# Design skills are installed TOOLING (~/.claude/skills, ~/.claude/plugins), not a target
# project's named agents — so unlike gate roles they resolve globally (see adapter.md). The
# detection is recomputed each RECON and written into ## Capabilities (clobber-safe). The
# cross-sprint effectiveness tally lives in ## Design skills, owned by LESSONS LEARNED — this
# script NEVER writes that section.
SKILLS_ROOT="$HOME/.claude/skills"
GSTACK_ROOT="$HOME/.claude/skills/gstack"
PLUGINS_JSON="$HOME/.claude/plugins/installed_plugins.json"

# _match_skill <dir> <regex> — echoes the first subdir NAME whose <dir>/<name>/SKILL.md exists
# and whose name matches <regex>. Skills are directories containing SKILL.md (not flat *.md),
# so the lead/gate _match_in_dir helper cannot find them.
_match_skill() {
  local root="$1" pattern="$2" d base
  [ -d "$root" ] || return 0
  for d in "$root"/*/; do
    [ -e "$d/SKILL.md" ] || continue
    base="$(basename "$d")"
    if grep -Eiq "$pattern" <<< "$base"; then printf '%s' "$base"; return 0; fi
  done
  return 0
}

# resolve_design_skill <regex> — global skills dir first, then the gstack subdir.
resolve_design_skill() {
  local m
  m="$(_match_skill "$SKILLS_ROOT" "$1")"; [ -n "$m" ] && { printf '%s' "$m"; return 0; }
  _match_skill "$GSTACK_ROOT" "$1"
}

D_REVIEW="$(resolve_design_skill 'design-review|design-shotgun')"
D_CONSULT="$(resolve_design_skill 'design-consultation|design-html|design-system')"
D_A11Y="$(resolve_design_skill 'accessibility|a11y|wcag')"
D_FRONTEND=""
if [ -f "$PLUGINS_JSON" ] && grep -q '"frontend-design@' "$PLUGINS_JSON" 2>/dev/null; then
  D_FRONTEND="frontend-design (plugin)"
fi
SIMPLIFY_SKILL="$(resolve_design_skill '^simplify$|code-simplifier')"
for pair in "review:$D_REVIEW" "consult:$D_CONSULT" "a11y:$D_A11Y" "frontend:$D_FRONTEND"; do
  k="${pair%%:*}"; v="${pair#*:}"
  if [ -n "$v" ]; then emit RECON capability_detected "design skill $k: $v"
  else emit RECON capability_absent "design skill $k: none (proceed analytically)"; fi
done

# --- Design system source detection (candidate paths only) -------------------------------
# A cheap, bounded hint pass over the TARGET repo so design-system candidates are visible in the
# banner and ## Capabilities. The DESIGN LEAD does the authoritative search + interpretation and
# writes the durable ## Design system section in repo-knowledge.md — this script never writes it.
DS_CANDIDATES="$(
  find "$TARGET" -maxdepth 4 \
    \( -name node_modules -o -name .git -o -name build -o -name dist -o -name .next \
       -o -name Pods -o -name vendor -o -name .smokejumper \) -prune -o \
    -type f \( \
      -iname 'tailwind.config.*' -o -iname 'DESIGN.md' -o -iname 'STYLEGUIDE.md' \
      -o -iname 'tokens.*' -o -iname '*.tokens.json' -o -iname 'theme.ts' -o -iname 'theme.css' \
      -o -iname 'Theme.swift' -o -iname 'DesignSystem*.swift' -o -iname 'Color.kt' -o -iname 'Type.kt' \
    \) -print 2>/dev/null | head -8 \
    | awk -v t="$TARGET/" 'index($0, t) == 1 { print substr($0, length(t) + 1); next } { print }' \
    | paste -sd, - || true
)"
for d in ".storybook" "design-system" "docs/design"; do
  [ -d "$TARGET/$d" ] && DS_CANDIDATES="${DS_CANDIDATES:+$DS_CANDIDATES,}$d/"
done
if [ -n "$DS_CANDIDATES" ]; then
  emit RECON capability_detected "design system candidates: $DS_CANDIDATES"
else
  emit RECON capability_absent "design system: none detected (design lead establishes baseline)"
fi

# --- Windowed functional health → design posture -----------------------------------------
# Scope failure counts to the last 2 DISTINCT prior sprints (exclude the current $SPRINT, which
# has no outcomes yet at RECON). A cumulative all-time count could never recover — the whole
# point of the posture is that health climbs back once functional issues are addressed. Sprint
# IDs are date-stamped (sprint-YYYY-MM-DD), so lexical sort = chronological.
WIN="$(grep -o '"sprint":"[^"]*"' "$LOG" 2>/dev/null | sed 's/.*:"//; s/"$//' | sort -u | grep -v "^$SPRINT\$" | tail -2 || true)"
FW=0; XW=0
if [ -n "$WIN" ]; then
  while IFS= read -r sid; do
    [ -n "$sid" ] || continue
    f="$(grep -c "\"sprint\":\"$sid\".*\"event\":\"gate_failed\"" "$LOG" 2>/dev/null || true)"
    x="$(grep -Ec "\"sprint\":\"$sid\".*\"outcome\":\"(failed|blocked)\"" "$LOG" 2>/dev/null || true)"
    FW=$(( FW + ${f:-0} ))
    XW=$(( XW + ${x:-0} ))
  done <<< "$WIN"
fi
HIST=$(( FW + XW ))
if [ -z "$WIN" ]; then
  HEALTH=FAIR            # no prior sprint → conservative; design weighting not yet earned
elif [ "$HIST" -ge 3 ]; then
  HEALTH=POOR
elif [ "$HIST" -ge 1 ]; then
  HEALTH=FAIR
else
  HEALTH=HEALTHY         # prior sprints existed and were clean
fi
[ "$HEALTH" = "HEALTHY" ] && POSTURE=WEIGHTED || POSTURE=ADVISORY
emit RECON design_posture_set "functionalHealth=$HEALTH designPosture=$POSTURE (window=last2sprints Fw=$FW Xw=$XW)" success

# --- Write the ## Lead & gate mapping and ## Capabilities sections in repo-knowledge.md ---
# replace_section <file> <header> <body-text>
# Splices <body-text> in under <header>, replacing the existing section body up to the next
# "## " heading. The body is passed via a file (not awk -v) because BSD/macOS awk rejects
# newlines in a -v assignment.
replace_section() {
  local file="$1" header="$2" body="$3" tmp bodyfile
  mktemp_traced tmp; mktemp_traced bodyfile
  printf '%s\n' "$body" > "$bodyfile"
  if grep -Fxq "$header" "$file"; then
    awk -v hdr="$header" -v bf="$bodyfile" '
      $0==hdr {
        print; print "";
        while ((getline line < bf) > 0) print line;
        close(bf);
        skip=1; next
      }
      skip && /^## / { skip=0 }
      skip { next }
      { print }
    ' "$file" > "$tmp"
  else
    cp "$file" "$tmp"
    printf '\n%s\n\n' "$header" >> "$tmp"
    cat "$bodyfile" >> "$tmp"
  fi
  # Atomic replace: cat into atomic_write (same-dir temp + rename) so a concurrent
  # reader never sees a half-written file; with_lock at the call site serializes writers.
  atomic_write "$file" < "$tmp"
}

# --- Optional version-pin verification ----------------------------------------------------
# Detected CLI backends are compared against the pins in references/dependencies.json.
# A mismatch is a warning only (pin-notify-opt-in policy) — never blocks the scan.
pin_of() { # pin_of <dependency-id> — prints the pinned version or nothing
  local manifest="$SCRIPT_DIR/../references/dependencies.json"
  [ -f "$manifest" ] || return 0
  if have_jq; then
    jq -r --arg id "$1" '.dependencies[] | select(.id == $id) | .pin // empty' "$manifest" 2>/dev/null || true
  else
    # The bundled manifest puts the id before the pin on separate lines.
    awk -F '"' -v id="$1" '
      !selected && /^[[:space:]]*"id"[[:space:]]*:/ && $4 == id {
        selected = 1
        indent = $1
        next
      }
      selected && /^[[:space:]]*}/ && match($0, /[^[:space:]]/) <= length(indent) { exit }
      selected && $1 == indent && $2 == "pin" {
        if (NF >= 4) print $4
        exit
      }
    ' "$manifest" 2>/dev/null || true
  fi
}
warn_pin_drift() { # warn_pin_drift <dependency-id> <version-cmd...>
  local id="$1"; shift
  local pin installed
  pin="$(pin_of "$id" || true)"
  [ -n "$pin" ] || return 0
  installed="$("$@" 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)"
  [ -n "$installed" ] || return 0
  if [ "$installed" != "$pin" ]; then
    warn "$id installed v$installed differs from tested pin v$pin (see references/dependencies.json)"
    emit RECON capability_detected "$id version drift: installed=$installed pin=$pin" warning
  fi
}
[ "$CODEX" = yes ] && warn_pin_drift codex codex --version
command -v gh >/dev/null 2>&1 && warn_pin_drift gh gh --version

MAPPING="$(cat <<EOF
- Product lead: \`$PRODUCT_LEAD\` ($PRODUCT_SRC)
- Engineering lead: \`$ENG_LEAD\` ($ENG_SRC)
- Design lead: \`$DESIGN_LEAD\` ($DESIGN_SRC)
- adapter.agents.uiImplementer: ${UI_IMPL:-null (bundled generic)}
- adapter.agents.backendImplementer: ${BACKEND_IMPL:-null (bundled generic)}
- adapter.agents.safetyGuardian: ${SAFETY_GUARD:-null (none — route safety-critical to human + log gap)}
- adapter.agents.dataAuditor: ${DATA_AUDIT:-null (bundled generic)}
- adapter.agents.localizationReviewer: ${L10N_REVIEW:-null (skip l10n gate)}
- adapter.gate.designReviewer: ${GATE_DESIGN:-null (skip)}
- adapter.gate.thesisGuardian: ${GATE_THESIS:-null (skip)}
- adapter.gate.reviewIntegrity: ${GATE_INTEGRITY:-null (skip)}
- adapter.gate.firstUseCritic: ${GATE_FIRSTUSE:-null (skip)}
- adapter.gate.qualityControl: ${GATE_QC:-null (basic self-review checklist)}
- _Resolved by sj-adapter-scan.sh on $(TS). Model tier (\`adapter.model.*\`) is read from the target CLAUDE.md by RECON, not by this script._
EOF
)"

CAPABILITIES="$(cat <<EOF
- adapter.capabilities.asyncLoop: $ASYNC_LOOP (Lane A $([ "$ASYNC_LOOP" = yes ] && echo available || echo unavailable → all work Lane B))
- adapter.capabilities.codex: $CODEX
- adapter.capabilities.metaswarm: $METASWARM (yes → may route the adversarial gate through metaswarm; no → bundled flow)
- adapter.capabilities.bugsweep: $BUGSWEEP (yes → may run a deep bug-hunt pass in REVIEW; no → skip)
- adapter.capabilities.tracker: $TRACKER
- adapter.skills.design.review: ${D_REVIEW:-null}
- adapter.skills.design.consult: ${D_CONSULT:-null}
- adapter.skills.design.a11y: ${D_A11Y:-null}
- adapter.skills.design.frontend: ${D_FRONTEND:-null}
- adapter.designSystem: ${DS_CANDIDATES:-none detected (design lead establishes baseline)}
- adapter.health.functionalHealth: $HEALTH (window=last2sprints Fw=$FW Xw=$XW)
- adapter.health.designPosture: $POSTURE
- productContext: $PCL_STATUS
EOF
)"

# Serialize writers: two concurrent RECON runs must not interleave section rewrites.
with_lock "$SJ_DIR/.rk.lock" replace_section "$RK" "## Lead & gate mapping" "$MAPPING"
with_lock "$SJ_DIR/.rk.lock" replace_section "$RK" "## Capabilities" "$CAPABILITIES"

# --- Machine-readable adapter output ------------------------------------------------------
# Downstream phases (DECIDE, lane routing) parse THIS, not the markdown rendering above.
# Keys mirror references/adapter.md; the contract test in tests/ keeps them in sync.
# adapter.model.* stays null here by design — RECON reads model tiers from the target's
# CLAUDE.md, not from this script.
jstr()  { if [ -n "$1" ]; then printf '"%s"' "$(json_escape "$1")"; else printf 'null'; fi; }
jbool() { [ "$1" = yes ] && printf 'true' || printf 'false'; }

atomic_write "$ADAPTER_JSON" <<EOF
{
  "scannedAt": "$(TS)",
  "sprint": "$SPRINT",
  "leads": {
    "productLead": $(jstr "$PRODUCT_LEAD"),
    "productLeadSource": $(jstr "$PRODUCT_SRC"),
    "engineeringLead": $(jstr "$ENG_LEAD"),
    "engineeringLeadSource": $(jstr "$ENG_SRC"),
    "designLead": $(jstr "$DESIGN_LEAD"),
    "designLeadSource": $(jstr "$DESIGN_SRC")
  },
  "agents": {
    "uiImplementer": $(jstr "$UI_IMPL"),
    "backendImplementer": $(jstr "$BACKEND_IMPL"),
    "safetyGuardian": $(jstr "$SAFETY_GUARD"),
    "invariantGuardian": $(jstr "$SAFETY_GUARD"),
    "dataAuditor": $(jstr "$DATA_AUDIT"),
    "localizationReviewer": $(jstr "$L10N_REVIEW")
  },
  "gate": {
    "designReviewer": $(jstr "$GATE_DESIGN"),
    "thesisGuardian": $(jstr "$GATE_THESIS"),
    "reviewIntegrity": $(jstr "$GATE_INTEGRITY"),
    "firstUseCritic": $(jstr "$GATE_FIRSTUSE"),
    "qualityControl": $(jstr "$GATE_QC")
  },
  "capabilities": {
    "asyncLoop": $(jbool "$ASYNC_LOOP"),
    "codex": $(jbool "$CODEX"),
    "metaswarm": $(jbool "$METASWARM"),
    "bugsweep": $(jbool "$BUGSWEEP"),
    "tracker": $(if [ "$TRACKER" = none ]; then printf 'null'; else jstr "$TRACKER"; fi),
    "syncFrameworks": []
  },
  "model": {
    "defaultTier": null,
    "escalationTier": null,
    "floor": null
  },
  "skills": {
    "simplify": $(jstr "$SIMPLIFY_SKILL"),
    "design": {
      "review": $(jstr "$D_REVIEW"),
      "consult": $(jstr "$D_CONSULT"),
      "a11y": $(jstr "$D_A11Y"),
      "frontend": $(jstr "$D_FRONTEND")
    }
  },
  "health": {
    "functionalHealth": $(jstr "$HEALTH"),
    "designPosture": $(jstr "$POSTURE")
  },
  "designSystemCandidates": $(jstr "$DS_CANDIDATES"),
  "productContext": $(jstr "$PCL_PATH")
}
EOF
if have_jq && ! jq -e . "$ADAPTER_JSON" >/dev/null 2>&1; then
  warn "adapter-scan.json failed JSON validation — fix the scan before trusting downstream parsing"
fi

emit RECON leads_established "product=$PRODUCT_LEAD eng=$ENG_LEAD design=$DESIGN_LEAD ($PRODUCT_SRC/$ENG_SRC/$DESIGN_SRC)" success

# --- Banner (visible signal — the point of this script) ----------------------------------
cat <<EOF

=== SmokeJumper — Leads Established ===
  Product lead:      $PRODUCT_LEAD   [$PRODUCT_SRC]
  Engineering lead:  $ENG_LEAD   [$ENG_SRC]
  Design lead:       $DESIGN_LEAD   [$DESIGN_SRC]
  Gates resolved:    designReviewer=${GATE_DESIGN:-null} thesisGuardian=${GATE_THESIS:-null} reviewIntegrity=${GATE_INTEGRITY:-null} firstUseCritic=${GATE_FIRSTUSE:-null} qualityControl=${GATE_QC:-null}
  Capabilities:      asyncLoop=$ASYNC_LOOP codex=$CODEX metaswarm=$METASWARM bugsweep=$BUGSWEEP tracker=$TRACKER
  Design skills:     review=${D_REVIEW:-null} consult=${D_CONSULT:-null} a11y=${D_A11Y:-null} frontend=${D_FRONTEND:-null}
  Design system:     ${DS_CANDIDATES:-none detected — design lead establishes baseline}
  Functional health: $HEALTH  →  design posture: $POSTURE
  Product context:   $PCL_STATUS
  Mapping written →  $RK  (## Lead & gate mapping)
=======================================

How leads are run: these names are PERSONAS. Adopt a lead by reading its definition file
and acting as that role for the phase (see references/runtime.md). If your runtime supports
subagent dispatch you MAY dispatch instead — either way, a lead is not "established" until
its definition has been read. BUNDLED leads load from the plugin's agents/ directory.
EOF
