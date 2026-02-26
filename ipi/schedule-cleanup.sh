#!/usr/bin/env bash
set -euo pipefail

# =============================================
# Schedule automatic cleanup via EventBridge
# Usage:
#   ./schedule-cleanup.sh              # default: midnight tonight (JST)
#   ./schedule-cleanup.sh 23:30        # today at 23:30 JST
#   ./schedule-cleanup.sh 2026-02-25T03:00  # specific date+time JST
#   ./schedule-cleanup.sh --cancel     # cancel scheduled cleanup
# =============================================

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/config.sh"

REGION=$(cat "${SCRIPT_DIR}/.cheapest_region" 2>/dev/null || echo "")
if [ -z "$REGION" ]; then
  echo "❌ .cheapest_region not found. No active cluster."
  exit 1
fi

INFRA_ID=$(jq -r '.infraID' "${IPI_INSTALL_DIR}/metadata.json" 2>/dev/null || echo "")
if [ -z "$INFRA_ID" ]; then
  echo "❌ metadata.json not found. Was the installation successful?"
  exit 1
fi

ACCOUNT_ID=$(aws sts get-caller-identity --query 'Account' --output text)
ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/sno-scheduled-cleanup-role"
SCHEDULE_GROUP="sno-cleanup"

# ---- Cancel mode ----
if [ "${1:-}" = "--cancel" ]; then
  echo "Cancelling scheduled cleanup..."
  SCHEDULES=$(aws scheduler list-schedules --region $REGION --group-name "$SCHEDULE_GROUP" \
    --query 'Schedules[*].Name' --output text 2>/dev/null || true)
  for NAME in $SCHEDULES; do
    aws scheduler delete-schedule --region "$REGION" \
      --group-name "$SCHEDULE_GROUP" --name "$NAME" 2>/dev/null \
      && echo "  ✅ Deleted $NAME" \
      || echo "  (not found: $NAME)"
  done
  echo "✅ Scheduled cleanup cancelled."
  exit 0
fi

# ---- Verify IAM role exists ----
if ! aws iam get-role --role-name sno-scheduled-cleanup-role > /dev/null 2>&1; then
  echo "❌ IAM Role 'sno-scheduled-cleanup-role' not found."
  echo "   Create it first (one-time setup)."
  exit 1
fi

# ---- Find master instances via tags ----
MASTER_INSTANCE_IDS=$(aws ec2 describe-instances \
  --region "$REGION" \
  --filters "Name=tag:kubernetes.io/cluster/${INFRA_ID},Values=owned" \
            "Name=tag:Name,Values=*-master-*" \
            "Name=instance-state-name,Values=running" \
  --query 'Reservations[*].Instances[*].InstanceId' --output text | tr '\t' ',')

if [ -z "$MASTER_INSTANCE_IDS" ]; then
  echo "❌ No running master instances found for $INFRA_ID"
  exit 1
fi

# ---- Find NLBs via tags ----
EXT_NLB_ARN=$(aws elbv2 describe-load-balancers --region "$REGION" \
  --query "LoadBalancers[?contains(LoadBalancerName,'${INFRA_ID}') && Scheme=='internet-facing'].LoadBalancerArn" \
  --output text 2>/dev/null | head -1)

INT_NLB_ARN=$(aws elbv2 describe-load-balancers --region "$REGION" \
  --query "LoadBalancers[?contains(LoadBalancerName,'${INFRA_ID}') && Scheme=='internal'].LoadBalancerArn" \
  --output text 2>/dev/null | head -1)

# ---- Parse time argument ----
INPUT_TIME="${1:-00:00}"

if [[ "$INPUT_TIME" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]]; then
  SCHEDULE_JST="$INPUT_TIME"
else
  HOUR="${INPUT_TIME%%:*}"
  NOW_HOUR=$(date +%H)

  if [ "$HOUR" -le "$NOW_HOUR" ]; then
    TARGET_DATE=$(date -v+1d +%Y-%m-%d)
  else
    TARGET_DATE=$(date +%Y-%m-%d)
  fi
  SCHEDULE_JST="${TARGET_DATE}T${INPUT_TIME}"
fi

