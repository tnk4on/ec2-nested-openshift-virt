#!/usr/bin/env bash
set -e

source "$(dirname "$0")/config.sh"
source "$(dirname "$0")/.upi-state.env"

REGION="$CHEAPEST_REGION"
AZ="$CHEAPEST_AZ"

echo "============================================="
echo "Step 2: Create AWS Infrastructure (UPI)"
echo "  Topology: $CLUSTER_TOPOLOGY ($MASTER_REPLICAS master)"
echo "  Region: $REGION"
echo "  Ranked AZs: $RANKED_AZS"
echo "  EFS: $ENABLE_EFS"
echo "============================================="

# ---- Generate Ignition Configs ----
echo ""
echo "--- Generating Ignition configs ---"

mkdir -p "$UPI_INSTALL_DIR"

# Create install-config.yaml (platform: aws for Cloud Provider integration)
cat <<EOF > "$UPI_INSTALL_DIR/install-config.yaml"
apiVersion: v1
baseDomain: $BASE_DOMAIN
compute:
- name: worker
  replicas: 0
controlPlane:
  name: master
  replicas: $MASTER_REPLICAS
metadata:
  name: $CLUSTER_NAME
networking:
  machineNetwork:
  - cidr: 10.0.0.0/16
  networkType: OVNKubernetes
platform:
  aws:
    region: $REGION
pullSecret: '$(cat "$PULL_SECRET_FILE")'
sshKey: '$SSH_PUB_KEY'
EOF

# Make a backup before it gets consumed by openshift-install
# (openshift-install deletes install-config.yaml after generating manifests)
TIMESTAMP=$(date +%Y%m%d-%H%M%S)
cp "$UPI_INSTALL_DIR/install-config.yaml" "$UPI_INSTALL_DIR/install-config.yaml.bak"
cp "$UPI_INSTALL_DIR/install-config.yaml" "$UPI_INSTALL_DIR/install-config.yaml.bak.${TIMESTAMP}"
echo "✅ install-config.yaml backed up:"
echo "   install-config.yaml.bak"
echo "   install-config.yaml.bak.${TIMESTAMP}"

# Generate standard ignition configs (bootstrap.ign + master.ign)
"$BIN_DIR/openshift-install" create ignition-configs --dir="$UPI_INSTALL_DIR"

echo "✅ Ignition configs generated"
echo "   bootstrap.ign: $(wc -c < "$UPI_INSTALL_DIR/bootstrap.ign") bytes"
echo "   master.ign:    $(wc -c < "$UPI_INSTALL_DIR/master.ign") bytes"

# ---- Extract Infrastructure Name ----
INFRA_ID=$(jq -r '.infraID' "$UPI_INSTALL_DIR/metadata.json")
echo "Infrastructure ID: $INFRA_ID"

# ---- Create VPC ----
echo ""
echo "--- Creating VPC ---"
VPC_ID=$(aws ec2 create-vpc \
  --region "$REGION" \
  --cidr-block 10.0.0.0/16 \
  --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=${INFRA_ID}-vpc},{Key=kubernetes.io/cluster/${INFRA_ID},Value=owned}]" \
  --query 'Vpc.VpcId' --output text)
echo "VPC: $VPC_ID"

aws ec2 modify-vpc-attribute --region "$REGION" --vpc-id "$VPC_ID" --enable-dns-support
aws ec2 modify-vpc-attribute --region "$REGION" --vpc-id "$VPC_ID" --enable-dns-hostnames

# ---- Create Internet Gateway ----
IGW_ID=$(aws ec2 create-internet-gateway \
  --region "$REGION" \
  --tag-specifications "ResourceType=internet-gateway,Tags=[{Key=Name,Value=${INFRA_ID}-igw}]" \
  --query 'InternetGateway.InternetGatewayId' --output text)
aws ec2 attach-internet-gateway --region "$REGION" --internet-gateway-id "$IGW_ID" --vpc-id "$VPC_ID"
echo "Internet Gateway: $IGW_ID"

