#!/bin/bash
# Keep docker's data where EDGE_DOCKER_DATA_ROOT in .env says (safe to run any number of times)
#
# What the key is for, and how to switch a host whose docker already keeps its data
# elsewhere: "Hosts with a second disk for /app" in the README.
#
# Steps:
#   1. Read EDGE_DOCKER_DATA_ROOT from .env and check it. Empty: nothing is done. A value
#      that is not accepted stops the script before anything is changed.
#   2. Find where docker keeps its data now: docker info while docker.service is active,
#      data-root in /etc/docker/daemon.json (or docker's default without one) while it is
#      stopped. While it is starting or stopping, nothing is changed.
#      When that is another directory and docker runs with it, or it holds data, nothing
#      is changed, the commands that switch by hand are printed and the script succeeds.
#   3. Set data-root in /etc/docker/daemon.json, keeping the file's other keys, and install
#      systemd/docker.service.d/edge-data-root.conf with the path filled in.
# docker is never restarted and no data is moved. A file is written only when it differs.
#
# Run by bootstrap-host.sh before it installs docker, and by host-apply.sh.
#
# Usage: ./setup-docker-data.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"

cd "$ROOT_DIR"

DAEMON_JSON=/etc/docker/daemon.json
DEFAULT_DATA_ROOT=/var/lib/docker
DOCKER_UNIT=docker.service
DROPIN_FILE=edge-data-root.conf
DROPIN_DIR="/etc/systemd/system/$DOCKER_UNIT.d"
DROPIN_PATH="$DROPIN_DIR/$DROPIN_FILE"

# One key out of .env as it is written there. Unlike env_value in setup-prompt.sh, quotes
# and spaces are kept, so that a value carrying them is refused rather than read as
# another path.
env_raw() {
  [ -f .env ] || return 0
  sed -n "/^$1=/{s/^$1=//;p;q;}" .env
}

# Put one file in place, owned by root with mode 644, as setup-prompt.sh does with its own.
# Returns 0 with placed set to installed, or to unchanged when the same content, owner and
# mode were there already and nothing was written. Returns 1 when a symlink stands in its
# place, which is left alone. A directory or anything else that is not a regular file
# stops the script.
# Called as an if condition, where set -e does not apply inside it, hence the explicit
# exits.
place_file() {
  local src="$1" dest="$2"
  if [ -L "$dest" ]; then
    echo "  $dest is a symlink (to $(readlink "$dest")): left as it is"
    return 1
  fi
  if [ -e "$dest" ] && [ ! -f "$dest" ]; then
    echo "$dest exists but is not a regular file; nothing was written to it." >&2
    echo "Move it out of the way, then run: make host-apply" >&2
    exit 1
  fi
  if [ -f "$dest" ] && cmp -s "$src" "$dest" \
    && [ "$(stat -c '%U:%G %a' "$dest")" = "root:root 644" ]; then
    placed=unchanged
    echo "  Unchanged"
  else
    # -T: dest is the file itself, never a directory to put src into
    sudo install -T -m 644 -o root -g root "$src" "$dest" || exit 1
    placed=installed
    echo "  Installed"
  fi
}

# A directory with anything in it. Read as root: docker keeps its data directory closed to
# other users. The trailing slash makes find look inside a symlink to a directory, which
# is how some hosts put /var/lib/docker on another disk.
holds_data() {
  sudo test -d "$1" && [ -n "$(sudo find "$1/" -mindepth 1 -maxdepth 1 -print -quit)" ]
}

# ---- 1. Read and check .env -------------------------------------------------------
data_root="$(env_raw EDGE_DOCKER_DATA_ROOT)"
if [ -z "$data_root" ]; then
  echo "EDGE_DOCKER_DATA_ROOT is empty: docker is left as it is"
  exit 0
fi
# The path also goes into a systemd drop-in, where a space would split it and % would be
# read as a specifier
path_re='^(/[A-Za-z0-9_][A-Za-z0-9_.-]*)+$'
if ! [[ "$data_root" =~ $path_re ]]; then
  echo "EDGE_DOCKER_DATA_ROOT in .env must be an absolute path of letters, digits, underscores, dots and hyphens, each part starting with a letter, digit or underscore, with no quotes or spaces (got: $data_root); nothing was changed." >&2
  exit 1
fi

# ---- 2. Where docker keeps its data now ---------------------------------------------
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

if sudo test -e "$DAEMON_JSON" && ! sudo test -f "$DAEMON_JSON"; then
  echo "$DAEMON_JSON exists but is not a regular file; nothing was changed." >&2
  echo "Move it out of the way, then run: make host-apply" >&2
  exit 1
fi
if sudo test -f "$DAEMON_JSON"; then
  sudo cat "$DAEMON_JSON" >"$work/current.json"
else
  : >"$work/current.json"
fi
# Prints data-root as the file has it (empty without one) and writes the file with
# data-root set and every other key kept. A file that is not a JSON object stops here:
# docker reads more than data-root from it, and none of that may be lost.
configured="$(python3 - "$work/current.json" "$data_root" "$work/daemon.json" "$DAEMON_JSON" <<'PY'
import json
import os
import sys

src, root, out, name = sys.argv[1:5]
with open(src) as f:
    text = f.read()
