#!/bin/sh

set -eu

CONFIG_DIR=${1:-/etc/containerd}
RUNSC_NETWORK=${2:-sandbox}
RUNSC_NVPROXY=${3:-false}
RUNSC_NET_RAW=${4:-false}
case "$RUNSC_NETWORK" in
  sandbox|host) ;;
  *)
    echo "[$(date +"%Y-%m-%d %H:%M:%S")] Unsupported runsc network mode: $RUNSC_NETWORK; expected sandbox or host." >&2
    exit 1
    ;;
esac
case "$RUNSC_NVPROXY" in
  true|false) ;;
  *)
    echo "[$(date +"%Y-%m-%d %H:%M:%S")] Invalid runsc nvproxy setting: $RUNSC_NVPROXY; expected true or false." >&2
    exit 1
    ;;
esac
case "$RUNSC_NET_RAW" in
  true|false) ;;
  *)
    echo "[$(date +"%Y-%m-%d %H:%M:%S")] Invalid runsc net-raw setting: $RUNSC_NET_RAW; expected true or false." >&2
    exit 1
    ;;
esac
CONFIG=$CONFIG_DIR/config.toml
SHIM_CONFIG="$CONFIG_DIR/runsc-gvisor.toml"
echo "[$(date +"%Y-%m-%d %H:%M:%S")] Requested runsc options: network=$RUNSC_NETWORK, nvproxy=$RUNSC_NVPROXY, net-raw=$RUNSC_NET_RAW."
if [ -n "${CONTAINERD_BINARY_PATH:-}" ]; then
  CONTAINERD="$CONTAINERD_BINARY_PATH/containerd"
else
  CONTAINERD=containerd
fi

if [ ! -f "$CONFIG" ] || [ -L "$CONFIG" ]; then
  echo "[$(date +"%Y-%m-%d %H:%M:%S")] Config file $CONFIG must exist and must not be a symlink." >&2
  exit 1
fi

