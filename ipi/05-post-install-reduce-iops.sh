#!/usr/bin/env bash
set -e

source "$(dirname "$0")/config.sh"

export KUBECONFIG="${IPI_INSTALL_DIR}/auth/kubeconfig"
REGION=$(cat "${SCRIPT_DIR}/.cheapest_region")

INFRA_ID=$(jq -r '.infraID' "${IPI_INSTALL_DIR}/metadata.json")

echo "============================================="
echo "Step 5: Reduce EBS IOPS to Save Costs"
echo "  Region: $REGION"
echo "  Masters: $MASTER_REPLICAS"
echo "============================================="

# Find all master instances
INSTANCE_IDS=$(aws ec2 describe-instances \
    --region "$REGION" \
    --filters "Name=tag:kubernetes.io/cluster/${INFRA_ID},Values=owned" \
              "Name=tag:Name,Values=*-master-*" \
              "Name=instance-state-name,Values=running" \
    --query 'Reservations[*].Instances[*].InstanceId' --output text)

if [ -z "$INSTANCE_IDS" ]; then
    echo "Error: Could not find any master EC2 instances."
    exit 1
fi

for IID in $INSTANCE_IDS; do
  echo ""
  echo "--- Processing $IID ---"

  VOLUME_ID=$(aws ec2 describe-instances \
      --region "$REGION" \
      --instance-ids "$IID" \
      --query 'Reservations[0].Instances[0].BlockDeviceMappings[0].Ebs.VolumeId' \
      --output text)

  if [ "$VOLUME_ID" == "None" ] || [ -z "$VOLUME_ID" ]; then
      echo "  ⚠️  Could not find EBS Volume for $IID, skipping"
      continue
  fi

  CURRENT_IOPS=$(aws ec2 describe-volumes --region "$REGION" --volume-ids "$VOLUME_ID" \
      --query 'Volumes[0].Iops' --output text)
  CURRENT_THROUGHPUT=$(aws ec2 describe-volumes --region "$REGION" --volume-ids "$VOLUME_ID" \
      --query 'Volumes[0].Throughput' --output text)

  echo "  Volume: $VOLUME_ID"
  echo "  Current:  IOPS=$CURRENT_IOPS  Throughput=${CURRENT_THROUGHPUT} MB/s"
  echo "  Target:   IOPS=$ROOT_VOLUME_IOPS_POST  Throughput=${ROOT_VOLUME_THROUGHPUT_POST} MB/s"

  if [ "$CURRENT_IOPS" -le "$ROOT_VOLUME_IOPS_POST" ] 2>/dev/null; then
      echo "  ✅ Already at or below target. Skipping."
      continue
  fi

  aws ec2 modify-volume \
      --region "$REGION" \
      --volume-id "$VOLUME_ID" \
      --iops "$ROOT_VOLUME_IOPS_POST" \
      --throughput "$ROOT_VOLUME_THROUGHPUT_POST" > /dev/null

  echo "  ✅ Modification requested"
done

echo ""
echo "Waiting 10s for modifications to start..."
sleep 10

NODE_COUNT=$(echo "$INSTANCE_IDS" | wc -w | tr -d ' ')
echo ""
echo "================================================="
echo "✅ EBS optimization applied to $NODE_COUNT volume(s)!"
echo "   IOPS:       $ROOT_VOLUME_IOPS_POST"
echo "   Throughput: ${ROOT_VOLUME_THROUGHPUT_POST} MB/s"
SAVINGS=$(echo "($ROOT_VOLUME_IOPS - $ROOT_VOLUME_IOPS_POST) * 0.005 * $NODE_COUNT + ($ROOT_VOLUME_THROUGHPUT - $ROOT_VOLUME_THROUGHPUT_POST) * 0.04 * $NODE_COUNT" | bc)
echo "   Savings:    ~\$${SAVINGS}/month"
echo "================================================="
