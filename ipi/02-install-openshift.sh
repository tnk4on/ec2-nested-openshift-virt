#!/usr/bin/env bash
set -e

source "$(dirname "$0")/config.sh"

BIN_DIR="$(dirname "$0")/bin"
INSTALL_DIR="$(dirname "$0")/install-dir"

mkdir -p "$BIN_DIR"

# Detect local architecture for binary download
detect_url_base() {
    case "$(uname -m)" in
        arm64|aarch64) echo "https://mirror.openshift.com/pub/openshift-v4/aarch64/clients/ocp/$OCP_VERSION" ;;
        x86_64|amd64)  echo "https://mirror.openshift.com/pub/openshift-v4/x86_64/clients/ocp/$OCP_VERSION" ;;
        *) echo "Error: Unsupported architecture: $(uname -m)" >&2; exit 1 ;;
    esac
}

detect_suffix() {
    case "$(uname -s)/$(uname -m)" in
        Darwin/arm64|Darwin/aarch64) echo "mac-arm64" ;;
        Darwin/x86_64|Darwin/amd64)  echo "mac" ;;
        Linux/aarch64|Linux/arm64)   echo "linux-arm64" ;;
        Linux/x86_64|Linux/amd64)    echo "linux" ;;
        *) echo "Error: Unsupported platform: $(uname -s)/$(uname -m)" >&2; exit 1 ;;
    esac
}

# Download openshift-install if not present
if [ ! -f "$BIN_DIR/openshift-install" ]; then
    URL_BASE=$(detect_url_base)
    SUFFIX=$(detect_suffix)
    echo "Downloading openshift-install (${SUFFIX})..."
    echo "  Tip: You can also place a binary from https://console.redhat.com/openshift/install/pull-secret into bin/"
    cd "$BIN_DIR"
    curl -sSL "${URL_BASE}/openshift-install-${SUFFIX}.tar.gz" | tar -xzf - openshift-install
    chmod +x openshift-install
    xattr -c openshift-install 2>/dev/null || true
    cd - >/dev/null
fi

# Download oc/kubectl if not present
if [ ! -f "$BIN_DIR/oc" ]; then
    URL_BASE=$(detect_url_base)
    SUFFIX=$(detect_suffix)
    echo "Downloading oc/kubectl (${SUFFIX})..."
    cd "$BIN_DIR"
    curl -sSL "${URL_BASE}/openshift-client-${SUFFIX}.tar.gz" | tar -xzf - oc kubectl
    chmod +x oc kubectl
    xattr -c oc kubectl 2>/dev/null || true
    cd - >/dev/null
fi

# Verify installer is executable
if ! "$BIN_DIR/openshift-install" version &>/dev/null; then
    echo "Error: bin/openshift-install is not executable."
    echo "Please place a valid binary (downloaded from https://console.redhat.com) into bin/openshift-install"
    exit 1
fi

# Verify install-config.yaml exists
if [ ! -f "$INSTALL_DIR/install-config.yaml" ]; then
    echo "Error: $INSTALL_DIR/install-config.yaml not found."
    echo "Please run 01-find-cheapest-spot.sh first."
    exit 1
fi

REGION=$(cat "$(dirname "$0")/.cheapest_region")

echo "================================================="
echo "Starting OpenShift SNO IPI Installation"
echo "Region: $REGION"
echo "$("$BIN_DIR/openshift-install" version | head -1)"
echo "================================================="

# Backup install-config.yaml before it gets consumed by openshift-install
# (openshift-install deletes install-config.yaml during create cluster)
if [ -f "$INSTALL_DIR/install-config.yaml" ]; then
    TIMESTAMP=$(date +%Y%m%d-%H%M%S)
    cp "$INSTALL_DIR/install-config.yaml" "$INSTALL_DIR/install-config.yaml.bak"
    cp "$INSTALL_DIR/install-config.yaml" "$INSTALL_DIR/install-config.yaml.bak.${TIMESTAMP}"
    echo "✅ install-config.yaml backed up:"
    echo "   $INSTALL_DIR/install-config.yaml.bak"
    echo "   $INSTALL_DIR/install-config.yaml.bak.${TIMESTAMP}"
fi

"$BIN_DIR/openshift-install" create cluster --dir="$INSTALL_DIR" --log-level=info

echo "================================================="
echo "✅ OpenShift SNO Installation Completed!"
echo ""
echo "KUBECONFIG: $INSTALL_DIR/auth/kubeconfig"
echo "Console URL: https://console-openshift-console.apps.${CLUSTER_NAME}.${BASE_DOMAIN}"
echo ""
echo "Next steps:"
echo "  ./03-post-install-nested-virt.sh  # Enable NestedVirtualization on EC2"
echo "  ./04-post-install-reduce-iops.sh  # Reduce EBS IOPS to save cost"
echo "================================================="
