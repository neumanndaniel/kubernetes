#!/bin/sh

set -eu

cp /install-gvisor.sh /k8s-node
cp /add-runsc-runtime.sh /k8s-node

/usr/bin/nsenter -m/proc/1/ns/mnt -- chmod u+x /tmp/gvisor/install-gvisor.sh
/usr/bin/nsenter -m/proc/1/ns/mnt /tmp/gvisor/install-gvisor.sh "$CONTAINERD_BINARY_PATH" "$GVISOR_RELEASE"
/usr/bin/nsenter -m/proc/1/ns/mnt -- chmod u+x /tmp/gvisor/add-runsc-runtime.sh
/usr/bin/nsenter -m/proc/1/ns/mnt /tmp/gvisor/add-runsc-runtime.sh "$CONTAINERD_CONFIG_PATH" "${RUNSC_NETWORK:-sandbox}" "${RUNSC_NVPROXY:-false}" "${RUNSC_NET_RAW:-false}"
/usr/bin/nsenter -m/proc/1/ns/mnt -- systemctl restart containerd

echo "[$(date +"%Y-%m-%d %H:%M:%S")] Successfully installed gvisor and restarted containerd on node ${NODE_NAME}."

sleep infinity
