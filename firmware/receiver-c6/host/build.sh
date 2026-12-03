#!/usr/bin/env bash
# Copyright (c) 2026 The syndactyl authors
# SPDX-License-Identifier: Apache-2.0
#
# Build syndactyl-c6-bridge next to this script (macOS, with Xcode or its command-line tools).
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
swiftc -O -o "$here/syndactyl-c6-bridge" "$here/../../../watch/Shared/IMAADPCM.swift" "$here/main.swift"
echo "built $here/syndactyl-c6-bridge"
