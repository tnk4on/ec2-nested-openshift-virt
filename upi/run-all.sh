#!/usr/bin/env bash
set -e

# =============================================================================
# UPI Full Installation Pipeline (01-06)
# Records precise timing for each step for cost calculation
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "$0")"; pwd)"
TIMING_LOG="${SCRIPT_DIR}/timing.log"
OVERALL_START=$(date +%s)

echo "=============================================" | tee "$TIMING_LOG"
echo "UPI Full Installation Pipeline" | tee -a "$TIMING_LOG"
echo "Topology: ${CLUSTER_TOPOLOGY:-sno}" | tee -a "$TIMING_LOG"
echo "Started: $(date '+%Y-%m-%d %H:%M:%S %Z')" | tee -a "$TIMING_LOG"
echo "=============================================" | tee -a "$TIMING_LOG"
echo "" | tee -a "$TIMING_LOG"

run_step() {
  local STEP_NUM="$1"
  local STEP_SCRIPT="$2"
  local STEP_DESC="$3"

  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" | tee -a "$TIMING_LOG"
  echo "Step ${STEP_NUM}: ${STEP_DESC}" | tee -a "$TIMING_LOG"
  echo "Start: $(date '+%Y-%m-%d %H:%M:%S %Z')" | tee -a "$TIMING_LOG"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" | tee -a "$TIMING_LOG"

  local STEP_START=$(date +%s)

  bash "${SCRIPT_DIR}/${STEP_SCRIPT}" 2>&1 | tee -a "${TIMING_LOG}.step${STEP_NUM}.log"
  local EXIT_CODE=${PIPESTATUS[0]}

  local STEP_END=$(date +%s)
  local STEP_DURATION=$((STEP_END - STEP_START))
  local STEP_MINS=$((STEP_DURATION / 60))
  local STEP_SECS=$((STEP_DURATION % 60))
  local ELAPSED=$((STEP_END - OVERALL_START))

  echo "" | tee -a "$TIMING_LOG"
  if [ $EXIT_CODE -eq 0 ]; then
    echo "✅ Step ${STEP_NUM} completed in ${STEP_MINS}m ${STEP_SECS}s (total elapsed: $((ELAPSED/60))m $((ELAPSED%60))s)" | tee -a "$TIMING_LOG"
  else
    echo "❌ Step ${STEP_NUM} FAILED (exit code: ${EXIT_CODE}) after ${STEP_MINS}m ${STEP_SECS}s" | tee -a "$TIMING_LOG"
    exit $EXIT_CODE
  fi
  echo "" | tee -a "$TIMING_LOG"

  echo "STEP${STEP_NUM}_NAME=\"${STEP_DESC}\"" >> "${TIMING_LOG}.env"
  echo "STEP${STEP_NUM}_START=${STEP_START}" >> "${TIMING_LOG}.env"
  echo "STEP${STEP_NUM}_END=${STEP_END}" >> "${TIMING_LOG}.env"
  echo "STEP${STEP_NUM}_DURATION=${STEP_DURATION}" >> "${TIMING_LOG}.env"
}

# Initialize timing env file
echo "# UPI Installation Timing Data" > "${TIMING_LOG}.env"
echo "OVERALL_START=${OVERALL_START}" >> "${TIMING_LOG}.env"
echo "OVERALL_START_DATE=\"$(date '+%Y-%m-%d %H:%M:%S %Z')\"" >> "${TIMING_LOG}.env"

# Clean up previous install-dir if exists
if [ -d "${SCRIPT_DIR}/install-dir" ]; then
  echo "Cleaning previous install-dir..." | tee -a "$TIMING_LOG"
  rm -rf "${SCRIPT_DIR}/install-dir"
fi

# ---- Execute all steps ----
run_step 1 "01-find-cheapest-spot.sh"          "Find cheapest Spot AZ & RHCOS AMI"
run_step 2 "02-create-infra.sh"                "Create AWS infrastructure + Ignition"
run_step 3 "03-launch-spot-instance.sh"        "Launch Spot instance (multi-AZ retry)"
run_step 4 "04-wait-for-install.sh"            "Wait for OpenShift installation"
run_step 5 "05-post-install-operators.sh"      "Install OpenShift Virtualization Operator"
run_step 6 "06-post-install-reduce-iops.sh"    "Reduce EBS IOPS for cost savings"

# ---- Final Summary ----
OVERALL_END=$(date +%s)
OVERALL_DURATION=$((OVERALL_END - OVERALL_START))
OVERALL_MINS=$((OVERALL_DURATION / 60))
OVERALL_SECS=$((OVERALL_DURATION % 60))

echo "OVERALL_END=${OVERALL_END}" >> "${TIMING_LOG}.env"
echo "OVERALL_END_DATE=\"$(date '+%Y-%m-%d %H:%M:%S %Z')\"" >> "${TIMING_LOG}.env"
echo "OVERALL_DURATION=${OVERALL_DURATION}" >> "${TIMING_LOG}.env"

echo "" | tee -a "$TIMING_LOG"
echo "=============================================" | tee -a "$TIMING_LOG"
echo "🎉 UPI Installation Complete!" | tee -a "$TIMING_LOG"
echo "=============================================" | tee -a "$TIMING_LOG"
echo "Finished: $(date '+%Y-%m-%d %H:%M:%S %Z')" | tee -a "$TIMING_LOG"
echo "Total Duration: ${OVERALL_MINS}m ${OVERALL_SECS}s" | tee -a "$TIMING_LOG"
echo "" | tee -a "$TIMING_LOG"

echo "Step Timing Summary:" | tee -a "$TIMING_LOG"
echo "──────────────────────────────────────────" | tee -a "$TIMING_LOG"
source "${TIMING_LOG}.env"
for i in 1 2 3 4 5 6; do
  eval "NAME=\$STEP${i}_NAME"
  eval "DUR=\$STEP${i}_DURATION"
  if [ -n "$DUR" ]; then
    printf "  Step %d: %3dm %02ds  %s\n" "$i" "$((DUR/60))" "$((DUR%60))" "$NAME" | tee -a "$TIMING_LOG"
  fi
done
echo "──────────────────────────────────────────" | tee -a "$TIMING_LOG"
printf "  Total: %3dm %02ds\n" "$OVERALL_MINS" "$OVERALL_SECS" | tee -a "$TIMING_LOG"
echo "" | tee -a "$TIMING_LOG"
echo "Timing data: ${TIMING_LOG}.env" | tee -a "$TIMING_LOG"
echo "KUBECONFIG:  ${SCRIPT_DIR}/install-dir/auth/kubeconfig" | tee -a "$TIMING_LOG"
echo "=============================================" | tee -a "$TIMING_LOG"
