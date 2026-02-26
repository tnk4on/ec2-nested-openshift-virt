#!/usr/bin/env bash
# 3-Way VM Clone Benchmark: EBS (copy) vs EFS vs FSx OpenZFS
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/config.sh"
source "$SCRIPT_DIR/.upi-state.env"

export KUBECONFIG="${UPI_INSTALL_DIR}/auth/kubeconfig"
OC="${BIN_DIR}/oc"
RESULTS_FILE="${SCRIPT_DIR}/3way-benchmark-results.log"
NS="bench-test"
GOLDEN_SIZE="6Gi"
IMAGE_URL="docker://quay.io/containerdisks/fedora:latest"

log() { echo "$@" | tee -a "$RESULTS_FILE"; }

run_single_test() {
  local STORAGE_NAME="$1"
  local SC_NAME="$2"
  local VOLUME_MODE="$3"
  local ACCESS_MODE="$4"

  log ""
  log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  log "Test: $STORAGE_NAME (SC=$SC_NAME volumeMode=$VOLUME_MODE)"
  log "Start: $(date '+%H:%M:%S')"
  log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

  local GOLDEN_NAME="golden-${SC_NAME}"
  local VM_NAME="vm-${SC_NAME}"

  # Import golden source
  $OC apply -f - <<DVEOF
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataVolume
metadata:
  name: ${GOLDEN_NAME}
  namespace: ${NS}
  annotations:
    cdi.kubevirt.io/storage.bind.immediate.requested: "true"
spec:
  source:
    registry:
      url: "${IMAGE_URL}"
  storage:
    accessModes: ["${ACCESS_MODE}"]
    volumeMode: ${VOLUME_MODE}
    resources:
      requests:
        storage: ${GOLDEN_SIZE}
    storageClassName: ${SC_NAME}
DVEOF

  local IMPORT_START=$(date +%s)
  while true; do
    local PHASE=$($OC get dv "$GOLDEN_NAME" -n "$NS" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    local PROG=$($OC get dv "$GOLDEN_NAME" -n "$NS" -o jsonpath='{.status.progress}' 2>/dev/null || echo "N/A")
    echo "  Import: phase=$PHASE progress=$PROG"
    [ "$PHASE" = "Succeeded" ] && break
    [ "$PHASE" = "Failed" ] && log "  ❌ Import FAILED" && $OC -n "$NS" get events --sort-by='.lastTimestamp' | tail -5 && return 1
    sleep 10
  done
  local IMPORT_DUR=$(( $(date +%s) - IMPORT_START ))
  log "  Import: ${IMPORT_DUR}s"

  # Create VM with cloned DV
  $OC apply -f - <<VMEOF
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: ${VM_NAME}
  namespace: ${NS}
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
          name: ${GOLDEN_NAME}
          namespace: ${NS}
      storage:
        accessModes: ["${ACCESS_MODE}"]
        volumeMode: ${VOLUME_MODE}
        resources:
          requests:
            storage: ${GOLDEN_SIZE}
        storageClassName: ${SC_NAME}
VMEOF

  local CLONE_START=$(date +%s)
  while true; do
    local DV_PHASE=$($OC get dv "$VM_NAME" -n "$NS" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    local DV_PROG=$($OC get dv "$VM_NAME" -n "$NS" -o jsonpath='{.status.progress}' 2>/dev/null || echo "N/A")
    local EL=$(( $(date +%s) - CLONE_START ))
    echo "  Clone: phase=$DV_PHASE progress=$DV_PROG elapsed=${EL}s"
    [ "$DV_PHASE" = "Succeeded" ] && break
    [ "$DV_PHASE" = "Failed" ] && log "  ❌ Clone FAILED" && $OC -n "$NS" get events --sort-by='.lastTimestamp' | tail -10 && return 1
    sleep 5
  done
  local CLONE_END=$(date +%s)
  local CLONE_DUR=$((CLONE_END - CLONE_START))

  # Wait for VM Running
  local BOOT_TIMEOUT=120
  for i in $(seq 1 $BOOT_TIMEOUT); do
    local VMI=$($OC get vmi "$VM_NAME" -n "$NS" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    [ "$VMI" = "Running" ] && break
    [ "$VMI" = "Failed" ] && log "  ❌ VM Boot FAILED" && $OC -n "$NS" get events --sort-by='.lastTimestamp' --field-selector involvedObject.kind=VirtualMachineInstance | tail -5 && return 1
    sleep 3
  done
  local BOOT_END=$(date +%s)
  local BOOT_DUR=$((BOOT_END - CLONE_END))

  log ""
  log "  ┌───────────────────────────────────────────┐"
  log "  │ $STORAGE_NAME"
  log "  │ Import:     ${IMPORT_DUR}s"
  log "  │ Clone:      ${CLONE_DUR}s"
  log "  │ Boot:       ${BOOT_DUR}s"
  log "  │ Total:      $(( CLONE_DUR + BOOT_DUR ))s"
  log "  └───────────────────────────────────────────┘"

  # Cleanup
  echo "  Cleaning up..."
  $OC delete vm "$VM_NAME" -n "$NS" --ignore-not-found --wait=false
  sleep 5
  $OC delete dv "$VM_NAME" -n "$NS" --ignore-not-found --wait=false 2>/dev/null || true
  $OC delete pvc "$VM_NAME" -n "$NS" --ignore-not-found --wait=false 2>/dev/null || true
  $OC delete dv "$GOLDEN_NAME" -n "$NS" --ignore-not-found --wait=false 2>/dev/null || true
  $OC delete pvc "$GOLDEN_NAME" -n "$NS" --ignore-not-found --wait=false 2>/dev/null || true
  $OC delete volumesnapshot -n "$NS" --all --wait=false 2>/dev/null || true
  # Wait for PVCs to clear
  for j in $(seq 1 30); do
    local PVC_COUNT=$($OC get pvc -n "$NS" -l "!cdi.kubevirt.io/storage.import.importPodName" --no-headers 2>/dev/null | wc -l | tr -d ' ')
    [ "$PVC_COUNT" -eq 0 ] && break
    sleep 5
  done
  echo "  Cleanup done"
}

# ======== MAIN ========
echo "" > "$RESULTS_FILE"
log "============================================="
log "3-Way VM Clone Benchmark"
log "Started: $(date '+%Y-%m-%d %H:%M:%S %Z')"
log "============================================="

# Setup namespace
$OC create namespace "$NS" --dry-run=client -o yaml | $OC apply -f -

# Ensure EBS uses copy strategy
$OC patch storageprofile gp3-csi --type merge -p '{"spec":{"cloneStrategy":"copy"}}' 2>/dev/null || true

# ---- Test 1: EBS gp3 (copy) ----
run_single_test "EBS gp3 (copy, 3000 IOPS)" "gp3-csi" "Block" "ReadWriteOnce"

# ---- Test 2: EFS (Elastic) ----
run_single_test "EFS (Elastic throughput)" "efs-sc" "Filesystem" "ReadWriteMany"

# ---- Test 3: FSx OpenZFS ----
run_single_test "FSx OpenZFS (64 MB/s)" "fsx-openzfs-sc" "Filesystem" "ReadWriteMany"

log ""
log "============================================="
log "🏁 3-Way Benchmark Complete"
log "Finished: $(date '+%Y-%m-%d %H:%M:%S %Z')"
log "============================================="

# Cleanup namespace
$OC delete ns "$NS" --wait=false 2>/dev/null || true
