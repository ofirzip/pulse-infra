#!/usr/bin/env bash
#
# track2-drift-demo.sh — Track 2 (live) verification for the VAST Observations demo.
#
# Deploys pulse-infra to GCP, scans pulse-demo, maps the workload, and runs
# `vast mapping check-drift` so the over-privileged `pulse-runner` SA (roles/owner)
# shows up as EXCESS against the narrow permission set the code actually uses.
#
# ⚠️  This deploys INTENTIONAL misconfigurations (roles/owner, a world-readable
#     bucket, and a publicly-invokable Cloud Function) to a REAL project.
#     Use a THROWAWAY / sandbox project only, and tear it down when done.
#
# Usage:
#   ./scripts/track2-drift-demo.sh <command>
#
# Commands:
#   up      terraform apply  (create the SA + grants + public resources)
#   scan    scan pulse-demo, register + map the cloud_function workload
#   drift   run check-drift + print the generated policy / risk
#   down    terraform destroy (remove everything)
#   all     up → scan → drift → down   (auto-teardown; set KEEP_UP=yes to keep)
#
# Safety gate (required for `up` and `all`):
#   Re-run echoing the project id back so an accidental run can't deploy:
#     I_UNDERSTAND_THIS_IS_A_SANDBOX=<project-id> ./scripts/track2-drift-demo.sh all
#
# Config (override via env):
#   PROJECT_ID        GCP project (default: read from environments/prod/terraform.tfvars)
#   REGION            default: us-central1
#   REPO              default: ofirzip/pulse-demo
#   WORKLOAD_NAME     default: pulse-daily-aggregation
#   WORKLOAD_TYPE     default: cloud_function
#   VAST_BIN          path to the vast CLI (default: ~/dev/APT/venv/bin/vast, else `vast`)
#   KEEP_UP=yes       (with `all`) skip the auto-teardown so you can inspect
#
set -euo pipefail

# ---------------------------------------------------------------------------
# Resolve paths & config
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFRA_DIR="${INFRA_DIR:-$(cd "$SCRIPT_DIR/../environments/prod" && pwd)}"
TFVARS="$INFRA_DIR/terraform.tfvars"

REGION="${REGION:-us-central1}"
REPO="${REPO:-ofirzip/pulse-demo}"
WORKLOAD_NAME="${WORKLOAD_NAME:-pulse-daily-aggregation}"
WORKLOAD_TYPE="${WORKLOAD_TYPE:-cloud_function}"

# PROJECT_ID: default to whatever the Terraform will actually deploy to (tfvars),
# so the check-drift lookup always targets the same project.
if [[ -z "${PROJECT_ID:-}" && -f "$TFVARS" ]]; then
  PROJECT_ID="$(sed -nE 's/^[[:space:]]*project_id[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$TFVARS" | head -1)"
fi
PROJECT_ID="${PROJECT_ID:-}"

# Resolve the vast CLI.
if [[ -z "${VAST_BIN:-}" ]]; then
  if [[ -x "$HOME/dev/APT/venv/bin/vast" ]]; then VAST_BIN="$HOME/dev/APT/venv/bin/vast"
  elif command -v vast >/dev/null 2>&1;        then VAST_BIN="vast"
  else echo "ERROR: vast CLI not found — set VAST_BIN" >&2; exit 1; fi
fi

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
c_red=$'\033[31m'; c_grn=$'\033[32m'; c_ylw=$'\033[33m'; c_rst=$'\033[0m'
say()  { printf '\n%s==>%s %s\n' "$c_grn" "$c_rst" "$*"; }
warn() { printf '%s!! %s%s\n' "$c_ylw" "$*" "$c_rst" >&2; }
die()  { printf '%sERROR: %s%s\n' "$c_red" "$*" "$c_rst" >&2; exit 1; }

require_tools() {
  command -v terraform >/dev/null 2>&1 || die "terraform not found on PATH"
  command -v gcloud    >/dev/null 2>&1 || die "gcloud not found on PATH"
  [[ -n "$PROJECT_ID" ]] || die "PROJECT_ID is empty and none found in $TFVARS"
}

check_adc() {
  say "Checking Application Default Credentials can read project $PROJECT_ID …"
  gcloud auth application-default print-access-token >/dev/null 2>&1 \
    || die "No ADC token. Run: gcloud auth application-default login"
  warn "The ADC identity needs project read on IAM to compute drift, e.g.:"
  warn "  roles/iam.securityReviewer + roles/cloudasset.viewer + roles/cloudfunctions.viewer"
}

# Safety gate for anything that creates resources.
confirm_sandbox() {
  [[ -n "$PROJECT_ID" ]] || die "PROJECT_ID is required (a THROWAWAY sandbox project)."
  if [[ "${I_UNDERSTAND_THIS_IS_A_SANDBOX:-}" != "$PROJECT_ID" ]]; then
    cat >&2 <<EOF
${c_red}=================== DANGER ===================${c_rst}
About to deploy INTENTIONAL misconfigurations to GCP project:
    ${c_ylw}$PROJECT_ID${c_rst}
  • pulse-runner SA granted roles/owner  (full project control)
  • reports bucket world-readable        (allUsers -> objectViewer)
  • Cloud Function publicly invokable     (allUsers -> invoker, unauthenticated)

These are REAL, publicly-exposed resources. Use a THROWAWAY project ONLY.

To proceed, echo the project id back as confirmation:
  ${c_grn}I_UNDERSTAND_THIS_IS_A_SANDBOX=$PROJECT_ID $0 ${1:-<cmd>}${c_rst}
${c_red}=============================================${c_rst}
EOF
    exit 1
  fi
  case "$PROJECT_ID" in
    *prod*) warn "Project id contains 'prod' — double-check this is really a sandbox." ;;
  esac
}