# ---- Create Subnets (one per ranked AZ for multi-AZ Spot retry) ----
CIDR_INDEX=0
SUBNET_MAP=""  # az=subnetId pairs
IFS=',' read -ra AZ_ARRAY <<< "$RANKED_AZS"
for AZ in "${AZ_ARRAY[@]}"; do
  CIDR="10.0.$((CIDR_INDEX * 16)).0/20"
  SID=$(aws ec2 create-subnet \
    --region "$REGION" \
    --vpc-id "$VPC_ID" \
    --cidr-block "$CIDR" \
    --availability-zone "$AZ" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=${INFRA_ID}-public-${AZ}},{Key=kubernetes.io/cluster/${INFRA_ID},Value=owned}]" \
    --query 'Subnet.SubnetId' --output text)
  aws ec2 modify-subnet-attribute --region "$REGION" --subnet-id "$SID" --map-public-ip-on-launch
  echo "Subnet: $SID ($AZ, $CIDR)"
  [ -n "$SUBNET_MAP" ] && SUBNET_MAP+=","
  SUBNET_MAP+="${AZ}=${SID}"
  CIDR_INDEX=$((CIDR_INDEX + 1))
done

# ---- Route Table ----
RT_ID=$(aws ec2 create-route-table \
  --region "$REGION" \
  --vpc-id "$VPC_ID" \
  --tag-specifications "ResourceType=route-table,Tags=[{Key=Name,Value=${INFRA_ID}-public-rt}]" \
  --query 'RouteTable.RouteTableId' --output text)
aws ec2 create-route --region "$REGION" --route-table-id "$RT_ID" --destination-cidr-block 0.0.0.0/0 --gateway-id "$IGW_ID" > /dev/null
# Associate route table with all subnets
for AZ in "${AZ_ARRAY[@]}"; do
  SID=$(echo "$SUBNET_MAP" | tr ',' '\n' | grep "^${AZ}=" | cut -d= -f2)
  aws ec2 associate-route-table --region "$REGION" --route-table-id "$RT_ID" --subnet-id "$SID" > /dev/null
done
echo "Route Table: $RT_ID (associated with ${#AZ_ARRAY[@]} subnets)"

# ---- Security Group ----
echo ""
echo "--- Creating Security Group ---"
SG_ID=$(aws ec2 create-security-group \
  --region "$REGION" \
  --group-name "${INFRA_ID}-sg" \
  --description "OpenShift UPI Security Group" \
  --vpc-id "$VPC_ID" \
  --tag-specifications "ResourceType=security-group,Tags=[{Key=Name,Value=${INFRA_ID}-sg},{Key=kubernetes.io/cluster/${INFRA_ID},Value=owned}]" \
  --query 'GroupId' --output text)

# Allow all traffic within the SG (node-to-node)
aws ec2 authorize-security-group-ingress --region "$REGION" --group-id "$SG_ID" --source-group "$SG_ID" --protocol -1 > /dev/null
# SSH - restricted to your current public IP
MY_IP=$(curl -s --connect-timeout 5 https://checkip.amazonaws.com || curl -s --connect-timeout 5 https://ifconfig.me)
echo "  Your public IP for SSH: $MY_IP"
aws ec2 authorize-security-group-ingress --region "$REGION" --group-id "$SG_ID" --protocol tcp --port 22 --cidr "${MY_IP}/32" \
  --tag-specifications 'ResourceType=security-group-rule,Tags=[{Key=Name,Value=ssh-from-admin},{Key=auto-added,Value=true}]' > /dev/null
# Kubernetes API
aws ec2 authorize-security-group-ingress --region "$REGION" --group-id "$SG_ID" --protocol tcp --port 6443 --cidr 0.0.0.0/0 > /dev/null
# Machine Config Server (bootstrap)
aws ec2 authorize-security-group-ingress --region "$REGION" --group-id "$SG_ID" --protocol tcp --port 22623 --cidr 0.0.0.0/0 > /dev/null
# HTTPS (apps / console)
aws ec2 authorize-security-group-ingress --region "$REGION" --group-id "$SG_ID" --protocol tcp --port 443 --cidr 0.0.0.0/0 > /dev/null
# HTTP
aws ec2 authorize-security-group-ingress --region "$REGION" --group-id "$SG_ID" --protocol tcp --port 80 --cidr 0.0.0.0/0 > /dev/null
echo "Security Group: $SG_ID"

# ---- IAM Role & Instance Profile ----
echo ""
echo "--- Creating IAM Role ---"

IAM_ROLE_NAME="${INFRA_ID}-master-role"
INSTANCE_PROFILE_NAME="${INFRA_ID}-master-profile"

# Trust policy for EC2
cat <<TRUST_EOF > /tmp/upi-trust-policy.json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": { "Service": "ec2.amazonaws.com" },
      "Action": "sts:AssumeRole"
    }
  ]
}
TRUST_EOF

