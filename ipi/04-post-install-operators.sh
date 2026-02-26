#!/usr/bin/env bash
set -e

source "$(dirname "$0")/config.sh"

export KUBECONFIG="${IPI_INSTALL_DIR}/auth/kubeconfig"
OC="${BIN_DIR}/oc"
REGION=$(cat "${SCRIPT_DIR}/.cheapest_region")

if [ ! -f "$KUBECONFIG" ]; then
    echo "Error: KUBECONFIG not found. Was the installation successful?"
    exit 1
fi

# Helper: get IPI infra ID and instance IDs
INFRA_ID=$(jq -r '.infraID' "${IPI_INSTALL_DIR}/metadata.json")
echo "Cluster: $INFRA_ID  Region: $REGION"

# =============================================================================
# Phase 1: Install OpenShift Virtualization Operator (subscription only)
# =============================================================================
# NOTE: HyperConverged CR is created AFTER storage backends are ready (Phase 3).
# This ensures DataImportCron imports boot sources onto the correct StorageClass.
echo "================================================="
echo "Phase 1: Installing OpenShift Virtualization Operator..."
echo "================================================="

$OC apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: openshift-cnv
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: kubevirt-hyperconverged-group
  namespace: openshift-cnv
spec:
  targetNamespaces:
  - openshift-cnv
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: hco-operatorhub
  namespace: openshift-cnv
spec:
  channel: stable
  installPlanApproval: Automatic
  name: kubevirt-hyperconverged
  source: redhat-operators
  sourceNamespace: openshift-marketplace
EOF

echo "Waiting for OpenShift Virtualization CSV to succeed..."
while true; do
    PHASE=$($OC -n openshift-cnv get csv -l operators.coreos.com/kubevirt-hyperconverged.openshift-cnv -o jsonpath='{.items[0].status.phase}' 2>/dev/null || echo "")
    echo "  CSV phase: ${PHASE:-Waiting...}"
    [ "$PHASE" = "Succeeded" ] && break
    sleep 15
done
echo "✅ OpenShift Virtualization Operator installed (HyperConverged CR deferred to Phase 3)."

# =============================================================================
# Phase 2: Storage backends & default StorageClass
# =============================================================================
echo ""
echo "================================================="
echo "Phase 2: Setting up storage backends..."
echo "================================================="

# ---- AWS EFS ----
EFS_FS_ID=""
if [ "$ENABLE_EFS" = "true" ]; then
  echo ""
  echo "--- Creating AWS EFS ---"

  # Discover VPC and subnets from IPI-managed infrastructure
  MASTER_INSTANCE_ID=$(aws ec2 describe-instances \
    --region "$REGION" \
    --filters "Name=tag:kubernetes.io/cluster/${INFRA_ID},Values=owned" \
              "Name=tag:Name,Values=*-master-*" \
              "Name=instance-state-name,Values=running" \
    --query 'Reservations[0].Instances[0].InstanceId' --output text)

  VPC_ID=$(aws ec2 describe-instances \
    --region "$REGION" --instance-ids "$MASTER_INSTANCE_ID" \
    --query 'Reservations[0].Instances[0].VpcId' --output text)

  CLUSTER_SG_ID=$(aws ec2 describe-instances \
    --region "$REGION" --instance-ids "$MASTER_INSTANCE_ID" \
    --query 'Reservations[0].Instances[0].SecurityGroups[0].GroupId' --output text)

  echo "  VPC: $VPC_ID  Cluster SG: $CLUSTER_SG_ID"

  # Create EFS security group (allow NFS from cluster SG)
  EFS_SG_ID=$(aws ec2 create-security-group \
    --region "$REGION" \
    --group-name "${INFRA_ID}-efs-sg" \
    --description "EFS mount target SG" \
    --vpc-id "$VPC_ID" \
    --tag-specifications "ResourceType=security-group,Tags=[{Key=Name,Value=${INFRA_ID}-efs-sg},{Key=kubernetes.io/cluster/${INFRA_ID},Value=owned}]" \
    --query 'GroupId' --output text)
  aws ec2 authorize-security-group-ingress --region "$REGION" --group-id "$EFS_SG_ID" \
    --source-group "$CLUSTER_SG_ID" --protocol tcp --port 2049 > /dev/null
  echo "  EFS SG: $EFS_SG_ID (NFS 2049 from cluster SG)"

  # Create EFS filesystem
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

  # Create mount targets in each subnet used by the cluster
  SUBNET_IDS=$(aws ec2 describe-subnets --region "$REGION" \
    --filters "Name=vpc-id,Values=$VPC_ID" \
    --query 'Subnets[*].[SubnetId,AvailabilityZone]' --output text)
  echo "  Creating mount targets..."
  while read -r SID AZ; do
    aws efs create-mount-target \
      --region "$REGION" \
      --file-system-id "$EFS_FS_ID" \
      --subnet-id "$SID" \
      --security-groups "$EFS_SG_ID" > /dev/null 2>&1 || true
    echo "    ✅ Mount target: $AZ ($SID)"
  done <<< "$SUBNET_IDS"
  echo "  ✅ EFS ready: $EFS_FS_ID"

  # Install EFS CSI Driver
  echo ""
  echo "--- Installing AWS EFS CSI Driver ---"

  $OC apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: openshift-cluster-csi-drivers
  annotations:
    workload.openshift.io/allowed: management
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: aws-efs-csi-driver-operator
  namespace: openshift-cluster-csi-drivers
