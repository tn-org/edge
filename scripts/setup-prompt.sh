#!/bin/bash
# Set the host name and the login prompt (safe to run any number of times)
#
# What the prompt shows, the two .env keys, why Session Manager needs ENV and how to take
# it off a host: "Login prompt" in the README.
#
# Steps:
#   1. Read EDGE_HOST_NAME, EDGE_PROMPT_COLOR and APP_ENV from .env and check them. A value
#      that is not accepted stops the script before anything is changed.
#   2. Set the host name, when EDGE_HOST_NAME is set and the host runs or boots under
#      another one.
#   3. Install prompt/zz-edge-prompt.sh into /etc/profile.d, with the colour filled in.
#   4. On a host with the SSM Agent, install prompt/edge-ssm-shell-env and the agent's
#      drop-in, and restart the agent when it does not run with the setting yet. Only a
#      run with a terminal restarts it; any other run says how to.
# A file is written only when its content, owner or mode differ, so a run with nothing to
# change writes nothing and restarts nothing.
#
# Usage: ./setup-prompt.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"

cd "$ROOT_DIR"

PROMPT_FILE=zz-edge-prompt.sh
PROMPT_PATH="/etc/profile.d/$PROMPT_FILE"
# The drop-in names this path in ENV=, so the two change together
SHELL_ENV_FILE=edge-ssm-shell-env
SHELL_ENV_PATH="/etc/$SHELL_ENV_FILE"
SSM_UNIT=amazon-ssm-agent.service
DROPIN_FILE=edge-login-shell.conf
DROPIN_DIR="/etc/systemd/system/$SSM_UNIT.d"
DROPIN_PATH="$DROPIN_DIR/$DROPIN_FILE"

# One key out of .env, read the way mode-lib.sh reads its own (first match, quotes and
# spaces stripped) rather than by sourcing the file, which would load its secrets as well
env_value() {
  [ -f .env ] || return 0
  sed -n "/^$1=/{s/^$1=//;p;q;}" .env | tr -d "\"' "
}

# Put one file in place, owned by root with mode 644, and say what happened, as
# setup-swap.sh does with its own. Returns 0 with placed set to installed, or to unchanged
# when the same content, owner and mode were there already and nothing was written.
# Returns 1 when a symlink stands in its place, which is left alone: install would replace
# it and undo a link to /dev/null put there to turn the file off. A directory or anything
# else that is not a regular file stops the script.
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

# ---- 1. Read and check .env -------------------------------------------------------
host_name="$(env_value EDGE_HOST_NAME)"
color="$(env_value EDGE_PROMPT_COLOR)"
app_env="$(env_value APP_ENV)"

color_from=EDGE_PROMPT_COLOR
if [ -z "$color" ]; then
  case "$app_env" in
    production) color=red ;;
    staging) color=yellow ;;
    *) color=green ;;
  esac
  color_from="APP_ENV=${app_env:-(unset)}"
fi
case "$color" in
  red) color_code=31 ;;
  green) color_code=32 ;;
  yellow) color_code=33 ;;
  blue) color_code=34 ;;
  magenta) color_code=35 ;;
  cyan) color_code=36 ;;
  white) color_code=37 ;;
  *)
    echo "EDGE_PROMPT_COLOR in .env must be red, green, yellow, blue, magenta, cyan, white or empty (got: $color); nothing was changed." >&2
    exit 1
    ;;
esac

# One lower-case RFC 1123 label only. hostnamectl may store any other name in a changed
# form, which would never match .env and would be set again on every run, and the prompt
# shows the name up to its first dot, so two hosts named a.x and a.y would look the same
name_re='^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'
if [ -n "$host_name" ] && ! [[ "$host_name" =~ $name_re ]]; then
  echo "EDGE_HOST_NAME in .env must be one host name label of at most 63 characters: lower-case letters, digits and hyphens, no dots (got: $host_name); nothing was changed." >&2
  exit 1
