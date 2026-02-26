#!/usr/bin/env bash
# =============================================================================
# Prerequisites Check
# Run this before starting the installation to verify all requirements are met.
# =============================================================================

set -e
source "$(dirname "$0")/config.sh"

ERRORS=0
WARNINGS=0

pass()    { echo "  ✅ $1"; }
fail()    { echo "  ❌ $1"; ERRORS=$((ERRORS+1)); }
warn()    { echo "  ⚠️  $1"; WARNINGS=$((WARNINGS+1)); }
info()    { echo "     $1"; }

echo "============================================="
echo "Prerequisites Check"
echo "============================================="

# ---- CLI Tools ----
echo ""
echo "--- Required CLI Tools ---"

# AWS CLI
if command -v aws &>/dev/null; then
  AWS_VER=$(aws --version 2>&1 | head -1)
  if echo "$AWS_VER" | grep -q "aws-cli/2"; then
    pass "AWS CLI v2: $AWS_VER"
  else
    fail "AWS CLI v1 detected: $AWS_VER"
    info "Install v2: https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html"
  fi
else
  fail "AWS CLI not found"
  info "Install: https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html"
  info "  macOS:  brew install awscli"
  info "  Linux:  curl 'https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip' -o awscliv2.zip && unzip awscliv2.zip && sudo ./aws/install"
fi

# openshift-install
if command -v openshift-install &>/dev/null || [ -f "$BIN_DIR/openshift-install" ]; then
  OI_VER=$("$BIN_DIR/openshift-install" version 2>/dev/null | head -1 || openshift-install version 2>/dev/null | head -1)
  pass "openshift-install: $OI_VER"
else
  fail "openshift-install not found"
  info "Download: https://console.redhat.com/openshift/install"
  info "  or: https://mirror.openshift.com/pub/openshift-v4/clients/ocp/stable/"
fi

# oc
if command -v oc &>/dev/null || [ -f "$BIN_DIR/oc" ]; then
  OC_VER=$("$BIN_DIR/oc" version --client 2>/dev/null | head -1 || oc version --client 2>/dev/null | head -1)
  pass "oc: $OC_VER"
else
  fail "oc (OpenShift CLI) not found"
  info "Download: https://console.redhat.com/openshift/install"
  info "  or: https://mirror.openshift.com/pub/openshift-v4/clients/ocp/stable/"
fi

# kubectl
if command -v kubectl &>/dev/null || [ -f "$BIN_DIR/kubectl" ]; then
  pass "kubectl: $(kubectl version --client -o json 2>/dev/null | jq -r '.clientVersion.gitVersion' 2>/dev/null || echo 'installed')"
else
  warn "kubectl not found (oc can substitute, but some scripts may expect kubectl)"
  info "Install: https://kubernetes.io/docs/tasks/tools/"
fi

# jq
if command -v jq &>/dev/null; then
  pass "jq: $(jq --version 2>/dev/null)"
else
  fail "jq not found"
  info "Install:"
  info "  macOS:  brew install jq"
  info "  RHEL:   sudo dnf install jq"
  info "  Ubuntu: sudo apt-get install jq"
fi

# curl
if command -v curl &>/dev/null; then
  pass "curl: installed"
else
  fail "curl not found"
  info "Install:"
  info "  RHEL:   sudo dnf install curl"
  info "  Ubuntu: sudo apt-get install curl"
fi

# python3 (used by schedule-cleanup.sh)
if command -v python3 &>/dev/null; then
  pass "python3: $(python3 --version 2>&1)"
else
  warn "python3 not found (required by schedule-cleanup.sh)"
  info "Install:"
  info "  macOS:  brew install python3"
  info "  RHEL:   sudo dnf install python3"
fi

# bc (used by reduce-iops scripts)
if command -v bc &>/dev/null; then
  pass "bc: installed"
else
  warn "bc not found (used for cost calculations in reduce-iops)"
  info "Install:"
  info "  macOS:  (pre-installed)"
  info "  RHEL:   sudo dnf install bc"
fi

# ---- AWS Authentication ----
echo ""
echo "--- AWS Authentication ---"

if aws sts get-caller-identity &>/dev/null; then
  ACCOUNT_ID=$(aws sts get-caller-identity --query 'Account' --output text)
  USER_ARN=$(aws sts get-caller-identity --query 'Arn' --output text)
  pass "Authenticated: $USER_ARN (Account: $ACCOUNT_ID)"
else
  fail "AWS credentials not configured or expired"
  info "Run: aws configure"
  info "  or: export AWS_ACCESS_KEY_ID=... && export AWS_SECRET_ACCESS_KEY=..."
fi

# ---- Route 53 Hosted Zone ----
echo ""
echo "--- Route 53 ---"

ZONE_ID=$(aws route53 list-hosted-zones-by-name \
  --dns-name "$BASE_DOMAIN" \
  --query "HostedZones[?Name=='${BASE_DOMAIN}.'].Id" \
  --output text 2>/dev/null | head -1)

if [ -n "$ZONE_ID" ] && [ "$ZONE_ID" != "None" ]; then
  pass "Hosted Zone for '$BASE_DOMAIN': $ZONE_ID"
else
  fail "No Route 53 Hosted Zone found for '$BASE_DOMAIN'"
  info "Create one:"
  info "  aws route53 create-hosted-zone --name $BASE_DOMAIN --caller-reference \$(date +%s)"
  info "Then update your domain's NS records to point to Route 53."
fi

# ---- Pull Secret ----
echo ""
echo "--- Pull Secret ---"

if [ -f "$PULL_SECRET_FILE" ]; then
  # Validate JSON
  if jq empty "$PULL_SECRET_FILE" 2>/dev/null; then
    pass "Pull secret: $PULL_SECRET_FILE (valid JSON)"
  else
    fail "Pull secret exists but is not valid JSON: $PULL_SECRET_FILE"
  fi
else
  fail "Pull secret not found: $PULL_SECRET_FILE"
  info "Download from: https://console.redhat.com/openshift/install/pull-secret"
  info "Save as: $PULL_SECRET_FILE"
fi

# ---- SSH Key ----
echo ""
echo "--- SSH Key ---"

if [ -n "$SSH_KEY_FILE" ] && [ -f "$SSH_KEY_FILE" ]; then
  pass "SSH key: $SSH_KEY_FILE"
else
  warn "No SSH key found (will be auto-generated during installation)"
fi

# ---- Summary ----
echo ""
echo "============================================="
if [ $ERRORS -eq 0 ] && [ $WARNINGS -eq 0 ]; then
  echo "✅ All prerequisites met! Ready to install."
elif [ $ERRORS -eq 0 ]; then
  echo "⚠️  $WARNINGS warning(s) found. Installation should still work."
else
  echo "❌ $ERRORS error(s) found. Please fix before proceeding."
fi
echo "============================================="

exit $ERRORS
