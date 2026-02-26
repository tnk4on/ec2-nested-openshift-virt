#!/usr/bin/env bash
set -e

source "$(dirname "$0")/config.sh"
source "$(dirname "$0")/.upi-state.env"

REGION="$CHEAPEST_REGION"

echo "============================================="
echo "UPI Cleanup"
echo "  Topology: $CLUSTER_TOPOLOGY ($MASTER_REPLICAS master)"
echo "  Infrastructure ID: $INFRA_ID"
echo "  Region: $REGION"
echo "============================================="

echo ""
echo "WARNING: This will destroy ALL UPI resources:"
echo "  - EC2 Instances: ${MASTER_INSTANCE_IDS:-unknown}"
echo "  - VPC: ${VPC_ID:-unknown}"
echo "  - IAM Role: ${IAM_ROLE_NAME:-unknown}"
echo "  - S3 Bucket: ${S3_BUCKET:-unknown}"
[ -n "$EFS_FS_ID" ] && echo "  - EFS: ${EFS_FS_ID}"
[ -n "$CEPH_OSD_VOL_IDS" ] && echo "  - Ceph OSD Volumes: ${CEPH_OSD_VOL_IDS}"
echo "  - DNS Records in Route53"
echo ""
read -p "Are you sure? (y/N) " -n 1 -r
echo

if [[ ! $REPLY =~ ^[Yy]$ ]]; then
  echo "Aborted."
  exit 0
fi

echo ""

# ---- Terminate Bootstrap Instance ----
if [ -n "$BOOTSTRAP_INSTANCE_ID" ]; then
  echo "Terminating bootstrap: $BOOTSTRAP_INSTANCE_ID"
  aws ec2 terminate-instances --region "$REGION" --instance-ids "$BOOTSTRAP_INSTANCE_ID" > /dev/null 2>&1 || true
fi

# ---- Terminate Master Instance(s) ----
if [ -n "$MASTER_INSTANCE_IDS" ]; then
  IFS=',' read -ra MIDS <<< "$MASTER_INSTANCE_IDS"
  for MID in "${MIDS[@]}"; do
    echo "Terminating master: $MID"
    aws ec2 terminate-instances --region "$REGION" --instance-ids "$MID" > /dev/null 2>&1 || true
  done
elif [ -n "$MASTER_INSTANCE_ID" ]; then
  echo "Terminating master: $MASTER_INSTANCE_ID"
  aws ec2 terminate-instances --region "$REGION" --instance-ids "$MASTER_INSTANCE_ID" > /dev/null 2>&1 || true
fi

# ---- Wait for instances to terminate, then delete Ceph OSD volumes ----
if [ -n "$CEPH_OSD_VOL_IDS" ]; then
  echo ""
  echo "--- Deleting Ceph OSD EBS volumes ---"
  echo "  Waiting for instances to terminate (for volume detach)..."
  IFS=',' read -ra MIDS <<< "${MASTER_INSTANCE_IDS:-$MASTER_INSTANCE_ID}"
  for MID in "${MIDS[@]}"; do
    aws ec2 wait instance-terminated --region "$REGION" --instance-ids "$MID" 2>/dev/null || true
  done
  IFS=',' read -ra VOL_IDS <<< "$CEPH_OSD_VOL_IDS"
  for VID in "${VOL_IDS[@]}"; do
    echo "  Deleting volume: $VID"
    aws ec2 delete-volume --region "$REGION" --volume-id "$VID" 2>/dev/null || true
  done
  echo "  ✅ Ceph OSD volumes deleted"
fi

# ---- Delete NLBs and Target Groups ----
echo ""
echo "--- Deleting NLBs and Target Groups ---"
if [ -n "$EXT_NLB_ARN" ]; then
  # Delete listeners first
  LISTENERS=$(aws elbv2 describe-listeners --region "$REGION" --load-balancer-arn "$EXT_NLB_ARN" --query 'Listeners[*].ListenerArn' --output text 2>/dev/null || true)
  for L in $LISTENERS; do
    aws elbv2 delete-listener --region "$REGION" --listener-arn "$L" 2>/dev/null || true
  done
  aws elbv2 delete-load-balancer --region "$REGION" --load-balancer-arn "$EXT_NLB_ARN" 2>/dev/null || true
  echo "  Deleted ExtNLB"
fi
if [ -n "$INT_NLB_ARN" ]; then
  LISTENERS=$(aws elbv2 describe-listeners --region "$REGION" --load-balancer-arn "$INT_NLB_ARN" --query 'Listeners[*].ListenerArn' --output text 2>/dev/null || true)
  for L in $LISTENERS; do
    aws elbv2 delete-listener --region "$REGION" --listener-arn "$L" 2>/dev/null || true
  done
  aws elbv2 delete-load-balancer --region "$REGION" --load-balancer-arn "$INT_NLB_ARN" 2>/dev/null || true
  echo "  Deleted IntNLB"