# containerd's documented format puts the version before any other setting.
VERSION=$(awk '
  /^[[:space:]]*(#|$)/ { next }
  {
    line = $0
    sub(/[[:space:]]*#.*/, "", line)
    if (line !~ /^[[:space:]]*version[[:space:]]*=[[:space:]]*[+]?[0-9]+[[:space:]]*$/) exit 1
    sub(/^[^=]*=[[:space:]]*/, "", line)
    sub(/[[:space:]]*$/, "", line)
    print line
    found = 1
    exit
  }
  END { if (!found) exit 1 }
' "$CONFIG") || {
  echo "[$(date +"%Y-%m-%d %H:%M:%S")] Cannot determine config version: version must be the first setting in $CONFIG." >&2
  exit 1
}
if [ "$VERSION" -lt 2 ]; then
  echo "[$(date +"%Y-%m-%d %H:%M:%S")] Unsupported containerd config version $VERSION; version 2 or later is required." >&2
  exit 1
fi

ORIGINAL=$(mktemp "${TMPDIR:-/tmp}/gvisor-original.XXXXXX")
BASE_DUMP=
CURRENT_DUMP=
STAGED=
STAGED_DUMP=
BASE_FILTERED=
STAGED_FILTERED=
SHIM_STAGED=
SHIM_ORIGINAL=
cleanup() {
  rm -f "$ORIGINAL"
  [ -z "$BASE_DUMP" ] || rm -f "$BASE_DUMP"
  [ -z "$CURRENT_DUMP" ] || rm -f "$CURRENT_DUMP"
  [ -z "$STAGED" ] || rm -f "$STAGED"
  [ -z "$STAGED_DUMP" ] || rm -f "$STAGED_DUMP"
  [ -z "$BASE_FILTERED" ] || rm -f "$BASE_FILTERED"
  [ -z "$STAGED_FILTERED" ] || rm -f "$STAGED_FILTERED"
  [ -z "$SHIM_STAGED" ] || rm -f "$SHIM_STAGED"
  [ -z "$SHIM_ORIGINAL" ] || rm -f "$SHIM_ORIGINAL"
}
trap cleanup EXIT

cp -p "$CONFIG" "$ORIGINAL"
BASE_DUMP=$(mktemp "${TMPDIR:-/tmp}/gvisor-dump.XXXXXX")
"$CONTAINERD" --config "$CONFIG" config dump > "$BASE_DUMP"

# Inspect containerd's normalized TOML output, including imported settings.
runtime_status() {
  awk '
    /^[[:space:]]*\[/ {
      if (active && !valid) conflict = 1
      header = $0
      gsub(/[[:space:]\047"]/, "", header)
      modern = "[plugins.io.containerd.cri.v1.runtime"
      if (header == modern "]" || index(header, modern ".") == 1) modern_plugin = 1
      current = (header == modern ".containerd.runtimes.runsc]")
      legacy = (header == "[plugins.io.containerd.grpc.v1.cri.containerd.runtimes.runsc]")
      active = current || legacy
      if (active) {
        found = 1
        if (current) modern_found = 1
        valid = 0
      }
      next
    }
    active && /^[[:space:]]*runtime_type[[:space:]]*=/ {
      value = $0
      sub(/^[^=]*=[[:space:]]*/, "", value)
      sub(/[[:space:]]*$/, "", value)
      if (value == "\"io.containerd.runsc.v1\"" || value == "\047io.containerd.runsc.v1\047") valid = 1
    }
    END {
      if (active && !valid) conflict = 1
      if (conflict) print "conflict"
      else if (modern_plugin && !modern_found) print "absent"
      else if (found) print "configured"
      else print "absent"
    }
  ' "$1"
}

# Ignore the new handler when checking for unrelated changes in the effective config.
without_runsc() {
  awk '
    /^[[:space:]]*\[/ {
      header = $0
      gsub(/[[:space:]\047"]/, "", header)
      legacy = "[plugins.io.containerd.grpc.v1.cri.containerd.runtimes.runsc"
      current = "[plugins.io.containerd.cri.v1.runtime.containerd.runtimes.runsc"
      skip = (header == legacy "]" || index(header, legacy ".") == 1 ||
              header == current "]" || index(header, current ".") == 1)
    }
    !skip && $0 !~ /^[[:space:]]*$/ { print }
  ' "$1"
}

shim_options_status() {
  awk -v path="$SHIM_CONFIG" '
    /^[[:space:]]*\[/ {
      header = $0
      gsub(/[[:space:]\047"]/, "", header)
      active = (header == "[plugins.io.containerd.cri.v1.runtime.containerd.runtimes.runsc.options]" ||
                header == "[plugins.io.containerd.grpc.v1.cri.containerd.runtimes.runsc.options]")
      if (active) found++
      next
    }
    active && /^[[:space:]]*[^#[:space:]]/ {
      line = $0
      sub(/^[[:space:]]*/, "", line)
      key = line
      sub(/[[:space:]]*=.*/, "", key)
      sub(/^[^=]*=[[:space:]]*/, "", line)
      gsub(/^[\047"]|[\047"][[:space:]]*$/, "", line)
      if (key == "ConfigPath" && line == path) config = 1
      else if (key == "TypeUrl" && line == "io.containerd.runsc.v1.options") type = 1
      else other = 1
    }
    END {
      if (!found) print "absent"
      else if (found == 1 && config && type && !other) print "managed"
      else print "custom"
    }
  ' "$1"
}

if [ ! -d /run/systemd/system ]; then
  echo "[$(date +"%Y-%m-%d %H:%M:%S")] systemd must be running to restart containerd." >&2
  exit 1
fi
if ! SYSTEMD_INFO=$(systemctl --version); then
  echo "[$(date +"%Y-%m-%d %H:%M:%S")] Cannot determine the systemd version; systemctl is required to restart containerd." >&2
  exit 1
fi

CGROUP_FS=$(stat -f -c %T /sys/fs/cgroup) || {
  echo "[$(date +"%Y-%m-%d %H:%M:%S")] Cannot determine the host cgroup filesystem." >&2
  exit 1
}
SYSTEMD_CGROUP=false
case "$CGROUP_FS" in
  cgroup2fs)
    SYSTEMD_VERSION=$(printf '%s\n' "$SYSTEMD_INFO" | awk 'NR == 1 && $1 == "systemd" && $2 ~ /^[0-9]+$/ { print $2 }')
    if [ -z "$SYSTEMD_VERSION" ]; then
      echo "[$(date +"%Y-%m-%d %H:%M:%S")] Cannot determine the systemd version." >&2
      exit 1
    fi
    if [ "$SYSTEMD_VERSION" -lt 244 ]; then
      echo "[$(date +"%Y-%m-%d %H:%M:%S")] Warning: systemd $SYSTEMD_VERSION is older than 244; not enabling runsc systemd-cgroup. Containerd may reject v1 metrics on cgroup v2." >&2
    else
      SYSTEMD_CGROUP=true
    fi
    ;;
  tmpfs|cgroupfs) ;;
  *)
    echo "[$(date +"%Y-%m-%d %H:%M:%S")] Unsupported cgroup filesystem: $CGROUP_FS." >&2
    exit 1
    ;;
esac

echo "[$(date +"%Y-%m-%d %H:%M:%S")] Detected cgroup filesystem: $CGROUP_FS; selected systemd-cgroup=$SYSTEMD_CGROUP."

OPTIONS=$(shim_options_status "$BASE_DUMP")
CONFIGURE_SHIM=false
if [ "$SYSTEMD_CGROUP" = true ] || [ "$RUNSC_NETWORK" = host ] || [ "$RUNSC_NVPROXY" = true ] || [ "$RUNSC_NET_RAW" = true ] || [ "$OPTIONS" = managed ]; then
  CONFIGURE_SHIM=true
  case "$CONFIG_DIR" in
    /*) ;;
    *) echo "[$(date +"%Y-%m-%d %H:%M:%S")] The containerd config directory must be an absolute path." >&2; exit 1 ;;
  esac
  case "$CONFIG_DIR" in
    *[\"\\]*|*'
'*) echo "[$(date +"%Y-%m-%d %H:%M:%S")] Unsupported characters in containerd config directory: $CONFIG_DIR" >&2; exit 1 ;;
  esac
fi

STATUS=$(runtime_status "$BASE_DUMP")
case "$STATUS" in
  configured)
    if [ "$CONFIGURE_SHIM" != true ]; then
      if [ "$CGROUP_FS" = cgroup2fs ] && [ "$(shim_options_status "$BASE_DUMP")" != absent ]; then
        echo "[$(date +"%Y-%m-%d %H:%M:%S")] Warning: existing runsc options were retained and may still enable systemd-cgroup." >&2
      fi
      echo "[$(date +"%Y-%m-%d %H:%M:%S")] runsc runtime is already configured in $CONFIG; existing runtime options were left unchanged."
      exit 0
    fi
    ;;
  conflict)
    echo "[$(date +"%Y-%m-%d %H:%M:%S")] Conflicting runsc runtime configuration in $CONFIG or its imports." >&2
    exit 1
    ;;
esac

STAGED=$(mktemp "$CONFIG_DIR/.gvisor-config.XXXXXX")
STAGED_DUMP=$(mktemp "${TMPDIR:-/tmp}/gvisor-staged-dump.XXXXXX")
BASE_FILTERED=$(mktemp "${TMPDIR:-/tmp}/gvisor-base-filtered.XXXXXX")
STAGED_FILTERED=$(mktemp "${TMPDIR:-/tmp}/gvisor-staged-filtered.XXXXXX")
without_runsc "$BASE_DUMP" > "$BASE_FILTERED"

# Prefer an explicitly configured modern runtime over the legacy CRI plugin.
PLUGIN=$(awk '
  /^[[:space:]]*\[/ {
    header = $0
    sub(/[[:space:]]*#.*/, "", header)
    gsub(/[[:space:]]/, "", header)
    if (header ~ /^\[plugins\.("io\.containerd\.cri\.v1\.runtime"|\047io\.containerd\.cri\.v1\.runtime\047)(\.|\])/) modern = 1
    if (header ~ /^\[plugins\.("io\.containerd\.grpc\.v1\.cri"|\047io\.containerd\.grpc\.v1\.cri\047)(\.|\])/) legacy = 1
  }
  END {
    if (modern) print "io.containerd.cri.v1.runtime"
    else if (legacy) print "io.containerd.grpc.v1.cri"
    else exit 1
  }
' "$ORIGINAL") || {
  echo "[$(date +"%Y-%m-%d %H:%M:%S")] Cannot determine the CRI plugin from $CONFIG; an explicit plugin section is required." >&2
  exit 1
}

cp -p "$ORIGINAL" "$STAGED"
if [ "$STATUS" = absent ]; then
  printf '\n[plugins."%s".containerd.runtimes.runsc]\n  runtime_type = "io.containerd.runsc.v1"\n' "$PLUGIN" >> "$STAGED"
fi

if [ "$CONFIGURE_SHIM" = true ]; then
  # Do not replace runtime options supplied by the user or an imported config.
  case "$OPTIONS" in
    absent)
      printf '\n[plugins."%s".containerd.runtimes.runsc.options]\n  TypeUrl = "io.containerd.runsc.v1.options"\n  ConfigPath = "%s"\n' "$PLUGIN" "$SHIM_CONFIG" >> "$STAGED"
      ;;
    custom)
      echo "[$(date +"%Y-%m-%d %H:%M:%S")] Custom runsc options detected; manage this runtime separately. No options were changed." >&2
      exit 1
      ;;
  esac

  SHIM_STAGED=$(mktemp "$CONFIG_DIR/.gvisor-runsc.XXXXXX")
  {
    printf '[runsc_config]\n'
    if [ "$SYSTEMD_CGROUP" = true ]; then
      printf '  systemd-cgroup = "true"\n'
    fi
    printf '  network = "%s"\n' "$RUNSC_NETWORK"
    printf '  nvproxy = "%s"\n' "$RUNSC_NVPROXY"
    printf '  net-raw = "%s"\n' "$RUNSC_NET_RAW"
  } > "$SHIM_STAGED"
  chmod 644 "$SHIM_STAGED"
  if [ -e "$SHIM_CONFIG" ] || [ -L "$SHIM_CONFIG" ]; then
    if [ ! -f "$SHIM_CONFIG" ] || [ -L "$SHIM_CONFIG" ]; then
      echo "[$(date +"%Y-%m-%d %H:%M:%S")] Conflicting shim configuration at $SHIM_CONFIG; it was not changed." >&2
      exit 1
    fi
    SHIM_ORIGINAL=$(mktemp "${TMPDIR:-/tmp}/gvisor-shim-original.XXXXXX")
    cp -p "$SHIM_CONFIG" "$SHIM_ORIGINAL"
    # Only update the small configuration format owned by this installer.
    if ! awk '
      NR == 1 && $0 == "[runsc_config]" { header = 1; next }
      /^  systemd-cgroup = "true"$/ { systemd++; next }
      /^  network = "(sandbox|host)"$/ { network++; next }
      /^  nvproxy = "(true|false)"$/ { nvproxy++; next }
      /^  net-raw = "(true|false)"$/ { net_raw++; next }
      { invalid = 1 }
      END { exit !(header && !invalid && systemd <= 1 && network <= 1 && nvproxy <= 1 && net_raw <= 1 && (systemd || network || nvproxy || net_raw)) }
    ' "$SHIM_ORIGINAL"; then
      echo "[$(date +"%Y-%m-%d %H:%M:%S")] Conflicting shim configuration at $SHIM_CONFIG; it was not changed." >&2
      exit 1
    fi
  fi
fi

if ! "$CONTAINERD" --config "$STAGED" config dump > "$STAGED_DUMP"; then
  echo "[$(date +"%Y-%m-%d %H:%M:%S")] Containerd rejected the staged $PLUGIN configuration." >&2
  exit 1
fi
if [ "$(runtime_status "$STAGED_DUMP")" != "configured" ]; then
  echo "[$(date +"%Y-%m-%d %H:%M:%S")] The $PLUGIN configuration did not register the expected runsc runtime." >&2
  exit 1
fi
if [ "$CONFIGURE_SHIM" = true ] && [ "$(shim_options_status "$STAGED_DUMP")" != managed ]; then
  echo "[$(date +"%Y-%m-%d %H:%M:%S")] The staged configuration did not register the expected runsc shim options." >&2
  exit 1
fi
without_runsc "$STAGED_DUMP" > "$STAGED_FILTERED"
if ! cmp -s "$BASE_FILTERED" "$STAGED_FILTERED"; then
  echo "[$(date +"%Y-%m-%d %H:%M:%S")] The $PLUGIN configuration would change other containerd settings." >&2
  exit 1
fi

CURRENT_DUMP=$(mktemp "${TMPDIR:-/tmp}/gvisor-current-dump.XXXXXX")
"$CONTAINERD" --config "$CONFIG" config dump > "$CURRENT_DUMP"
if ! cmp -s "$CONFIG" "$ORIGINAL" || ! cmp -s "$BASE_DUMP" "$CURRENT_DUMP"; then
  echo "[$(date +"%Y-%m-%d %H:%M:%S")] The containerd configuration or its imports changed during validation." >&2
  exit 1
fi

if [ "$CONFIGURE_SHIM" = true ]; then
  if [ -n "$SHIM_ORIGINAL" ]; then
    if [ -L "$SHIM_CONFIG" ] || ! cmp -s "$SHIM_ORIGINAL" "$SHIM_CONFIG"; then
      echo "[$(date +"%Y-%m-%d %H:%M:%S")] Shim configuration changed during validation." >&2
      exit 1
    fi
    if ! cmp -s "$SHIM_STAGED" "$SHIM_CONFIG"; then
      mv "$SHIM_STAGED" "$SHIM_CONFIG"
    fi
  elif [ ! -e "$SHIM_CONFIG" ] && [ ! -L "$SHIM_CONFIG" ]; then
    if ! ln "$SHIM_STAGED" "$SHIM_CONFIG"; then
      echo "[$(date +"%Y-%m-%d %H:%M:%S")] Could not create $SHIM_CONFIG safely." >&2
      exit 1
    fi
  elif [ -L "$SHIM_CONFIG" ] || ! cmp -s "$SHIM_STAGED" "$SHIM_CONFIG"; then
    echo "[$(date +"%Y-%m-%d %H:%M:%S")] Shim configuration changed during validation." >&2
    exit 1
  fi
fi

mv "$STAGED" "$CONFIG"
echo "[$(date +"%Y-%m-%d %H:%M:%S")] Successfully configured runsc runtime in $CONFIG (CRI plugin: $PLUGIN)."
echo "[$(date +"%Y-%m-%d %H:%M:%S")] Configured runsc options: network=$RUNSC_NETWORK, nvproxy=$RUNSC_NVPROXY, net-raw=$RUNSC_NET_RAW, systemd-cgroup=$SYSTEMD_CGROUP."
if [ "$CONFIGURE_SHIM" = true ]; then
  echo "[$(date +"%Y-%m-%d %H:%M:%S")] runsc shim configuration: $SHIM_CONFIG."
fi
