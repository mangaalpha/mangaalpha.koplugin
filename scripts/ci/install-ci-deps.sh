#!/usr/bin/env bash
# Single source of truth for installing LuaJIT, LuaSocket, luacheck, and busted
# in GitHub Actions workflows (ci.yml and release.yml).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
sudo bash "${SCRIPT_DIR}/sanitize-ubuntu-apt.sh"
# shellcheck source=scripts/ci/sanitize-ubuntu-apt.sh disable=SC1091
source "${SCRIPT_DIR}/sanitize-ubuntu-apt.sh"

apt_retry sudo apt-get update
apt_retry sudo apt-get install -y --no-install-recommends \
  luajit luarocks lua-socket liblua5.1-0-dev build-essential
sudo luarocks --lua-version=5.1 install luacheck 1.2.0
sudo luarocks --lua-version=5.1 install busted 2.3.0