# IAM policy for Cloud Provider integration (EBS, ELB, Route53, EC2 describe)
cat <<POLICY_EOF > /tmp/upi-master-policy.json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "ec2:*",
        "elasticloadbalancing:*",
        "s3:GetObject",
        "iam:PassRole"
      ],
      "Resource": "*"
    }
  ]
}
POLICY_EOF

aws iam create-role \
  --role-name "$IAM_ROLE_NAME" \
  --assume-role-policy-document file:///tmp/upi-trust-policy.json \
  --tags "Key=kubernetes.io/cluster/${INFRA_ID},Value=owned" > /dev/null 2>&1 || true

aws iam put-role-policy \
  --role-name "$IAM_ROLE_NAME" \
  --policy-name "${INFRA_ID}-master-policy" \
  --policy-document file:///tmp/upi-master-policy.json > /dev/null

aws iam create-instance-profile \
  --instance-profile-name "$INSTANCE_PROFILE_NAME" > /dev/null 2>&1 || true

aws iam add-role-to-instance-profile \
  --instance-profile-name "$INSTANCE_PROFILE_NAME" \
  --role-name "$IAM_ROLE_NAME" > /dev/null 2>&1 || true

echo "IAM Role: $IAM_ROLE_NAME"
echo "Instance Profile: $INSTANCE_PROFILE_NAME"

# ---- Route53: Hosted Zone ----
echo ""
echo "--- Configuring Route53 DNS ---"

# Find the hosted zone for base domain
HOSTED_ZONE_ID=$(aws route53 list-hosted-zones-by-name \
  --dns-name "$BASE_DOMAIN" \
  --query "HostedZones[?Name=='${BASE_DOMAIN}.'].Id" \
  --output text | sed 's|/hostedzone/||')

if [ -z "$HOSTED_ZONE_ID" ] || [ "$HOSTED_ZONE_ID" == "None" ]; then
  echo "Error: Hosted Zone for $BASE_DOMAIN not found in Route53."
  echo "Please create it first."
  exit 1
fi
echo "Hosted Zone: $HOSTED_ZONE_ID ($BASE_DOMAIN)"

# ---- Upload Bootstrap Ignition to S3 (too large for user-data 16KB limit) ----
echo ""
echo "--- Uploading Bootstrap Ignition to S3 ---"
S3_BUCKET="${INFRA_ID}-bootstrap-ign"
aws s3 mb "s3://${S3_BUCKET}" --region "$REGION" 2>/dev/null || true
aws s3 cp "$UPI_INSTALL_DIR/bootstrap.ign" "s3://${S3_BUCKET}/bootstrap.ign" --region "$REGION"
echo "Bootstrap Ignition uploaded to s3://${S3_BUCKET}/bootstrap.ign"

# Create a pre-signed URL (valid for 2 hours)
BOOTSTRAP_IGN_URL=$(aws s3 presign "s3://${S3_BUCKET}/bootstrap.ign" --region "$REGION" --expires-in 7200)

# Create a small redirect ignition for bootstrap (bootstrap.ign is ~300KB, exceeds 16KB user-data limit)
cat <<IGN_EOF > /tmp/bootstrap-redirect.ign
{
  "ignition": {
    "version": "3.1.0",
    "config": {
      "merge": [{
        "source": "${BOOTSTRAP_IGN_URL}"
      }]
    }
  }
}
IGN_EOF

