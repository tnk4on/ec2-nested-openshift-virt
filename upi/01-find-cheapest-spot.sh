#!/usr/bin/env bash
set -e

source "$(dirname "$0")/config.sh"

echo "============================================="
echo "Step 1: Find cheapest Spot AZ & RHCOS AMI"
echo "============================================="

REGIONS=(
  "ap-northeast-1"
)

# Collect ALL AZ prices across regions
ALL_PRICES=""
for REGION in "${REGIONS[@]}"; do
  echo "Checking region: $REGION"
  RESULT=$(aws ec2 describe-spot-price-history \
    --instance-types "$INSTANCE_TYPE" \
    --product-descriptions "Linux/UNIX" \
    --start-time $(date -u +%Y-%m-%dT%H:%M:%SZ) \
    --query 'SpotPriceHistory[*].[AvailabilityZone,SpotPrice]' \
    --output text --region "$REGION" 2>/dev/null || true)

  if [ -n "$RESULT" ]; then
    # Prefix each line with region
    while read -r AZ PRICE; do
      [ -z "$AZ" ] || [ -z "$PRICE" ] && continue
      ALL_PRICES+="${PRICE} ${AZ} ${REGION}"$'\n'
    done <<< "$RESULT"
  fi
done

if [ -z "$ALL_PRICES" ]; then
  echo "Error: Could not find spot pricing for $INSTANCE_TYPE in any region."
  exit 1
fi

# Sort by price (ascending), filter empty lines
SORTED=$(echo "$ALL_PRICES" | grep -v '^\s*$' | sort -n)

# Extract cheapest
CHEAPEST_PRICE=$(echo "$SORTED" | head -1 | awk '{print $1}')
CHEAPEST_AZ=$(echo "$SORTED" | head -1 | awk '{print $2}')
CHEAPEST_REGION=$(echo "$SORTED" | head -1 | awk '{print $3}')

echo ""
echo "================================================="
echo "✅ Spot Pricing (ranked by price):"
echo "$SORTED" | awk '{printf "   %s %-14s $%s/hr\n", ($3 == prev ? "  " : ""), $2, $1; prev=$3}'
echo ""
echo "   Cheapest: $CHEAPEST_AZ ($CHEAPEST_REGION) @ \$${CHEAPEST_PRICE}/hr"
echo "================================================="

# Determine RHCOS AMI for the cheapest region
echo ""
echo "Looking up RHCOS AMI for $CHEAPEST_REGION..."
RHCOS_AMI=$("$BIN_DIR/openshift-install" coreos print-stream-json 2>/dev/null | \
  jq -r ".architectures.x86_64.images.aws.regions.\"${CHEAPEST_REGION}\".image" 2>/dev/null || true)

if [ -z "$RHCOS_AMI" ] || [ "$RHCOS_AMI" == "null" ]; then
  echo "Warning: Could not auto-detect RHCOS AMI."
  RHCOS_AMI="MANUAL_ENTRY_REQUIRED"
fi
echo "RHCOS AMI: $RHCOS_AMI"

# Build ranked AZ list for the cheapest region (for multi-AZ retry in Step 3)
RANKED_AZS=$(echo "$SORTED" | awk -v region="$CHEAPEST_REGION" '$3 == region {print $2}' | tr '\n' ',' | sed 's/,$//')
echo "Ranked AZs in $CHEAPEST_REGION: $RANKED_AZS"

# Save state
cat <<EOF > "$(dirname "$0")/.upi-state.env"
CHEAPEST_REGION=$CHEAPEST_REGION
CHEAPEST_AZ=$CHEAPEST_AZ
CHEAPEST_PRICE=$CHEAPEST_PRICE
RANKED_AZS=$RANKED_AZS
RHCOS_AMI=$RHCOS_AMI
EOF

echo ""
echo "State saved to .upi-state.env"
echo "Next step: Run ./02-create-infra.sh"
