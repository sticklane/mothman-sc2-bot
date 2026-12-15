#!/usr/bin/env bash
set -euo pipefail
cd "$HOME/sc2-local-arena/eval-loop"
export PATH="$HOME/.local/bin:$HOME/.cargo/bin:/usr/local/bin:/usr/bin:/bin"
for cmd in gh jj racket raco python3 systemctl; do command -v "$cmd" >/dev/null; done
systemctl --user show-environment >/dev/null
gh auth status --hostname github.com >/dev/null 2>&1 || { echo "Sign in with gh auth login first." >&2; exit 1; }
systemd-analyze --user verify ./mothman-release.service ./mothman-release.timer
mkdir -p "$HOME/.config/systemd/user"
for file in mothman-release.service mothman-release.timer;do
    install -m 644 "$file" "$HOME/.config/systemd/user/$file"
done
systemctl --user daemon-reload
systemctl --user enable --now mothman-release.timer
systemctl --user start --no-block mothman-release.service
echo "Release checks started. Follow with journalctl --user -fu mothman-release.service"