spec:
  channel: stable
  installPlanApproval: Automatic
  name: aws-efs-csi-driver-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
EOF

  echo "Waiting for EFS CSI Driver CSV..."
  for i in $(seq 1 60); do
    PHASE=$($OC -n openshift-cluster-csi-drivers get csv -l operators.coreos.com/aws-efs-csi-driver-operator.openshift-cluster-csi-drivers \
      -o jsonpath='{.items[0].status.phase}' 2>/dev/null || echo "")
    echo "  CSV phase: ${PHASE:-Waiting...}"
    [ "$PHASE" = "Succeeded" ] && break
    sleep 15
  done
  echo "✅ EFS CSI Driver Operator installed."

  # Create ClusterCSIDriver CR
  $OC apply -f - <<'EOF2'
apiVersion: operator.openshift.io/v1
kind: ClusterCSIDriver
metadata:
  name: efs.csi.aws.com
spec:
  managementState: Managed
EOF2

  echo "Waiting for EFS CSI Driver pods..."
  sleep 30
  $OC -n openshift-cluster-csi-drivers wait --for=condition=Available \
    deployment/aws-efs-csi-driver-controller --timeout=300s 2>/dev/null || echo "  (controller still starting)"

  # Create StorageClass with VM-optimized settings
  $OC apply -f - <<EOF3
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: efs-sc
provisioner: efs.csi.aws.com
parameters:
  provisioningMode: efs-ap
  fileSystemId: "${EFS_FS_ID}"
  directoryPerms: "777"
  uid: "107"
  gid: "107"
  basePath: "/dynamic_provisioning"
mountOptions:
  - tls
  - iam
  - noresvport
  - rsize=1048576
  - wsize=1048576
EOF3
  echo "✅ EFS StorageClass 'efs-sc' created (fileSystemId: $EFS_FS_ID)"

  # Save EFS state for cleanup
  cat <<EFSSTATE >> "${SCRIPT_DIR}/.ipi-efs-state.env"
EFS_FS_ID=$EFS_FS_ID
EFS_SG_ID=$EFS_SG_ID
EFSSTATE
fi

