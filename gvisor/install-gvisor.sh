#!/bin/sh

INSTALL_PATH=${1:-/usr/bin}
RELEASE=${GVISOR_RELEASE:-latest}

CHECK_RUN_RESULT=$(which containerd)
EXPECTED_RESULT="$INSTALL_PATH/containerd"
if [ -z "$CHECK_RUN_RESULT" ]; then
  echo "[$(date +"%Y-%m-%d %H:%M:%S")] containerd not found in PATH. Exiting."
  exit 1
elif [ "$CHECK_RUN_RESULT" != "$EXPECTED_RESULT" ]; then
  echo "[$(date +"%Y-%m-%d %H:%M:%S")] containerd found at $CHECK_RUN_RESULT, expected $EXPECTED_RESULT. Exiting."
  exit 1
fi

(
  set -e
  ARCH=$(uname -m)
  URL=https://storage.googleapis.com/gvisor/releases/release/${RELEASE}/${ARCH}
  wget ${URL}/gvisor.tar.zstd ${URL}/gvisor.tar.zstd.sha512
  sha512sum -c gvisor.tar.zstd.sha512
  sudo tar --zstd -xf gvisor.tar.zstd -C "$INSTALL_PATH"
  rm -f gvisor.tar.zstd gvisor.tar.zstd.sha512
)

echo "[$(date +"%Y-%m-%d %H:%M:%S")] Successfully installed gvisor to $INSTALL_PATH."
