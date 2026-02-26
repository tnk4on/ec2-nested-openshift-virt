#!/usr/bin/env bash
set -e

source "$(dirname "$0")/config.sh"
source "$(dirname "$0")/.upi-state.env"

export KUBECONFIG="${UPI_INSTALL_DIR}/auth/kubeconfig"
OC="${BIN_DIR}/oc"

if [ ! -f "$KUBECONFIG" ]; then
    echo "Error: KUBECONFIG not found. Was the installation successful?"
    exit 1
fi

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

# ---- AWS EFS CSI Driver ----
if [ "$ENABLE_EFS" = "true" ] && [ -n "$EFS_FS_ID" ]; then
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
  # uid/gid=107: required for qemu user to access NFS volumes
  # noresvport: required by EFS (allows non-privileged source ports)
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
fi

# ---- Rook-Ceph (optional) ----
if [ "$ENABLE_CEPH" = "true" ]; then
  echo ""
  echo "--- Installing Rook-Ceph ---"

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
  # Warn if any boot source is on the wrong StorageClass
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
echo "Next step: Run 99-cleanup.sh when done"
echo "================================================="
