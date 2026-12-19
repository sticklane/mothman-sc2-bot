#!/usr/bin/env bash
# Per-lane isolated Racket compile + test wrapper with shared read-only base .zo cache.
#
# Usage:
#   tools/racket-lane-test.sh --warm-base [target1.rkt ...] [--base-zo-dir <dir>]
#   tools/racket-lane-test.sh <lane-name> [--base-zo-dir <dir>] [--no-base-cache] --compile <src1.rkt ...> -- <test1.rkt ...>
#   tools/racket-lane-test.sh <lane-name> [--base-zo-dir <dir>] [--no-base-cache] -- <test1.rkt ...>
#   tools/racket-lane-test.sh <lane-name> [--raco-test] <test1.rkt> [test2.rkt ...]
#
# When BASE_ZO_DIR (/tmp/mothman-base-zo-<tree_id> or --base-zo-dir) exists and is
# non-empty, sets PLTCOMPILEDROOTS="${ZO_DIR}:${BASE_ZO_DIR}:" so raco make writes ONLY
# newly touched .zo files into ephemeral ${ZO_DIR} while reading precompiled untouched
# modules from ${BASE_ZO_DIR} (zero stray .zo files in the repository).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

resolve_repo_file() {
  local p="$1"
  if [[ -f "$p" ]]; then
    printf '%s' "$p"
  elif [[ -f "${REPO_ROOT}/${p}" ]]; then
    printf '%s' "${REPO_ROOT}/${p}"
  else
    printf '%s' "$p"
  fi
}

usage() {
  cat <<'EOF' >&2
Usage:
  tools/racket-lane-test.sh --warm-base [target1.rkt ...] [--base-zo-dir <dir>]
  tools/racket-lane-test.sh <lane-name> [--base-zo-dir <dir>] [--no-base-cache] --compile <src1.rkt> [src2.rkt ...] -- <test1.rkt> [test2.rkt ...]
  tools/racket-lane-test.sh <lane-name> [--base-zo-dir <dir>] [--no-base-cache] -- <test1.rkt> [test2.rkt ...]
  tools/racket-lane-test.sh <lane-name> [--raco-test] <test1.rkt> [test2.rkt ...]
EOF
}

if [[ $# -lt 1 ]]; then
  usage
  exit 2
fi

LANE=""
BASE_ZO_DIR="${MOTHMAN_BASE_ZO_DIR:-}"
USE_BASE_CACHE=1
WARM_BASE=0
WARM_FILES=()
COMPILE_FILES=()
TEST_FILES=()
RUNNER=(racket)
MODE="init"

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --base-zo-dir)
      if [[ $# -lt 2 ]]; then
        echo "[racket-lane-test] ERROR: --base-zo-dir requires a directory argument." >&2
        exit 2
      fi
      BASE_ZO_DIR="$2"
      shift 2
      ;;
    --base-zo-dir=*)
      BASE_ZO_DIR="${1#*=}"
      shift
      ;;
    --raco-test)
      RUNNER=(raco test)
      shift
      ;;
    --no-base-cache)
      USE_BASE_CACHE=0
      shift
      ;;
    --warm-base)
      WARM_BASE=1
      MODE="warm"
      shift
      ;;
    --compile)
      MODE="compile"
      shift
      ;;
    --)
      MODE="tests"
      shift
      ;;
    *)
      if [[ "$MODE" == "init" ]] && [[ -z "$LANE" ]]; then
        LANE="$1"
        MODE="tests"
      elif [[ "$MODE" == "warm" ]]; then
        WARM_FILES+=("$1")
      elif [[ "$MODE" == "compile" ]]; then
        COMPILE_FILES+=("$1")
      else
        TEST_FILES+=("$1")
      fi
      shift
      ;;
  esac
done

if ! command -v raco >/dev/null 2>&1 || ! command -v racket >/dev/null 2>&1; then
  echo "[racket-lane-test] ERROR: raco and racket must be installed in PATH." >&2
  exit 127
fi

if [[ -z "$BASE_ZO_DIR" ]]; then
  TREE_ID="$(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || printf 'nogit')"
  SAFE_TREE_ID="$(printf '%s' "$TREE_ID" | tr -cs 'A-Za-z0-9._-' '_' | sed 's/^_*//;s/_*$//')"
  if [[ -z "$SAFE_TREE_ID" ]]; then
    SAFE_TREE_ID="nogit"
  fi
  BASE_ZO_DIR="/tmp/mothman-base-zo-${SAFE_TREE_ID}"
fi

now_ms() {
  date +%s%3N
}

fmt_sec() {
  local ms="$1"
  printf '%d.%02ds' $((ms / 1000)) $(((ms % 1000) / 10))
}

# Separate sandbox invocations can have the same PID and share /tmp.
# Racket otherwise defaults to /var/tmp, which can be read-only.
ZO_DIR="$(mktemp -d /tmp/mothman-test.XXXXXXXX)"
trap 'rm -rf -- "$ZO_DIR"' EXIT
export TMPDIR="$ZO_DIR"