resolve_workload_id() {
  # Print the UUID of the GCP workload named $WORKLOAD_NAME, or empty.
  "$VAST_BIN" workload list --output-format json 2>/dev/null | python3 -c '
import sys, json
name = sys.argv[1]
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
rows = data if isinstance(data, list) else data.get("workloads", data.get("items", []))
for w in rows or []:
    if not isinstance(w, dict):
        continue
    if w.get("name") == name and (w.get("cloud") in (None, "gcp")):
        wid = w.get("workload_id") or w.get("id") or w.get("uuid")
        if wid:
            print(wid); break
' "$WORKLOAD_NAME"
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------
cmd_up() {
  require_tools; confirm_sandbox up; check_adc
  say "terraform init (if needed) + apply in $INFRA_DIR (project=$PROJECT_ID)"
  terraform -chdir="$INFRA_DIR" init -input=false >/dev/null
  terraform -chdir="$INFRA_DIR" apply -input=false -auto-approve
  say "Apply complete. pulse-runner now has roles/owner in $PROJECT_ID."
}

cmd_scan() {
  require_tools
  say "Registering + scanning $REPO (GCP)…"
  "$VAST_BIN" settings code github add-repo "$REPO" >/dev/null 2>&1 || true
  "$VAST_BIN" code scan-repo --repo "$REPO" --cloud gcp

  say "Registering the $WORKLOAD_TYPE workload '$WORKLOAD_NAME'…"
  "$VAST_BIN" workload add \
    --name "$WORKLOAD_NAME" --type "$WORKLOAD_TYPE" --cloud gcp \
    --account-id "$PROJECT_ID" --region "$REGION" 2>&1 | sed 's/^/    /' || \
    warn "workload add returned non-zero (may already exist) — continuing"

  local wid; wid="$(resolve_workload_id)"
  [[ -n "$wid" ]] || die "Could not resolve workload id for '$WORKLOAD_NAME' (check 'vast workload list')"
  say "Mapping $REPO → workload $wid"
  "$VAST_BIN" mapping map "$REPO" "$wid" 2>&1 | sed 's/^/    /' || \
    warn "mapping map returned non-zero (may already be mapped) — continuing"
}

cmd_drift() {
  require_tools; check_adc
  local wid; wid="$(resolve_workload_id)"
  [[ -n "$wid" ]] || die "No workload '$WORKLOAD_NAME' registered — run '$0 scan' first"

  say "Generated least-privilege policy (what the code USES):"
  "$VAST_BIN" code get-policy "$REPO" 2>/dev/null | sed 's/^/    /' || true

  say "check-drift for workload $wid (project $PROJECT_ID) — expect state=EXCESS"
  "$VAST_BIN" mapping check-drift "$wid" --cloud gcp --project "$PROJECT_ID"

  say "Risk / observations:"
  "$VAST_BIN" code assess-risk "$REPO" 2>&1 | sed 's/^/    /' || true
  "$VAST_BIN" code get-risk "$REPO"    2>&1 | sed 's/^/    /' || true

  cat <<EOF

${c_grn}Interpretation:${c_rst}
  • state=excess  → pulse-runner (roles/owner) is far broader than the code needs
                    → surfaces as blast.unused_permissions / broad_service_grant
  • blast.least_privilege_aligned should be ABSENT (owner breaks alignment)
  Compare against docs/vast-observations-verification.md (B1 / B3).
EOF
}

cmd_down() {
  require_tools
  say "terraform destroy in $INFRA_DIR (project=$PROJECT_ID)…"
  terraform -chdir="$INFRA_DIR" destroy -input=false -auto-approve
  say "Destroyed. (VAST workload/mapping left in place; remove with 'vast workload delete' if desired.)"
}

cmd_all() {
  confirm_sandbox all
  local _applied=0
  teardown_trap() {
    if [[ "$_applied" == 1 ]]; then
      if [[ "${KEEP_UP:-}" == "yes" ]]; then
        warn "KEEP_UP=yes — resources LEFT RUNNING in $PROJECT_ID. Run '$0 down' when finished."
      else
        say "Auto-teardown (set KEEP_UP=yes to skip)…"
        cmd_down || warn "TEARDOWN FAILED — run '$0 down' manually to avoid leaving public resources up!"
      fi
    fi
  }
  trap teardown_trap EXIT

  cmd_up;   _applied=1
  cmd_scan
  cmd_drift
}

# ---------------------------------------------------------------------------
main() {
  local cmd="${1:-}"
  case "$cmd" in
    up)    cmd_up   ;;
    scan)  cmd_scan ;;
    drift) cmd_drift;;
    down)  cmd_down ;;
    all)   cmd_all  ;;
    ""|-h|--help|help)
      sed -nE 's/^# ?//p' "${BASH_SOURCE[0]}" | sed -n '2,40p'
      ;;
    *) die "Unknown command '$cmd' (try: up | scan | drift | down | all)";;
  esac
}
main "$@"