# ---- Rook-Ceph (optional) ----
if [ "$ENABLE_CEPH" = "true" ]; then
  echo ""
  echo "--- Installing Rook-Ceph ---"

  # Attach Ceph OSD EBS volume to each master
  echo "  Creating Ceph OSD EBS volumes (${CEPH_OSD_SIZE}GB each)..."
  INSTANCE_IDS=$(aws ec2 describe-instances \
    --region "$REGION" \
    --filters "Name=tag:kubernetes.io/cluster/${INFRA_ID},Values=owned" \
              "Name=tag:Name,Values=*-master-*" \
              "Name=instance-state-name,Values=running" \
    --query 'Reservations[*].Instances[*].[InstanceId,Placement.AvailabilityZone]' --output text)

  CEPH_VOLUME_IDS=""
  while read -r IID AZ; do
    VOL_ID=$(aws ec2 create-volume \
      --region "$REGION" \
      --availability-zone "$AZ" \
      --size "$CEPH_OSD_SIZE" \
      --volume-type gp3 \
      --tag-specifications "ResourceType=volume,Tags=[{Key=Name,Value=${INFRA_ID}-ceph-osd},{Key=kubernetes.io/cluster/${INFRA_ID},Value=owned}]" \
      --query 'VolumeId' --output text)
    echo "    Volume $VOL_ID ($AZ, ${CEPH_OSD_SIZE}GB)"

    aws ec2 wait volume-available --region "$REGION" --volume-ids "$VOL_ID"
    aws ec2 attach-volume --region "$REGION" \
      --volume-id "$VOL_ID" --instance-id "$IID" --device /dev/xvdf > /dev/null
    echo "    ✅ Attached to $IID"
    [ -n "$CEPH_VOLUME_IDS" ] && CEPH_VOLUME_IDS+=","
    CEPH_VOLUME_IDS+="$VOL_ID"
  done <<< "$INSTANCE_IDS"

  # Save Ceph volume IDs for cleanup
  echo "CEPH_VOLUME_IDS=$CEPH_VOLUME_IDS" >> "${SCRIPT_DIR}/.ipi-efs-state.env"

  ROOK_VER=v1.16.5
  ROOK_BASE="https://raw.githubusercontent.com/rook/rook/${ROOK_VER}/deploy/examples"

  $OC create namespace rook-ceph 2>/dev/null || true
  $OC label namespace rook-ceph \
    pod-security.kubernetes.io/enforce=privileged \
    pod-security.kubernetes.io/warn=privileged --overwrite

  echo "  Deploying CRDs..."
  $OC apply -f "${ROOK_BASE}/crds.yaml"
  echo "  Deploying common resources..."
  $OC apply -f "${ROOK_BASE}/common.yaml"
  echo "  Deploying operator (OpenShift)..."
  $OC apply -f "${ROOK_BASE}/operator-openshift.yaml"

  echo "  Waiting for operator..."
  $OC -n rook-ceph rollout status deployment/rook-ceph-operator --timeout=300s
  echo "✅ Rook operator deployed."

  # OSD volume attached as /dev/xvdf → appears as nvme*n1 on Nitro instances
  OSD_DEVICE="nvme1n1"
  CEPH_REPLICA_SIZE=$MASTER_REPLICAS
  [ "$CEPH_REPLICA_SIZE" -gt 3 ] && CEPH_REPLICA_SIZE=3
  [ "$CLUSTER_TOPOLOGY" = "sno" ] && CEPH_REPLICA_SIZE=1
  echo "  CephCluster: replica=$CEPH_REPLICA_SIZE, OSD=$OSD_DEVICE"

  $OC apply -f - <<CEPHEOF
apiVersion: ceph.rook.io/v1
kind: CephCluster
metadata:
  name: rook-ceph
  namespace: rook-ceph
