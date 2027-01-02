#!/usr/bin/env bash
# Authoritative fast_ci gate runner for mangaalpha.koplugin.
# Executes all fast CI checks in order and, when clean and not --no-receipt,
# issues a Schema v2 HMAC-signed fast_ci=PASS receipt via gate_attestation.py.
set -euo pipefail

export PATH="$HOME/.local/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
RECEIPTS_DIR=""
NO_RECEIPT=0
FREEZE_SHA=""

usage() {
  cat <<'EOF'
Usage: verify-fast-ci.sh [options]
  --repo <dir>          Repository root (default: parent of scripts/)
  --receipts-dir <dir>  Override gate receipts directory
  --no-receipt          Run all checks without issuing a gate receipt
  --freeze-check <sha>  Verify frozen business Lua files have zero diff vs <sha>
  -h, --help            Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo)
      [[ $# -ge 2 ]] || { echo "[verify-fast-ci ERROR] --repo requires a value" >&2; exit 2; }
      REPO_ROOT="$(cd "$2" && pwd -P)"
      shift 2
      ;;
    --receipts-dir)
      [[ $# -ge 2 ]] || { echo "[verify-fast-ci ERROR] --receipts-dir requires a value" >&2; exit 2; }
      RECEIPTS_DIR="$2"
      shift 2
      ;;
    --no-receipt)
      NO_RECEIPT=1
      shift
      ;;
    --freeze-check)
      [[ $# -ge 2 ]] || { echo "[verify-fast-ci ERROR] --freeze-check requires a commit SHA" >&2; exit 2; }
      FREEZE_SHA="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "[verify-fast-ci ERROR] Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

for tool in python3 git luacheck luajit busted; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "[verify-fast-ci ERROR] Required tool not found in PATH: $tool" >&2
    exit 1
  fi
done

if [[ -n "$FREEZE_SHA" ]]; then
  echo "[verify-fast-ci] [0/8] Freeze check against ${FREEZE_SHA}..."
  git -C "$REPO_ROOT" diff --exit-code "$FREEZE_SHA" -- \
    _meta.lua main.lua storage.lua usb_auth.lua launcher.lua \
    http_worker.lua api_client.lua diag_logger.lua remote_control.lua net/ ui/ reader/ offline/
fi

echo "[verify-fast-ci] [1/8] Running privacy & secret scan..."
python3 "${REPO_ROOT}/scripts/privacy-scan.py" --repo "${REPO_ROOT}"

echo "[verify-fast-ci] [2/8] Verifying docs/DECISIONS.md AT-* constants..."
python3 "${REPO_ROOT}/scripts/verify-decisions.py"

echo "[verify-fast-ci] [3/8] Verifying INVARIANTS ref-count GC, line caps & test discipline..."
python3 "${REPO_ROOT}/scripts/verify-invariants.py" --repo "${REPO_ROOT}"

echo "[verify-fast-ci] [4/8] Verifying eink_offload golden contract parity & CI deps syntax..."
CONTRACT_PARITY_RAN=0
if [[ -f "${REPO_ROOT}/scripts/verify-contract-parity.py" || -f "${REPO_ROOT}/spec/fixtures/contracts/eink_offload/schema_manifest.json" ]]; then
  python3 "${REPO_ROOT}/scripts/verify-contract-parity.py" --repo "${REPO_ROOT}"
  CONTRACT_PARITY_RAN=1
fi
if [[ -f "${REPO_ROOT}/scripts/ci/install-ci-deps.sh" || -d "${REPO_ROOT}/scripts/ci" ]]; then
  bash -n "${REPO_ROOT}/scripts/ci/install-ci-deps.sh"
fi

echo "[verify-fast-ci] [5/8] Running luacheck..."
(cd "${REPO_ROOT}" && luacheck .)

echo "[verify-fast-ci] [6/8] Running LuaJIT loadfile check (60-upvalue & syntax guard)..."
(
  cd "${REPO_ROOT}"
  lua_count=0
  while IFS= read -r -d '' f; do
    LUA_CHECK_FILE="$f" luajit -e 'assert(loadfile(assert(os.getenv("LUA_CHECK_FILE"))))'
    lua_count=$((lua_count + 1))
  done < <(find . -name '*.lua' -not -path './.git/*' -print0)
  echo "luajit loadfile: OK (${lua_count} files)"
)

echo "[verify-fast-ci] [7/8] Running busted (LuaJIT 2.1)..."
(cd "${REPO_ROOT}" && busted --lua=luajit -v)

echo "[verify-fast-ci] [8/8] Running Python gate, CI & privacy contract unit tests..."
UNITTEST_TARGETS=("scripts/test_gates_and_privacy.py")
if [[ -f "${REPO_ROOT}/scripts/test_ci_and_lock4.py" ]]; then
  UNITTEST_TARGETS+=("scripts/test_ci_and_lock4.py")
fi
if [[ -f "${REPO_ROOT}/scripts/test_verify_contract_parity.py" ]]; then
  UNITTEST_TARGETS+=("scripts/test_verify_contract_parity.py")
fi
if [[ -f "${REPO_ROOT}/scripts/test_pre_push_unpublished_retract.py" ]]; then
  UNITTEST_TARGETS+=("scripts/test_pre_push_unpublished_retract.py")
fi
(cd "${REPO_ROOT}" && python3 -m unittest "${UNITTEST_TARGETS[@]}")

if [[ "$NO_RECEIPT" -eq 0 ]]; then
  if [[ -z "$(git -C "${REPO_ROOT}" status --porcelain)" ]]; then
    echo "[verify-fast-ci] Issuing Schema v2 HMAC receipt for fast_ci..."
    python3 - "${REPO_ROOT}" "${RECEIPTS_DIR}" "${FREEZE_SHA}" "${CONTRACT_PARITY_RAN}" <<'PY'
import sys
from pathlib import Path

repo = Path(sys.argv[1]).resolve()
receipts_dir = sys.argv[2].strip() or None
freeze_sha = sys.argv[3].strip() or None
contract_parity_ran = sys.argv[4].strip() == "1"

sys.path.insert(0, str(repo / "scripts"))
from lib import gate_attestation as ga

checks = [
    "privacy-scan",
    "verify-decisions",
    "verify-invariants",
]
if contract_parity_ran:
    checks.append("verify-contract-parity")
checks.extend([
    "luacheck",
    "luajit-loadfile-60upvalue",
    "busted-luajit",
    "unittest-gates-and-privacy",
])
details = {"checks": checks}
if freeze_sha:
    details["freeze_check_sha"] = freeze_sha

doc = ga.record_gate_receipt(
    repo,
    "fast_ci",
    status="PASS",
    runner="scripts/verify-fast-ci.sh",
    receipts_dir=receipts_dir,
    details=details,
)
print(f"[verify-fast-ci] Receipt recorded: commit={doc['commit_sha'][:12]} gate=fast_ci status=PASS")
PY
  else
    echo "[verify-fast-ci] WARN: Working tree is dirty; skipping fast_ci receipt issuance." >&2
  fi
fi

echo "[verify-fast-ci] ALL CHECKS PASSED."
