#!/usr/bin/env bash
set -e

# =============================================================================
# VM Clone Performance Testing Script (IPI)
# Tests different cloning strategies and storage configurations
# =============================================================================

source "$(dirname "$0")/config.sh"

export KUBECONFIG="${IPI_INSTALL_DIR}/auth/kubeconfig"
OC="${BIN_DIR}/oc"
REGION=$(cat "${SCRIPT_DIR}/.cheapest_region")
INFRA_ID=$(jq -r '.infraID' "${IPI_INSTALL_DIR}/metadata.json")

RESULTS_FILE="${SCRIPT_DIR}/clone-test-results.log"
TEST_NS="clone-test"

echo "=============================================" | tee "$RESULTS_FILE"
echo "VM Clone Performance Test" | tee -a "$RESULTS_FILE"
echo "Started: $(date '+%Y-%m-%d %H:%M:%S %Z')" | tee -a "$RESULTS_FILE"
echo "=============================================" | tee -a "$RESULTS_FILE"

# ---- Helper Functions ----

cleanup_test_vm() {
  local VM_NAME="$1"
  echo "  Cleaning up $VM_NAME..."
  $OC delete vm "$VM_NAME" -n "$TEST_NS" --ignore-not-found --wait=false 2>/dev/null || true
  sleep 5
  $OC delete dv "$VM_NAME" -n "$TEST_NS" --ignore-not-found 2>/dev/null || true
  $OC delete pvc "$VM_NAME" -n "$TEST_NS" --ignore-not-found 2>/dev/null || true
  $OC delete volumesnapshot -n "$TEST_NS" --all --wait=false 2>/dev/null || true
  # Wait for PVCs to clear
  for i in $(seq 1 30); do
    PVC_COUNT=$($OC get pvc -n "$TEST_NS" --no-headers 2>/dev/null | grep -v golden | wc -l | tr -d ' ')
    [ "$PVC_COUNT" -eq 0 ] && break
    sleep 3
  done
}

