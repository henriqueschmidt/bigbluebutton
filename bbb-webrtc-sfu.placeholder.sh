#!/bin/bash
set -euo pipefail

# Pin the matching original audio recorder integration on top of v2.26.0.
revision=a94e7d4ca2dbaa23a2fb435c7d5f82e590335448
mkdir bbb-webrtc-sfu
cd bbb-webrtc-sfu
git init -q
git remote add origin https://github.com/henriqueschmidt/bbb-webrtc-sfu.git
git fetch -q --no-tags --depth=1 origin "$revision"
git checkout -q --detach "$revision"
