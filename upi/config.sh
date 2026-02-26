#!/usr/bin/env bash
set -e

# =============================================================================
# UPI OpenShift Configuration
# =============================================================================
# Supports two cluster topologies:
#   sno     - Single Node OpenShift (1 master, no workers)
#   compact - 3-Node Compact Cluster (3 masters, no workers, masters=workers)

# ---- Cluster Topology ----
export CLUSTER_TOPOLOGY="${CLUSTER_TOPOLOGY:-sno}"   # "sno" or "compact"

case "$CLUSTER_TOPOLOGY" in
  sno)
    export MASTER_REPLICAS=1
    export CLUSTER_NAME="${CLUSTER_NAME:-sno}"
    ;;
  compact)
    export MASTER_REPLICAS=3
    export CLUSTER_NAME="${CLUSTER_NAME:-ocp}"
    ;;
  *)
    echo "❌ Invalid CLUSTER_TOPOLOGY: $CLUSTER_TOPOLOGY (must be 'sno' or 'compact')"
    exit 1
    ;;
esac

# ---- Storage Options ----
# EFS: AWS Elastic File System (NFS, RWX, fast clone, low cost)
#   Best for: large-scale VM provisioning, cost-sensitive workloads
export ENABLE_EFS="${ENABLE_EFS:-false}"

# Rook-Ceph: Software-defined block storage (RBD, Block+RWX, CSI COW clone)
#   Best for: fastest cloning (6s), live migration, block I/O
#   Creates a dedicated EBS volume for Ceph OSD
export ENABLE_CEPH="${ENABLE_CEPH:-false}"
# Ceph OSD size per node (GB). Topology-dependent:
#   Boot source catalog: 6 images × 30Gi PVC = 180Gi
#   Ceph RBD thin provisioning — actual usage ~6GB/image (~36GB total)
#   SNO  (replica=1): 1 OSD holds all PVCs → 250GB
#   Compact (replica=3): thin-provisioned, actual ~37GB/OSD → 100GB/node
if [ -z "$CEPH_OSD_SIZE" ]; then
  case "$CLUSTER_TOPOLOGY" in
    sno)     export CEPH_OSD_SIZE=250 ;;
    compact) export CEPH_OSD_SIZE=100 ;;
  esac
fi
export CEPH_OSD_SIZE

# Default StorageClass: ebs | efs | ceph
#   Controls which StorageClass is marked as the cluster default
export DEFAULT_STORAGE="${DEFAULT_STORAGE:-ebs}"

# ---- Common Settings ----
export BASE_DOMAIN="${BASE_DOMAIN:-example.com}"
export INSTANCE_TYPE="${INSTANCE_TYPE:-m8i.2xlarge}"
export OCP_VERSION="${OCP_VERSION:-stable}"

# UPI-specific settings
export STACK_NAME_PREFIX="openshift-${CLUSTER_NAME}"
export ROOT_VOLUME_SIZE=120
export BOOTSTRAP_INSTANCE_TYPE="m5.xlarge"
export ROOT_VOLUME_TYPE="gp3"
# High IOPS during installation
export ROOT_VOLUME_IOPS=6000
export ROOT_VOLUME_THROUGHPUT=1000
# Reduced IOPS after installation
export ROOT_VOLUME_IOPS_POST=3000
export ROOT_VOLUME_THROUGHPUT_POST=125

# Directories
SCRIPT_DIR="$(cd "$(dirname "$0")"; pwd)"
export SCRIPT_DIR
export ROOT_DIR="$(dirname "$SCRIPT_DIR")"
# Use local bin/ if it exists, otherwise find tools from PATH
if [ -d "${ROOT_DIR}/bin" ]; then
  export BIN_DIR="${ROOT_DIR}/bin"
else
  export BIN_DIR="$(dirname "$(command -v oc 2>/dev/null || echo /usr/local/bin/oc)")"
fi
export PULL_SECRET_FILE="${ROOT_DIR}/pull-secret.txt"
export UPI_INSTALL_DIR="${SCRIPT_DIR}/install-dir"

# Use existing SSH key if available, otherwise generate ed25519
SSH_KEY_FILE=""
for key in "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_rsa" "$HOME/.ssh/id_ecdsa"; do
    if [ -f "$key" ]; then
        SSH_KEY_FILE="$key"
        break
    fi
done
if [ -z "$SSH_KEY_FILE" ]; then
    SSH_KEY_FILE="$HOME/.ssh/id_ed25519"
    echo "No SSH key found, generating ed25519 key at $SSH_KEY_FILE..."
    ssh-keygen -t ed25519 -f "$SSH_KEY_FILE" -N ""
fi
export SSH_KEY_FILE
export SSH_PUB_KEY=$(cat "${SSH_KEY_FILE}.pub")

echo "--- UPI Configuration ---"
echo "Topology:      $CLUSTER_TOPOLOGY (${MASTER_REPLICAS} master)"
echo "Cluster Name:  $CLUSTER_NAME"
echo "Base Domain:   $BASE_DOMAIN"
echo "Instance Type: $INSTANCE_TYPE"
echo "Storage:       default=$DEFAULT_STORAGE  EFS=$ENABLE_EFS  Ceph=$ENABLE_CEPH"
[ "$ENABLE_CEPH" = "true" ] && echo "Ceph OSD:      ${CEPH_OSD_SIZE}GB gp3"
echo "Stack Prefix:  $STACK_NAME_PREFIX"
echo "SSH Key File:  $SSH_KEY_FILE"
echo "-------------------------"
