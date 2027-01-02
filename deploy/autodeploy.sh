#!/bin/bash
# Pull-based auto-deploy, same as WatchPi's: checks GitHub every 10 minutes
# (see the timer); if main has new commits, updates the app and restarts it,
# rolling back if any step fails or /api/health doesn't answer afterwards.
# Runs as root via swipe-deploy.service — no webhooks, no exposed ports.
# Root runs the copy in /usr/local/sbin, never this file: anything the app
# user can write must not be executed as root.

set -euo pipefail
REPO=/srv/apps/swipe
BRANCH=main
APPUSER=$(stat -c %U "$REPO")   # the app runs as whoever owns its folder
[ "$APPUSER" != root ] || { echo "$REPO is owned by root; give it to the account the app should run as" >&2; exit 1; }
SERVICE=swipe
PORT=8002   # keep in sync with SWIPE_PORT in deploy/swipe.service

healthy() {
  for _ in $(seq 1 10); do
    if curl -sf "http://localhost:$PORT/api/health" >/dev/null; then return 0; fi
    sleep 2
  done
  return 1
}

# run git as the repo owner — root running git in a user-owned repo trips
# git's "dubious ownership" safety check
GIT() { runuser -u "$APPUSER" -- git -C "$REPO" "$@"; }

# Copy the systemd units, filling in the account's name: the repo may say
# __USER__ rather than name it.
install_units() {
  local f
  for f in "$REPO"/deploy/*.service "$REPO"/deploy/*.timer; do
    sed "s/__USER__/$APPUSER/g" "$f" > "/etc/systemd/system/$(basename "$f")" || return 1
  done
}

# Put commit $1 live. One && chain, so any failed step (pip losing the
# network, say) makes the whole release fail and the caller rolls back.
# `set -e` can't do that: it would exit with HEAD already on the new commit,
# and the next run would see "nothing new" and never retry.
release() {
  GIT reset --quiet --hard "$1" &&
  runuser -u "$APPUSER" -- "$REPO/venv/bin/pip" install -q -r "$REPO/requirements.txt" &&
  install_units &&
  install -o root -g root -m 755 "$REPO/deploy/autodeploy.sh" "/usr/local/sbin/$SERVICE-autodeploy" &&
  systemctl daemon-reload &&
  systemctl restart "$SERVICE" &&
  healthy
}

GIT fetch --quiet origin "$BRANCH"
LOCAL=$(GIT rev-parse HEAD)
REMOTE=$(GIT rev-parse "origin/$BRANCH")

[ "$LOCAL" = "$REMOTE" ] && exit 0   # nothing new — the common case

echo "deploying $LOCAL -> $REMOTE"
if release "$REMOTE"; then
  echo "deployed $(GIT log -1 --oneline)"
  exit 0
fi

echo "deploy FAILED — ROLLING BACK to $LOCAL"
if release "$LOCAL"; then
  echo "ROLLED BACK to $(GIT log -1 --oneline) — retrying $REMOTE on the next run; if it keeps failing, fix it and push"
else
  echo "ROLLBACK ALSO UNHEALTHY — manual intervention needed (journalctl -u $SERVICE)"
fi
exit 1