# Convert JST to UTC for EventBridge (JST = UTC+9)
SCHEDULE_UTC=$(python3 -c "
from datetime import datetime, timedelta
try:
    dt = datetime.strptime('${SCHEDULE_JST}', '%Y-%m-%dT%H:%M')
except:
    dt = datetime.strptime('${SCHEDULE_JST}', '%Y-%m-%dT%H:%M:%S')
utc = dt - timedelta(hours=9)
print(utc.strftime('%Y-%m-%dT%H:%M:%S'))
") || { echo "❌ Invalid time format: $SCHEDULE_JST"; exit 1; }

echo "============================================="
echo "Schedule Automatic Cleanup"
echo "  Cluster:    ${INFRA_ID}"
echo "  Region:     ${REGION}"
echo "  Cleanup at: ${SCHEDULE_JST} JST (${SCHEDULE_UTC} UTC)"
echo "  Master(s): ${MASTER_INSTANCE_IDS}"
[ -n "$EXT_NLB_ARN" ] && echo "  Ext NLB:   ${EXT_NLB_ARN##*/}"
[ -n "$INT_NLB_ARN" ] && echo "  Int NLB:   ${INT_NLB_ARN##*/}"
echo "============================================="

# ---- Ensure schedule group exists ----
aws scheduler create-schedule-group --name "$SCHEDULE_GROUP" --region "$REGION" 2>/dev/null || true

# ---- Delete existing schedules (idempotent) ----
SCHEDULES=$(aws scheduler list-schedules --region $REGION --group-name "$SCHEDULE_GROUP" \
  --query 'Schedules[*].Name' --output text 2>/dev/null || true)
for NAME in $SCHEDULES; do
  aws scheduler delete-schedule --region "$REGION" \
    --group-name "$SCHEDULE_GROUP" --name "$NAME" 2>/dev/null || true
done

# ---- Create schedules ----
echo ""
echo "--- Creating schedules ---"

# 1. Terminate EC2 instance(s)
IFS=',' read -ra MIDS <<< "$MASTER_INSTANCE_IDS"
for i in "${!MIDS[@]}"; do
  aws scheduler create-schedule --region "$REGION" \
    --name "sno-terminate-ec2-${i}" \
    --group-name "$SCHEDULE_GROUP" \
    --schedule-expression "at(${SCHEDULE_UTC})" \
    --schedule-expression-timezone "UTC" \
    --flexible-time-window '{"Mode":"OFF"}' \
    --target "{
      \"Arn\": \"arn:aws:scheduler:::aws-sdk:ec2:terminateInstances\",
      \"RoleArn\": \"${ROLE_ARN}\",
      \"Input\": \"{\\\"InstanceIds\\\": [\\\"${MIDS[$i]}\\\"]}\"\
    }" \
    --action-after-completion DELETE \
    > /dev/null 2>&1
  echo "  ✅ EC2 terminate: ${MIDS[$i]}"
done

# 2. Delete Ext NLB
if [ -n "$EXT_NLB_ARN" ]; then
  aws scheduler create-schedule --region "$REGION" \
    --name sno-delete-ext-nlb \
    --group-name "$SCHEDULE_GROUP" \
    --schedule-expression "at(${SCHEDULE_UTC})" \
    --schedule-expression-timezone "UTC" \
    --flexible-time-window '{"Mode":"OFF"}' \
    --target "{
      \"Arn\": \"arn:aws:scheduler:::aws-sdk:elasticloadbalancingv2:deleteLoadBalancer\",
      \"RoleArn\": \"${ROLE_ARN}\",
      \"Input\": \"{\\\"LoadBalancerArn\\\": \\\"${EXT_NLB_ARN}\\\"}\"\
    }" \
    --action-after-completion DELETE \
    > /dev/null 2>&1
  echo "  ✅ Delete Ext NLB: ${EXT_NLB_ARN##*/}"
fi

# 3. Delete Int NLB
if [ -n "$INT_NLB_ARN" ]; then
  aws scheduler create-schedule --region "$REGION" \
    --name sno-delete-int-nlb \
    --group-name "$SCHEDULE_GROUP" \
    --schedule-expression "at(${SCHEDULE_UTC})" \
    --schedule-expression-timezone "UTC" \
    --flexible-time-window '{"Mode":"OFF"}' \
    --target "{
      \"Arn\": \"arn:aws:scheduler:::aws-sdk:elasticloadbalancingv2:deleteLoadBalancer\",
      \"RoleArn\": \"${ROLE_ARN}\",
      \"Input\": \"{\\\"LoadBalancerArn\\\": \\\"${INT_NLB_ARN}\\\"}\"\
    }" \
    --action-after-completion DELETE \
    > /dev/null 2>&1
  echo "  ✅ Delete Int NLB: ${INT_NLB_ARN##*/}"
fi

echo ""
echo "============================================="
echo "✅ Cleanup scheduled for ${SCHEDULE_JST} JST"
echo ""
echo "  At that time, these will be auto-deleted:"
for MID in "${MIDS[@]}"; do
  echo "    - EC2: $MID"
done
[ -n "$EXT_NLB_ARN" ] && echo "    - NLB: ${EXT_NLB_ARN##*/}"
[ -n "$INT_NLB_ARN" ] && echo "    - NLB: ${INT_NLB_ARN##*/}"
echo ""
echo "  Remaining resources can be cleaned with:"
echo "    ./99-cleanup.sh"
echo ""
echo "  To cancel: ./schedule-cleanup.sh --cancel"
echo "============================================="
