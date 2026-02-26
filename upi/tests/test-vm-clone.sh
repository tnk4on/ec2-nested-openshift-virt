#!/usr/bin/env bash
set -e

# =============================================================================
# VM Clone Performance Testing Script
# Tests different cloning strategies and storage configurations
# =============================================================================

source "$(dirname "$0")/config.sh"
source "$(dirname "$0")/.upi-state.env"

REGION="$CHEAPEST_REGION"
export KUBECONFIG="${UPI_INSTALL_DIR}/auth/kubeconfig"
OC="${BIN_DIR}/oc"

RESULTS_FILE="$(dirname "$0")/clone-test-results.log"
TEST_NS="clone-test"

echo "=============================================" | tee "$RESULTS_FILE"
echo "VM Clone Performance Test" | tee -a "$RESULTS_FILE"
echo "Started: $(date '+%Y-%m-%d %H:%M:%S %Z')" | tee -a "$RESULTS_FILE"
echo "=============================================" | tee -a "$RESULTS_FILE"

# ---- Helper Functions ----

cleanup_test_vm() {
  echo "  Cleaning up test resources..."
  $OC delete vm test-vm -n "$TEST_NS" --ignore-not-found --wait=false 2>/dev/null || true
  # Wait for VM to actually terminate so DV/PVC can be freed
  for i in $(seq 1 30); do
    VM_COUNT=$($OC get vm -n "$TEST_NS" --no-headers 2>/dev/null | wc -l | tr -d ' ')
    [ "$VM_COUNT" -eq 0 ] && break
    sleep 3
  done
  $OC delete dv test-vm -n "$TEST_NS" --ignore-not-found --wait=true --timeout=60s 2>/dev/null || true
  $OC delete pvc test-vm -n "$TEST_NS" --ignore-not-found --wait=true --timeout=60s 2>/dev/null || true
  # Wait for PVCs associated with the VM to be released
  for i in $(seq 1 20); do
    REMAINING=$($OC get pvc -n "$TEST_NS" --no-headers 2>/dev/null | grep -c test-vm || true)
    [ "$REMAINING" -eq 0 ] && break
    sleep 5
  done
  # Delete any leftover VolumeSnapshots
  $OC delete volumesnapshot -n "$TEST_NS" --all --wait=false 2>/dev/null || true
  echo "  ✅ Cleanup complete"
}

