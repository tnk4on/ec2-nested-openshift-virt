#!/usr/bin/env bash
set -e

source "$(dirname "$0")/config.sh"

export KUBECONFIG="$(dirname "$0")/install-dir/auth/kubeconfig"
REGION=$(cat "$(dirname "$0")/.cheapest_region")

if [ ! -f "$KUBECONFIG" ]; then
    echo "Error: KUBECONFIG not found at $KUBECONFIG. Was the installation successful?"
    exit 1
fi

echo "Finding the EC2 Instance ID for the control plane node..."

# IPI names the node in the format <cluster-name>-<random>-master-0
# We can find it via AWS tags
INFRA_ID=$(jq -r '.infraID' "$(dirname "$0")/install-dir/metadata.json")
INSTANCE_ID=$(aws ec2 describe-instances \
    --region "$REGION" \
    --filters "Name=tag:kubernetes.io/cluster/${INFRA_ID},Values=owned" "Name=tag:Name,Values=*-master-*" "Name=instance-state-name,Values=running" \
    --query 'Reservations[0].Instances[0].InstanceId' \
    --output text)

if [ "$INSTANCE_ID" == "None" ] || [ -z "$INSTANCE_ID" ]; then
    echo "Error: Could not find the control plane EC2 instance."
    exit 1
fi

echo "Found Instance ID: $INSTANCE_ID"
echo "Stopping instance to modify CPU options..."
aws ec2 stop-instances --region "$REGION" --instance-ids "$INSTANCE_ID" >/dev/null

echo "Waiting for instance to stop..."
aws ec2 wait instance-stopped --region "$REGION" --instance-ids "$INSTANCE_ID"

echo "Enabling NestedVirtualization..."
aws ec2 modify-instance-cpu-options \
    --region "$REGION" \
    --instance-id "$INSTANCE_ID" \
    --core-count 4 \
    --threads-per-core 2 \
    --nested-virtualization enabled

echo "Starting instance..."
aws ec2 start-instances --region "$REGION" --instance-ids "$INSTANCE_ID" >/dev/null

echo "Waiting for instance to be running..."
aws ec2 wait instance-running --region "$REGION" --instance-ids "$INSTANCE_ID"

echo "Instance started. Waiting for the OpenShift node to become Ready again..."
"$(dirname "$0")/bin/oc" wait --for=condition=Ready node --all --timeout=600s

echo "================================================="
echo "✅ NestedVirtualization is now ENABLED."
echo "You can now install OpenShift Virtualization Operator."
echo "================================================="