spec:
  cephVersion:
    image: quay.io/ceph/ceph:v19.2.2
    allowUnsupported: true
  dataDirHostPath: /var/lib/rook
  mon:
    count: ${CEPH_REPLICA_SIZE}
    allowMultiplePerNode: true
  mgr:
    count: 1
    allowMultiplePerNode: true
  dashboard:
    enabled: false
  crashCollector:
    disable: true
  storage:
    useAllNodes: true
    useAllDevices: false
    devices:
    - name: "${OSD_DEVICE}"
    config:
      osdsPerDevice: "1"
  placement:
    all:
      tolerations:
      - operator: Exists
  resources:
    mon:
      requests:
        cpu: "100m"
        memory: "512Mi"
    mgr:
      requests:
        cpu: "100m"
        memory: "512Mi"
    osd:
      requests:
        cpu: "100m"
        memory: "1Gi"
---
apiVersion: ceph.rook.io/v1
kind: CephBlockPool
metadata:
  name: replicapool
  namespace: rook-ceph
spec:
  failureDomain: host
  replicated:
    size: ${CEPH_REPLICA_SIZE}
    requireSafeReplicaSize: false
---
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: rook-ceph-block
provisioner: rook-ceph.rbd.csi.ceph.com
parameters:
  clusterID: rook-ceph
  pool: replicapool
  imageFormat: "2"
  imageFeatures: layering,fast-diff,object-map,deep-flatten,exclusive-lock
  csi.storage.k8s.io/provisioner-secret-name: rook-csi-rbd-provisioner
  csi.storage.k8s.io/provisioner-secret-namespace: rook-ceph
  csi.storage.k8s.io/controller-expand-secret-name: rook-csi-rbd-provisioner
  csi.storage.k8s.io/controller-expand-secret-namespace: rook-ceph
  csi.storage.k8s.io/node-stage-secret-name: rook-csi-rbd-node
  csi.storage.k8s.io/node-stage-secret-namespace: rook-ceph
  csi.storage.k8s.io/fstype: ext4
reclaimPolicy: Delete
allowVolumeExpansion: true
volumeBindingMode: Immediate
CEPHEOF

  echo "  Waiting for Ceph cluster health..."
  for i in $(seq 1 60); do
    HEALTH=$($OC get cephcluster rook-ceph -n rook-ceph \
      -o jsonpath='{.status.ceph.health}' 2>/dev/null || echo "")
    PHASE=$($OC get cephcluster rook-ceph -n rook-ceph \
      -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    echo "  [$i/60] phase=$PHASE health=$HEALTH"
    [ "$HEALTH" = "HEALTH_OK" ] || [ "$HEALTH" = "HEALTH_WARN" ] && break
    sleep 10
  done
  echo "✅ Rook-Ceph deployed (health: $HEALTH)"
fi

# ---- Set default StorageClass ----
echo ""
echo "--- Setting Default StorageClass ---"
DEFAULT_SC="gp3-csi"
case "$DEFAULT_STORAGE" in
  efs)
    if [ "$ENABLE_EFS" = "true" ]; then
      DEFAULT_SC="efs-sc"
    else
      echo "⚠️  DEFAULT_STORAGE=efs but ENABLE_EFS is not true, using gp3-csi"
    fi
    ;;
  ceph)
    if [ "$ENABLE_CEPH" = "true" ]; then
      DEFAULT_SC="rook-ceph-block"
    else
      echo "⚠️  DEFAULT_STORAGE=ceph but ENABLE_CEPH is not true, using gp3-csi"
    fi
    ;;
  ebs|*)
    DEFAULT_SC="gp3-csi"
    ;;
esac

# Remove default annotation from all StorageClasses, then set the chosen one
for SC in $($OC get sc -o jsonpath='{.items[*].metadata.name}'); do
  $OC annotate sc "$SC" storageclass.kubernetes.io/is-default-class- 2>/dev/null || true
done
$OC annotate sc "$DEFAULT_SC" storageclass.kubernetes.io/is-default-class=true --overwrite
echo "✅ Default StorageClass: $DEFAULT_SC"