create_golden_source() {
  echo "  Creating golden source DataVolume (Fedora cloud image via registry)..."
  $OC apply -f - <<'EOF'
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataVolume
metadata:
  name: golden-source
  namespace: clone-test
  annotations:
    cdi.kubevirt.io/storage.bind.immediate.requested: "true"
spec:
  source:
    registry:
      url: "docker://quay.io/containerdisks/fedora:latest"
  storage:
    accessModes:
    - ReadWriteOnce
    volumeMode: Block
    resources:
      requests:
        storage: 6Gi
    storageClassName: gp3-csi
EOF

  echo "  Waiting for golden source import to complete..."
  local IMPORT_START=$(date +%s)
  while true; do
    PHASE=$($OC get dv golden-source -n "$TEST_NS" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    PROGRESS=$($OC get dv golden-source -n "$TEST_NS" -o jsonpath='{.status.progress}' 2>/dev/null || echo "N/A")
    echo "    DV phase=$PHASE progress=$PROGRESS"
    [ "$PHASE" = "Succeeded" ] && break
    if [ "$PHASE" = "Failed" ]; then
      echo "  ❌ Golden source import failed!"
      $OC describe dv golden-source -n "$TEST_NS"
      $OC get events -n "$TEST_NS" --sort-by='.lastTimestamp' | tail -20
      return 1
    fi
    sleep 10
  done
  local IMPORT_END=$(date +%s)
  local IMPORT_DUR=$((IMPORT_END - IMPORT_START))
  echo "  ✅ Golden source ready in ${IMPORT_DUR}s" | tee -a "$RESULTS_FILE"
}

deploy_vm_from_clone() {
  local TEST_NAME="$1"
  echo ""
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" | tee -a "$RESULTS_FILE"
  echo "Test: $TEST_NAME" | tee -a "$RESULTS_FILE"
  echo "Start: $(date '+%Y-%m-%d %H:%M:%S %Z')" | tee -a "$RESULTS_FILE"
  echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" | tee -a "$RESULTS_FILE"

  # Get current StorageProfile cloneStrategy
  local CLONE_STRATEGY=$($OC get storageprofile gp3-csi -o jsonpath='{.status.cloneStrategy}' 2>/dev/null || echo "unknown")
  echo "  Current cloneStrategy: $CLONE_STRATEGY" | tee -a "$RESULTS_FILE"

  # Check VolumeSnapshotClass
  local VSC=$($OC get volumesnapshotclass --no-headers 2>/dev/null | awk '{print $1}' | tr '\n' ',' | sed 's/,$//')
  echo "  VolumeSnapshotClasses: ${VSC:-none}" | tee -a "$RESULTS_FILE"

  local TOTAL_START=$(date +%s)

  # Create VM with cloned DataVolume
  echo "  Creating VM with cloned DataVolume..."
  $OC apply -f - <<'EOF'
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: test-vm
  namespace: clone-test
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
          name: test-vm
  dataVolumeTemplates:
  - metadata:
      name: test-vm
    spec:
      source:
        pvc:
          name: golden-source
          namespace: clone-test
      storage:
        accessModes:
        - ReadWriteOnce
        volumeMode: Block
        resources:
          requests:
            storage: 6Gi
        storageClassName: gp3-csi
EOF

  # Measure DV clone time
  local CLONE_START=$(date +%s)
  echo "  Waiting for DataVolume clone to complete..."
  local LAST_PHASE=""
  while true; do
    DV_PHASE=$($OC get dv test-vm -n "$TEST_NS" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    DV_PROGRESS=$($OC get dv test-vm -n "$TEST_NS" -o jsonpath='{.status.progress}' 2>/dev/null || echo "N/A")
    if [ "$DV_PHASE" != "$LAST_PHASE" ]; then
      echo "    DV phase=$DV_PHASE progress=$DV_PROGRESS ($(( $(date +%s) - CLONE_START ))s)"
      LAST_PHASE="$DV_PHASE"
    fi
    [ "$DV_PHASE" = "Succeeded" ] && break
    if [ "$DV_PHASE" = "Failed" ]; then
      echo "  ❌ Clone failed!" | tee -a "$RESULTS_FILE"
      $OC describe dv test-vm -n "$TEST_NS" | tail -30
      $OC get events -n "$TEST_NS" --sort-by='.lastTimestamp' | tail -20
      return 1
    fi
    sleep 3
  done
  local CLONE_END=$(date +%s)
  local CLONE_DUR=$((CLONE_END - CLONE_START))

  # Measure VM ready time
  echo "  Waiting for VM to reach Running..."
  while true; do
    VM_STATUS=$($OC get vmi test-vm -n "$TEST_NS" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    [ "$VM_STATUS" = "Running" ] && break
    sleep 3
  done
  local VM_READY=$(date +%s)
  local VM_DUR=$((VM_READY - CLONE_END))
  local TOTAL_DUR=$((VM_READY - TOTAL_START))

  echo "" | tee -a "$RESULTS_FILE"
  echo "  ┌─────────────────────────────────────────┐" | tee -a "$RESULTS_FILE"
  echo "  │ Results: $TEST_NAME" | tee -a "$RESULTS_FILE"
  echo "  │ Clone Strategy:     $CLONE_STRATEGY" | tee -a "$RESULTS_FILE"
  echo "  │ DV Clone Time:      ${CLONE_DUR}s" | tee -a "$RESULTS_FILE"
  echo "  │ VM Boot Time:       ${VM_DUR}s" | tee -a "$RESULTS_FILE"
  echo "  │ Total (Clone+Boot): ${TOTAL_DUR}s" | tee -a "$RESULTS_FILE"
  echo "  └─────────────────────────────────────────┘" | tee -a "$RESULTS_FILE"
  echo "" | tee -a "$RESULTS_FILE"

  # Cleanup for next test
  cleanup_test_vm
}

# ---- Setup ----
echo ""
echo "--- Setting up test namespace ---"
$OC create namespace "$TEST_NS" --dry-run=client -o yaml | $OC apply -f -

# ---- Show baseline config ----
echo ""
echo "--- Current StorageProfile (gp3-csi) ---" | tee -a "$RESULTS_FILE"
$OC get storageprofile gp3-csi -o jsonpath='{.status}' 2>/dev/null | python3 -m json.tool | tee -a "$RESULTS_FILE"

echo ""
echo "--- Current VolumeSnapshotClasses ---" | tee -a "$RESULTS_FILE"
$OC get volumesnapshotclass 2>/dev/null | tee -a "$RESULTS_FILE"
echo ""

# ---- Show current EBS IOPS ----
echo "--- Current EBS Volume Config ---" | tee -a "$RESULTS_FILE"
IFS=',' read -ra MASTER_IDS_ARRAY <<< "$MASTER_INSTANCE_IDS"
for IID in "${MASTER_IDS_ARRAY[@]}"; do
  VOLUME_ID=$(aws ec2 describe-instances --region "$REGION" --instance-ids "$IID" \
    --query 'Reservations[0].Instances[0].BlockDeviceMappings[0].Ebs.VolumeId' --output text)
  IOPS=$(aws ec2 describe-volumes --region "$REGION" --volume-ids "$VOLUME_ID" \
    --query 'Volumes[0].Iops' --output text)
  THROUGHPUT=$(aws ec2 describe-volumes --region "$REGION" --volume-ids "$VOLUME_ID" \
    --query 'Volumes[0].Throughput' --output text)
  echo "  $VOLUME_ID: IOPS=$IOPS Throughput=${THROUGHPUT}MB/s" | tee -a "$RESULTS_FILE"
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
echo ""
echo "--- Setting cloneStrategy to csi-clone ---"
$OC patch storageprofile gp3-csi --type merge -p '{"spec":{"cloneStrategy":"csi-clone"}}' 2>/dev/null || \
  echo "  ⚠️  Could not patch StorageProfile"
sleep 5
echo "  Updated cloneStrategy: $($OC get storageprofile gp3-csi -o jsonpath='{.status.cloneStrategy}')"

deploy_vm_from_clone "CSI Clone (csi-clone, 3000 IOPS)"

# Reset cloneStrategy back to snapshot
echo "--- Resetting cloneStrategy to snapshot ---"
$OC patch storageprofile gp3-csi --type merge -p '{"spec":{"cloneStrategy":"snapshot"}}' 2>/dev/null || true
sleep 5

# =====================================================
# TEST 3: Host-Assisted Clone (copy strategy, no snapshot)
# =====================================================
echo ""
echo "--- Setting cloneStrategy to copy (host-assisted) ---"
$OC patch storageprofile gp3-csi --type merge -p '{"spec":{"cloneStrategy":"copy"}}' 2>/dev/null || \
  echo "  ⚠️  Could not patch StorageProfile"
sleep 5
echo "  Updated cloneStrategy: $($OC get storageprofile gp3-csi -o jsonpath='{.status.cloneStrategy}')"

deploy_vm_from_clone "Host-Assisted Clone (copy, 3000 IOPS)"

# Reset cloneStrategy back to snapshot
echo "--- Resetting cloneStrategy to snapshot ---"
$OC patch storageprofile gp3-csi --type merge -p '{"spec":{"cloneStrategy":"snapshot"}}' 2>/dev/null || true
sleep 5

# =====================================================
# TEST 4: Higher IOPS (snapshot clone, 6000 IOPS / 500 MB/s)
# =====================================================
echo ""
echo "--- Increasing EBS IOPS to 6000 / Throughput to 500 ---"
for IID in "${MASTER_IDS_ARRAY[@]}"; do
  VOLUME_ID=$(aws ec2 describe-instances --region "$REGION" --instance-ids "$IID" \
    --query 'Reservations[0].Instances[0].BlockDeviceMappings[0].Ebs.VolumeId' --output text)
  echo "  Modifying $VOLUME_ID: IOPS=6000, Throughput=500"
  aws ec2 modify-volume --region "$REGION" --volume-id "$VOLUME_ID" \
    --iops 6000 --throughput 500 > /dev/null 2>&1 || echo "  ⚠️  modify-volume failed (cooldown period?)"
done
echo "  Waiting 30s for volume modification to apply..."
sleep 30

deploy_vm_from_clone "Snapshot Clone + High IOPS (6000/500)"

# Revert IOPS back
echo "--- Reverting IOPS to 3000/125 ---"
for IID in "${MASTER_IDS_ARRAY[@]}"; do
  VOLUME_ID=$(aws ec2 describe-instances --region "$REGION" --instance-ids "$IID" \
    --query 'Reservations[0].Instances[0].BlockDeviceMappings[0].Ebs.VolumeId' --output text)
  aws ec2 modify-volume --region "$REGION" --volume-id "$VOLUME_ID" \
    --iops 3000 --throughput 125 > /dev/null 2>&1 || true
done

# ---- Final Cleanup ----
echo ""
echo "--- Final cleanup ---"
$OC delete dv golden-source -n "$TEST_NS" --ignore-not-found 2>/dev/null || true
$OC delete pvc golden-source -n "$TEST_NS" --ignore-not-found 2>/dev/null || true
$OC delete namespace "$TEST_NS" --wait=false 2>/dev/null || true

# ---- Summary ----
echo "" | tee -a "$RESULTS_FILE"
echo "=============================================" | tee -a "$RESULTS_FILE"
echo "🏁 All Tests Complete" | tee -a "$RESULTS_FILE"
echo "Finished: $(date '+%Y-%m-%d %H:%M:%S %Z')" | tee -a "$RESULTS_FILE"
echo "Results: $RESULTS_FILE" | tee -a "$RESULTS_FILE"
echo "=============================================" | tee -a "$RESULTS_FILE"
