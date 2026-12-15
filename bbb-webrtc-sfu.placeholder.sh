#!/bin/bash
set -euo pipefail

# Pin the matching original audio recorder integration on top of v2.26.0.
revision=8d9857ca9d23358b3d0375e95e3c4c22caa096ac
mkdir bbb-webrtc-sfu
cd bbb-webrtc-sfu
git init -q
git remote add origin https://github.com/henriqueschmidt/bbb-webrtc-sfu.git
git fetch -q --no-tags --depth=1 origin "$revision"
git checkout -q --detach "$revision"
