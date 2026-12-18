#!/bin/sh
# Copyright (c) 2026 The thenar authors
# SPDX-License-Identifier: MIT-0
#
# Start the helper at login and keep it running (a per-user launch agent), logging to
# ~/Library/Logs/thenar/helper.log. The built helper beside this script is copied to
# ~/Library/Application Support/thenar/, so the agent does not depend on where the checkout is. Run on the Mac the
# board is plugged into; run again after rebuilding the helper to install and restart it; "install-login-item.sh
# remove" takes the agent away (the copy stays). The helper takes no arguments: it finds the board by its USB identity
# on whichever USB port it is plugged into.
set -eu
label=org.thenar.helper
here=$(cd "$(dirname "$0")" && pwd)
plist="$HOME/Library/LaunchAgents/$label.plist"
logdir="$HOME/Library/Logs/thenar"
bindir="$HOME/Library/Application Support/thenar"
domain="gui/$(id -u)"

launchctl bootout "$domain/$label" 2>/dev/null || true
if [ "${1:-}" = remove ]; then
	rm -f "$plist"
	echo "removed $label"
	exit 0
fi
[ -x "$here/thenar-helper" ] || { echo "build the helper first: $here/build.sh" >&2; exit 2; }
mkdir -p "$logdir" "$bindir" "$HOME/Library/LaunchAgents"
cp "$here/thenar-helper" "$bindir/thenar-helper"
cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>$label</string>
	<key>ProgramArguments</key><array><string>$bindir/thenar-helper</string></array>
	<key>RunAtLoad</key><true/>
	<key>KeepAlive</key><true/>
	<key>ThrottleInterval</key><integer>10</integer>
	<key>StandardOutPath</key><string>$logdir/helper.log</string>
	<key>StandardErrorPath</key><string>$logdir/helper.log</string>
	<key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
PLIST
launchctl bootstrap "$domain" "$plist"
echo "started $label; log: $logdir/helper.log"
