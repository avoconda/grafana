#!/usr/bin/env bash
# Analyzes feature flag migration progress from the legacy pattern to OpenFeature SDK.
#
# A flag is classified as:
#   migrated     — every side it's used on (BE and/or FE) has been fully migrated
#   partial      — used in both BE and FE, but at least one side is not yet migrated
#   not_migrated — used on one or both sides with no migration done
#   no_usage     — defined in registry but no call sites found anywhere
#
# Old patterns:
#   BE: featureToggles.IsEnabled(ctx, "flagName") or IsEnabled(ctx, FlagXxx)
#   FE: config.featureToggles.flagName
# New patterns:
#   BE: openfeature.NewDefaultClient().Boolean(ctx, "flagName" | FlagXxx, ...)
#   FE: useBooleanFlagValue('flagName', ...)
#
# Requires: GRAFANA_MISC_STATS_API_KEY environment variable
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REGISTRY="$REPO_ROOT/pkg/services/featuremgmt/registry.go"
PKG_DIR="$REPO_ROOT/pkg"
FE_DIRS=("$REPO_ROOT/public" "$REPO_ROOT/packages")

# Build lists of file paths that use each pattern — not lines.
# Flag constants and their openfeature calls can be on different lines in the same file,
# so we need file-level matching: "does this file use openfeature AND reference flag X?"
TMPDIR_FF=$(mktemp -d)
trap 'rm -rf "$TMPDIR_FF"' EXIT

echo "Building file lists..." >&2
grep -rl  --include="*.go"              "IsEnabled"           "$PKG_DIR"       > "$TMPDIR_FF/be_old_files.txt" 2>/dev/null || true
grep -rl  --include="*.go"              "openfeature"         "$PKG_DIR"       > "$TMPDIR_FF/be_new_files.txt" 2>/dev/null || true
grep -rl  --include="*.ts" --include="*.tsx" \
          -e "featureToggles" -e "getFeatureToggle" \
          "${FE_DIRS[@]}"  > "$TMPDIR_FF/fe_old_files.txt" 2>/dev/null || true
grep -rl  --include="*.ts" --include="*.tsx" \
          -e "useBooleanFlagValue" -e "getFeatureFlagClient" \
          "${FE_DIRS[@]}"  > "$TMPDIR_FF/fe_new_files.txt" 2>/dev/null || true

# Given a file-list and a pattern, count how many files in the list also match the pattern.
count_files() {
  local file_list="$1"
  local pattern="$2"
  [[ -s "$file_list" ]] || { echo 0; return; }
  xargs grep -lE "$pattern" < "$file_list" 2>/dev/null | wc -l | tr -d ' '
}

TOTAL=0; MIGRATED=0; PARTIAL=0; NOT_MIGRATED=0; NO_USAGE=0

echo "Classifying flags..." >&2

while IFS= read -r name; do
  # dashboardUndoRedo → FlagDashboardUndoRedo
  flag_const="Flag$(echo "${name:0:1}" | tr '[:lower:]' '[:upper:]')${name:1}"

  be_old=$(count_files "$TMPDIR_FF/be_old_files.txt" "\"${name}\"|${flag_const}")
  be_new=$(count_files "$TMPDIR_FF/be_new_files.txt" "\"${name}\"|${flag_const}")
  # FE: flag referenced as property access (no quotes) — match name as whole word
  fe_old=$(count_files "$TMPDIR_FF/fe_old_files.txt" "\b${name}\b")
  fe_new=$(count_files "$TMPDIR_FF/fe_new_files.txt" "'${name}'|\"${name}\"")

  be_used=false; [[ "$be_old" -gt 0 || "$be_new" -gt 0 ]] && be_used=true
  fe_used=false; [[ "$fe_old" -gt 0 || "$fe_new" -gt 0 ]] && fe_used=true
  be_mig=false;  [[ "$be_used" == true && "$be_old" -eq 0 ]] && be_mig=true
  fe_mig=false;  [[ "$fe_used" == true && "$fe_old" -eq 0 ]] && fe_mig=true

  if   [[ "$be_used" == false && "$fe_used" == false ]]; then flag_status="no_usage"
  elif [[ "$be_used" == true  && "$fe_used" == true  ]]; then
    [[ "$be_mig" == true && "$fe_mig" == true ]] && flag_status="migrated" || flag_status="partial"
  elif [[ "$be_used" == true  ]]; then [[ "$be_mig" == true ]] && flag_status="migrated" || flag_status="not_migrated"
  else                                  [[ "$fe_mig" == true ]] && flag_status="migrated" || flag_status="not_migrated"
  fi

  TOTAL=$((TOTAL + 1))
  case "$flag_status" in
    migrated)     MIGRATED=$((MIGRATED + 1)) ;;
    partial)      PARTIAL=$((PARTIAL + 1)) ;;
    not_migrated) NOT_MIGRATED=$((NOT_MIGRATED + 1)) ;;
    no_usage)     NO_USAGE=$((NO_USAGE + 1)) ;;
  esac
done < <(grep -oE 'Name:[[:space:]]+"[a-zA-Z][^"]+"' "$REGISTRY" | sed 's/.*"\(.*\)"/\1/')

echo "Total: $TOTAL | Migrated: $MIGRATED | Partial: $PARTIAL | Not migrated: $NOT_MIGRATED | No usage: $NO_USAGE" >&2

# --- Build and push Graphite payload ---
TIMESTAMP=$(date +%s)
PAYLOAD="["

append_metric() {
  [[ "$PAYLOAD" != "[" ]] && PAYLOAD+=","
  PAYLOAD+="{\"name\":\"${1}\",\"value\":${2},\"interval\":86400,\"mtype\":\"gauge\",\"time\":${TIMESTAMP}}"
}

append_metric "grafana.ci-code.featureflags.total"        "$TOTAL"
append_metric "grafana.ci-code.featureflags.migrated"     "$MIGRATED"
append_metric "grafana.ci-code.featureflags.partial"      "$PARTIAL"
append_metric "grafana.ci-code.featureflags.not_migrated" "$NOT_MIGRATED"
append_metric "grafana.ci-code.featureflags.no_usage"     "$NO_USAGE"

PAYLOAD+="]"

echo "Publishing metrics to Graphite..." >&2

AUTH=$(echo -n "6371:${GRAFANA_MISC_STATS_API_KEY}" | base64 | tr -d '\n')

curl -sf \
  -X POST \
  -H "Content-Type: application/json" \
  -H "Authorization: Basic ${AUTH}" \
  -d "$PAYLOAD" \
  "https://graphite-us-central1.grafana.net/metrics"

echo "Done." >&2