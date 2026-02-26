#!/usr/bin/env bash
set -e

source "$(dirname "$0")/config.sh"
source "$(dirname "$0")/.upi-state.env"

REGION="$CHEAPEST_REGION"

echo "============================================="
echo "Step 4: Wait for OpenShift Installation"
echo "  Topology: $CLUSTER_TOPOLOGY ($MASTER_REPLICAS master)"
echo "  Infrastructure ID: $INFRA_ID"
echo "  Bootstrap: $BOOTSTRAP_INSTANCE_ID"
echo "  Masters:   $MASTER_INSTANCE_IDS"
echo "============================================="

# ===========================================================
# Phase 0: DNS pre-check
# ===========================================================
echo ""
echo "--- Pre-check: Verifying DNS resolution ---"
MAX_DNS_WAIT=300
DNS_ELAPSED=0
while ! dig +short "api.${CLUSTER_NAME}.${BASE_DOMAIN}" | grep -q '[0-9]'; do
  if [ $DNS_ELAPSED -ge $MAX_DNS_WAIT ]; then
    echo "❌ DNS for api.${CLUSTER_NAME}.${BASE_DOMAIN} not resolving after ${MAX_DNS_WAIT}s"
    echo "   Check Route53 records and NLB status."
    exit 1
  fi
  echo "  DNS not ready, waiting 10s... (${DNS_ELAPSED}/${MAX_DNS_WAIT}s)"
  sleep 10
  DNS_ELAPSED=$((DNS_ELAPSED + 10))
done
echo "  ✅ api.${CLUSTER_NAME}.${BASE_DOMAIN} resolves to: $(dig +short api.${CLUSTER_NAME}.${BASE_DOMAIN} | head -1)"

# ===========================================================
# Phase 1: Wait for bootstrap to complete
# ===========================================================
echo ""
echo "--- Phase 1: Waiting for bootstrap to complete ---"
echo "  (This may take 15-25 minutes)"
echo ""

"$BIN_DIR/openshift-install" wait-for bootstrap-complete \
  --dir="$UPI_INSTALL_DIR" \
  --log-level=info 2>&1

echo ""
echo "✅ Bootstrap complete!"

# ===========================================================
# Phase 2: Deregister bootstrap from NLB target groups
# ===========================================================
echo ""
echo "--- Phase 2: Deregistering bootstrap from NLB target groups ---"

for TG_ARN in "$EXT_API_TG_ARN" "$INT_API_TG_ARN" "$INT_SVC_TG_ARN"; do
  aws elbv2 deregister-targets --region "$REGION" \
    --target-group-arn "$TG_ARN" \
    --targets Id=$BOOTSTRAP_PRIVATE_IP > /dev/null 2>&1 || true
done
echo "  ✅ Bootstrap deregistered from all target groups"

# ===========================================================
# Phase 3: Terminate bootstrap (no longer needed)
# ===========================================================
echo ""
echo "--- Phase 3: Removing bootstrap node ---"
echo "  Terminating: $BOOTSTRAP_INSTANCE_ID"
aws ec2 terminate-instances --region "$REGION" --instance-ids "$BOOTSTRAP_INSTANCE_ID" > /dev/null 2>&1 || true
echo "  ✅ Bootstrap terminated."

# ===========================================================
# Phase 4: Wait for cluster installation to complete
# ===========================================================
echo ""
echo "--- Phase 4: Waiting for cluster installation ---"
echo "  (This may take 15-30 minutes)"
echo ""

"$BIN_DIR/openshift-install" wait-for install-complete \
  --dir="$UPI_INSTALL_DIR" \
  --log-level=info 2>&1

echo ""
echo "================================================="
echo "✅ OpenShift UPI Installation Complete!"
echo ""
echo "KUBECONFIG: ${UPI_INSTALL_DIR}/auth/kubeconfig"
echo "Console:    https://console-openshift-console.apps.${CLUSTER_NAME}.${BASE_DOMAIN}"
echo ""
echo "To access the cluster:"
echo "  export KUBECONFIG=${UPI_INSTALL_DIR}/auth/kubeconfig"
echo "  ${BIN_DIR}/oc get nodes"
echo "  ${BIN_DIR}/oc get co"
echo "================================================="
