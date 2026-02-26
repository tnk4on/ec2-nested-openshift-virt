#!/usr/bin/env bash
set -e

# =============================================================================
# Enable SSH Access to OpenShift Nodes (IPI)
# =============================================================================
# This script automatically:
# 1. Detects your current public IP
# 2. Finds the cluster's Security Group(s)
# 3. Adds an SSH inbound rule (port 22) restricted to your IP
# 4. Shows the SSH command to connect
#
# Usage: ./enable-ssh.sh
# =============================================================================

source "$(dirname "$0")/config.sh"

INSTALL_DIR="${IPI_INSTALL_DIR}"
REGION=$(cat "${SCRIPT_DIR}/.cheapest_region" 2>/dev/null || true)

if [ -z "$REGION" ]; then
  echo "Error: Could not determine region. Is the cluster installed?"
  exit 1
fi

echo "============================================="
echo "Enable SSH Access to OpenShift Node"
echo "  Region: $REGION"
echo "============================================="

# ---- Get current public IP ----
echo ""
echo "Detecting your public IP..."
MY_IP=$(curl -s --connect-timeout 5 https://checkip.amazonaws.com || \
        curl -s --connect-timeout 5 https://ifconfig.me || \
        curl -s --connect-timeout 5 https://api.ipify.org)

if [ -z "$MY_IP" ]; then
  echo "Error: Could not detect your public IP."
  exit 1
fi
echo "Your public IP: $MY_IP"

# ---- Find the cluster's EC2 instance and security groups ----
echo ""
echo "Finding cluster resources..."

if [ ! -f "$INSTALL_DIR/metadata.json" ]; then
  echo "Error: $INSTALL_DIR/metadata.json not found."
  echo "Has the cluster been installed?"
  exit 1
fi
CLUSTER_ID=$(jq -r '.infraID // .cluster_id' "$INSTALL_DIR/metadata.json")
TAG_KEY="kubernetes.io/cluster/${CLUSTER_ID}"

echo "Cluster ID: $CLUSTER_ID"

# Find master instance(s)
INSTANCE_INFO=$(aws ec2 describe-instances \
  --region "$REGION" \
  --filters "Name=tag-key,Values=${TAG_KEY}" \
            "Name=instance-state-name,Values=running" \
  --query 'Reservations[].Instances[].[InstanceId,PublicIpAddress,PrivateIpAddress,SecurityGroups[].GroupId]' \
  --output json)

if [ "$INSTANCE_INFO" = "[]" ] || [ -z "$INSTANCE_INFO" ]; then
  echo "Error: No running instances found for cluster $CLUSTER_ID"
  exit 1
fi

# Extract unique security group IDs
SG_IDS=$(echo "$INSTANCE_INFO" | jq -r '.[][3][]' 2>/dev/null | sort -u)

if [ -z "$SG_IDS" ]; then
  echo "Error: Could not find security groups."
  exit 1
fi

echo "Security Groups found:"
echo "$SG_IDS" | while read sg; do echo "  $sg"; done

# ---- Add SSH rule to each security group ----
echo ""
echo "Adding SSH inbound rule (port 22) from $MY_IP/32..."

RULE_ADDED=false
for SG_ID in $SG_IDS; do
  # Check if rule already exists
  EXISTING=$(aws ec2 describe-security-group-rules \
    --region "$REGION" \
    --filters "Name=group-id,Values=${SG_ID}" \
    --query "SecurityGroupRules[?FromPort==\`22\` && ToPort==\`22\` && CidrIpv4=='${MY_IP}/32']" \
    --output text 2>/dev/null || true)

  if [ -n "$EXISTING" ] && [ "$EXISTING" != "None" ]; then
    echo "  $SG_ID: SSH rule already exists for $MY_IP/32 ✓"
    RULE_ADDED=true
    continue
  fi

  aws ec2 authorize-security-group-ingress \
    --region "$REGION" \
    --group-id "$SG_ID" \
    --protocol tcp \
    --port 22 \
    --cidr "${MY_IP}/32" \
    --tag-specifications "ResourceType=security-group-rule,Tags=[{Key=Name,Value=ssh-from-admin},{Key=auto-added,Value=true}]" \
    > /dev/null 2>&1 && {
      echo "  $SG_ID: ✅ SSH rule added for $MY_IP/32"
      RULE_ADDED=true
    } || {
      echo "  $SG_ID: ⚠️  Could not add rule (may already exist or insufficient permissions)"
    }
done

# ---- Display connection info ----
echo ""
echo "================================================="
echo "✅ SSH Access Configured"
echo ""

echo "$INSTANCE_INFO" | jq -r '
  .[] |
  "  Instance:   \(.[0])\n  Public IP:   \(.[1] // "N/A")\n  Private IP:  \(.[2] // "N/A")\n"
' 2>/dev/null

echo "SSH Command (RHCOS uses 'core' user):"
FIRST_PUBLIC_IP=$(echo "$INSTANCE_INFO" | jq -r '.[0][1] // empty' 2>/dev/null)
if [ -n "$FIRST_PUBLIC_IP" ] && [ "$FIRST_PUBLIC_IP" != "null" ]; then
  echo "  ssh -i ${SSH_KEY_FILE} core@${FIRST_PUBLIC_IP}"
else
  FIRST_PRIVATE_IP=$(echo "$INSTANCE_INFO" | jq -r '.[0][2] // empty' 2>/dev/null)
  echo "  ssh -i ${SSH_KEY_FILE} core@${FIRST_PRIVATE_IP}"
  echo ""
  echo "  ⚠️  No public IP found. You may need a bastion host or VPN."
fi
echo ""
echo "Note: Your IP ($MY_IP) has been allowed."
echo "      If your IP changes, re-run this script."
echo "================================================="