# ---- Create Private Hosted Zone (required for ingress operator) ----
echo ""
echo "--- Creating Private Hosted Zone ---"
PRIVATE_ZONE_ID=$(aws route53 create-hosted-zone \
  --name "${CLUSTER_NAME}.${BASE_DOMAIN}" \
  --vpc VPCRegion=$REGION,VPCId=$VPC_ID \
  --caller-reference "${INFRA_ID}-private-$(date +%s)" \
  --hosted-zone-config PrivateZone=true \
  --query 'HostedZone.Id' --output text)
# Strip /hostedzone/ prefix
PRIVATE_ZONE_ID="${PRIVATE_ZONE_ID##*/}"
aws route53 change-tags-for-resource --resource-type hostedzone --resource-id "$PRIVATE_ZONE_ID" \
  --add-tags Key=Name,Value=${INFRA_ID}-int Key=kubernetes.io/cluster/${INFRA_ID},Value=owned
echo "Private Zone: $PRIVATE_ZONE_ID (${CLUSTER_NAME}.${BASE_DOMAIN})"

# ---- Create NLBs and Target Groups (official UPI architecture) ----
echo ""
echo "--- Creating Network Load Balancers ---"

# Build subnet ID list for NLB
SUBNET_IDS=""
for AZ in "${AZ_ARRAY[@]}"; do
  SID=$(echo "$SUBNET_MAP" | tr ',' '\n' | grep "^${AZ}=" | cut -d= -f2)
  [ -n "$SUBNET_IDS" ] && SUBNET_IDS+=" "
  SUBNET_IDS+="$SID"
done

# External NLB (internet-facing) — api:6443
EXT_NLB_ARN=$(aws elbv2 create-load-balancer \
  --region "$REGION" \
  --name "${INFRA_ID}-ext" \
  --type network \
  --ip-address-type ipv4 \
  --scheme internet-facing \
  --subnets $SUBNET_IDS \
  --tags Key=kubernetes.io/cluster/${INFRA_ID},Value=owned \
  --query 'LoadBalancers[0].LoadBalancerArn' --output text)
echo "Ext NLB: ${INFRA_ID}-ext"

# Internal NLB — api-int:6443 + MCS:22623
INT_NLB_ARN=$(aws elbv2 create-load-balancer \
  --region "$REGION" \
  --name "${INFRA_ID}-int" \
  --type network \
  --ip-address-type ipv4 \
  --scheme internal \
  --subnets $SUBNET_IDS \
  --tags Key=kubernetes.io/cluster/${INFRA_ID},Value=owned \
  --query 'LoadBalancers[0].LoadBalancerArn' --output text)
echo "Int NLB: ${INFRA_ID}-int"

# Target Groups (ip-type for registering IPs directly)
EXT_API_TG_ARN=$(aws elbv2 create-target-group \
  --region "$REGION" \
  --name "${INFRA_ID}-aext" \
  --protocol TCP --port 6443 \
  --target-type ip \
  --vpc-id "$VPC_ID" \
  --health-check-protocol HTTPS \
  --health-check-port 6443 \
  --health-check-path "/readyz" \
  --health-check-interval-seconds 10 \
  --healthy-threshold-count 2 \
  --unhealthy-threshold-count 2 \
  --tags Key=kubernetes.io/cluster/${INFRA_ID},Value=owned \
  --query 'TargetGroups[0].TargetGroupArn' --output text)
echo "External API TG: ${INFRA_ID}-aext"

INT_API_TG_ARN=$(aws elbv2 create-target-group \
  --region "$REGION" \
  --name "${INFRA_ID}-aint" \
  --protocol TCP --port 6443 \
  --target-type ip \
  --vpc-id "$VPC_ID" \
  --health-check-protocol HTTPS \
  --health-check-port 6443 \
  --health-check-path "/readyz" \
  --health-check-interval-seconds 10 \
  --healthy-threshold-count 2 \
  --unhealthy-threshold-count 2 \
  --tags Key=kubernetes.io/cluster/${INFRA_ID},Value=owned \
  --query 'TargetGroups[0].TargetGroupArn' --output text)