fi
# Wait for NLBs to fully delete before TGs (ENIs)
echo "  Waiting for NLB deletion (30s)..."
sleep 30
for TG_ARN in "$EXT_API_TG_ARN" "$INT_API_TG_ARN" "$INT_SVC_TG_ARN"; do
  [ -n "$TG_ARN" ] && aws elbv2 delete-target-group --region "$REGION" --target-group-arn "$TG_ARN" 2>/dev/null || true
done
echo "  Deleted Target Groups"

# ---- Delete DNS Records (public zone — ALIAS records) ----
if [ -n "$HOSTED_ZONE_ID" ]; then
  echo "Deleting Route53 DNS records..."
  # Delete all non-NS/SOA records from public zone for this cluster
  RECORDS=$(aws route53 list-resource-record-sets --hosted-zone-id "$HOSTED_ZONE_ID" \
    --query "ResourceRecordSets[?contains(Name,'${CLUSTER_NAME}.${BASE_DOMAIN}') && Type != 'NS' && Type != 'SOA']" --output json 2>/dev/null)
  if [ -n "$RECORDS" ] && [ "$RECORDS" != "[]" ]; then
    CHANGES=$(echo "$RECORDS" | jq '[.[] | {"Action":"DELETE","ResourceRecordSet":.}]')
    aws route53 change-resource-record-sets --hosted-zone-id "$HOSTED_ZONE_ID" \
      --change-batch "{\"Changes\":$CHANGES}" > /dev/null 2>&1 || echo "  (some DNS records may have already been removed)"
  fi
fi

# ---- Delete Private Hosted Zone ----
if [ -n "$PRIVATE_ZONE_ID" ]; then
  echo "Deleting Private Hosted Zone: $PRIVATE_ZONE_ID"
  # Delete all non-default records first
  RECORDS=$(aws route53 list-resource-record-sets --hosted-zone-id "$PRIVATE_ZONE_ID" \
    --query "ResourceRecordSets[?Type != 'NS' && Type != 'SOA']" --output json 2>/dev/null)
  if [ -n "$RECORDS" ] && [ "$RECORDS" != "[]" ]; then
    CHANGES=$(echo "$RECORDS" | jq '[.[] | {"Action":"DELETE","ResourceRecordSet":.}]')
    aws route53 change-resource-record-sets --hosted-zone-id "$PRIVATE_ZONE_ID" \
      --change-batch "{\"Changes\":$CHANGES}" > /dev/null 2>&1 || true
  fi
  aws route53 delete-hosted-zone --id "$PRIVATE_ZONE_ID" > /dev/null 2>&1 || true
fi

# ---- Delete S3 Buckets ----
# Delete the bootstrap ignition bucket (tracked in state)
if [ -n "$S3_BUCKET" ]; then
  echo "Deleting S3 bucket: $S3_BUCKET"
  aws s3 rb "s3://${S3_BUCKET}" --force --region "$REGION" 2>/dev/null || true
fi
# Delete any other S3 buckets created by OpenShift (e.g. image-registry)
echo "Checking for additional S3 buckets (${INFRA_ID}-*)..."
for BUCKET in $(aws s3 ls 2>/dev/null | awk '{print $3}' | grep "^${INFRA_ID}-"); do
  [ "$BUCKET" = "$S3_BUCKET" ] && continue  # already deleted above
  echo "  Deleting: $BUCKET"
  aws s3 rb "s3://${BUCKET}" --force 2>/dev/null || true
done

# ---- Delete IAM Resources ----
if [ -n "$IAM_ROLE_NAME" ]; then
  echo "Cleaning up IAM resources..."
  aws iam remove-role-from-instance-profile \
    --instance-profile-name "$INSTANCE_PROFILE_NAME" \
    --role-name "$IAM_ROLE_NAME" 2>/dev/null || true
  aws iam delete-instance-profile \
    --instance-profile-name "$INSTANCE_PROFILE_NAME" 2>/dev/null || true
  aws iam delete-role-policy \
    --role-name "$IAM_ROLE_NAME" \
    --policy-name "${INFRA_ID}-master-policy" 2>/dev/null || true
  aws iam delete-role \
    --role-name "$IAM_ROLE_NAME" 2>/dev/null || true
fi

# ---- Delete IAM Users (created by OpenShift CCO) ----
echo "Cleaning up IAM users created by OpenShift CCO..."
CCO_USERS=$(aws iam list-users \
  --query "Users[?starts_with(UserName,'${INFRA_ID}-')].UserName" \
  --output text 2>/dev/null)