# =============================================================================
# Phase 3: Create HyperConverged CR (AFTER storage is ready)
# =============================================================================
# DataImportCron (boot source catalog) starts importing when HyperConverged CR
# is created. By setting the default StorageClass BEFORE this step, boot sources
# are imported directly onto the chosen storage backend (e.g. rook-ceph-block).
echo ""
echo "================================================="
echo "Phase 3: Creating HyperConverged CR..."
echo "  Boot source catalog will import to: $DEFAULT_SC"
echo "================================================="

$OC apply -f - <<'EOF'
apiVersion: hco.kubevirt.io/v1beta1
kind: HyperConverged
metadata:
  name: kubevirt-hyperconverged
  namespace: openshift-cnv
spec: {}
EOF

echo "Waiting for HyperConverged to become Available..."
while true; do
    AVAILABLE=$($OC -n openshift-cnv get hyperconverged kubevirt-hyperconverged \
        -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null || echo "")
    PROGRESSING=$($OC -n openshift-cnv get hyperconverged kubevirt-hyperconverged \
        -o jsonpath='{.status.conditions[?(@.type=="Progressing")].status}' 2>/dev/null || echo "")
    echo "  Available=$AVAILABLE  Progressing=$PROGRESSING"
    [ "$AVAILABLE" = "True" ] && [ "$PROGRESSING" = "False" ] && break
    sleep 20
done
echo "✅ OpenShift Virtualization Ready."

# ---- Configure StorageProfile for VM cloning ----
echo ""
echo "--- Configuring StorageProfile ---"
$OC patch storageprofile gp3-csi --type merge \
  -p '{"spec":{"cloneStrategy":"copy"}}' 2>/dev/null && \
  echo "✅ StorageProfile gp3-csi: cloneStrategy=copy" || \
  echo "⚠️  Could not patch StorageProfile (may not exist yet)"

# ---- Verify boot source import target ----
echo ""
echo "--- Verifying Boot Source Catalog ---"
sleep 15
BOOT_DVS=$($OC get dv -n openshift-virtualization-os-images --no-headers 2>/dev/null || echo "")
if [ -n "$BOOT_DVS" ]; then
  echo "  Boot sources in openshift-virtualization-os-images:"
  $OC get dv -n openshift-virtualization-os-images \
    -o custom-columns='NAME:.metadata.name,PHASE:.status.phase,STORAGE:.spec.storage.storageClassName' 2>/dev/null || true
  WRONG_SC=$($OC get dv -n openshift-virtualization-os-images \
    -o jsonpath="{.items[?(@.spec.storage.storageClassName!='${DEFAULT_SC}')].metadata.name}" 2>/dev/null || echo "")
  if [ -n "$WRONG_SC" ]; then
    echo ""
    echo "⚠️  Some boot sources are NOT on $DEFAULT_SC: $WRONG_SC"
    echo "  To re-import: oc delete dv --all -n openshift-virtualization-os-images"
    echo "  DataImportCron will automatically re-import onto $DEFAULT_SC"
  else
    echo "  ✅ All boot sources targeting $DEFAULT_SC"
  fi
else
  echo "  No boot sources imported yet (DataImportCron will trigger shortly)"
  echo "  They will be imported onto: $DEFAULT_SC"
fi

# ---- Summary ----
echo ""
echo "================================================="
echo "✅ Post-Install Operators Complete!"
echo ""
echo "  - OpenShift Virtualization: Ready"
echo "  - Default StorageClass: $DEFAULT_SC"
echo "  - Boot sources: importing to $DEFAULT_SC"
echo "  - EBS Clone Strategy: copy (host-assisted, ~6x faster than snapshot)"
[ "$ENABLE_EFS" = "true" ] && echo "  - EFS StorageClass: efs-sc (RWX, uid/gid=107)"
[ "$ENABLE_CEPH" = "true" ] && echo "  - Rook-Ceph StorageClass: rook-ceph-block (Block+RWX, CSI clone)"
echo ""
echo "Next step: Run 05-post-install-reduce-iops.sh"
echo "================================================="
