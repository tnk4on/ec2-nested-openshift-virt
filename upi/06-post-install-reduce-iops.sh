#!/usr/bin/env bash
set -e

source "$(dirname "$0")/config.sh"
source "$(dirname "$0")/.upi-state.env"

REGION="$CHEAPEST_REGION"

export KUBECONFIG="${UPI_INSTALL_DIR}/auth/kubeconfig"

echo "============================================="
echo "Step 6: Reduce EBS IOPS to Save Costs"
echo "  Region: $REGION"
echo "  Masters: $MASTER_REPLICAS"
echo "============================================="

IFS=',' read -ra MASTER_IDS_ARRAY <<< "$MASTER_INSTANCE_IDS"

for IID in "${MASTER_IDS_ARRAY[@]}"; do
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

echo ""
echo "================================================="
echo "✅ EBS optimization applied to $MASTER_REPLICAS volume(s)!"
echo "   IOPS:       $ROOT_VOLUME_IOPS_POST"
echo "   Throughput: ${ROOT_VOLUME_THROUGHPUT_POST} MB/s"
SAVINGS=$(echo "($ROOT_VOLUME_IOPS - $ROOT_VOLUME_IOPS_POST) * 0.005 * $MASTER_REPLICAS + ($ROOT_VOLUME_THROUGHPUT - $ROOT_VOLUME_THROUGHPUT_POST) * 0.04 * $MASTER_REPLICAS" | bc)
echo "   Savings:    ~\$${SAVINGS}/month"
echo "================================================="
