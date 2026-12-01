# Login prompt: host name, working directory and git branch ("Login prompt" in the README)
# Installed to: /etc/profile.d/zz-edge-prompt.sh (by setup-prompt.sh, which replaces
# __EDGE_PROMPT_COLOR__ with the colour code of the host name)
#
# The name sorts after the other files in /etc/profile.d, so a PS1 one of them sets does
# not take over from this one.

# sh and ksh login shells read /etc/profile.d too; the escapes below are bash's
[ -n "$BASH_VERSION" ] || return 0

__edge_prompt_ref() {
  local b
  b=$(git branch --show-current 2>/dev/null)
  [ -n "$b" ] || b=$(git rev-parse --short HEAD 2>/dev/null)
  [ -n "$b" ] && printf " (%s)" "$b"
}
PS1="\[\e[1;__EDGE_PROMPT_COLOR__m\]\h\[\e[0m\]:\[\e[36m\]\w\[\e[0m\]"
PS1="$PS1\[\e[33m\]\$(__edge_prompt_ref)\[\e[0m\]\n\\$ "

# A login over SSH starts in /app instead of the home directory. /etc/bashrc reads this
# file for every interactive bash, so only a login shell still in the home directory
# moves; a shell opened from another directory stays there.
if shopt -q login_shell && [[ $- == *i* ]] && [ "$PWD" = "$HOME" ]; then
  cd /app 2>/dev/null || true
fi