echo "Internal API TG: ${INFRA_ID}-aint"

INT_SVC_TG_ARN=$(aws elbv2 create-target-group \
  --region "$REGION" \
  --name "${INFRA_ID}-sint" \
  --protocol TCP --port 22623 \
  --target-type ip \
  --vpc-id "$VPC_ID" \
  --health-check-protocol HTTPS \
  --health-check-port 22623 \
  --health-check-path "/healthz" \
  --health-check-interval-seconds 10 \
  --healthy-threshold-count 2 \
  --unhealthy-threshold-count 2 \
  --tags Key=kubernetes.io/cluster/${INFRA_ID},Value=owned \
  --query 'TargetGroups[0].TargetGroupArn' --output text)
echo "Internal Service TG: ${INFRA_ID}-sint"

# Listeners
aws elbv2 create-listener --region "$REGION" \
  --load-balancer-arn "$EXT_NLB_ARN" \
  --protocol TCP --port 6443 \
  --default-actions Type=forward,TargetGroupArn="$EXT_API_TG_ARN" > /dev/null
echo "Listener: ExtNLB:6443 → ExternalApiTG"

aws elbv2 create-listener --region "$REGION" \
  --load-balancer-arn "$INT_NLB_ARN" \
  --protocol TCP --port 6443 \
  --default-actions Type=forward,TargetGroupArn="$INT_API_TG_ARN" > /dev/null
echo "Listener: IntNLB:6443 → InternalApiTG"

aws elbv2 create-listener --region "$REGION" \
  --load-balancer-arn "$INT_NLB_ARN" \
  --protocol TCP --port 22623 \
  --default-actions Type=forward,TargetGroupArn="$INT_SVC_TG_ARN" > /dev/null
echo "Listener: IntNLB:22623 → InternalServiceTG"

# ---- Ingress TGs (HTTP/HTTPS) for compact topology ----
INGRESS_HTTP_TG_ARN=""
INGRESS_HTTPS_TG_ARN=""
if [ "$MASTER_REPLICAS" -gt 1 ]; then
  echo ""
  echo "--- Creating Ingress Target Groups (compact topology) ---"
  INGRESS_HTTPS_TG_ARN=$(aws elbv2 create-target-group \
    --region "$REGION" \
    --name "${INFRA_ID}-ihttps" \
    --protocol TCP --port 443 \
    --target-type ip \
    --vpc-id "$VPC_ID" \
    --health-check-protocol TCP \
    --health-check-port 443 \
    --health-check-interval-seconds 10 \
    --healthy-threshold-count 2 \
    --unhealthy-threshold-count 2 \
    --tags Key=kubernetes.io/cluster/${INFRA_ID},Value=owned \
    --query 'TargetGroups[0].TargetGroupArn' --output text)
  echo "Ingress HTTPS TG: ${INFRA_ID}-ihttps"

  INGRESS_HTTP_TG_ARN=$(aws elbv2 create-target-group \
    --region "$REGION" \
    --name "${INFRA_ID}-ihttp" \
    --protocol TCP --port 80 \
    --target-type ip \
    --vpc-id "$VPC_ID" \
    --health-check-protocol TCP \
    --health-check-port 80 \
    --health-check-interval-seconds 10 \
    --healthy-threshold-count 2 \
    --unhealthy-threshold-count 2 \
    --tags Key=kubernetes.io/cluster/${INFRA_ID},Value=owned \
    --query 'TargetGroups[0].TargetGroupArn' --output text)
  echo "Ingress HTTP TG: ${INFRA_ID}-ihttp"

  aws elbv2 create-listener --region "$REGION" \
    --load-balancer-arn "$EXT_NLB_ARN" \
    --protocol TCP --port 443 \
    --default-actions Type=forward,TargetGroupArn="$INGRESS_HTTPS_TG_ARN" > /dev/null
  echo "Listener: ExtNLB:443 → IngressHTTPS"

  aws elbv2 create-listener --region "$REGION" \
    --load-balancer-arn "$EXT_NLB_ARN" \
    --protocol TCP --port 80 \
    --default-actions Type=forward,TargetGroupArn="$INGRESS_HTTP_TG_ARN" > /dev/null
  echo "Listener: ExtNLB:80 → IngressHTTP"
