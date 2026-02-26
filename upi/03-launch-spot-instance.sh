#!/usr/bin/env bash
set -e

source "$(dirname "$0")/config.sh"
source "$(dirname "$0")/.upi-state.env"

REGION="$CHEAPEST_REGION"

echo "============================================="
echo "Step 3: Launch Bootstrap + Master(s) (UPI)"
echo "  Topology: $CLUSTER_TOPOLOGY ($MASTER_REPLICAS master)"
echo "  Region: $REGION"
echo "  Master:    $INSTANCE_TYPE (Spot)"
echo "  Bootstrap: $BOOTSTRAP_INSTANCE_TYPE (On-Demand)"
echo "  Ranked AZs: $RANKED_AZS"
echo "  RHCOS AMI: $RHCOS_AMI"
echo "============================================="

# ---- Wait for IAM instance profile to propagate ----
echo "Waiting for IAM Instance Profile to propagate (15s)..."
sleep 15

# ---- Launch Bootstrap EC2 (On-Demand) ----
echo ""
echo "--- Launching Bootstrap Node ---"
FIRST_AZ=$(echo "$RANKED_AZS" | cut -d, -f1)
BOOTSTRAP_SUBNET=$(echo "$SUBNET_MAP" | tr ',' '\n' | grep "^${FIRST_AZ}=" | cut -d= -f2)

BOOTSTRAP_INSTANCE_ID=$(aws ec2 run-instances \
  --region "$REGION" \
  --image-id "$RHCOS_AMI" \
  --instance-type "$BOOTSTRAP_INSTANCE_TYPE" \
  --iam-instance-profile "Name=${INSTANCE_PROFILE_NAME}" \
  --subnet-id "$BOOTSTRAP_SUBNET" \
  --security-group-ids "$SG_ID" \
  --user-data "file:///tmp/bootstrap-redirect.ign" \
  --block-device-mappings "[{\"DeviceName\":\"/dev/xvda\",\"Ebs\":{\"VolumeSize\":100,\"VolumeType\":\"gp3\",\"Iops\":6000,\"Throughput\":1000,\"DeleteOnTermination\":true}}]" \
  --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=${INFRA_ID}-bootstrap},{Key=kubernetes.io/cluster/${INFRA_ID},Value=owned}]" \
  --query 'Instances[0].InstanceId' --output text)

echo "  Bootstrap: $BOOTSTRAP_INSTANCE_ID ($BOOTSTRAP_INSTANCE_TYPE On-Demand)"
echo "  Waiting for bootstrap to be running..."
aws ec2 wait instance-running --region "$REGION" --instance-ids "$BOOTSTRAP_INSTANCE_ID"

BOOTSTRAP_PRIVATE_IP=$(aws ec2 describe-instances --region "$REGION" \
  --instance-ids "$BOOTSTRAP_INSTANCE_ID" \
  --query 'Reservations[0].Instances[0].PrivateIpAddress' --output text)
echo "  Bootstrap Private IP: $BOOTSTRAP_PRIVATE_IP"

# ---- Register bootstrap with NLB target groups ----
echo ""
echo "--- Registering bootstrap with NLB target groups ---"
for TG_ARN in "$EXT_API_TG_ARN" "$INT_API_TG_ARN" "$INT_SVC_TG_ARN"; do
  aws elbv2 register-targets --region "$REGION" \
    --target-group-arn "$TG_ARN" \
    --targets Id=$BOOTSTRAP_PRIVATE_IP > /dev/null
done
echo "  ✅ Bootstrap registered: ExtAPI(6443) + IntAPI(6443) + IntSvc(22623)"

# ---- Launch Master Node(s) (Spot, multi-AZ retry) ----
echo ""
echo "--- Launching $MASTER_REPLICAS Master Node(s) (Spot) ---"
IFS=',' read -ra AZ_ARRAY <<< "$RANKED_AZS"

MASTER_INSTANCE_IDS=""
MASTER_PRIVATE_IPS=""
MASTER_PUBLIC_IPS=""
LAUNCHED_AZS=""

