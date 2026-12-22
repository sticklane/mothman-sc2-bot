#!/usr/bin/env bash
# Run inside an isolated test snapshot with Racket and Lean installed.
set -eu
cd "$(dirname "$0")"
case "${1:-}" in
  --strict) experiment_args=(--strict) ;;
  "") experiment_args=() ;;
  *) echo "Usage: bash verify.sh [--strict]" >&2; exit 2 ;;
esac
failed=()
for check in check-*.rkt; do
  args=()
  if [[ $check == check-interrupt.rkt || $check == check-lock.rkt || $check == check-withdrawal.rkt ]]; then
    echo "$check is experimental. Use --strict to require agreement."
    args=("${experiment_args[@]}")
  fi
  echo "Running $check"
  if ! racket "$check" "${args[@]}"; then
    failed+=("$check")
  fi
done
if ((${#failed[@]})); then
  printf 'Failed %s\n' "${failed[@]}" >&2
  exit 1
fi