fi

# ---- DNS: ALIAS records pointing to NLBs ----
echo ""
echo "--- Creating DNS ALIAS records ---"

# Get NLB DNS names and hosted zone IDs for ALIAS records
EXT_NLB_DNS=$(aws elbv2 describe-load-balancers --region "$REGION" \
  --load-balancer-arns "$EXT_NLB_ARN" \
  --query 'LoadBalancers[0].DNSName' --output text)
EXT_NLB_ZONE=$(aws elbv2 describe-load-balancers --region "$REGION" \
  --load-balancer-arns "$EXT_NLB_ARN" \
  --query 'LoadBalancers[0].CanonicalHostedZoneId' --output text)

INT_NLB_DNS=$(aws elbv2 describe-load-balancers --region "$REGION" \
  --load-balancer-arns "$INT_NLB_ARN" \
  --query 'LoadBalancers[0].DNSName' --output text)
INT_NLB_ZONE=$(aws elbv2 describe-load-balancers --region "$REGION" \
  --load-balancer-arns "$INT_NLB_ARN" \
  --query 'LoadBalancers[0].CanonicalHostedZoneId' --output text)

# Public zone: api → ExtNLB
aws route53 change-resource-record-sets --hosted-zone-id "$HOSTED_ZONE_ID" \
  --change-batch "{\"Changes\":[{\"Action\":\"UPSERT\",\"ResourceRecordSet\":{\"Name\":\"api.${CLUSTER_NAME}.${BASE_DOMAIN}\",\"Type\":\"A\",\"AliasTarget\":{\"HostedZoneId\":\"$EXT_NLB_ZONE\",\"DNSName\":\"$EXT_NLB_DNS\",\"EvaluateTargetHealth\":false}}}]}" > /dev/null
echo "  Public:  api    → ExtNLB ($EXT_NLB_DNS)"

# Private zone: api → IntNLB, api-int → IntNLB
aws route53 change-resource-record-sets --hosted-zone-id "$PRIVATE_ZONE_ID" \
  --change-batch "{\"Changes\":[{\"Action\":\"UPSERT\",\"ResourceRecordSet\":{\"Name\":\"api.${CLUSTER_NAME}.${BASE_DOMAIN}\",\"Type\":\"A\",\"AliasTarget\":{\"HostedZoneId\":\"$INT_NLB_ZONE\",\"DNSName\":\"$INT_NLB_DNS\",\"EvaluateTargetHealth\":false}}},{\"Action\":\"UPSERT\",\"ResourceRecordSet\":{\"Name\":\"api-int.${CLUSTER_NAME}.${BASE_DOMAIN}\",\"Type\":\"A\",\"AliasTarget\":{\"HostedZoneId\":\"$INT_NLB_ZONE\",\"DNSName\":\"$INT_NLB_DNS\",\"EvaluateTargetHealth\":false}}}]}" > /dev/null
echo "  Private: api    → IntNLB ($INT_NLB_DNS)"
echo "  Private: api-int→ IntNLB ($INT_NLB_DNS)"

