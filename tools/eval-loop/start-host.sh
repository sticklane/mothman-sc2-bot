#!/bin/bash
# Run on the arena host as the arena user.
set -euo pipefail
cd "$(dirname "$0")"
echo "Checking Podman and the local SC2 image..."
podman ps -q >/dev/null
podman image inspect docker.io/aiarena/arenaclient-combined:v0.8.0 >/dev/null
systemctl --user show-environment >/dev/null
systemd-analyze --user verify ./mothman-local-eval.service
unit="$HOME/.config/systemd/user/mothman-local-eval.service"
mkdir -p "$(dirname "$unit")"
if [[ -e "$unit" ]] && ! cmp -s mothman-local-eval.service "$unit"; then
  echo "A different service already exists at $unit" >&2
  exit 1
fi
install -m 644 mothman-local-eval.service "$unit"
systemctl --user daemon-reload
if ! systemctl --user is-active --quiet mothman-local-eval.service; then
  python3 -B scheduler.py stop
  echo "Waiting for any active pair to finish. This can take several minutes."
  flock -w 1900 runtime/lock true
fi
systemctl --user enable --now mothman-local-eval.service
systemctl --user is-active mothman-local-eval.service

if [[ -d /dev/dri ]]; then
  systemd-analyze --user verify ./mothman-highlights.service ./mothman-highlights.timer
  for item in mothman-highlights.service mothman-highlights.timer; do
    target="$HOME/.config/systemd/user/$item"
    if [[ -e "$target" ]] && ! cmp -s "$item" "$target"; then
      echo "A different unit already exists at $target" >&2
      exit 1
    fi
    install -m 644 "$item" "$target"
  done
  systemctl --user daemon-reload
  systemctl --user enable --now mothman-highlights.timer
fi