conf = {}
if text.strip():
    try:
        conf = json.loads(text)
    except ValueError as e:
        sys.exit(f"{name} is not valid JSON ({e}); nothing was changed.")
    if not isinstance(conf, dict):
        sys.exit(f"{name} does not hold a JSON object; nothing was changed.")
current = conf.get("data-root")
print(os.path.normpath(current) if isinstance(current, str) and current else "")
conf["data-root"] = root
with open(out, "w") as f:
    json.dump(conf, f, indent=2)
    f.write("\n")
PY
)"

running=0
# A unit that is not installed reads as inactive
state="$(systemctl show -p ActiveState --value "$DOCKER_UNIT" 2>/dev/null || true)"
case "$state" in
  active)
    running=1
    # Asked only while the service is active: with docker.socket listening, docker info
    # would start a stopped docker
    if ! current="$(sudo timeout 30 docker info --format '{{.DockerRootDir}}' 2>/dev/null)" \
      || [ -z "$current" ]; then
      echo "Warning: $DOCKER_UNIT is active, but docker info gave no data directory within 30 seconds; nothing was changed."
      echo "Check docker (sudo docker info), then run: make host-apply"
      exit 0
    fi
    ;;
  inactive|failed|"")
    current="${configured:-$DEFAULT_DATA_ROOT}"
    ;;
  *)
    # Starting or stopping: the daemon may already use a directory that is still empty,
    # and neither daemon.json nor docker info says which
    echo "Warning: $DOCKER_UNIT is $state; nothing was changed."
    echo "Once it has started or stopped, run: make host-apply"
    exit 0
    ;;
esac

in_use=""
if [ "$current" != "$data_root" ]; then
  if [ "$running" -eq 1 ]; then
    in_use="docker runs with its data in $current; nothing was changed, and docker is not restarted."
  elif holds_data "$current"; then
    in_use="docker would start with its data in $current, which holds data; nothing was changed."
  fi
fi
if [ -n "$in_use" ]; then
  echo "Warning: EDGE_DOCKER_DATA_ROOT in .env is $data_root, but $in_use"
  echo "Switching makes docker see only what is in $data_root. The images, containers, networks and volumes in $current stay on the disk but are no longer seen, so every container on this host has to be started again."
  echo "To switch by hand, at a time when every container on this host can stop (\"Hosts with a second disk for /app\" in the README):"
  echo "  sudo systemctl stop docker.socket docker.service"
  echo "  sudo mkdir -p $data_root"
  echo "  sudo cp -a $current/. $data_root/"
  echo "  sudo mv $current $current.old"
  echo "  $SCRIPT_DIR/setup-docker-data.sh"
  echo "  sudo systemctl start docker"
  echo "Leave out the cp to start from an empty $data_root. Once everything runs again, remove $current.old."
  exit 0
fi

# ---- 3. daemon.json and the drop-in -------------------------------------------------
echo "Setting data-root in $DAEMON_JSON..."
data_root_set=1
if [ "$configured" = "$data_root" ]; then
  echo "  Unchanged ($data_root)"
elif sudo test -L "$DAEMON_JSON"; then
  # install would replace the link rather than write to the file it points to
  data_root_set=0
  echo "  $DAEMON_JSON is a symlink (to $(sudo readlink "$DAEMON_JSON")): left as it is"
  echo "  Set \"data-root\": \"$data_root\" in the file it points to by hand, then run: make host-apply"
else
  mode=644
  if sudo test -f "$DAEMON_JSON"; then
    mode="$(sudo stat -c %a "$DAEMON_JSON")"
  fi
  sudo mkdir -p "$(dirname "$DAEMON_JSON")"
  sudo install -T -m "$mode" -o root -g root "$work/daemon.json" "$DAEMON_JSON"
  echo "  Set to $data_root"
fi

echo ""
echo "Installing $DROPIN_PATH..."
sed "s|__EDGE_DOCKER_DATA_ROOT__|$data_root|" "$ROOT_DIR/systemd/$DOCKER_UNIT.d/$DROPIN_FILE" >"$work/$DROPIN_FILE"
sudo mkdir -p "$DROPIN_DIR"
dropin_set=0
if place_file "$work/$DROPIN_FILE" "$DROPIN_PATH"; then
  dropin_set=1
  # Whether to reload is read from systemd, not from what this run wrote, so a run that
  # stopped between the two is finished by the next one. grep reads its input to the end
  # (no -q): with pipefail an early exit would fail the pipeline through SIGPIPE.
  if ! systemctl show -p RequiresMountsFor --value "$DOCKER_UNIT" | tr ' ' '\n' | grep -xF "$data_root" >/dev/null; then
    sudo systemctl daemon-reload
  fi
fi

echo ""
if [ "$data_root_set" -eq 0 ]; then
  echo "docker's data location is not set (see above)"
elif [ "$dropin_set" -eq 0 ]; then
  echo "docker's data location is $data_root, but $DROPIN_PATH is not edge's (see above), so nothing here keeps docker from starting before that volume is mounted"
elif [ "$running" -eq 1 ]; then
  echo "docker keeps its data in $data_root"
else
  echo "docker keeps its data in $data_root from its next start"
fi