if [ -n "$CCO_USERS" ]; then
  for USER in $CCO_USERS; do
    # Delete access keys
    for KEY in $(aws iam list-access-keys --user-name "$USER" \
      --query 'AccessKeyMetadata[*].AccessKeyId' --output text 2>/dev/null); do
      aws iam delete-access-key --user-name "$USER" --access-key-id "$KEY" 2>/dev/null || true
    done
    # Delete inline policies
    for POL in $(aws iam list-user-policies --user-name "$USER" \
      --query 'PolicyNames[*]' --output text 2>/dev/null); do
      aws iam delete-user-policy --user-name "$USER" --policy-name "$POL" 2>/dev/null || true
    done
    # Detach managed policies
    for ARN in $(aws iam list-attached-user-policies --user-name "$USER" \
      --query 'AttachedPolicies[*].PolicyArn' --output text 2>/dev/null); do
      aws iam detach-user-policy --user-name "$USER" --policy-arn "$ARN" 2>/dev/null || true
    done
    aws iam delete-user --user-name "$USER" 2>/dev/null || true
    echo "  Deleted: $USER"
  done
else
  echo "  No CCO users found for ${INFRA_ID}"
fi

# ---- Delete Security Group ----
if [ -n "$SG_ID" ]; then
  echo "Deleting Security Group: $SG_ID"
  # Wait for ENIs to be freed after instance termination
  sleep 15
  for i in 1 2 3; do
    aws ec2 delete-security-group --region "$REGION" --group-id "$SG_ID" 2>/dev/null && break
    echo "  Retry $i: SG still in use, waiting 10s..."
    sleep 10
  done
fi

# ---- Delete Subnets (multi-AZ) ----
if [ -n "$SUBNET_MAP" ]; then
  IFS=',' read -ra SUBNET_ENTRIES <<< "$SUBNET_MAP"
  for ENTRY in "${SUBNET_ENTRIES[@]}"; do
    SID="${ENTRY#*=}"
    echo "Deleting Subnet: $SID"
    aws ec2 delete-subnet --region "$REGION" --subnet-id "$SID" 2>/dev/null || true
  done
elif [ -n "$SUBNET_ID" ]; then
  echo "Deleting Subnet: $SUBNET_ID"
  aws ec2 delete-subnet --region "$REGION" --subnet-id "$SUBNET_ID" 2>/dev/null || true
fi

# ---- Delete Route Table ----
if [ -n "$RT_ID" ]; then
  echo "Deleting Route Table: $RT_ID"
  # Disassociate all non-main associations first (multi-AZ subnets)
  ASSOC_IDS=$(aws ec2 describe-route-tables --region "$REGION" --route-table-ids "$RT_ID" \
    --query 'RouteTables[0].Associations[?!Main].RouteTableAssociationId' --output text 2>/dev/null || true)
  for ASSOC_ID in $ASSOC_IDS; do
    [ "$ASSOC_ID" = "None" ] && continue
    aws ec2 disassociate-route-table --region "$REGION" --association-id "$ASSOC_ID" 2>/dev/null || true
  done
  aws ec2 delete-route-table --region "$REGION" --route-table-id "$RT_ID" 2>/dev/null || true
fi

# ---- Detach and Delete Internet Gateway ----
if [ -n "$IGW_ID" ] && [ -n "$VPC_ID" ]; then
  echo "Deleting Internet Gateway: $IGW_ID"
  aws ec2 detach-internet-gateway --region "$REGION" --internet-gateway-id "$IGW_ID" --vpc-id "$VPC_ID" 2>/dev/null || true
  aws ec2 delete-internet-gateway --region "$REGION" --internet-gateway-id "$IGW_ID" 2>/dev/null || true
fi

# ---- Delete VPC ----
# ---- Delete EFS ----
if [ -n "$EFS_FS_ID" ]; then
  echo "Deleting EFS: $EFS_FS_ID"
  # Delete mount targets first
  MT_IDS=$(aws efs describe-mount-targets --region "$REGION" --file-system-id "$EFS_FS_ID" \
    --query 'MountTargets[*].MountTargetId' --output text 2>/dev/null || true)
  for MT_ID in $MT_IDS; do
    [ "$MT_ID" = "None" ] && continue
    aws efs delete-mount-target --region "$REGION" --mount-target-id "$MT_ID" 2>/dev/null || true
    echo "  Deleted mount target: $MT_ID"
  done
  # Wait for mount targets to be deleted
  echo "  Waiting for mount targets to be removed..."
  sleep 30
  aws efs delete-file-system --region "$REGION" --file-system-id "$EFS_FS_ID" 2>/dev/null || true
  echo "  ✅ EFS deleted: $EFS_FS_ID"
fi

# ---- Delete EFS Security Group ----
if [ -n "$EFS_SG_ID" ]; then
  echo "Deleting EFS SG: $EFS_SG_ID"
  aws ec2 delete-security-group --region "$REGION" --group-id "$EFS_SG_ID" 2>/dev/null || true
fi

if [ -n "$VPC_ID" ]; then
  echo "Deleting VPC: $VPC_ID"
  aws ec2 delete-vpc --region "$REGION" --vpc-id "$VPC_ID" 2>/dev/null || true
fi

# ---- Clean up state files ----
rm -f "$(dirname "$0")/.upi-state.env"

echo ""
echo "================================================="
echo "✅ UPI Cleanup Complete"
echo "   All AWS resources have been deleted."
echo "================================================="
