# SPDX-License-Identifier: GPL-2.0-or-later
# Copyright (C) 2026 Pooya Parsa <pooya@pi0.io>
# /etc/profile.d/kw-term.sh: the console starts as "linux" (busybox init:
# vt102), without colors; the page's xterm.js and the CLI's host terminal
# are xterm-compatible.

case $TERM in linux|vt102|"") export TERM=xterm-256color ;; esac

# Use Claude Code's fullscreen interface on the terminal. Let PATH select
# the installed program or the first-use shim, and honor a user's override.
case $- in *i*)
	claude() { CLAUDE_CODE_NO_FLICKER=${CLAUDE_CODE_NO_FLICKER-1} command claude "$@"; }
esac
