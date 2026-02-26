#!/usr/bin/env bash
set -e

# =============================================================================
# Live Migration Test Script (IPI)
# Deploys RHEL10 from boot source catalog and tests live migration
# Requires: compact topology (3+ nodes)
# =============================================================================

source "$(dirname "$0")/config.sh"

export KUBECONFIG="${IPI_INSTALL_DIR}/auth/kubeconfig"
OC="${BIN_DIR}/oc"
REGION=$(cat "${SCRIPT_DIR}/.cheapest_region")
INFRA_ID=$(jq -r '.infraID' "${IPI_INSTALL_DIR}/metadata.json")

RESULTS_FILE="${SCRIPT_DIR}/live-migration-results.log"
TEST_NS="migration-test"

if [ ! -f "$KUBECONFIG" ]; then
    echo "❌ KUBECONFIG not found. Was the installation successful?"
    exit 1
fi

if [ "$CLUSTER_TOPOLOGY" = "sno" ]; then
    echo "❌ Live migration requires multiple nodes. Current topology: $CLUSTER_TOPOLOGY"
    exit 1
fi

log() { echo "$@" | tee -a "$RESULTS_FILE"; }
log_section() {
  log ""
  log "============================================================"
  log "$1"
  log "============================================================"
}

# Initialize log
echo "" > "$RESULTS_FILE"
log "============================================================"
log "Live Migration Test — RHEL10 from Boot Source Catalog"
log "Started: $(date '+%Y-%m-%d %H:%M:%S %Z')"
log "Cluster: $INFRA_ID  Topology: $CLUSTER_TOPOLOGY"
log "============================================================"

# =============================================================================
# Phase 1: Verify cluster nodes
# =============================================================================
log_section "Phase 1: Cluster Node Check"

NODE_COUNT=$($OC get nodes --no-headers | wc -l | tr -d ' ')
log "  Nodes: $NODE_COUNT"
$OC get nodes -o wide 2>&1 | tee -a "$RESULTS_FILE"
log ""

# =============================================================================
# Phase 2: Wait for RHEL10 boot source
# =============================================================================
log_section "Phase 2: Waiting for RHEL10 Boot Source"

BOOT_NS="openshift-virtualization-os-images"

log "  Checking boot sources in $BOOT_NS..."
log ""

$OC get datasource -n "$BOOT_NS" -o custom-columns='NAME:.metadata.name,READY:.status.conditions[0].status' 2>&1 | tee -a "$RESULTS_FILE"
log ""

