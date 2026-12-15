#!/bin/bash
set -euo pipefail

# Pin the matching original audio recorder integration on top of v2.26.0.
revision=63c6aaf5c56124a9faaeb2d49f6d95730bfd31af
mkdir bbb-webrtc-sfu
cd bbb-webrtc-sfu
git init -q
git remote add origin https://github.com/henriqueschmidt/bbb-webrtc-sfu.git
git fetch -q --no-tags --depth=1 origin "$revision"
git checkout -q --detach "$revision"
