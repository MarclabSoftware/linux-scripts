#!/usr/bin/env bash

set -Eeuo pipefail
IFS=$'\n\t'

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO_ROOT
TEST_TMP="$(mktemp -d)"
readonly TEST_TMP
trap 'rm -rf -- "${TEST_TMP}"' EXIT

cat >"${TEST_TMP}/cold_backup.env" <<'EOF'
COLD_BACKUP_NVME_UUID=test-uuid
COLD_BACKUP_NVME_MOUNT=/mnt/test-backup
COLD_BACKUP_NVME_DATA_SOURCE=/srv/data/
COLD_BACKUP_SOURCE_MOUNT=/srv
COLD_BACKUP_HOME_SOURCE=/home/test-user/data
EOF
chmod 0600 "${TEST_TMP}/cold_backup.env"

# Looking below an autofs mount can spin up a disk or wait for an absent one.
# The configuration check can normalize names without resolving any symlinks.
mkdir "${TEST_TMP}/bin"
cat >"${TEST_TMP}/bin/realpath" <<'EOF'
#!/usr/bin/env bash
[[ $1 == -ms ]] || exit 42
exec "${REALPATH_BIN}" "$@"
EOF
chmod 0700 "${TEST_TMP}/bin/realpath"
REALPATH_BIN=$(command -v realpath)
export REALPATH_BIN
PATH="${TEST_TMP}/bin:${PATH}" COLD_BACKUP_ENV_FILE="${TEST_TMP}/cold_backup.env" \
    "${REPO_ROOT}/src/scripts/cold_backup.sh" --check-config |
    grep -Fx 'cold_backup configuration is valid' >/dev/null

for assignment in \
    'COLD_BACKUP_NVME_BULK_DESTINATION=/' \
    'COLD_BACKUP_NVME_BULK_DESTINATION=/home/' \
    'COLD_BACKUP_NVME_HOME_DESTINATION=/data/child' \
    'COLD_BACKUP_HOME_SOURCE=/mnt/test-backup/other/../data/subtree' \
    'COLD_BACKUP_NVME_MOUNT=/' \
    'COLD_BACKUP_NVME_MOUNT=relative' \
    'COLD_BACKUP_NVME_MOUNT=/mnt/../' \
    'COLD_BACKUP_NVME_BULK_DESTINATION=/../outside' \
    'COLD_BACKUP_NVME_HOME_DESTINATION=relative'; do
    cp -- "${TEST_TMP}/cold_backup.env" "${TEST_TMP}/invalid.env"
    printf '%s\n' "${assignment}" >>"${TEST_TMP}/invalid.env"
    if COLD_BACKUP_ENV_FILE="${TEST_TMP}/invalid.env" \
        "${REPO_ROOT}/src/scripts/cold_backup.sh" --check-config >/dev/null 2>&1; then
        printf 'unsafe backup path accepted: %s\n' "${assignment}" >&2
        exit 1
    fi
done

chmod 0666 "${TEST_TMP}/cold_backup.env"
if COLD_BACKUP_ENV_FILE="${TEST_TMP}/cold_backup.env" \
    "${REPO_ROOT}/src/scripts/cold_backup.sh" --check-config 2>/dev/null; then
    printf 'world-writable environment file was unexpectedly accepted\n' >&2
    exit 1
fi
