#!/bin/sh
# Copyright (c) 2026 The syndactyl authors
# SPDX-License-Identifier: Apache-2.0
#
# Start syndactyl-snap at login and keep it running (a per-user launch agent), logging to
# ~/Library/Logs/syndactyl/snap.log. The built app beside this script is copied to ~/Library/Application Support/syndactyl/.
# Run on the Mac the receiver is plugged into; run again after rebuilding; "install.sh remove" takes the agent away.
# The first start asks for Accessibility permission (System Settings, Privacy & Security, Accessibility; on macOS 27
# the list is called "Device Control and Data Access").
set -eu
label=org.syndactyl.snap
here=$(cd "$(dirname "$0")" && pwd)
plist="$HOME/Library/LaunchAgents/$label.plist"
logdir="$HOME/Library/Logs/syndactyl"
bindir="$HOME/Library/Application Support/syndactyl"
domain="gui/$(id -u)"

launchctl bootout "$domain/$label" 2>/dev/null || true
# bootout returns before the agent is gone; starting it again too soon fails ("Bootstrap failed: 5").
i=0
while launchctl print "$domain/$label" >/dev/null 2>&1 && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
if [ "${1:-}" = remove ]; then
	rm -f "$plist"
	echo "removed $label"
	exit 0
fi
[ -d "$here/syndactyl-snap.app" ] || { echo "build it first: $here/build.sh" >&2; exit 2; }
mkdir -p "$logdir" "$bindir" "$HOME/Library/LaunchAgents"
rm -rf "$bindir/syndactyl-snap.app"
cp -R "$here/syndactyl-snap.app" "$bindir/"
cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>$label</string>
	<key>ProgramArguments</key><array><string>$bindir/syndactyl-snap.app/Contents/MacOS/syndactyl-snap</string></array>
	<key>RunAtLoad</key><true/>
	<key>KeepAlive</key><true/>
	<key>ThrottleInterval</key><integer>10</integer>
	<key>StandardOutPath</key><string>$logdir/snap.log</string>
	<key>StandardErrorPath</key><string>$logdir/snap.log</string>
	<key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
PLIST
launchctl bootstrap "$domain" "$plist" 2>/dev/null || { sleep 1; launchctl bootstrap "$domain" "$plist"; }
echo "started $label; log: $logdir/snap.log"
