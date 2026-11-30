#!/bin/sh
# opencord - back up the three volumes into dated archives, keeping the last few.
#
#   ./backup.sh
#
# Writes $BACKUP_DIR/<date>/{work,agent-data,bridge-data}.tgz (by default under
# ~/opencord-backups) and deletes all but the newest $KEEP (default 7). The
# agent is paused for the second or two it takes to copy its session database,
# so that copy is consistent. A request in progress carries on afterwards. The
# sandbox is copied while the agent runs.
#
# To run it every night at 3:00, add this line with crontab -e:
#   0 3 * * * $HOME/opencord/backup.sh >> $HOME/opencord-backups/backup.log 2>&1
#
# To restore: ./start.sh --stop, then unpack each archive into its volume, as
# here for work.tgz into opencord_work, and ./start.sh again:
#   docker run --rm --network none -u root --entrypoint sh -v opencord_work:/v \
#     -v "$HOME/opencord-backups/<date>:/in:ro" opencord-opencode-agent \
#     -c 'find /v -mindepth 1 -delete && tar --numeric-owner -xzf /in/work.tgz -C /v'
set -eu
cd "$(dirname "$0")"

BACKUP_DIR="${BACKUP_DIR:-$HOME/opencord-backups}"
KEEP="${KEEP:-7}"

compose() {
    docker compose --project-directory "$PWD" -f "$PWD/compose.yaml" "$@" </dev/null
}

dest="$BACKUP_DIR/$(date +%Y-%m-%d)"
part="$dest.partial"
rm -rf "$part"
mkdir -p "$part"
began="$(date +%s)"

# Archives volume opencord_$1 into $part/$1.tgz, owned by whoever runs this.
archive() {
    docker run --rm --network none -u root --entrypoint sh \
        -v "opencord_$1:/v:ro" -v "$part:/out" -e OWNER="$(id -u):$(id -g)" \
        opencord-opencode-agent \
        -c "tar --numeric-owner -czf /out/$1.tgz -C /v . && chown \"\$OWNER\" /out/$1.tgz" </dev/null
}

archive work
archive bridge-data

agent="$(compose ps -q opencode-agent)" || agent=""
paused=""
if [ -n "$agent" ] && [ "$(docker inspect --format '{{.State.Status}}' "$agent")" = running ]; then
    trap '[ -z "$paused" ] || docker unpause "$paused" >/dev/null 2>&1' EXIT
    docker pause "$agent" >/dev/null
    paused="$agent"
fi
archive agent-data
if [ -n "$paused" ]; then
    docker unpause "$paused" >/dev/null
    paused=""
fi

rm -rf "$dest"
mv "$part" "$dest"

# Keep the newest $KEEP dated folders.
ls -1d "$BACKUP_DIR"/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] | sort -r | tail -n +"$((KEEP + 1))" |
    while read -r old; do rm -rf "$old"; done

echo "backup: $(date '+%Y-%m-%d %H:%M') wrote $dest ($(du -sh "$dest" | cut -f1)) in $(($(date +%s) - began))s"