# ---- Create EFS (compact topology only) ----
EFS_FS_ID=""
EFS_SG_ID=""
if [ "$ENABLE_EFS" = "true" ]; then
  echo ""
  echo "--- Creating EFS Filesystem ---"
  EFS_SG_ID=$(aws ec2 create-security-group \
    --region "$REGION" \
    --group-name "${INFRA_ID}-efs-sg" \
    --description "EFS mount target SG" \
    --vpc-id "$VPC_ID" \
    --tag-specifications "ResourceType=security-group,Tags=[{Key=Name,Value=${INFRA_ID}-efs-sg},{Key=kubernetes.io/cluster/${INFRA_ID},Value=owned}]" \
    --query 'GroupId' --output text)
  aws ec2 authorize-security-group-ingress --region "$REGION" --group-id "$EFS_SG_ID" \
    --source-group "$SG_ID" --protocol tcp --port 2049 > /dev/null
  echo "  EFS SG: $EFS_SG_ID (NFS 2049 from cluster SG)"

  EFS_FS_ID=$(aws efs create-file-system \
    --region "$REGION" \
    --performance-mode generalPurpose \
    --throughput-mode elastic \
    --encrypted \
    --tags Key=Name,Value=${INFRA_ID}-efs Key=kubernetes.io/cluster/${INFRA_ID},Value=owned \
    --query 'FileSystemId' --output text)
  echo "  EFS FileSystem: $EFS_FS_ID"

  echo "  Waiting for EFS to become available..."
  while true; do
    STATE=$(aws efs describe-file-systems --region "$REGION" --file-system-id "$EFS_FS_ID" \
      --query 'FileSystems[0].LifeCycleState' --output text)
    [ "$STATE" = "available" ] && break
    sleep 5
  done

  echo "  Creating mount targets in each AZ..."
  for AZ in "${AZ_ARRAY[@]}"; do
    SID=$(echo "$SUBNET_MAP" | tr ',' '\n' | grep "^${AZ}=" | cut -d= -f2)
    aws efs create-mount-target \
      --region "$REGION" \
      --file-system-id "$EFS_FS_ID" \
      --subnet-id "$SID" \
      --security-groups "$EFS_SG_ID" > /dev/null 2>&1 || true
    echo "    ✅ Mount target: $AZ ($SID)"
  done
  echo "  ✅ EFS ready: $EFS_FS_ID"
fi

# ---- Save all resource IDs ----
cat <<STATE_EOF >> "$(dirname "$0")/.upi-state.env"
INFRA_ID=$INFRA_ID
VPC_ID=$VPC_ID
IGW_ID=$IGW_ID
SUBNET_MAP=$SUBNET_MAP
RT_ID=$RT_ID
SG_ID=$SG_ID
IAM_ROLE_NAME=$IAM_ROLE_NAME
INSTANCE_PROFILE_NAME=$INSTANCE_PROFILE_NAME
HOSTED_ZONE_ID=$HOSTED_ZONE_ID
PRIVATE_ZONE_ID=$PRIVATE_ZONE_ID
S3_BUCKET=$S3_BUCKET
EXT_NLB_ARN=$EXT_NLB_ARN
INT_NLB_ARN=$INT_NLB_ARN
EXT_API_TG_ARN=$EXT_API_TG_ARN
INT_API_TG_ARN=$INT_API_TG_ARN
INT_SVC_TG_ARN=$INT_SVC_TG_ARN
INGRESS_HTTPS_TG_ARN=$INGRESS_HTTPS_TG_ARN
INGRESS_HTTP_TG_ARN=$INGRESS_HTTP_TG_ARN
EFS_FS_ID=$EFS_FS_ID
EFS_SG_ID=$EFS_SG_ID
STATE_EOF

echo ""
echo "================================================="
echo "✅ AWS Infrastructure Created"
echo "   Topology:         $CLUSTER_TOPOLOGY ($MASTER_REPLICAS master)"
echo "   VPC:              $VPC_ID"
echo "   Subnets:          $SUBNET_MAP"
echo "   Security Group:   $SG_ID"
echo "   IAM Role:         $IAM_ROLE_NAME"
echo "   S3 Bucket:        $S3_BUCKET"
echo "   Ext NLB:          ${INFRA_ID}-ext"
echo "   Int NLB:          ${INFRA_ID}-int"
[ -n "$EFS_FS_ID" ] && echo "   EFS:              $EFS_FS_ID"
echo "   Hosted Zone:      $HOSTED_ZONE_ID"
echo "   Private Zone:     $PRIVATE_ZONE_ID"
echo "   Infrastructure:   $INFRA_ID"
echo "================================================="
echo ""
echo "Next step: Run ./03-launch-spot-instance.sh"