create_golden_source() {
  echo "" | tee -a "$RESULTS_FILE"
  echo "--- Creating Golden Source PVC (6Gi) ---" | tee -a "$RESULTS_FILE"

  $OC apply -f - <<EOF
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataVolume
metadata:
  name: golden-source
  namespace: ${TEST_NS}
  annotations:
    cdi.kubevirt.io/storage.bind.immediate.requested: "true"
spec:
  source:
    registry:
      url: "docker://quay.io/containerdisks/fedora:latest"
  storage:
    accessModes: ["ReadWriteOnce"]
    resources:
      requests:
        storage: 6Gi
    storageClassName: gp3-csi
EOF

  echo "  Waiting for golden source import..."
  while true; do
    PHASE=$($OC get dv golden-source -n "$TEST_NS" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    PROGRESS=$($OC get dv golden-source -n "$TEST_NS" -o jsonpath='{.status.progress}' 2>/dev/null || echo "N/A")
    echo "    phase=$PHASE progress=$PROGRESS"
    [ "$PHASE" = "Succeeded" ] && break
    [ "$PHASE" = "Failed" ] && echo "  ❌ Import FAILED" && exit 1
    sleep 10
  done
  echo "  ✅ Golden source ready" | tee -a "$RESULTS_FILE"
}

deploy_vm_from_clone() {
  local TEST_NAME="$1"
  local VM_NAME="test-vm-$(date +%s)"

  echo "" | tee -a "$RESULTS_FILE"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" | tee -a "$RESULTS_FILE"
  echo "TEST: $TEST_NAME" | tee -a "$RESULTS_FILE"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" | tee -a "$RESULTS_FILE"

  echo "  StorageProfile cloneStrategy: $($OC get storageprofile gp3-csi -o jsonpath='{.status.cloneStrategy}' 2>/dev/null)" | tee -a "$RESULTS_FILE"

  $OC apply -f - <<EOF
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: ${VM_NAME}
  namespace: ${TEST_NS}
spec:
  running: true
  template:
    spec:
      domain:
        cpu:
          cores: 1
        devices:
          disks:
          - name: rootdisk
            disk:
              bus: virtio
        resources:
          requests:
            memory: 1Gi
      volumes:
      - name: rootdisk
        dataVolume:
          name: ${VM_NAME}
  dataVolumeTemplates:
  - metadata:
      name: ${VM_NAME}
    spec:
      source:
        pvc:
          name: golden-source
          namespace: ${TEST_NS}
      storage:
        accessModes: ["ReadWriteOnce"]
        resources:
          requests:
            storage: 6Gi
        storageClassName: gp3-csi
EOF

  # Measure clone time
  local CLONE_START=$(date +%s)
  while true; do
    DV_PHASE=$($OC get dv "$VM_NAME" -n "$TEST_NS" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    DV_PROGRESS=$($OC get dv "$VM_NAME" -n "$TEST_NS" -o jsonpath='{.status.progress}' 2>/dev/null || echo "N/A")
    ELAPSED=$(( $(date +%s) - CLONE_START ))
    echo "    Clone: phase=$DV_PHASE progress=$DV_PROGRESS elapsed=${ELAPSED}s"
    [ "$DV_PHASE" = "Succeeded" ] && break
    [ "$DV_PHASE" = "Failed" ] && echo "  ❌ Clone FAILED" | tee -a "$RESULTS_FILE" && cleanup_test_vm "$VM_NAME" && return
    sleep 5
  done
  local CLONE_END=$(date +%s)
  local CLONE_DUR=$((CLONE_END - CLONE_START))

  # Measure boot time
  for i in $(seq 1 60); do
    VMI_PHASE=$($OC get vmi "$VM_NAME" -n "$TEST_NS" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    echo "    VMI phase=$VMI_PHASE"
    [ "$VMI_PHASE" = "Running" ] && break
    sleep 5
  done
  local BOOT_END=$(date +%s)
  local BOOT_DUR=$((BOOT_END - CLONE_END))

  echo "" | tee -a "$RESULTS_FILE"
  echo "  ┌───────────────────────────────────────────┐" | tee -a "$RESULTS_FILE"
  echo "  │ $TEST_NAME" | tee -a "$RESULTS_FILE"
  echo "  │ Clone:  ${CLONE_DUR}s" | tee -a "$RESULTS_FILE"
  echo "  │ Boot:   ${BOOT_DUR}s" | tee -a "$RESULTS_FILE"
  echo "  │ Total:  $(( CLONE_DUR + BOOT_DUR ))s" | tee -a "$RESULTS_FILE"
  echo "  └───────────────────────────────────────────┘" | tee -a "$RESULTS_FILE"

  cleanup_test_vm "$VM_NAME"
}

# ---- Setup ----
echo ""
echo "--- Setting up test namespace ---"
$OC create namespace "$TEST_NS" --dry-run=client -o yaml | $OC apply -f -

# ---- Show baseline config ----
echo ""
echo "--- Current StorageProfile (gp3-csi) ---" | tee -a "$RESULTS_FILE"
$OC get storageprofile gp3-csi -o yaml 2>/dev/null | grep -A5 "status:" | tee -a "$RESULTS_FILE" || true

echo ""
echo "--- Current StorageClasses ---" | tee -a "$RESULTS_FILE"
for SC in $($OC get sc -o jsonpath='{.items[*].metadata.name}'); do
  DEFAULT=$($OC get sc "$SC" -o jsonpath='{.metadata.annotations.storageclass\.kubernetes\.io/is-default-class}' 2>/dev/null || echo "false")
  echo "  $SC (default=$DEFAULT)" | tee -a "$RESULTS_FILE"
done
echo ""

# ---- Create Golden Source (once) ----
create_golden_source

# =====================================================
# TEST 1: Baseline (snapshot clone, 3000 IOPS)
# =====================================================
deploy_vm_from_clone "Baseline (snapshot clone, 3000 IOPS)"

# =====================================================
# TEST 2: CSI Volume Clone (csi-clone strategy)
# =====================================================
echo "--- Setting cloneStrategy to csi-clone ---"
$OC patch storageprofile gp3-csi --type merge -p '{"spec":{"cloneStrategy":"csi-clone"}}' 2>/dev/null || \
  echo "  ⚠️  Could not patch StorageProfile"
sleep 5
echo "  Updated cloneStrategy: $($OC get storageprofile gp3-csi -o jsonpath='{.status.cloneStrategy}')"

deploy_vm_from_clone "CSI Volume Clone (csi-clone, 3000 IOPS)"

# =====================================================
# TEST 3: Host-Assisted (copy strategy)
# =====================================================
echo "--- Setting cloneStrategy to copy ---"
$OC patch storageprofile gp3-csi --type merge -p '{"spec":{"cloneStrategy":"copy"}}' 2>/dev/null || \
  echo "  ⚠️  Could not patch StorageProfile"
sleep 5
echo "  Updated cloneStrategy: $($OC get storageprofile gp3-csi -o jsonpath='{.status.cloneStrategy}')"

deploy_vm_from_clone "Host-Assisted Clone (copy, 3000 IOPS)"

# Reset cloneStrategy back to copy (recommended)
echo "--- Keeping cloneStrategy at copy (recommended for EBS) ---"

# ---- Final Cleanup ----
echo ""
echo "--- Final cleanup ---"
$OC delete dv golden-source -n "$TEST_NS" --ignore-not-found 2>/dev/null || true
$OC delete pvc golden-source -n "$TEST_NS" --ignore-not-found 2>/dev/null || true
$OC delete namespace "$TEST_NS" --wait=false 2>/dev/null || true

echo "" | tee -a "$RESULTS_FILE"
echo "=============================================" | tee -a "$RESULTS_FILE"
echo "Finished: $(date '+%Y-%m-%d %H:%M:%S %Z')" | tee -a "$RESULTS_FILE"
echo "Results: $RESULTS_FILE" | tee -a "$RESULTS_FILE"
echo "=============================================" | tee -a "$RESULTS_FILE"
