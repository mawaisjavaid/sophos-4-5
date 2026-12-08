#!/usr/bin/env bash
# Deploy the Sophos V4.5 fix (branch 4.5-sophos) to THIS Wazuh manager.
#   - asks for your GitHub username + token (hidden; never written to disk or git config)
#   - clones the branch, backs up, deploys rules + sync service, restarts, verifies
#   - offers rollback if verification fails
#
# Usage:  sudo bash deploy_sophos_v45.sh
# Options (env):  DRY_RUN=1          show what would happen, change nothing
#                 ASSUME_YES=1       skip the confirmation prompt
#                 GH_USER / GH_TOKEN skip the prompts (e.g. for automation)
#                 SOPHOS_DIR=/opt/athena/sophos-sync-service
#                 BRANCH=4.5-sophos  REPO_DIR=<existing checkout, skips the clone>
set -uo pipefail

REPO_URL="https://github.com/Athena-Software-Group/athena-dashboard-plugins.git"
BRANCH="${BRANCH:-4.5-sophos}"
SOPHOS_DIR="${SOPHOS_DIR:-/opt/athena/sophos-sync-service}"
RULES_DST="/var/ossec/etc/rules/sophos_rules.xml"
DRY="${DRY_RUN:-0}"
TS=$(date +%Y%m%d-%H%M%S)
BK="/opt/athena/sophos-backup-v45-$TS"
WORK=""