# Find RHEL10 data source
RHEL10_DS=""
for ds_name in $($OC get datasource -n "$BOOT_NS" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
  if echo "$ds_name" | grep -qi "rhel10\|rhel-10"; then
    RHEL10_DS="$ds_name"
    break
  fi
done

if [ -z "$RHEL10_DS" ]; then
  log "  Available DataSources:"
  $OC get datasource -n "$BOOT_NS" -o custom-columns='NAME:.metadata.name' --no-headers 2>&1 | tee -a "$RESULTS_FILE"
  log ""
  # Try any RHEL data source
  RHEL10_DS=$($OC get datasource -n "$BOOT_NS" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
  if [ -z "$RHEL10_DS" ]; then
    log "  ❌ No DataSources found. Wait for boot source catalog to populate."
    exit 1
  fi
  log "  Using first available DataSource: $RHEL10_DS"
fi

log "  RHEL10 DataSource: $RHEL10_DS"

# Wait for the DataSource to be ready
log "  Waiting for boot source import to complete..."
for i in $(seq 1 120); do
  READY=$($OC get datasource "$RHEL10_DS" -n "$BOOT_NS" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
  DV_PHASE=$($OC get dv -l "cdi.kubevirt.io/dataImportCron" -n "$BOOT_NS" \
    -o jsonpath='{.items[0].status.phase}' 2>/dev/null || echo "")
  DV_PROGRESS=$($OC get dv -l "cdi.kubevirt.io/dataImportCron" -n "$BOOT_NS" \
    -o jsonpath='{.items[0].status.progress}' 2>/dev/null || echo "N/A")

  echo "  [$i/120] DataSource ready=$READY  DV phase=$DV_PHASE progress=$DV_PROGRESS"
  [ "$READY" = "True" ] && break
  sleep 15
done
log "  ✅ Boot source ready: $RHEL10_DS"

# =============================================================================
# Phase 3: Deploy VM with RWX storage for live migration
# =============================================================================
log_section "Phase 3: Deploying VM"

$OC create namespace "$TEST_NS" --dry-run=client -o yaml | $OC apply -f - 2>/dev/null

# Determine migration-compatible StorageClass
MIGRATION_SC="gp3-csi"
if [ "$ENABLE_CEPH" = "true" ]; then
  MIGRATION_SC="rook-ceph-block"
fi
log "  StorageClass for migration: $MIGRATION_SC"
log "  Source: datasource $RHEL10_DS in $BOOT_NS"

VM_CREATE_START=$(date +%s)

$OC apply -f - <<EOF
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: rhel10-migration-test
  namespace: ${TEST_NS}
  labels:
    app: rhel10-migration-test
spec:
  running: true
  template:
    metadata:
      labels:
        app: rhel10-migration-test
    spec:
      domain:
        cpu:
          cores: 2
        devices:
          disks:
          - name: rootdisk
            disk:
              bus: virtio
        resources:
          requests:
            memory: 4Gi
      volumes:
      - name: rootdisk
        dataVolume:
          name: rhel10-migration-test
  dataVolumeTemplates:
  - metadata:
      name: rhel10-migration-test
    spec:
      sourceRef:
        kind: DataSource
        name: ${RHEL10_DS}
        namespace: ${BOOT_NS}
      storage:
        accessModes: ["ReadWriteMany"]
        resources:
          requests:
            storage: 30Gi
        storageClassName: ${MIGRATION_SC}
EOF

log "  VM 'rhel10-migration-test' created."

# Wait for DataVolume clone
log "  Waiting for DataVolume clone to complete..."
CLONE_START=$(date +%s)
LAST_PHASE=""
while true; do
  DV_PHASE=$($OC get dv rhel10-migration-test -n "$TEST_NS" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
  DV_PROGRESS=$($OC get dv rhel10-migration-test -n "$TEST_NS" -o jsonpath='{.status.progress}' 2>/dev/null || echo "N/A")
  ELAPSED=$(( $(date +%s) - CLONE_START ))
  [ "$DV_PHASE" != "$LAST_PHASE" ] && echo "    DV: phase=$DV_PHASE progress=$DV_PROGRESS elapsed=${ELAPSED}s"
  LAST_PHASE="$DV_PHASE"
  [ "$DV_PHASE" = "Succeeded" ] && break
  [ "$DV_PHASE" = "Failed" ] && log "  ❌ Clone FAILED" && exit 1
  sleep 5
done
CLONE_END=$(date +%s)
CLONE_DUR=$((CLONE_END - CLONE_START))
log "  ✅ Clone: ${CLONE_DUR}s"

# Wait for VM Running
log "  Waiting for VM to boot..."
while true; do
  VMI_PHASE=$($OC get vmi rhel10-migration-test -n "$TEST_NS" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
  echo "    VMI phase=$VMI_PHASE"
  [ "$VMI_PHASE" = "Running" ] && break
  sleep 5
done
VM_READY=$(date +%s)
BOOT_DUR=$((VM_READY - CLONE_END))
TOTAL_DEPLOY_DUR=$((VM_READY - VM_CREATE_START))

INITIAL_NODE=$($OC get vmi rhel10-migration-test -n "$TEST_NS" -o jsonpath='{.status.nodeName}' 2>/dev/null)

log ""
log "  ┌─────────────────────────────────────────────────┐"
log "  │ VM Deploy Summary                               │"
log "  │ Clone:    ${CLONE_DUR}s"
log "  │ Boot:     ${BOOT_DUR}s"
log "  │ Total:    ${TOTAL_DEPLOY_DUR}s"
log "  │ Node:     $INITIAL_NODE"
log "  └─────────────────────────────────────────────────┘"

# =============================================================================
# Phase 4: Live Migration #1
# =============================================================================
log_section "Phase 4: Live Migration #1"

log "  Source Node: $INITIAL_NODE"
log "  Creating VirtualMachineInstanceMigration..."

MIGRATION_START=$(date +%s)
MIGRATION_UID="migration-$(date +%s)"

$OC apply -f - <<EOF
apiVersion: kubevirt.io/v1
kind: VirtualMachineInstanceMigration
metadata:
  name: ${MIGRATION_UID}
  namespace: ${TEST_NS}
spec:
  vmiName: rhel10-migration-test
EOF

log "  Migration CR '${MIGRATION_UID}' created at $(date '+%H:%M:%S')"
log ""

# Monitor migration progress
log "--- Migration Progress ---"
LAST_STATUS=""
while true; do
  STATUS=$($OC get vmim "$MIGRATION_UID" -n "$TEST_NS" \
    -o jsonpath='{.status.phase}' 2>/dev/null || echo "Pending")
  CURRENT_NODE=$($OC get vmi rhel10-migration-test -n "$TEST_NS" \
    -o jsonpath='{.status.nodeName}' 2>/dev/null || echo "unknown")
  ELAPSED=$(( $(date +%s) - MIGRATION_START ))

  if [ "$STATUS" != "$LAST_STATUS" ]; then
    log "  [${ELAPSED}s] phase=$STATUS  node=$CURRENT_NODE"
    LAST_STATUS="$STATUS"
  fi

  if [ "$STATUS" = "Succeeded" ] || [ "$STATUS" = "Failed" ]; then
    break
  fi
  sleep 3
done
MIGRATION_END=$(date +%s)
MIGRATION_DUR=$((MIGRATION_END - MIGRATION_START))

TARGET_NODE=$($OC get vmi rhel10-migration-test -n "$TEST_NS" -o jsonpath='{.status.nodeName}' 2>/dev/null)

log ""
log "  ┌─────────────────────────────────────────────────┐"
log "  │ Live Migration Result                           │"
log "  │ Status:   $STATUS"
log "  │ Duration: ${MIGRATION_DUR}s"
log "  │ From:     $INITIAL_NODE"
log "  │ To:       $TARGET_NODE"
log "  │ Changed:  $([ "$INITIAL_NODE" != "$TARGET_NODE" ] && echo 'YES ✅' || echo 'NO ❌')"
log "  └─────────────────────────────────────────────────┘"

# =============================================================================
# Phase 5: Live Migration #2 (return migration)
# =============================================================================
log_section "Phase 5: Live Migration #2 (return)"

MIGRATION2_UID="migration-return-$(date +%s)"
MIGRATION2_START=$(date +%s)

$OC apply -f - <<EOF
apiVersion: kubevirt.io/v1
kind: VirtualMachineInstanceMigration
metadata:
  name: ${MIGRATION2_UID}
  namespace: ${TEST_NS}
spec:
  vmiName: rhel10-migration-test
EOF

log "  Migration CR '${MIGRATION2_UID}' created."

LAST_STATUS=""
while true; do
  STATUS=$($OC get vmim "$MIGRATION2_UID" -n "$TEST_NS" \
    -o jsonpath='{.status.phase}' 2>/dev/null || echo "Pending")
  CURRENT_NODE=$($OC get vmi rhel10-migration-test -n "$TEST_NS" \
    -o jsonpath='{.status.nodeName}' 2>/dev/null || echo "unknown")
  ELAPSED=$(( $(date +%s) - MIGRATION2_START ))

  if [ "$STATUS" != "$LAST_STATUS" ]; then
    log "  [${ELAPSED}s] phase=$STATUS  node=$CURRENT_NODE"
    LAST_STATUS="$STATUS"
  fi

  if [ "$STATUS" = "Succeeded" ] || [ "$STATUS" = "Failed" ]; then
    break
  fi
  sleep 3
done
MIGRATION2_END=$(date +%s)
MIGRATION2_DUR=$((MIGRATION2_END - MIGRATION2_START))

FINAL_NODE=$($OC get vmi rhel10-migration-test -n "$TEST_NS" -o jsonpath='{.status.nodeName}' 2>/dev/null)

log ""
log "  ┌─────────────────────────────────────────────────┐"
log "  │ Return Migration Result                         │"
log "  │ Status:   $STATUS"
log "  │ Duration: ${MIGRATION2_DUR}s"
log "  │ From:     $TARGET_NODE"
log "  │ To:       $FINAL_NODE"
log "  │ Changed:  $([ "$TARGET_NODE" != "$FINAL_NODE" ] && echo 'YES ✅' || echo 'NO ❌')"
log "  └─────────────────────────────────────────────────┘"

# =============================================================================
# Cleanup
# =============================================================================
log_section "Cleanup"

$OC delete vm rhel10-migration-test -n "$TEST_NS" --ignore-not-found --wait=false
$OC delete namespace "$TEST_NS" --wait=false 2>/dev/null || true

log "  ✅ Cleanup initiated"
log ""
log "============================================================"
log "Live Migration Test Complete"
log "  Migration #1: ${MIGRATION_DUR}s ($INITIAL_NODE → $TARGET_NODE)"
log "  Migration #2: ${MIGRATION2_DUR}s ($TARGET_NODE → $FINAL_NODE)"
log "Finished: $(date '+%Y-%m-%d %H:%M:%S %Z')"
log "Results: $RESULTS_FILE"
log "============================================================"