fi

# ---- 2. Host name -----------------------------------------------------------------
echo "Host name..."
if [ -z "$host_name" ]; then
  echo "  EDGE_HOST_NAME is empty: left as $(hostname)"
else
  # The name the host runs under and the one it boots with (/etc/hostname) are compared
  # both, because hostnamectl set-hostname sets the two together
  static_name=""
  if [ -f /etc/hostname ]; then
    static_name="$(tr -d '[:space:]' </etc/hostname)"
  fi
  if [ "$(hostname)" = "$host_name" ] && [ "$static_name" = "$host_name" ]; then
    echo "  Unchanged ($host_name)"
  else
    sudo hostnamectl set-hostname "$host_name"
    echo "  Set to $host_name; shells already open show it after logging in again"
  fi
fi

# ---- 3. Prompt --------------------------------------------------------------------
echo ""
echo "Installing the login prompt ($PROMPT_PATH, host name in $color from $color_from)..."
rendered="$(mktemp)"
trap 'rm -f "$rendered"' EXIT
sed "s/__EDGE_PROMPT_COLOR__/$color_code/" "$ROOT_DIR/prompt/$PROMPT_FILE" >"$rendered"
if place_file "$rendered" "$PROMPT_PATH" && [ "$placed" = installed ]; then
  echo "  Shells already open keep their prompt until they log in again"
fi

# ---- 4. Session Manager -----------------------------------------------------------
echo ""
echo "Making Session Manager shells bash login shells..."
ssm_state="$(systemctl show -p LoadState --value "$SSM_UNIT" 2>/dev/null || true)"
if [ "$ssm_state" != loaded ]; then
  echo "  $SSM_UNIT is not in use on this host (LoadState: ${ssm_state:-unknown}): skipped"
else
  echo "Installing $SHELL_ENV_PATH..."
  place_file "$ROOT_DIR/prompt/$SHELL_ENV_FILE" "$SHELL_ENV_PATH" || true

  echo "Installing $DROPIN_PATH..."
  sudo mkdir -p "$DROPIN_DIR"
  if place_file "$ROOT_DIR/systemd/$SSM_UNIT.d/$DROPIN_FILE" "$DROPIN_PATH"; then
    # Whether to reload and restart is read from systemd and from the running agent, not
    # from what this run wrote, so a run that stopped between the write and the restart is
    # finished by the next one. grep reads its input to the end (no -q): with pipefail an
    # early exit would fail the pipeline through SIGPIPE and pass for "not there".
    wanted="ENV=$SHELL_ENV_PATH"
    unit_has_env() {
      systemctl show -p Environment --value "$SSM_UNIT" | tr ' ' '\n' | grep -xF "$wanted" >/dev/null
    }
    if ! unit_has_env; then
      sudo systemctl daemon-reload
    fi
    main_pid="$(systemctl show -p MainPID --value "$SSM_UNIT")"
    if ! systemctl is-active --quiet "$SSM_UNIT" || [ "${main_pid:-0}" = 0 ]; then
      echo "  $SSM_UNIT is not running; the setting applies from its next start"
    elif sudo cat "/proc/$main_pid/environ" | tr '\0' '\n' | grep -xF "$wanted" >/dev/null; then
      echo "  $SSM_UNIT already runs with it"
    elif [ -t 0 ]; then
      # Sessions already open stay connected through the restart
      sudo systemctl restart "$SSM_UNIT"
      echo "  Restarted $SSM_UNIT; new sessions start as bash login shells"
    else
      # Without a terminal this run may itself be a Run Command, which the agent it
      # restarts is carrying out
      echo "  $SSM_UNIT was not restarted, because this run has no terminal"
      echo "  To apply it: sudo systemctl restart $SSM_UNIT, or run make host-apply from a Session Manager shell"
    fi
  fi
fi

echo ""
echo "Login prompt configured"
echo "Log in again to see it: the host name in $color, then the directory and the git branch"
