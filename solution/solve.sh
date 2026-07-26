#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- Inspect before changing anything (read-only) ---
# Read the deployment state the runbook requires.
cat /app/docs/deployment_runbook.md || true

# Read the output contract: schemas, key sets, identifier payloads, checksum encodings.
python3 -c "import json;print(json.dumps(json.load(open('/app/docs/sync_contract.json')),indent=2))"

# Locate the governing CAB entries. The log is long and mostly routine, so index the
# ticketed decisions first, then read the ones that govern each stage.
grep -n "CFG-" /app/drift/sync_review_log.md | head -60 || true
python3 -c "import json;print(json.dumps(json.load(open('/app/docs/sync_contract.json'))['governing_entry_index'],indent=2))"

# Confirm which entries are superseded rather than governing.
grep -n "Superseded\|Revised" /app/drift/sync_review_log.md | head -20 || true

# Inspect the current host state and the broken compiler before touching either.
ls -la /usr/local/bin/sync-config /var/lock /app/output 2>&1 || true
getent passwd svc-config || echo "svc-config not provisioned"
ls -la /etc/cron.d/ 2>&1 || true
sed -n '1,60p' /app/workflow/config_sync.py || true

# Read the operational inputs the compile reconciles.
ls -la /app/data || true
python3 -c "import json;d=json.load(open('/app/data/drifts.json'));print(len(d),'drift rows')"

# --- Restore the deployment state defined in /app/docs/deployment_runbook.md ---

# Dedicated service account with no interactive shell.
if ! getent passwd svc-config >/dev/null; then
  useradd --system --shell /usr/sbin/nologin svc-config
fi

# Operator wrapper: executable, targets the live compiler, honors the lock.
cat > /usr/local/bin/sync-config <<'EOF'
#!/bin/sh
LOCK=/var/lock/config-sync.lock
if [ -e "$LOCK" ]; then
  echo "drift compile blocked by existing lock: $LOCK" >&2
  exit 75
fi
exec python3 /app/workflow/config_sync.py "$@"
EOF
chmod 0755 /usr/local/bin/sync-config

# Clear the stale lock left by the crashed rollout.
rm -f /var/lock/config-sync.lock

# Reinstate the schedule.
printf '*/5 * * * * svc-config /usr/local/bin/sync-config --input /app/data/drifts.json --output-dir /app/output\n' \
  > /etc/cron.d/config-sync
chmod 0644 /etc/cron.d/config-sync

# Output directory ownership and mode per runbook.
mkdir -p /app/output
chown svc-config:svc-config /app/output
chmod 0750 /app/output

# Log directory per runbook: prune the rollout leftover, then hand the directory to
# the service account and drop the world-writable mode.
mkdir -p /var/log/config-sync
rm -f /var/log/config-sync/compile.log.0
chown -R svc-config:svc-config /var/log/config-sync
chmod 0750 /var/log/config-sync

# Rotation drop-in. The su/create lines keep rotated files owned by svc-config.
cat > /etc/logrotate.d/config-sync <<'ROTEOF'
/var/log/config-sync/*.log {
    daily
    rotate 14
    compress
    missingok
    notifempty
    su svc-config svc-config
    create 0640 svc-config svc-config
}
ROTEOF
chmod 0644 /etc/logrotate.d/config-sync

# --- Restore the compiler itself and produce the responder outputs ---

cp "${SCRIPT_DIR}/config_sync_fixed.py" /app/workflow/config_sync.py
chmod +x /app/workflow/config_sync.py

/usr/local/bin/sync-config --input /app/data/drifts.json --output-dir /app/output