say()  { printf '\n\033[1m>>> %s\033[0m\n' "$*"; }
die()  { printf '\n\033[31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
run()  { if [ "$DRY" = 1 ]; then echo "[dry-run] $*"; else eval "$@"; fi; }
cleanup() { unset GH_TOKEN AUTH; [ -n "$WORK" ] && [ -z "${REPO_DIR:-}" ] && rm -rf "$WORK"; }
trap cleanup EXIT

[ "$(id -u)" = 0 ] || die "run as root (sudo)"
for c in git python3 systemctl; do command -v "$c" >/dev/null || die "missing command: $c"; done
[ -d "$SOPHOS_DIR" ] || die "sync service folder not found: $SOPHOS_DIR (set SOPHOS_DIR=...)"
[ -f "$SOPHOS_DIR/config.json" ] || die "$SOPHOS_DIR/config.json missing - configure the sync service first"
[ -x /var/ossec/bin/wazuh-analysisd ] || die "wazuh-manager not found on this host"

# ---- which sync/resync units exist on this host ---------------------------------
SYNC_UNIT=""; RESYNC_UNIT=""
for u in athena-sophos-sync sophos-sync; do
  systemctl cat "$u.service" >/dev/null 2>&1 && { SYNC_UNIT="$u"; break; }
done
for u in athena-sophos-resync sophos-resync; do
  systemctl cat "$u.service" >/dev/null 2>&1 && { RESYNC_UNIT="$u"; break; }
done
[ -n "$SYNC_UNIT" ] || die "no sophos sync systemd unit found (athena-sophos-sync / sophos-sync)"
ACTIVE=$(systemctl list-units --all --no-legend 'athena-sophos-sync.service' 'sophos-sync.service' | awk '$3=="active"{print $1}' | wc -l)
[ "$ACTIVE" -le 1 ] || die "TWO sync services are running at once - stop the duplicate first (systemctl stop/disable the one you do not use)"

# ---- clone ------------------------------------------------------------------------
WORK=$(mktemp -d /tmp/sophos-v45.XXXXXX)
if [ -n "${REPO_DIR:-}" ]; then
  WORK="$REPO_DIR"; say "Using existing checkout: $WORK"
else
  GH_USER="${GH_USER:-}"; GH_TOKEN="${GH_TOKEN:-}"
  [ -n "$GH_USER" ]  || read -r -p "GitHub username: " GH_USER
  [ -n "$GH_TOKEN" ] || { read -r -s -p "GitHub token (input hidden): " GH_TOKEN; echo; }
  [ -n "$GH_USER" ] && [ -n "$GH_TOKEN" ] || die "username and token are required"
  say "Cloning branch $BRANCH"
  AUTH=$(printf '%s:%s' "$GH_USER" "$GH_TOKEN" | base64 -w0)
  git -c http.extraheader="Authorization: Basic $AUTH" clone -q --depth 1 --branch "$BRANCH" "$REPO_URL" "$WORK" \
    || die "clone failed (check username/token and that branch $BRANCH exists)"
  unset GH_TOKEN AUTH            # token is only in memory, never stored in the clone's config
fi
V="$WORK/V4.5"
[ -d "$V/wazuh-rules" ] && [ -d "$V/sync-services/sophos-sync-service" ] || die "unexpected repo layout under $V"
echo "Commit: $(git -C "$WORK" log -1 --format='%h %s' 2>/dev/null)"

# ---- confirm ----------------------------------------------------------------------
cat <<EOF

About to deploy on $(hostname):
  rules   : $RULES_DST
  sync    : $SOPHOS_DIR  (index.js, sophos-fetch.js, siem-state.js; config.json untouched)
  units   : $SYNC_UNIT ${RESYNC_UNIT:+and $RESYNC_UNIT}
  backup  : $BK
  effect  : wazuh-manager restarts (ingestion pauses a few seconds)
EOF
if [ "$DRY" != 1 ] && [ "${ASSUME_YES:-0}" != 1 ]; then
  read -r -p "Continue? [y/N] " a; [ "$a" = y ] || [ "$a" = Y ] || die "cancelled"
fi

# ---- backup -----------------------------------------------------------------------
say "Backup -> $BK"
run "mkdir -p '$BK' && chmod 700 '$BK'"
run "cp -p '$RULES_DST' '$BK/' 2>/dev/null; cp -p '$SOPHOS_DIR'/{index.js,sophos-fetch.js} '$BK/'"
run "cp -p '$SOPHOS_DIR/siem-cursor-state.json' '$BK/' 2>/dev/null; true"

rollback() {
  say "ROLLING BACK to $BK"
  cp -p "$BK/sophos_rules.xml" "$RULES_DST" 2>/dev/null && chown wazuh:wazuh "$RULES_DST" && chmod 660 "$RULES_DST"
  cp -p "$BK/index.js" "$BK/sophos-fetch.js" "$SOPHOS_DIR/" 2>/dev/null
  rm -f "$SOPHOS_DIR/siem-cursor-state.json" "$SOPHOS_DIR/siem-state.js"
  systemctl restart wazuh-manager; systemctl restart "$SYNC_UNIT" ${RESYNC_UNIT:+"$RESYNC_UNIT"}
  echo "Rolled back. Services restarted on the previous versions."
}

# ---- rules ------------------------------------------------------------------------
say "Deploy rules"
run "cp '$V/wazuh-rules/sophos_rules.xml' '$RULES_DST' && chown wazuh:wazuh '$RULES_DST' && chmod 660 '$RULES_DST'"
if [ "$DRY" != 1 ]; then
  if ! /var/ossec/bin/wazuh-analysisd -t >/tmp/analysisd-test.$$ 2>&1; then
    tail -15 /tmp/analysisd-test.$$; rm -f /tmp/analysisd-test.$$
    cp -p "$BK/sophos_rules.xml" "$RULES_DST" 2>/dev/null; chown wazuh:wazuh "$RULES_DST"; chmod 660 "$RULES_DST"
    die "Wazuh config test FAILED - old rules restored, nothing restarted"
  fi
  rm -f /tmp/analysisd-test.$$; echo "analysisd config test: OK"
fi
run "systemctl restart wazuh-manager"
[ "$DRY" = 1 ] || { sleep 15; systemctl is-active --quiet wazuh-manager || { rollback; die "wazuh-manager did not come back - rolled back"; }; }

# ---- sync service -----------------------------------------------------------------
say "Deploy sync service"
run "cp '$V/sync-services/sophos-sync-service/'{index.js,sophos-fetch.js,siem-state.js} '$SOPHOS_DIR/'"
run "systemctl restart '$SYNC_UNIT' ${RESYNC_UNIT:+'$RESYNC_UNIT'}"

# ---- verify -----------------------------------------------------------------------
say "Verify (waiting ~75s for the first poll)"
if [ "$DRY" = 1 ]; then
  echo "[dry-run] sleep 75; bash $V/verify_sophos.sh $V"
else
  sleep 75
  SOPHOS_DIR="$SOPHOS_DIR" bash "$V/verify_sophos.sh" "$V"; rc=$?
  if [ $rc -ne 0 ]; then
    echo; echo "Verification reported $rc failed check(s)."
    read -r -p "Roll back now? [y/N] " a
    if [ "$a" = y ] || [ "$a" = Y ]; then rollback; exit 2; fi
    echo "Left deployed. Backup is in $BK (rollback steps are in V4.5/README.md)."; exit 2
  fi
fi

cat <<EOF

DONE. Backup: $BK
Remaining manual checks:
  1. a High Sophos event/alert produces the notification email in the PH SecOps mailbox
  2. next day: High/Critical counts in Sophos Central == wazuh-alerts (data.integration:sophos AND data.severity:(high OR critical))
EOF
