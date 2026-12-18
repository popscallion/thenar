#!/usr/bin/env bash
# Copyright (c) 2026 The thenar authors
# SPDX-License-Identifier: MIT-0
#
# Build thenar-helper next to this script (macOS, with Xcode or its command-line tools).
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
swiftc -O -o "$here/thenar-helper" "$here/main.swift"
echo "built $here/thenar-helper"
