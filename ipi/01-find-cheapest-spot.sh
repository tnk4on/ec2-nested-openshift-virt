#!/usr/bin/env bash
set -e

source "$(dirname "$0")/config.sh"

echo "Querying AWS for the cheapest Spot instance price for $INSTANCE_TYPE..."

# List of regions that support m8i instances (expand as needed)
# Not checking all regions to save time, but the major ones
REGIONS=(
  "us-east-1"
  "us-west-2"
  "ap-northeast-1"
)

CHEAPEST_PRICE=999
CHEAPEST_AZ=""
CHEAPEST_REGION=""

for REGION in "${REGIONS[@]}"; do
  echo "Checking region: $REGION"
  # Get spot price history for the last hour
  RESULT=$(aws ec2 describe-spot-price-history \
    --instance-types "$INSTANCE_TYPE" \
    --product-descriptions "Linux/UNIX" \
    --start-time $(date -u +%Y-%m-%dT%H:%M:%SZ) \
    --query 'SpotPriceHistory[*].[AvailabilityZone,SpotPrice]' \
    --output text --region "$REGION" 2>/dev/null || true)
  
  if [ -z "$RESULT" ]; then
    continue
  fi

  while read -r AZ PRICE; do
    if [ -z "$AZ" ] || [ -z "$PRICE" ]; then
      continue
    fi
    # Compare prices using awk
    IS_CHEAPER=$(echo "$PRICE $CHEAPEST_PRICE" | awk '{if ($1 < $2) print 1; else print 0}')
    if [ "$IS_CHEAPER" -eq 1 ]; then
      CHEAPEST_PRICE=$PRICE
      CHEAPEST_AZ=$AZ
      CHEAPEST_REGION=$REGION
    fi
  done <<< "$RESULT"
done

if [ -z "$CHEAPEST_REGION" ]; then
  echo "Error: Could not find spot pricing for $INSTANCE_TYPE in the configured regions."
  exit 1
fi

echo ""
echo "================================================="
echo "✅ Cheapest Location Found:"
echo "Region: $CHEAPEST_REGION"
echo "AZ: $CHEAPEST_AZ"
echo "Price: \$${CHEAPEST_PRICE} / hr"
echo "================================================="

# Save the region for the next scripts
echo "$CHEAPEST_REGION" > "$(dirname "$0")/.cheapest_region"

# Generate the initial install-config.yaml
INSTALL_DIR="$(dirname "$0")/install-dir"
mkdir -p "$INSTALL_DIR"

cat <<EOF > "$INSTALL_DIR/install-config.yaml"
apiVersion: v1
baseDomain: $BASE_DOMAIN
compute:
- name: worker
  replicas: 0
controlPlane:
  name: master
  replicas: $MASTER_REPLICAS
  platform:
    aws:
      type: $INSTANCE_TYPE
      # Use gp3 instead of io1, with high IOPS for faster installation
      # Note: We will reduce the IOPS later using a post-install script
      rootVolume:
        iops: 6000
        size: 120
        type: gp3
metadata:
  name: $CLUSTER_NAME
networking:
  machineNetwork:
  - cidr: 10.0.0.0/16
  networkType: OVNKubernetes
platform:
  aws:
    region: $CHEAPEST_REGION
pullSecret: '$(cat "$PULL_SECRET_FILE")'
sshKey: '$SSH_PUB_KEY'
EOF

echo "Generated $INSTALL_DIR/install-config.yaml tailored for Spot and gp3."
echo "Next step: Run 02-install-openshift.sh"
