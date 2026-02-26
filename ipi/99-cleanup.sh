#!/usr/bin/env bash
set -e

source "$(dirname "$0")/config.sh"

echo "================================================="
echo "WARNING: This will destroy the entire OpenShift cluster ($CLUSTER_NAME)"
echo "================================================="
read -p "Are you sure? (y/N) " -n 1 -r
echo

if [[ $REPLY =~ ^[Yy]$ ]]; then
    REGION=$(cat "${SCRIPT_DIR}/.cheapest_region" 2>/dev/null || echo "")
    INFRA_ID=$(jq -r '.infraID' "${IPI_INSTALL_DIR}/metadata.json" 2>/dev/null || echo "")

    # ---- Clean up EFS (if created) ----
    if [ -f "${SCRIPT_DIR}/.ipi-efs-state.env" ]; then
        source "${SCRIPT_DIR}/.ipi-efs-state.env"

        if [ -n "$REGION" ]; then
          echo ""
          echo "--- Cleaning up EFS ---"
          if [ -n "$EFS_FS_ID" ]; then
            echo "Deleting EFS: $EFS_FS_ID"
            # Delete mount targets first
            MT_IDS=$(aws efs describe-mount-targets --region "$REGION" --file-system-id "$EFS_FS_ID" \
              --query 'MountTargets[*].MountTargetId' --output text 2>/dev/null || true)
            for MT in $MT_IDS; do
              aws efs delete-mount-target --region "$REGION" --mount-target-id "$MT" 2>/dev/null || true
              echo "  Deleted mount target: $MT"
            done
            # Wait for mount targets to be deleted
            sleep 15
            aws efs delete-file-system --region "$REGION" --file-system-id "$EFS_FS_ID" 2>/dev/null || true
            echo "  ✅ EFS deleted"
          fi

          if [ -n "$EFS_SG_ID" ]; then
            echo "Deleting EFS SG: $EFS_SG_ID"
            aws ec2 delete-security-group --region "$REGION" --group-id "$EFS_SG_ID" 2>/dev/null || true
            echo "  ✅ EFS SG deleted"
          fi

          # ---- Clean up Ceph EBS volumes (if created) ----
          if [ -n "$CEPH_VOLUME_IDS" ]; then
            echo ""
            echo "--- Cleaning up Ceph OSD volumes ---"
            IFS=',' read -ra VIDS <<< "$CEPH_VOLUME_IDS"
            for VID in "${VIDS[@]}"; do
              echo "Detaching and deleting volume: $VID"
              aws ec2 detach-volume --region "$REGION" --volume-id "$VID" --force 2>/dev/null || true
            done
            sleep 10
            for VID in "${VIDS[@]}"; do
              aws ec2 delete-volume --region "$REGION" --volume-id "$VID" 2>/dev/null || true
            done
            echo "  ✅ Ceph OSD volumes deleted"
          fi
        fi

        rm -f "${SCRIPT_DIR}/.ipi-efs-state.env"
    fi

    # ---- Clean up EventBridge schedules (if any) ----
    if [ -n "$REGION" ]; then
      SCHEDULES=$(aws scheduler list-schedules --region "$REGION" --group-name "sno-cleanup" \
        --query 'Schedules[*].Name' --output text 2>/dev/null || true)
      if [ -n "$SCHEDULES" ]; then
        echo ""
        echo "--- Cancelling EventBridge schedules ---"
        for NAME in $SCHEDULES; do
          aws scheduler delete-schedule --region "$REGION" \
            --group-name "sno-cleanup" --name "$NAME" 2>/dev/null || true
          echo "  Deleted: $NAME"
        done
      fi
    fi

    # ---- Clean up IAM users created by OpenShift CCO ----
    if [ -n "$INFRA_ID" ]; then
      echo ""
      echo "--- Cleaning up IAM users (CCO) ---"
      CCO_USERS=$(aws iam list-users \
        --query "Users[?starts_with(UserName,'${INFRA_ID}-')].UserName" \
        --output text 2>/dev/null || true)
      if [ -n "$CCO_USERS" ]; then
        for USER in $CCO_USERS; do
          for KEY in $(aws iam list-access-keys --user-name "$USER" \
            --query 'AccessKeyMetadata[*].AccessKeyId' --output text 2>/dev/null); do
            aws iam delete-access-key --user-name "$USER" --access-key-id "$KEY" 2>/dev/null || true
          done
          for POLICY in $(aws iam list-user-policies --user-name "$USER" \
            --query 'PolicyNames[*]' --output text 2>/dev/null); do
            aws iam delete-user-policy --user-name "$USER" --policy-name "$POLICY" 2>/dev/null || true
          done
          aws iam delete-user --user-name "$USER" 2>/dev/null || true
          echo "  Deleted: $USER"
        done
      else
        echo "  No CCO users found."
      fi
    fi

    # ---- IPI destroy (handles VPC, instances, NLB, DNS, etc.) ----
    echo ""
    echo "--- Running openshift-install destroy cluster ---"
    "$BIN_DIR/openshift-install" destroy cluster --dir="$IPI_INSTALL_DIR" --log-level=info
    
    echo "Cleanup complete."
    rm -f "${SCRIPT_DIR}/.cheapest_region"
else
    echo "Aborted."
fi
