#!/bin/sh
# Copyright (c) 2026 The thenar authors
# SPDX-License-Identifier: MIT-0
#
# Start thenar-snap at login and keep it running (a per-user launch agent), logging to
# ~/Library/Logs/thenar/snap.log. The built app beside this script is copied to ~/Library/Application Support/thenar/.
# Run on the Mac the receiver is plugged into; run again after rebuilding; "install.sh remove" takes the agent away.
# The first start asks for Accessibility permission (System Settings, Privacy & Security, Accessibility; on macOS 27
# the list is called "Device Control and Data Access").
set -eu
label=org.thenar.snap
here=$(cd "$(dirname "$0")" && pwd)
plist="$HOME/Library/LaunchAgents/$label.plist"
logdir="$HOME/Library/Logs/thenar"
bindir="$HOME/Library/Application Support/thenar"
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
[ -d "$here/thenar-snap.app" ] || { echo "build it first: $here/build.sh" >&2; exit 2; }
mkdir -p "$logdir" "$bindir" "$HOME/Library/LaunchAgents"
rm -rf "$bindir/thenar-snap.app"
cp -R "$here/thenar-snap.app" "$bindir/"
cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>$label</string>
	<key>ProgramArguments</key><array><string>$bindir/thenar-snap.app/Contents/MacOS/thenar-snap</string></array>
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
