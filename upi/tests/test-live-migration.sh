#!/usr/bin/env bash
set -e

# =============================================================================
# Live Migration Test Script
# Deploys RHEL10 from boot source catalog and tests live migration
# Requires: compact topology (3+ nodes) with RWX-capable storage (Rook-Ceph)
# =============================================================================

source "$(dirname "$0")/config.sh"
source "$(dirname "$0")/.upi-state.env"

export KUBECONFIG="${UPI_INSTALL_DIR}/auth/kubeconfig"
OC="${BIN_DIR}/oc"

RESULTS_FILE="$(dirname "$0")/live-migration-results.log"
TEST_NS="live-migration-test"

if [ ! -f "$KUBECONFIG" ]; then
    echo "❌ KUBECONFIG not found. Was the installation successful?"
    exit 1
fi

if [ "$CLUSTER_TOPOLOGY" = "sno" ]; then
    echo "❌ Live migration requires multiple nodes. Current topology: $CLUSTER_TOPOLOGY"
    exit 1
fi

log() {
  echo "$@" | tee -a "$RESULTS_FILE"
}

log_section() {
  log ""
  log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  log "$1"
  log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
}

# Initialize log
echo "" > "$RESULTS_FILE"
log "============================================================"
log "Live Migration Test — RHEL10 from Boot Source Catalog"
log "Started: $(date '+%Y-%m-%d %H:%M:%S %Z')"
log "Topology: $CLUSTER_TOPOLOGY (${MASTER_REPLICAS} nodes)"
log "Default StorageClass: $DEFAULT_STORAGE"
log "============================================================"

# =============================================================================
# Phase 1: Pre-flight checks
# =============================================================================
log_section "Phase 1: Pre-flight Checks"

log ""
log "--- Cluster Nodes ---"
$OC get nodes -o wide 2>&1 | tee -a "$RESULTS_FILE"

log ""
log "--- StorageClasses ---"
$OC get sc 2>&1 | tee -a "$RESULTS_FILE"

log ""
log "--- Ceph Health ---"
$OC get cephcluster -n rook-ceph -o custom-columns='NAME:.metadata.name,PHASE:.status.phase,HEALTH:.status.ceph.health' 2>&1 | tee -a "$RESULTS_FILE"

log ""
log "--- HyperConverged Status ---"
$OC -n openshift-cnv get hyperconverged kubevirt-hyperconverged \
  -o jsonpath='Available={.status.conditions[?(@.type=="Available")].status}  Progressing={.status.conditions[?(@.type=="Progressing")].status}' 2>&1 | tee -a "$RESULTS_FILE"
log ""

# =============================================================================
# Phase 2: Wait for RHEL10 boot source
# =============================================================================
log_section "Phase 2: Waiting for RHEL10 Boot Source"

BOOT_NS="openshift-virtualization-os-images"

log "  Checking boot sources in $BOOT_NS..."
log ""

# List all boot sources
$OC get dv -n "$BOOT_NS" \
  -o custom-columns='NAME:.metadata.name,PHASE:.status.phase,STORAGE:.spec.storage.storageClassName' 2>&1 | tee -a "$RESULTS_FILE"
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
  # Try to find any RHEL10-related resource
  RHEL10_DS=$($OC get datasource -n "$BOOT_NS" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null | tr ' ' '\n' | grep -i "rhel10\|rhel-10" | head -1 || echo "")
  if [ -z "$RHEL10_DS" ]; then
    log "  ⚠️  No RHEL10 DataSource found. Waiting for DataImportCron to create it..."
    for i in $(seq 1 90); do
      RHEL10_DS=$($OC get datasource -n "$BOOT_NS" -o jsonpath='{.items[*].metadata.name}' 2>/dev/null | tr ' ' '\n' | grep -i "rhel10\|rhel-10" | head -1 || echo "")
      if [ -n "$RHEL10_DS" ]; then
        log "  Found RHEL10 DataSource: $RHEL10_DS"
        break
      fi
      echo "  [$i/90] Waiting for RHEL10 DataSource..."
      sleep 20
    done
    if [ -z "$RHEL10_DS" ]; then
      log "❌ RHEL10 DataSource not created after 30 minutes. Aborting."
      exit 1
    fi
  fi
fi

log "  RHEL10 DataSource: $RHEL10_DS"

