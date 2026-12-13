#!/usr/bin/env bash
# Local control-flow regression. No Docker, installed files or databases touched.
set -Eeuo pipefail
source "$(dirname "$0")/../lib.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
compose() {
    printf '%s\n' "$*" >> "$work/calls"
    [[ ${fail:-} != "$*" ]]
}
expected=$'up -d --wait postgres redis\nrun --rm --no-deps migrate\nrun --rm --no-deps db-grants\nup -d --no-deps --wait backend\nup -d --no-deps --wait caddy'
fail=''
start_services
[[ $(cat "$work/calls") == "$expected" ]]
for fail in 'up -d --wait postgres redis' 'run --rm --no-deps migrate' \
    'run --rm --no-deps db-grants' 'up -d --no-deps --wait backend'; do
    : > "$work/calls"
    if start_services; then printf 'Accepted failed stage: %s\n' "$fail" >&2; exit 1; fi
    [[ $(tail -1 "$work/calls") == "$fail" ]] # No API/proxy start after a failed prerequisite.
done
fail=''
: > "$work/calls"
resume_services
[[ $(cat "$work/calls") == $'up -d --no-deps --wait backend\nup -d --no-deps --wait caddy' ]]

# Exercise the real entrypoints with stubbed services and a temporary checkout.
mkdir "$work/deploy" "$work/backups"
cp "$(dirname "$0")/../"{update,domain}.sh "$work/deploy/"
cat > "$work/deploy/lib.sh" <<'SH'
APP_DIR=$LUMA_TEST_ROOT
BACKUP_DIR=$APP_DIR/backups
log() { printf '%s\n' "$*" >> "$APP_DIR/calls"; }
die() { printf '%s\n' "$*" >&2; exit 1; }
require_install() { :; }
require_clean_main() { :; }
lock_operation() { :; }
require_no_incomplete_restore() { [[ $scenario != pending ]] || die 'incomplete restore'; }
require_split_database_version() { :; }
git() {
    case $3 in
        rev-parse) if [[ $4 == HEAD || $scenario == current ]]; then printf 'old\n'; else printf 'new\n'; fi ;;
        fetch|merge|merge-base) log "$3" ;;
        *) return 1 ;;
    esac
}
compose() { log "compose $*"; }
start_backend() { log 'backend'; [[ $scenario != migration_failed ]]; }
start_services() { log 'unexpected public start'; return 1; }
health() { log health; [[ $scenario != proxy_failed ]]; }
root() { log "$1"; }
SH
cat > "$work/deploy/backup-crypto.sh" <<'SH'
backup_require_recovery() { :; }
SH
cat > "$work/deploy/backup.sh" <<'SH'
#!/usr/bin/env bash
[[ ${LUMA_UPDATE_SNAPSHOT:-} == 1 ]] || exit 1
printf 'snapshot\n' >> "$LUMA_TEST_ROOT/calls"
mkdir -p "$LUMA_TEST_ROOT/backups/snapshot"
printf 'old\n' > "$LUMA_TEST_ROOT/backups/snapshot/VERSION"
printf '%s\n' "$LUMA_TEST_ROOT/backups/snapshot"
SH
cat > "$work/deploy/restore.sh" <<'SH'
#!/usr/bin/env bash
[[ $1 == "$LUMA_TEST_ROOT/backups/snapshot" && ${LUMA_RESTORE_CONFIRMED:-} == 1 ]] || exit 1
printf 'restore snapshot\n' >> "$LUMA_TEST_ROOT/calls"
SH
export LUMA_TEST_ROOT=$work
run_update() {
    : > "$work/calls"
    scenario=$1 bash "$work/deploy/update.sh" > "$work/output" 2>&1
}
run_update current
[[ $(cat "$work/calls") == fetch ]]
prefix=$'fetch\nmerge-base\nsnapshot\nmerge\ncompose config --quiet\ncompose build backend migrate\nbackend'
if run_update migration_failed; then exit 1; fi
[[ $(cat "$work/calls") == "$prefix"$'\nrestore snapshot' ]]
if run_update proxy_failed; then exit 1; fi
[[ $(cat "$work/calls") == "$prefix"$'\ncompose up -d --no-deps --wait caddy\nhealth' ]]
run_update healthy
[[ $(cat "$work/calls") == "$prefix"$'\ncompose up -d --no-deps --wait caddy\nhealth\ninstall' ]]
if scenario=pending bash "$work/deploy/domain.sh" new.example.test > "$work/output" 2>&1; then exit 1; fi
[[ $(cat "$work/output") == 'incomplete restore' ]]
printf 'Database lifecycle ordering and failure gates passed (control-flow only).\n'
