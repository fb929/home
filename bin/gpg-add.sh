#!/usr/bin/env bash
#
# gpg_agent_cache_keys.sh 1.0.0
#
# Find every secret key (primary keys and subkeys) whose passphrase is not
# cached in gpg-agent and try to cache it by asking the agent to use the key.
# A failed or cancelled attempt does not stop the script.
#
# Usage: gpg_agent_cache_keys.sh [key-id ...]
#   Without arguments all secret keys in the keyring are processed.

set -o nounset -o pipefail

# pinentry needs to know the terminal when no GUI pinentry is used
if tty --silent 2>/dev/null || tty -s; then
    GPG_TTY="$(tty)"
    export GPG_TTY
fi

# Print "<type> <cached> <protection>" for a keygrip, or nothing when the
# agent has no such secret key.
agent_keyinfo() {
    local keygrip="${1}"
    gpg-connect-agent "keyinfo ${keygrip}" /bye </dev/null 2>/dev/null \
        | awk '$1 == "S" && $2 == "KEYINFO" { print $4, $7, $8 }'
}

# Turn free text into a string that is safe inside an Assuan command line.
assuan_escape() {
    printf '%s' "${1}" | tr -c 'A-Za-z0-9@._<>()-' '+'
}

DUMMY_HASH="0000000000000000000000000000000000000000000000000000000000000000"

# Ask the agent to make a dummy signature with the key. The agent has to
# unlock the key for that, which puts the passphrase into its cache. The
# signature itself is thrown away (and fails for encryption-only keys, after
# the unlock), only the unlock matters.
try_cache() {
    local keygrip="${1}"
    local description="${2}"

    gpg-connect-agent \
        "sigkey ${keygrip}" \
        "setkeydesc $(assuan_escape "${description}")" \
        "sethash --hash=sha256 ${DUMMY_HASH}" \
        "pksign" \
        /bye </dev/null >/dev/null 2>&1
}

# Check without any prompt whether the agent can use the key right now.
# True for keys cached under their own keygrip and for keys the agent opens
# silently with the last entered passphrase (keys sharing one passphrase).
# With pinentry disabled a locked key answers "No pinentry" (error code 85).
is_unlocked() {
    local keygrip="${1}"

    gpg-connect-agent \
        "option pinentry-mode=error" \
        "sigkey ${keygrip}" \
        "sethash --hash=sha256 ${DUMMY_HASH}" \
        "pksign" \
        /bye </dev/null 2>/dev/null \
        | LC_ALL=C awk '$1 == "ERR" && ($2 % 65536) == 85 { locked = 1 } END { exit locked }'
}

count_cached=0
count_added=0
count_failed=0
count_skipped=0

key_fingerprint=""
capabilities=""

# Colon listing: every "sec"/"ssb" record is followed by its "fpr" and "grp"
# records.
while IFS=':' read -r -a fields; do
    record="${fields[0]:-}"
    case "${record}" in
        sec)
            capabilities="$(printf '%s' "${fields[11]:-}" | tr -d 'A-Z')"
            key_fingerprint=""
            ;;
        ssb)
            capabilities="$(printf '%s' "${fields[11]:-}" | tr -d 'A-Z')"
            key_fingerprint=""
            ;;
        fpr)
            if [[ -z "${key_fingerprint}" ]]; then
                key_fingerprint="${fields[9]:-}"
            fi
            ;;
        grp)
            keygrip="${fields[9]:-}"
            label="${key_fingerprint: -16} [${capabilities:-?}]"

            read -r key_type cached protection <<< "$(agent_keyinfo "${keygrip}")"

            if [[ -z "${key_type:-}" ]]; then
                echo "SKIP    ${label}: secret key is not available"
                count_skipped=$((count_skipped + 1))
            elif [[ "${key_type}" == "T" ]]; then
                echo "SKIP    ${label}: key is on a smartcard"
                count_skipped=$((count_skipped + 1))
            elif [[ "${protection}" == "C" ]]; then
                echo "SKIP    ${label}: key has no passphrase"
                count_skipped=$((count_skipped + 1))
            elif [[ "${cached}" == "1" ]]; then
                echo "CACHED  ${label}"
                count_cached=$((count_cached + 1))
            elif is_unlocked "${keygrip}"; then
                echo "CACHED  ${label} (opens with the last entered passphrase)"
                count_cached=$((count_cached + 1))
            else
                try_cache "${keygrip}" "Unlock GnuPG key ${label} to cache it in gpg-agent"
                if is_unlocked "${keygrip}"; then
                    echo "ADDED   ${label}"
                    count_added=$((count_added + 1))
                else
                    echo "FAILED  ${label}"
                    count_failed=$((count_failed + 1))
                fi
            fi
            ;;
    esac
done < <(gpg --batch --with-colons --with-keygrip --list-secret-keys "$@")

echo
echo "already cached: ${count_cached}, added: ${count_added}, failed: ${count_failed}, skipped: ${count_skipped}"

if [[ "${count_failed}" -gt 0 ]]; then
    exit 1
fi