# Wait for the DataSource to be ready (latest DataVolume imported)
log "  Waiting for RHEL10 boot source import to complete..."
for i in $(seq 1 120); do
  # Check DataSource conditions
  READY=$($OC get datasource "$RHEL10_DS" -n "$BOOT_NS" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
  
  # Also check associated DataVolumes
  DV_LIST=$($OC get dv -n "$BOOT_NS" --no-headers 2>/dev/null | grep -i "rhel10\|rhel-10" || echo "")
  DV_PHASE=""
  if [ -n "$DV_LIST" ]; then
    DV_NAME=$(echo "$DV_LIST" | head -1 | awk '{print $1}')
    DV_PHASE=$($OC get dv "$DV_NAME" -n "$BOOT_NS" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    DV_PROGRESS=$($OC get dv "$DV_NAME" -n "$BOOT_NS" -o jsonpath='{.status.progress}' 2>/dev/null || echo "N/A")
  fi

  echo "  [$i/120] DataSource Ready=$READY  DV=$DV_NAME phase=$DV_PHASE progress=$DV_PROGRESS"
  
  if [ "$READY" = "True" ] || [ "$DV_PHASE" = "Succeeded" ]; then
    log "  ✅ RHEL10 boot source ready: $DV_NAME (phase=$DV_PHASE)"
    break
  fi
  sleep 10
done

RHEL10_SOURCE_PVC=$($OC get datasource "$RHEL10_DS" -n "$BOOT_NS" \
  -o jsonpath='{.status.source.pvc.name}' 2>/dev/null || echo "")
log "  Source PVC: $RHEL10_SOURCE_PVC"
log ""

# Show DataSource details
log "--- DataSource Details ---"
$OC describe datasource "$RHEL10_DS" -n "$BOOT_NS" 2>&1 | tee -a "$RESULTS_FILE"

# =============================================================================
# Phase 3: Deploy RHEL10 VM with RWX storage for live migration
# =============================================================================
log_section "Phase 3: Deploying RHEL10 VM"

$OC create namespace "$TEST_NS" --dry-run=client -o yaml | $OC apply -f - 2>/dev/null

# Determine StorageClass for live migration (must support RWX Block)
MIGRATION_SC="rook-ceph-block"
if ! $OC get sc "$MIGRATION_SC" &>/dev/null; then
  log "❌ StorageClass $MIGRATION_SC not found. Live migration requires RWX Block storage."
  exit 1
fi
log "  StorageClass for live migration: $MIGRATION_SC"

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
          interfaces:
          - name: default
            masquerade: {}
        resources:
          requests:
            memory: 2Gi
      networks:
      - name: default
        pod: {}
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
        accessModes:
        - ReadWriteMany
        volumeMode: Block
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
  if [ "$DV_PHASE" != "$LAST_PHASE" ]; then
    log "    DV phase=$DV_PHASE progress=$DV_PROGRESS (${ELAPSED}s)"
    LAST_PHASE="$DV_PHASE"
  else
    echo "    DV phase=$DV_PHASE progress=$DV_PROGRESS (${ELAPSED}s)"
  fi
  [ "$DV_PHASE" = "Succeeded" ] && break
  if [ "$DV_PHASE" = "Failed" ]; then
    log "  ❌ DataVolume clone failed!"
    $OC describe dv rhel10-migration-test -n "$TEST_NS" 2>&1 | tee -a "$RESULTS_FILE"
    $OC get events -n "$TEST_NS" --sort-by='.lastTimestamp' 2>&1 | tail -30 | tee -a "$RESULTS_FILE"
    exit 1
  fi
  sleep 5
done
CLONE_END=$(date +%s)
CLONE_DUR=$((CLONE_END - CLONE_START))
log "  ✅ DataVolume clone completed in ${CLONE_DUR}s"

# Wait for VM to reach Running
log "  Waiting for VMI to reach Running state..."
for i in $(seq 1 60); do
  VMI_PHASE=$($OC get vmi rhel10-migration-test -n "$TEST_NS" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
  echo "    VMI phase=$VMI_PHASE"
  [ "$VMI_PHASE" = "Running" ] && break
  sleep 5
done
VM_READY=$(date +%s)
BOOT_DUR=$((VM_READY - CLONE_END))
TOTAL_DEPLOY_DUR=$((VM_READY - VM_CREATE_START))

# Record initial node
INITIAL_NODE=$($OC get vmi rhel10-migration-test -n "$TEST_NS" -o jsonpath='{.status.nodeName}' 2>/dev/null)

log ""
log "  ┌─────────────────────────────────────────────────┐"
log "  │ VM Deployment Summary                           │"
log "  │ DataVolume Clone: ${CLONE_DUR}s"
log "  │ VM Boot:          ${BOOT_DUR}s"
log "  │ Total:            ${TOTAL_DEPLOY_DUR}s"
log "  │ Running on Node:  $INITIAL_NODE"
log "  └─────────────────────────────────────────────────┘"

# Capture pre-migration state
log ""
log "--- Pre-Migration VMI Details ---"
$OC get vmi rhel10-migration-test -n "$TEST_NS" -o wide 2>&1 | tee -a "$RESULTS_FILE"
log ""
$OC describe vmi rhel10-migration-test -n "$TEST_NS" 2>&1 | tee -a "$RESULTS_FILE"

# =============================================================================
# Phase 4: Execute Live Migration
# =============================================================================
log_section "Phase 4: Executing Live Migration"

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
  MIGRATION_PHASE=$($OC get vmim "$MIGRATION_UID" -n "$TEST_NS" \
    -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
  CURRENT_NODE=$($OC get vmi rhel10-migration-test -n "$TEST_NS" \
    -o jsonpath='{.status.nodeName}' 2>/dev/null || echo "")
  MIGRATION_STATE=$($OC get vmi rhel10-migration-test -n "$TEST_NS" \
    -o jsonpath='{.status.migrationState.completed}' 2>/dev/null || echo "")
  ELAPSED=$(( $(date +%s) - MIGRATION_START ))

  STATUS_LINE="  [${ELAPSED}s] phase=$MIGRATION_PHASE node=$CURRENT_NODE completed=$MIGRATION_STATE"
  if [ "$STATUS_LINE" != "$LAST_STATUS" ]; then
    log "$STATUS_LINE"
    LAST_STATUS="$STATUS_LINE"
  else
    echo "$STATUS_LINE"
  fi

  if [ "$MIGRATION_PHASE" = "Succeeded" ]; then
    log "  ✅ Live Migration Succeeded!"
    break
  fi
  if [ "$MIGRATION_PHASE" = "Failed" ]; then
    log "  ❌ Live Migration Failed!"
    break
  fi
  sleep 3
done
MIGRATION_END=$(date +%s)
MIGRATION_DUR=$((MIGRATION_END - MIGRATION_START))

# Record target node
TARGET_NODE=$($OC get vmi rhel10-migration-test -n "$TEST_NS" -o jsonpath='{.status.nodeName}' 2>/dev/null)

log ""
log "  ┌─────────────────────────────────────────────────┐"
log "  │ Live Migration Result                           │"
log "  │ Duration:           ${MIGRATION_DUR}s"
log "  │ Source Node:        $INITIAL_NODE"
log "  │ Target Node:        $TARGET_NODE"
log "  │ Node Changed:       $([ "$INITIAL_NODE" != "$TARGET_NODE" ] && echo '✅ YES' || echo '❌ NO')"
log "  └─────────────────────────────────────────────────┘"

# =============================================================================
# Phase 5: Detailed Post-Migration Logging
# =============================================================================
log_section "Phase 5: Post-Migration Detailed Logs"

log ""
log "--- Migration CR Details ---"
$OC describe vmim "$MIGRATION_UID" -n "$TEST_NS" 2>&1 | tee -a "$RESULTS_FILE"

log ""
log "--- Migration State from VMI ---"
$OC get vmi rhel10-migration-test -n "$TEST_NS" \
  -o jsonpath='{.status.migrationState}' 2>/dev/null | python3 -m json.tool 2>&1 | tee -a "$RESULTS_FILE"
log ""

log ""
log "--- Post-Migration VMI Details ---"
$OC get vmi rhel10-migration-test -n "$TEST_NS" -o wide 2>&1 | tee -a "$RESULTS_FILE"
log ""
$OC describe vmi rhel10-migration-test -n "$TEST_NS" 2>&1 | tee -a "$RESULTS_FILE"

log ""
log "--- VMI YAML (full) ---"
$OC get vmi rhel10-migration-test -n "$TEST_NS" -o yaml 2>&1 | tee -a "$RESULTS_FILE"

log ""
log "--- Events in ${TEST_NS} ---"
$OC get events -n "$TEST_NS" --sort-by='.lastTimestamp' 2>&1 | tee -a "$RESULTS_FILE"

log ""
log "--- VM Status ---"
$OC get vm rhel10-migration-test -n "$TEST_NS" -o yaml 2>&1 | tee -a "$RESULTS_FILE"

log ""
log "--- PVC / PV Details ---"
$OC get pvc -n "$TEST_NS" -o wide 2>&1 | tee -a "$RESULTS_FILE"
log ""
PVC_NAME=$($OC get pvc -n "$TEST_NS" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "")
if [ -n "$PVC_NAME" ]; then
  PV_NAME=$($OC get pvc "$PVC_NAME" -n "$TEST_NS" -o jsonpath='{.spec.volumeName}' 2>/dev/null || echo "")
  if [ -n "$PV_NAME" ]; then
    $OC describe pv "$PV_NAME" 2>&1 | tee -a "$RESULTS_FILE"
  fi
fi

log ""
log "--- Node Status ---"
$OC get nodes -o wide 2>&1 | tee -a "$RESULTS_FILE"

# =============================================================================
# Phase 6: Second Migration (return to original node)
# =============================================================================
log_section "Phase 6: Second Migration (Verify Return)"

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

log "  Migration CR '${MIGRATION2_UID}' created (return migration)"
log ""

# Monitor second migration
LAST_STATUS=""
while true; do
  MIGRATION_PHASE=$($OC get vmim "$MIGRATION2_UID" -n "$TEST_NS" \
    -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
  CURRENT_NODE=$($OC get vmi rhel10-migration-test -n "$TEST_NS" \
    -o jsonpath='{.status.nodeName}' 2>/dev/null || echo "")
  ELAPSED=$(( $(date +%s) - MIGRATION2_START ))

  STATUS_LINE="  [${ELAPSED}s] phase=$MIGRATION_PHASE node=$CURRENT_NODE"
  if [ "$STATUS_LINE" != "$LAST_STATUS" ]; then
    log "$STATUS_LINE"
    LAST_STATUS="$STATUS_LINE"
  else
    echo "$STATUS_LINE"
  fi

  if [ "$MIGRATION_PHASE" = "Succeeded" ]; then
    log "  ✅ Return Migration Succeeded!"
    break
  fi
  if [ "$MIGRATION_PHASE" = "Failed" ]; then
    log "  ❌ Return Migration Failed!"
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
log "  │ Duration:           ${MIGRATION2_DUR}s"
log "  │ From Node:          $TARGET_NODE"
log "  │ To Node:            $FINAL_NODE"
log "  │ Node Changed:       $([ "$TARGET_NODE" != "$FINAL_NODE" ] && echo '✅ YES' || echo '❌ NO')"
log "  └─────────────────────────────────────────────────┘"

log ""
log "--- Second Migration CR Details ---"
$OC describe vmim "$MIGRATION2_UID" -n "$TEST_NS" 2>&1 | tee -a "$RESULTS_FILE"

log ""
log "--- Second Migration State from VMI ---"
$OC get vmi rhel10-migration-test -n "$TEST_NS" \
  -o jsonpath='{.status.migrationState}' 2>/dev/null | python3 -m json.tool 2>&1 | tee -a "$RESULTS_FILE"
log ""

log ""
log "--- All Events (Final) ---"
$OC get events -n "$TEST_NS" --sort-by='.lastTimestamp' 2>&1 | tee -a "$RESULTS_FILE"

# =============================================================================
# Final Summary
# =============================================================================
log ""
log "============================================================"
log "🏁 Live Migration Test Complete"
log "============================================================"
log ""
log "  RHEL10 DataSource:          $RHEL10_DS"
log "  StorageClass:               $MIGRATION_SC (RWX Block)"
log "  DataVolume Clone:           ${CLONE_DUR}s"
log "  VM Boot:                    ${BOOT_DUR}s"
log "  Total Deploy:               ${TOTAL_DEPLOY_DUR}s"
log ""
log "  Migration 1:"
log "    Duration:                 ${MIGRATION_DUR}s"
log "    $INITIAL_NODE → $TARGET_NODE"
log "    Result:                   $([ "$INITIAL_NODE" != "$TARGET_NODE" ] && echo '✅ SUCCESS' || echo '❌ FAILED (same node)')"
log ""
log "  Migration 2 (return):"
log "    Duration:                 ${MIGRATION2_DUR}s"
log "    $TARGET_NODE → $FINAL_NODE"
log "    Result:                   $([ "$TARGET_NODE" != "$FINAL_NODE" ] && echo '✅ SUCCESS' || echo '❌ FAILED (same node)')"
log ""
log "  Finished: $(date '+%Y-%m-%d %H:%M:%S %Z')"
log "  Results:  $RESULTS_FILE"
log ""
log "  ⚠️  VM 'rhel10-migration-test' is still running in namespace '$TEST_NS'."
log "  To clean up: oc delete namespace $TEST_NS"
log "============================================================"