for MASTER_IDX in $(seq 0 $((MASTER_REPLICAS - 1))); do
  echo ""
  echo "  --- Master $MASTER_IDX ---"
  MASTER_LAUNCHED=false

  for AZ in "${AZ_ARRAY[@]}"; do
    # For multi-master, assign each to a different AZ if possible
    if [ "$MASTER_REPLICAS" -gt 1 ] && echo "$LAUNCHED_AZS" | grep -q "$AZ" 2>/dev/null; then
      continue  # Try a different AZ first
    fi

    SUBNET_ID=$(echo "$SUBNET_MAP" | tr ',' '\n' | grep "^${AZ}=" | cut -d= -f2)
    if [ -z "$SUBNET_ID" ]; then
      echo "  ⚠️  No subnet for $AZ, skipping"
      continue
    fi

    echo "  Trying Spot in $AZ..."
    RESULT=$(aws ec2 run-instances \
      --region "$REGION" \
      --image-id "$RHCOS_AMI" \
      --instance-type "$INSTANCE_TYPE" \
      --instance-market-options '{"MarketType":"spot","SpotOptions":{"SpotInstanceType":"one-time"}}' \
      --cpu-options '{"NestedVirtualization":"enabled"}' \
      --iam-instance-profile "Name=${INSTANCE_PROFILE_NAME}" \
      --subnet-id "$SUBNET_ID" \
      --security-group-ids "$SG_ID" \
      --user-data "file://${UPI_INSTALL_DIR}/master.ign" \
      --block-device-mappings "[{\"DeviceName\":\"/dev/xvda\",\"Ebs\":{\"VolumeSize\":${ROOT_VOLUME_SIZE},\"VolumeType\":\"${ROOT_VOLUME_TYPE}\",\"Iops\":${ROOT_VOLUME_IOPS},\"Throughput\":${ROOT_VOLUME_THROUGHPUT},\"DeleteOnTermination\":true}}]" \
      --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=${INFRA_ID}-master-${MASTER_IDX}},{Key=kubernetes.io/cluster/${INFRA_ID},Value=owned}]" \
        "ResourceType=volume,Tags=[{Key=Name,Value=${INFRA_ID}-master-${MASTER_IDX}-vol},{Key=kubernetes.io/cluster/${INFRA_ID},Value=owned}]" \
      --query 'Instances[0].InstanceId' --output text 2>&1) && {
        echo "  ✅ Spot master-${MASTER_IDX} launched in $AZ: $RESULT"
        [ -n "$MASTER_INSTANCE_IDS" ] && MASTER_INSTANCE_IDS+=","
        MASTER_INSTANCE_IDS+="$RESULT"
        [ -n "$LAUNCHED_AZS" ] && LAUNCHED_AZS+=","
        LAUNCHED_AZS+="$AZ"
        MASTER_LAUNCHED=true
        break
      } || {
        echo "  ❌ $AZ: $RESULT"
      }
  done

  # If first pass failed (all AZs already used), retry any AZ
  if [ "$MASTER_LAUNCHED" = false ]; then
    for AZ in "${AZ_ARRAY[@]}"; do
      SUBNET_ID=$(echo "$SUBNET_MAP" | tr ',' '\n' | grep "^${AZ}=" | cut -d= -f2)
      [ -z "$SUBNET_ID" ] && continue
      echo "  Retrying Spot in $AZ (same AZ allowed)..."
      RESULT=$(aws ec2 run-instances \
        --region "$REGION" \
        --image-id "$RHCOS_AMI" \
        --instance-type "$INSTANCE_TYPE" \
        --instance-market-options '{"MarketType":"spot","SpotOptions":{"SpotInstanceType":"one-time"}}' \
        --cpu-options '{"NestedVirtualization":"enabled"}' \
        --iam-instance-profile "Name=${INSTANCE_PROFILE_NAME}" \
        --subnet-id "$SUBNET_ID" \
        --security-group-ids "$SG_ID" \
        --user-data "file://${UPI_INSTALL_DIR}/master.ign" \
        --block-device-mappings "[{\"DeviceName\":\"/dev/xvda\",\"Ebs\":{\"VolumeSize\":${ROOT_VOLUME_SIZE},\"VolumeType\":\"${ROOT_VOLUME_TYPE}\",\"Iops\":${ROOT_VOLUME_IOPS},\"Throughput\":${ROOT_VOLUME_THROUGHPUT},\"DeleteOnTermination\":true}}]" \
        --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=${INFRA_ID}-master-${MASTER_IDX}},{Key=kubernetes.io/cluster/${INFRA_ID},Value=owned}]" \
          "ResourceType=volume,Tags=[{Key=Name,Value=${INFRA_ID}-master-${MASTER_IDX}-vol},{Key=kubernetes.io/cluster/${INFRA_ID},Value=owned}]" \
        --query 'Instances[0].InstanceId' --output text 2>&1) && {
          echo "  ✅ Spot master-${MASTER_IDX} launched in $AZ: $RESULT"
          [ -n "$MASTER_INSTANCE_IDS" ] && MASTER_INSTANCE_IDS+=","
          MASTER_INSTANCE_IDS+="$RESULT"
          [ -n "$LAUNCHED_AZS" ] && LAUNCHED_AZS+=","
          LAUNCHED_AZS+="$AZ"
          MASTER_LAUNCHED=true
          break
        } || {
          echo "  ❌ $AZ: $RESULT"
        }
    done
  fi

  if [ "$MASTER_LAUNCHED" = false ]; then
    echo ""
    echo "❌ Spot capacity unavailable for master-${MASTER_IDX} in ALL AZs"
    echo "   Terminating all launched instances..."
    for IID in $(echo "$MASTER_INSTANCE_IDS" | tr ',' ' '); do
      aws ec2 terminate-instances --region "$REGION" --instance-ids "$IID" > /dev/null 2>&1 || true
    done
    aws ec2 terminate-instances --region "$REGION" --instance-ids "$BOOTSTRAP_INSTANCE_ID" > /dev/null 2>&1 || true
    exit 1
  fi