if [[ "$WARM_BASE" -eq 1 ]]; then
  if [[ ${#WARM_FILES[@]} -eq 0 ]]; then
    if [[ -f "${REPO_ROOT}/lib/bot-runtime.rkt" ]]; then
      WARM_FILES+=("${REPO_ROOT}/lib/bot-runtime.rkt")
    else
      echo "[racket-lane-test] ERROR: --warm-base requires at least one target .rkt file." >&2
      usage
      exit 2
    fi
  fi
  RESOLVED_WARM=()
  for wf in "${WARM_FILES[@]}"; do
    rwf="$(resolve_repo_file "$wf")"
    if [[ ! -f "$rwf" ]]; then
      echo "[racket-lane-test] ERROR: warm-base target not found: $wf" >&2
      exit 2
    fi
    RESOLVED_WARM+=("$rwf")
  done
  WARM_FILES=("${RESOLVED_WARM[@]}")
  mkdir -p "$BASE_ZO_DIR"
  WARM_T0="$(now_ms)"
  LOCK_FILE="${BASE_ZO_DIR}.lock"
  if command -v flock >/dev/null 2>&1; then
    (
      echo "[racket-lane-test] waiting for warm-base lock $LOCK_FILE" >&2
      flock -x -w 120 9 || {
        echo "[racket-lane-test] could not acquire $LOCK_FILE within 120s" >&2
        exit 1
      }
      env PLTCOMPILEDROOTS="${BASE_ZO_DIR}:" raco make "${WARM_FILES[@]}"
    ) 9>"$LOCK_FILE"
  else
    env PLTCOMPILEDROOTS="${BASE_ZO_DIR}:" raco make "${WARM_FILES[@]}"
  fi
  WARM_MS=$(( $(now_ms) - WARM_T0 ))
  echo "[racket-lane-test] warm-base targets=${#WARM_FILES[@]} dir=${BASE_ZO_DIR} completed in $(fmt_sec "$WARM_MS")"
  if [[ ${#TEST_FILES[@]} -eq 0 ]] && [[ ${#COMPILE_FILES[@]} -eq 0 ]]; then
    exit 0
  fi
fi

if [[ -z "$LANE" ]]; then
  LANE="lane"
fi

SAFE_LANE="$(printf '%s' "$LANE" | tr -cs 'A-Za-z0-9._-' '_' | sed 's/^_*//;s/_*$//')"
if [[ -z "$SAFE_LANE" ]]; then
  SAFE_LANE="lane"
fi

if [[ ${#TEST_FILES[@]} -eq 0 ]]; then
  echo "[racket-lane-test] ERROR: at least one test .rkt file is required." >&2
  usage
  exit 2
fi

RESOLVED_COMPILE=()
for cf in "${COMPILE_FILES[@]}"; do
  rcf="$(resolve_repo_file "$cf")"
  if [[ ! -f "$rcf" ]]; then
    echo "[racket-lane-test] ERROR: file not found: $cf" >&2
    exit 2
  fi
  RESOLVED_COMPILE+=("$rcf")
done
COMPILE_FILES=("${RESOLVED_COMPILE[@]}")

RESOLVED_TESTS=()
for tf in "${TEST_FILES[@]}"; do
  rtf="$(resolve_repo_file "$tf")"
  if [[ ! -f "$rtf" ]]; then
    echo "[racket-lane-test] ERROR: file not found: $tf" >&2
    exit 2
  fi
  RESOLVED_TESTS+=("$rtf")
done
TEST_FILES=("${RESOLVED_TESTS[@]}")

BASE_CACHE_DESC="none"
COMPILED_ROOTS="${ZO_DIR}:"
if [[ "$USE_BASE_CACHE" -eq 1 ]] && [[ -d "$BASE_ZO_DIR" ]] && [[ -n "$(ls -A "$BASE_ZO_DIR" 2>/dev/null)" ]]; then
  COMPILED_ROOTS="${ZO_DIR}:${BASE_ZO_DIR}:"
  BASE_CACHE_DESC="hit(${BASE_ZO_DIR})"
fi

TOTAL_T0="$(now_ms)"
MAKE_TARGETS=()
if [[ ${#COMPILE_FILES[@]} -gt 0 ]]; then
  MAKE_TARGETS+=("${COMPILE_FILES[@]}")
fi
MAKE_TARGETS+=("${TEST_FILES[@]}")

echo "[racket-lane-test] lane=${SAFE_LANE} compiling ${#MAKE_TARGETS[@]} targets (base_cache=${BASE_CACHE_DESC})"
COMPILE_T0="$(now_ms)"
env PLTCOMPILEDROOTS="$COMPILED_ROOTS" raco make "${MAKE_TARGETS[@]}"
COMPILE_MS=$(( $(now_ms) - COMPILE_T0 ))
echo "[racket-lane-test] lane=${SAFE_LANE} compiled=${#MAKE_TARGETS[@]} files in $(fmt_sec "$COMPILE_MS") (isolated=${ZO_DIR}, base_cache=${BASE_CACHE_DESC})"

for test_file in "${TEST_FILES[@]}"; do
  TEST_T0="$(now_ms)"
  env PLTCOMPILEDROOTS="$COMPILED_ROOTS" "${RUNNER[@]}" "$test_file"
  TEST_MS=$(( $(now_ms) - TEST_T0 ))
  echo "[racket-lane-test] PASS ${test_file} ($(fmt_sec "$TEST_MS"))"
done

TOTAL_MS=$(( $(now_ms) - TOTAL_T0 ))
echo "[racket-lane-test] lane=${SAFE_LANE} ALL ${#TEST_FILES[@]} tests PASSED in $(fmt_sec "$TOTAL_MS")"