done

# ---- Wait for all masters to be running ----
echo ""
echo "--- Waiting for all masters to be running ---"
IFS=',' read -ra MASTER_IDS_ARRAY <<< "$MASTER_INSTANCE_IDS"
aws ec2 wait instance-running --region "$REGION" --instance-ids "${MASTER_IDS_ARRAY[@]}"

# ---- Collect IPs and register with NLB ----
echo ""
echo "--- Registering masters with NLB target groups ---"
for IID in "${MASTER_IDS_ARRAY[@]}"; do
  PRIV_IP=$(aws ec2 describe-instances --region "$REGION" --instance-ids "$IID" \
    --query 'Reservations[0].Instances[0].PrivateIpAddress' --output text)
  PUB_IP=$(aws ec2 describe-instances --region "$REGION" --instance-ids "$IID" \
    --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
  [ -n "$MASTER_PRIVATE_IPS" ] && MASTER_PRIVATE_IPS+=","
  MASTER_PRIVATE_IPS+="$PRIV_IP"
  [ -n "$MASTER_PUBLIC_IPS" ] && MASTER_PUBLIC_IPS+=","
  MASTER_PUBLIC_IPS+="$PUB_IP"
  echo "  $IID: public=$PUB_IP private=$PRIV_IP"

  # Register with API target groups
  for TG_ARN in "$EXT_API_TG_ARN" "$INT_API_TG_ARN" "$INT_SVC_TG_ARN"; do
    aws elbv2 register-targets --region "$REGION" \
      --target-group-arn "$TG_ARN" \
      --targets Id=$PRIV_IP > /dev/null
  done

  # Register with Ingress TGs (compact topology)
  if [ -n "$INGRESS_HTTPS_TG_ARN" ]; then
    aws elbv2 register-targets --region "$REGION" \
      --target-group-arn "$INGRESS_HTTPS_TG_ARN" --targets Id=$PRIV_IP > /dev/null
    aws elbv2 register-targets --region "$REGION" \
      --target-group-arn "$INGRESS_HTTP_TG_ARN" --targets Id=$PRIV_IP > /dev/null
  fi
done
echo "  ✅ All masters registered with NLB target groups"

# ---- Wait for NLBs to become active ----
echo ""
echo "--- Waiting for NLBs to become active ---"
for NLB_ARN in "$EXT_NLB_ARN" "$INT_NLB_ARN"; do
  NLB_NAME=$(aws elbv2 describe-load-balancers --region "$REGION" \
    --load-balancer-arns "$NLB_ARN" \
    --query 'LoadBalancers[0].LoadBalancerName' --output text 2>/dev/null)
  while true; do
    STATE=$(aws elbv2 describe-load-balancers --region "$REGION" \
      --load-balancer-arns "$NLB_ARN" \
      --query 'LoadBalancers[0].State.Code' --output text 2>/dev/null)
    [ "$STATE" = "active" ] && break
    echo "  $NLB_NAME: $STATE, waiting 10s..."
    sleep 10
  done
  echo "  ✅ $NLB_NAME: active"
done

# ---- Set *.apps DNS ----
echo ""
echo "--- Creating *.apps DNS records ---"

# For SNO: *.apps → Master IP (direct A record)
# For compact: *.apps → NLB ALIAS (load balanced across masters)
FIRST_MASTER_PUB=$(echo "$MASTER_PUBLIC_IPS" | cut -d, -f1)
FIRST_MASTER_PRIV=$(echo "$MASTER_PRIVATE_IPS" | cut -d, -f1)

if [ "$MASTER_REPLICAS" -eq 1 ]; then
  # SNO: direct A record to master IP
  aws route53 change-resource-record-sets --hosted-zone-id "$HOSTED_ZONE_ID" \
    --change-batch "{\"Changes\":[{\"Action\":\"UPSERT\",\"ResourceRecordSet\":{\"Name\":\"*.apps.${CLUSTER_NAME}.${BASE_DOMAIN}\",\"Type\":\"A\",\"TTL\":60,\"ResourceRecords\":[{\"Value\":\"$FIRST_MASTER_PUB\"}]}}]}" > /dev/null
  aws route53 change-resource-record-sets --hosted-zone-id "$PRIVATE_ZONE_ID" \
    --change-batch "{\"Changes\":[{\"Action\":\"UPSERT\",\"ResourceRecordSet\":{\"Name\":\"*.apps.${CLUSTER_NAME}.${BASE_DOMAIN}\",\"Type\":\"A\",\"TTL\":60,\"ResourceRecords\":[{\"Value\":\"$FIRST_MASTER_PRIV\"}]}}]}" > /dev/null
  echo "  Public:  *.apps → $FIRST_MASTER_PUB"
  echo "  Private: *.apps → $FIRST_MASTER_PRIV"
else
  # Compact: ALIAS to ExtNLB (which has Ingress TGs for 443/80)
  EXT_NLB_DNS=$(aws elbv2 describe-load-balancers --region "$REGION" \
    --load-balancer-arns "$EXT_NLB_ARN" \
    --query 'LoadBalancers[0].DNSName' --output text)
  EXT_NLB_ZONE=$(aws elbv2 describe-load-balancers --region "$REGION" \
    --load-balancer-arns "$EXT_NLB_ARN" \
    --query 'LoadBalancers[0].CanonicalHostedZoneId' --output text)
  aws route53 change-resource-record-sets --hosted-zone-id "$HOSTED_ZONE_ID" \
    --change-batch "{\"Changes\":[{\"Action\":\"UPSERT\",\"ResourceRecordSet\":{\"Name\":\"*.apps.${CLUSTER_NAME}.${BASE_DOMAIN}\",\"Type\":\"A\",\"AliasTarget\":{\"HostedZoneId\":\"$EXT_NLB_ZONE\",\"DNSName\":\"$EXT_NLB_DNS\",\"EvaluateTargetHealth\":false}}}]}" > /dev/null
  aws route53 change-resource-record-sets --hosted-zone-id "$PRIVATE_ZONE_ID" \
    --change-batch "{\"Changes\":[{\"Action\":\"UPSERT\",\"ResourceRecordSet\":{\"Name\":\"*.apps.${CLUSTER_NAME}.${BASE_DOMAIN}\",\"Type\":\"A\",\"AliasTarget\":{\"HostedZoneId\":\"$EXT_NLB_ZONE\",\"DNSName\":\"$EXT_NLB_DNS\",\"EvaluateTargetHealth\":false}}}]}" > /dev/null
  echo "  Public:  *.apps → ExtNLB ($EXT_NLB_DNS)"
  echo "  Private: *.apps → ExtNLB ($EXT_NLB_DNS)"
fi

# ---- Save state ----
# For backward compat, also set MASTER_INSTANCE_ID/MASTER_PUBLIC_IP/MASTER_PRIVATE_IP to first master
cat <<STATE_EOF >> "$(dirname "$0")/.upi-state.env"
BOOTSTRAP_INSTANCE_ID=$BOOTSTRAP_INSTANCE_ID
BOOTSTRAP_PRIVATE_IP=$BOOTSTRAP_PRIVATE_IP
MASTER_INSTANCE_IDS=$MASTER_INSTANCE_IDS
MASTER_PRIVATE_IPS=$MASTER_PRIVATE_IPS
MASTER_PUBLIC_IPS=$MASTER_PUBLIC_IPS
MASTER_INSTANCE_ID=$FIRST_MASTER_PUB
MASTER_PUBLIC_IP=$FIRST_MASTER_PUB
MASTER_PRIVATE_IP=$FIRST_MASTER_PRIV
LAUNCHED_AZS=$LAUNCHED_AZS
LAUNCH_TYPE=spot
STATE_EOF

# Fix: MASTER_INSTANCE_ID should be the instance ID, not the IP
sed -i '' "s/^MASTER_INSTANCE_ID=.*/MASTER_INSTANCE_ID=$(echo "$MASTER_INSTANCE_IDS" | cut -d, -f1)/" "$(dirname "$0")/.upi-state.env"

# ---- Create and attach Ceph OSD EBS volume ----
CEPH_OSD_VOL_IDS=""
if [ "$ENABLE_CEPH" = "true" ]; then
  echo ""
  echo "--- Creating Ceph OSD EBS volumes (${CEPH_OSD_SIZE}GB gp3 each) ---"
  IFS=',' read -ra MASTER_IDS <<< "$MASTER_INSTANCE_IDS"
  IFS=',' read -ra MASTER_AZS <<< "$LAUNCHED_AZS"
  for idx in "${!MASTER_IDS[@]}"; do
    IID="${MASTER_IDS[$idx]}"
    AZ="${MASTER_AZS[$idx]}"
    VOL_ID=$(aws ec2 create-volume --region "$REGION" \
      --volume-type gp3 --size "$CEPH_OSD_SIZE" \
      --availability-zone "$AZ" \
      --tag-specifications "ResourceType=volume,Tags=[{Key=Name,Value=${INFRA_ID}-ceph-osd-${idx}},{Key=kubernetes.io/cluster/${INFRA_ID},Value=owned}]" \
      --query 'VolumeId' --output text)
    aws ec2 wait volume-available --region "$REGION" --volume-ids "$VOL_ID"
    aws ec2 attach-volume --region "$REGION" --volume-id "$VOL_ID" \
      --instance-id "$IID" --device /dev/xvdf > /dev/null
    echo "  ✅ OSD volume $VOL_ID (${CEPH_OSD_SIZE}GB) → $IID ($AZ)"
    [ -n "$CEPH_OSD_VOL_IDS" ] && CEPH_OSD_VOL_IDS="${CEPH_OSD_VOL_IDS},"
    CEPH_OSD_VOL_IDS="${CEPH_OSD_VOL_IDS}${VOL_ID}"
  done
  echo "CEPH_OSD_VOL_IDS=$CEPH_OSD_VOL_IDS" >> "$(dirname "$0")/.upi-state.env"
fi

echo ""
echo "================================================="
echo "✅ Bootstrap + ${MASTER_REPLICAS} Master(s) Launched"
echo "   Bootstrap: $BOOTSTRAP_INSTANCE_ID ($BOOTSTRAP_INSTANCE_TYPE On-Demand)"
for i in $(seq 0 $((MASTER_REPLICAS - 1))); do
  IID=$(echo "$MASTER_INSTANCE_IDS" | cut -d, -f$((i+1)))
  AZ_I=$(echo "$LAUNCHED_AZS" | cut -d, -f$((i+1)))
  echo "   Master-$i:  $IID ($INSTANCE_TYPE Spot, $AZ_I)"
done
echo "   NLB routing: api/api-int → NLB → [bootstrap + masters]"
echo "================================================="
echo ""
echo "Next step: Run ./04-wait-for-install.sh"
