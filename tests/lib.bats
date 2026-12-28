#!/usr/bin/env bats
# Unit tests for the pure parts of the library.
#
# Scope: functions with real logic and no side effects on the host — JSON
# escaping, manifest parsing, the .orig/.bak branch, the journal round trip.
# The provisioning functions are not usefully unit-testable; a container smoke
# test would tell you more than mocking apt.
#
# sudo is stubbed so everything runs unprivileged inside a temp tree.

# For `run !`. A bare `! cmd` does not fail a bats test unless it is the last
# line: set -e ignores a negated command (shellcheck SC2314).
bats_require_minimum_version 1.5.0

setup() {
    LIB="${BATS_TEST_DIRNAME}/../lib"
    BIN="${BATS_TEST_DIRNAME}/../bin"
    TMP="$(mktemp -d)"
    # The journal hashes only world-readable content (other-read on the file,
    # other-execute on every ancestor). mktemp -d is 0700, and the caller's
    # umask may be 002 or 077, so pin both or every hashing test would see a
    # private file. This assumes TMPDIR's own ancestors are world-searchable,
    # as /tmp is.
    chmod 0755 "$TMP"
    umask 022

    # shellcheck disable=SC2317
    sudo() { case "${1:-}" in -v|-n) shift ;; esac; [[ $# -eq 0 ]] && return 0; "$@"; }
    export -f sudo

    export JOURNAL_DIR="${TMP}/var/lib/provision"
    export JOURNAL_FILE="${JOURNAL_DIR}/changes.jsonl"

    # shellcheck source=/dev/null
    . "${LIB}/log.sh"
    # cleanup.sh is deliberately NOT sourced here. It installs `trap _cleanup_run
    # EXIT` (plus INT/TERM handlers), and in the bats test process that replaces
    # the EXIT trap bats uses to emit the TAP result line — so a FAILING test
    # printed nothing at all, leaving only "Executed N instead of expected M".
    # The suite exited non-zero, but never said which test broke.
    #
    # Nothing here needs it: the two cleanup tests source it inside their own
    # `bash -c` subshells, and the only library callers (privilege.sh, oui.sh)
    # guard with `declare -f cleanup_push`.
    # shellcheck source=/dev/null
    . "${LIB}/journal.sh"
    # shellcheck source=/dev/null
    . "${LIB}/backup.sh"
    # shellcheck source=/dev/null
    . "${LIB}/apt.sh"
    # shellcheck source=/dev/null
    . "${LIB}/git.sh"
    # shellcheck source=/dev/null
    . "${LIB}/privilege.sh"
}

# git.sh writes into ~/.ssh and ~/.gitconfig, so every test below redirects HOME
# into the temp tree first. Without it the suite would rewrite the running
# user's real git identity and ssh config.
_git_home() {
    export HOME="${TMP}/home"
    mkdir -p "${HOME}"
    journal_init "test" "v1"
}

teardown() {
    # The FIFO race tests start a background writer; never leave it running.
    if [[ -f "${TMP}/yes.pid" ]]; then
        kill "$(cat "${TMP}/yes.pid")" 2>/dev/null || true
    fi
    # Some tests lock a directory (mode 0000); a failed one leaves it locked.
    # Directories only, found without following links: a test may leave a
    # symlink that points out of the tree, and nothing out there is touched.
    # Repeated, because a locked directory hides the ones inside it.
    local pass
    for pass in 1 2 3 4; do
        find -P "${TMP}" -type d ! -perm -u+rwx -exec chmod u+rwx {} + 2>/dev/null || true
    done
    rm -rf "${TMP}"
}

# ── _json_escape ──────────────────────────────────────────────────────────────

@test "_json_escape passes plain text through unchanged" {
    run _json_escape "plain text"
    [ "$output" = "plain text" ]
}

@test "_json_escape escapes double quotes" {
    run _json_escape 'say "hi"'
    [ "$output" = 'say \"hi\"' ]
}

@test "_json_escape escapes backslashes before quotes" {
    # Order matters: escaping quotes first would double-escape the backslash.
    run _json_escape 'a\b"c'
    [ "$output" = 'a\\b\"c' ]
}

@test "_json_escape escapes tabs" {
    run _json_escape "$(printf 'a\tb')"
    [ "$output" = 'a\tb' ]
}

# ── journal ───────────────────────────────────────────────────────────────────

@test "journal_record emits one valid JSON object per call" {
    journal_init "test" "v1.2.3"
    journal_record modify /etc/example "did a thing"
    journal_record install some-package "installed it"

    [ "$(wc -l < "$JOURNAL_FILE")" -eq 2 ]
    python3 -c "
import json,sys
for line in open('${JOURNAL_FILE}'):
    json.loads(line)
"
}

@test "journal_record records the version it was given" {
    journal_init "test" "v1.2.3"
    journal_record modify /etc/example "x"
    grep -q '"version":"v1.2.3"' "$JOURNAL_FILE"
}

@test "journal_record survives a detail containing quotes and backslashes" {
    journal_init "test" "v1"
    journal_record modify /etc/example 'quote " slash \ end'
    run python3 -c "
import json
d = json.loads(open('${JOURNAL_FILE}').readline())
print(d['detail'])
"
    [ "$output" = 'quote " slash \ end' ]
}

@test "journal_record hashes an existing target and omits the hash otherwise" {
    journal_init "test" "v1"
    printf 'content\n' > "${TMP}/f"
    journal_record modify "${TMP}/f" "real file"
    journal_record install not-a-file "package"

    grep -q '"sha256_after"' <(sed -n 1p "$JOURNAL_FILE")
    ! grep -q '"sha256_after"' <(sed -n 2p "$JOURNAL_FILE")
}

@test "journal_record never records file contents" {
    journal_init "test" "v1"
    printf 'SUPERSECRETVALUE\n' > "${TMP}/secret"
    journal_record modify "${TMP}/secret" "wrote credentials"
    ! grep -q SUPERSECRETVALUE "$JOURNAL_FILE"
}

# Every line of the journal must parse as a JSON object.
_journal_valid_json() {
    python3 -c 'import json,sys; [json.loads(l) for l in sys.stdin]' < "$JOURNAL_FILE"
}

@test "_json_escape escapes every control character JSON forbids raw" {
    run _json_escape $'a\001b\bc\fd\037e\x7ff'
    [ "$output" = 'a\u0001b\bc\fd\u001fe'$'\x7f''f' ]
}

@test "_json_escape escapes control characters under the C locale" {
    run env LC_ALL=C bash -c '. "$1/log.sh"; . "$1/journal.sh"; _json_escape $'"'"'x\001\033y'"'"'' _ "$LIB"
    [ "$output" = 'x\u0001\u001by' ]
}

@test "journal_record writes valid JSON for fields holding control characters" {
    journal_init "test" "v1"
    local s=$'ctl \001 bs \b ff \f esc \033 us \037 del \x7f tab \t nl \n cr \r end'
    journal_record modify "/etc/x${s}" "$s" "key${s}=val${s}"
    _journal_valid_json
    run python3 -c "
import json
d = json.loads(open('${JOURNAL_FILE}').readline())
print(d['detail'] == d['target'][len('/etc/x'):], end='')
"
    [ "$output" = "True" ]
    run python3 -c "
import json
print(json.loads(open('${JOURNAL_FILE}').readline())['detail'], end='')
"
    [ "$output" = "$s" ]
}

@test "journal_record hashes a file whose name holds a backslash and a newline" {
    # GNU sha256sum prefixes its line with a backslash for such a name when
    # given it as an argument; that prefix must not reach the journal.
    journal_init "test" "v1"
    local f="${TMP}/"$'back\\slash\nnewline'
    printf 'content\n' > "$f"
    journal_record modify "$f" "odd name"
    _journal_valid_json
    local want
    want="$(sha256sum < "$f")"
    want="${want%% *}"
    run python3 -c "
import json
print(json.loads(open('${JOURNAL_FILE}').readline())['sha256_after'], end='')
"
    [ "$output" = "$want" ]
}

@test "journal_record hashes only world-readable content, and never uses sudo" {
    # Any sudo call at all is a failure: hashing must not escalate.
    # shellcheck disable=SC2317
    sudo() { printf '%s\n' "$*" >> "${TMP}/sudo.calls"; return 1; }
    mkdir -m 0755 "${TMP}/pub"
    mkdir -m 0700 "${TMP}/priv"
    mkdir -m 0711 "${TMP}/xonly"
    printf 'a\n' > "${TMP}/pub/a.conf";   chmod 0644 "${TMP}/pub/a.conf"
    printf 'k\n' > "${TMP}/pub/key";      chmod 0600 "${TMP}/pub/key"
    printf 'g\n' > "${TMP}/pub/grp";      chmod 0640 "${TMP}/pub/grp"
    printf 'b\n' > "${TMP}/priv/b.conf";  chmod 0644 "${TMP}/priv/b.conf"
    printf 'c\n' > "${TMP}/xonly/c.conf"; chmod 0644 "${TMP}/xonly/c.conf"
    mkdir -m 0705 "${TMP}/nogrp"
    printf 'd\n' > "${TMP}/pub/nogrp";    chmod 0604 "${TMP}/pub/nogrp"
    printf 'e\n' > "${TMP}/nogrp/e.conf"; chmod 0644 "${TMP}/nogrp/e.conf"
    ln -s "${TMP}/priv/b.conf" "${TMP}/pub/link-to-priv"
    ln -s "${TMP}/pub/a.conf" "${TMP}/priv/link-to-pub"
    journal_init "test" "v1"
    local t
    for t in pub/a.conf pub/key pub/grp priv/b.conf xonly/c.conf \
             pub/link-to-priv priv/link-to-pub pub/nogrp nogrp/e.conf; do
        journal_record modify "${TMP}/${t}" "$t"
    done
    _journal_valid_json
    [ ! -e "${TMP}/sudo.calls" ]
    # target -> recorded hash, or "-" for none
    run python3 -c "
import json, os, sys
for l in open(os.environ['JOURNAL_FILE']):
    d = json.loads(l)
    print(d['detail'], d.get('sha256_after', '-'))
"
    local want_a want_c
    want_a="$(sha256sum < "${TMP}/pub/a.conf")"; want_a="${want_a%% *}"
    want_c="$(sha256sum < "${TMP}/xonly/c.conf")"; want_c="${want_c%% *}"
    [ "${lines[0]}" = "pub/a.conf ${want_a}" ]         # 0644 in 0755 dirs
    [ "${lines[1]}" = "pub/key -" ]                    # 0600
    [ "${lines[2]}" = "pub/grp -" ]                    # 0640, no other-read
    [ "${lines[3]}" = "priv/b.conf -" ]                # 0644 inside 0700
    [ "${lines[4]}" = "xonly/c.conf ${want_c}" ]       # 0711 dir: search is enough
    [ "${lines[5]}" = "pub/link-to-priv -" ]           # rule applies to the target
    [ "${lines[6]}" = "priv/link-to-pub ${want_a}" ]   # ...whichever way round
    [ "${lines[7]}" = "pub/nogrp -" ]                  # 0604 shuts out the group
    [ "${lines[8]}" = "nogrp/e.conf -" ]               # 0705 ancestor likewise
}

@test "journal_record_nohash records the change without a hash" {
    journal_init "test" "v1"
    printf 'private\n' > "${TMP}/key"
    journal_record_nohash create "${TMP}/key" "generated key" "kind=private"
    journal_record create "${TMP}/key" "same file, hashed"
    _journal_valid_json
    run ! grep -q '"sha256_after"' <(sed -n 1p "$JOURNAL_FILE")
    grep -q '"kind":"private"' <(sed -n 1p "$JOURNAL_FILE")
    grep -q '"target":"'"${TMP}"'/key"' <(sed -n 1p "$JOURNAL_FILE")
    # The opt-out is per call; it must not leak into the next record.
    grep -q '"sha256_after"' <(sed -n 2p "$JOURNAL_FILE")
}

@test "journal_record does not hash a bare-name target, even through a planted symlink" {
    printf 'public\n' > "${TMP}/public"
    mkdir "${TMP}/cwd"
    ln -s "${TMP}/public" "${TMP}/cwd/lxd"
    journal_init "test" "v1"
    (cd "${TMP}/cwd" && journal_record install lxd "snap installed")
    _journal_valid_json
    run ! grep -q '"sha256_after"' "$JOURNAL_FILE"
}

# Stand-in for the race: the first `stat` call (the mode check in _sha256_of)
# answers for the regular file, then swaps a FIFO in at the same path before
# the read. $1 = "idle" (no writer) or "firehose" (a writer that never stops:
# `yes` holds the FIFO open read-write, so the pipe is full before dd opens it).
_race_fifo_after_stat() {
    _RACE_FILE="$1"
    _RACE_KIND="$2"
    # shellcheck disable=SC2317
    stat() {
        local rc=0
        command stat "$@" || rc=$?
        if [[ ! -p "$_RACE_FILE" ]]; then
            if [[ "$_RACE_KIND" != firehose ]]; then
                rm -f "$_RACE_FILE"
                mkfifo -m 0644 "$_RACE_FILE"
            fi
            if [[ "$_RACE_KIND" == firehose ]]; then
                # The endless writer was started in the test's own shell on a
                # side FIFO; swap that FIFO in by rename, as an attacker would.
                # Starting it here instead, inside journal.sh's
                # `mapfile < <(stat …)`, hangs bash 5.2: the process
                # substitution does not finish while its background child
                # lives. A real writer is never our child.
                rm -f "$_RACE_FILE"
                mv -f -- "${_RACE_FILE}.side" "$_RACE_FILE"
            fi
        fi
        return "$rc"
    }
}

@test "journal_record does not hang when a FIFO is swapped in after the mode check" {
    printf 'regular\n' > "${TMP}/racy"
    run timeout 10 bash -c '
        set -euo pipefail
        . "$1/log.sh"; . "$1/journal.sh"
        eval "$2"
        _race_fifo_after_stat "$3" idle
        journal_init test v1
        journal_record modify "$3" "raced"
        echo survived
    ' _ "$LIB" "$(declare -f _race_fifo_after_stat)" "${TMP}/racy"
    [ "$status" -eq 0 ]
    [[ "$output" == *survived* ]]
    [ -p "${TMP}/racy" ]
    _journal_valid_json
}

@test "journal_record cuts off a FIFO whose writer never stops" {
    SECONDS=0
    printf 'regular\n' > "${TMP}/firehose"
    # The stub records the writer's pid under $TMP for teardown to kill.
    export TMP
    run timeout 20 bash -c '
        . "$1/log.sh"; . "$1/journal.sh"
        eval "$2"
        _race_fifo_after_stat "$3" firehose
        mkfifo -m 0644 "$3.side"
        # Never ends; fd 1 is the side FIFO (read-write, so the open cannot
        # block); nothing else of this shell is inherited.
        yes 1<>"$3.side" 2>/dev/null </dev/null 3>&- 4>&- &
        echo $! > "$TMP/yes.pid"
        _JOURNAL_HASH_TIMEOUT=2
        journal_init test v1
        journal_record modify "$3" "firehose"
        echo survived
    ' _ "$LIB" "$(declare -f _race_fifo_after_stat)" "${TMP}/firehose"
    # Printed only if the test fails: which of hang (124), signal or error.
    echo "status=$status after ${SECONDS}s; output: $output"
    # The writer really ran, so the cut-off was exercised, not skipped.
    [ -s "${TMP}/yes.pid" ]
    kill "$(cat "${TMP}/yes.pid")" 2>/dev/null || true
    [ "$status" -eq 0 ]
    [[ "$output" == *survived* ]]
    [ -p "${TMP}/firehose" ]
    run ! grep -q '"sha256_after"' "$JOURNAL_FILE"
}

@test "a hash timeout of 0 or garbage falls back to the default" {
    # timeout(1) treats 0 as "no limit", which would switch off the guard
    # against a FIFO whose writer never stops.
    printf 'x\n' > "${TMP}/pub.conf"
    local v
    export TMP
    for v in 0 00 abc -5 ''; do
        rm -f "${TMP}/timeout.calls"
        run bash -c '
            timeout() { printf "%s\n" "$*" >> "$TMP/timeout.calls"; command timeout "$@"; }
            . "$1/log.sh"; . "$1/journal.sh"
            _JOURNAL_HASH_TIMEOUT="$3"
            journal_init test v1 >/dev/null
            journal_record modify "$2" "t"
        ' _ "$LIB" "${TMP}/pub.conf" "$v"
        grep -q '^-k 2 60 dd ' "${TMP}/timeout.calls" \
            || { echo "value '$v': $(cat "${TMP}/timeout.calls" 2>&1)"; false; }
    done
}

@test "journal_record does not prompt for sudo when the timestamp has expired" {
    journal_init "test" "v1"
    # Pretend the journal needs root, and sudo's timestamp has run out: -n
    # fails, and anything without -n would have prompted.
    _JOURNAL_SUDO=1
    # shellcheck disable=SC2317
    sudo() {
        [[ "${1:-}" == -n ]] && return 1
        printf '%s\n' "$*" >> "${TMP}/prompted"
        return 1
    }
    run journal_record install some-package "x"
    [ "$status" -eq 0 ]
    [ ! -e "${TMP}/prompted" ]
    [[ "$output" == *"Could not write journal entry"* ]]
}

@test "journal_record stays non-fatal and hashless on an unreadable file" {
    [[ "$EUID" -eq 0 ]] && skip "root can read anywhere"
    printf 'x\n' > "${TMP}/locked"
    chmod 0000 "${TMP}/locked"
    # sudo is unavailable: the hash must be omitted, never empty or partial,
    # and the caller's set -euo pipefail must not be tripped.
    run bash -c '
        set -euo pipefail
        sudo() { return 1; }
        . "$1/log.sh"; . "$1/journal.sh"
        journal_init test v1
        journal_record modify "$2" "unreadable"
        echo survived
    ' _ "$LIB" "${TMP}/locked"
    chmod 0600 "${TMP}/locked"
    [ "$status" -eq 0 ]
    [[ "$output" == *survived* ]]
    [ "$(wc -l < "$JOURNAL_FILE")" -eq 1 ]
    _journal_valid_json
    run ! grep -q '"sha256_after"' "$JOURNAL_FILE"
}

@test "_journal_needs_sudo is false for a missing dir under a writable parent" {
    run _journal_needs_sudo "${TMP}/a/b/c"
    [ "$status" -eq 1 ]
}

@test "_journal_needs_sudo is true under a parent the user cannot write" {
    [[ "$EUID" -eq 0 ]] && skip "root can write anywhere"
    mkdir "${TMP}/ro"
    chmod 0555 "${TMP}/ro"
    run _journal_needs_sudo "${TMP}/ro/journal"
    chmod 0755 "${TMP}/ro"
    [ "$status" -eq 0 ]
}

@test "journal_init creates a per-user journal without sudo" {
    # shellcheck disable=SC2317
    sudo() { printf '%s\n' "$*" >> "${TMP}/sudo.log"; "$@"; }
    JOURNAL_DIR="${TMP}/home/.local/state/tool"
    JOURNAL_FILE=""
    journal_init "test" "v1"
    journal_record install some-package "x"
    [ ! -e "${TMP}/sudo.log" ]
    [ -O "${TMP}/home/.local" ]
    [ -O "${TMP}/home/.local/state" ]
    [ "$(wc -l < "$JOURNAL_FILE")" -eq 1 ]
}

@test "journal file and lock follow a JOURNAL_DIR set after sourcing" {
    JOURNAL_DIR="${TMP}/late"
    JOURNAL_FILE=""
    journal_init "test" "v1"
    [ "$JOURNAL_FILE" = "${TMP}/late/changes.jsonl" ]
    [ "$JOURNAL_LOCK" = "${TMP}/late/.lock" ]
    journal_record install some-package "x"
    [ "$(wc -l < "${TMP}/late/changes.jsonl")" -eq 1 ]
}

# ── backup_file ───────────────────────────────────────────────────────────────

@test "backup_file does nothing when the target does not exist" {
    journal_init "test" "v1"
    run backup_file "${TMP}/absent"
    [ "$status" -eq 0 ]
    [ ! -e "${TMP}/absent.orig" ]
    [ ! -e "${TMP}/absent.bak" ]
}

@test "backup_file uses .bak for a file no package tracks" {
    journal_init "test" "v1"
    printf 'v1\n' > "${TMP}/untracked.conf"
    backup_file "${TMP}/untracked.conf"
    [ -f "${TMP}/untracked.conf.bak" ]
    [ ! -e "${TMP}/untracked.conf.orig" ]
}

@test "backup_file writes .orig once, then .bak, and never overwrites .orig" {
    journal_init "test" "v1"
    printf 'pristine\n' > "${TMP}/app.conf"

    # Pretend the packaging system shipped exactly this content.
    _maintainer_md5() { md5sum < "${TMP}/shipped" | cut -d' ' -f1; }
    cp "${TMP}/app.conf" "${TMP}/shipped"

    backup_file "${TMP}/app.conf"          # pristine -> .orig
    printf 'edited\n' > "${TMP}/app.conf"
    backup_file "${TMP}/app.conf"          # no longer pristine -> .bak
    printf 'edited again\n' > "${TMP}/app.conf"
    backup_file "${TMP}/app.conf"          # -> .bak again, overwritten

    [ "$(cat "${TMP}/app.conf.orig")" = "pristine" ]
    [ "$(cat "${TMP}/app.conf.bak")"  = "edited again" ]
}

@test "backup_file preserves mode" {
    journal_init "test" "v1"
    printf 'x\n' > "${TMP}/perm.conf"
    chmod 0640 "${TMP}/perm.conf"
    backup_file "${TMP}/perm.conf"
    [ "$(stat -c %a "${TMP}/perm.conf.bak")" = "640" ]
}

@test "backup_file records the backup path in the journal" {
    journal_init "test" "v1"
    printf 'x\n' > "${TMP}/j.conf"
    backup_file "${TMP}/j.conf" "because"
    grep -q "\"backup\":\"${TMP}/j.conf.bak\"" "$JOURNAL_FILE"
}

# A directory the invoking user may not search, and a stand-in for root that
# can: it opens the directory for the one command it runs, and logs it. The
# directory is the test user's own, so it is also presented as root's, which
# is what makes backup_file ask; _locked_dir_own leaves the real owner.
_locked_dir() {
    _locked_dir_own
    # shellcheck disable=SC2317
    _backup_dir_owner() { echo 0; }
}

# What the privileged existence question looks like in sudo.calls.
_asked_root() { grep -cF " sh $1 $2" "${TMP}/sudo.calls" 2>/dev/null || true; }

_locked_dir_own() {
    mkdir "${TMP}/locked"
    # shellcheck disable=SC2317
    sudo() {
        case "${1:-}" in -v|-n) shift ;; esac
        [[ $# -eq 0 ]] && return 0
        printf '%s\n' "$*" >> "${TMP}/sudo.calls"
        local rc=0
        chmod 0700 "${TMP}/locked"
        "$@" || rc=$?
        chmod 0000 "${TMP}/locked"
        return "$rc"
    }
}

@test "backup_file backs up a file in a directory the invoking user cannot search" {
    [[ "$EUID" -eq 0 ]] && skip "root can see anywhere"
    journal_init "test" "v1"
    _locked_dir
    printf 'root only\n' > "${TMP}/locked/secret.conf"
    chmod 0000 "${TMP}/locked"
    # Invisible to an unprivileged test, exactly as a missing file is.
    [ ! -f "${TMP}/locked/secret.conf" ]

    run backup_file "${TMP}/locked/secret.conf" "replacing it"
    chmod 0700 "${TMP}/locked"
    [ "$status" -eq 0 ]
    [ "$(cat "${TMP}/locked/secret.conf.bak")" = "root only" ]
    [ ! -e "${TMP}/locked/secret.conf.orig" ]
    grep -q "\"action\":\"backup\",\"target\":\"${TMP}/locked/secret.conf\"" "$JOURNAL_FILE"
    grep -q "\"backup\":\"${TMP}/locked/secret.conf.bak\"" "$JOURNAL_FILE"
    [ "$(_asked_root -f "${TMP}/locked/secret.conf")" -eq 1 ]
}

@test "backup_file still does nothing for a file that is absent from such a directory" {
    [[ "$EUID" -eq 0 ]] && skip "root can see anywhere"
    journal_init "test" "v1"
    _locked_dir
    chmod 0000 "${TMP}/locked"
    run backup_file "${TMP}/locked/nothing.conf"
    chmod 0700 "${TMP}/locked"
    [ "$status" -eq 0 ]
    [ ! -e "${TMP}/locked/nothing.conf.bak" ]
    [ ! -e "${TMP}/locked/nothing.conf.orig" ]
    [ "$(wc -l < "$JOURNAL_FILE")" -eq 0 ]
    # Root was asked, and said no: this is not the unprivileged guess.
    [ "$(_asked_root -f "${TMP}/locked/nothing.conf")" -eq 1 ]
    [[ "$output" != *"Cannot check"* ]]
}

@test "backup_file dies when root cannot be asked about a file only root can see" {
    [[ "$EUID" -eq 0 ]] && skip "root can see anywhere"
    journal_init "test" "v1"
    _locked_dir
    printf 'root only\n' > "${TMP}/locked/secret.conf"
    chmod 0000 "${TMP}/locked"
    # A sudo that runs nothing: no timestamp, no terminal to prompt on.
    # shellcheck disable=SC2317
    sudo() { printf '%s\n' "$*" >> "${TMP}/sudo.calls"; return 1; }
    _then() { backup_file "$@"; echo "went on to modify it"; }
    run _then "${TMP}/locked/secret.conf"
    chmod 0700 "${TMP}/locked"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Could not find out whether ${TMP}/locked/secret.conf exists"* ]]
    [[ "$output" != *"went on to modify it"* ]]
    [ ! -e "${TMP}/locked/secret.conf.bak" ]
}

@test "backup_file does not ask root about a directory that someone else has closed" {
    [[ "$EUID" -eq 0 ]] && skip "root can see anywhere"
    journal_init "test" "v1"
    # The real owner: the test user, not root.
    _locked_dir_own
    printf 'not root territory\n' > "${TMP}/locked/secret.conf"
    chmod 0000 "${TMP}/locked"
    run backup_file "${TMP}/locked/secret.conf"
    chmod 0700 "${TMP}/locked"
    [ "$status" -eq 0 ]
    [ "$(grep -c "Cannot check ${TMP}/locked/secret.conf for a backup" <<< "$output")" -eq 1 ]
    [ ! -e "${TMP}/locked/secret.conf.bak" ]
    [ ! -e "${TMP}/sudo.calls" ]
    [ "$(wc -l < "$JOURNAL_FILE")" -eq 0 ]
}

@test "backup_file answers for a relative path in a working directory that cannot be searched, without looping" {
    [[ "$EUID" -eq 0 ]] && skip "root can search anywhere"
    mkdir "${TMP}/cwd"
    printf 'x\n' > "${TMP}/cwd/rel.conf"
    # shellcheck disable=SC2016
    run timeout 20 bash -c '
        . "$1/log.sh"; . "$1/journal.sh"; . "$1/backup.sh"
        sudo() { echo "asked root: $*"; "$@"; }
        cd "$2/cwd" && chmod 0000 "$2/cwd" || exit 9
        backup_file rel.conf
        echo "returned $?"
        backup_file sub/dir/rel.conf
        echo "returned $?"
    ' _ "$LIB" "$TMP"
    chmod 0700 "${TMP}/cwd"
    [ "$status" -eq 0 ]
    [ "$(grep -c '^returned 0$' <<< "$output")" -eq 2 ]
    [[ "$output" != *"asked root"* ]]
    [ ! -e "${TMP}/cwd/rel.conf.bak" ]
}

@test "backup_file backs up through a symlink whose target is in a directory only root can search" {
    [[ "$EUID" -eq 0 ]] && skip "root can see anywhere"
    journal_init "test" "v1"
    _locked_dir
    printf 'behind the link\n' > "${TMP}/locked/real.conf"
    ln -s "${TMP}/locked/real.conf" "${TMP}/link.conf"
    ln -s "${TMP}/nowhere/at-all.conf" "${TMP}/dangling.conf"
    chmod 0000 "${TMP}/locked"

    run backup_file "${TMP}/link.conf"
    [ "$status" -eq 0 ]
    [ "$(_asked_root -f "${TMP}/link.conf")" -eq 1 ]
    [ ! -L "${TMP}/link.conf.bak" ]
    [ "$(cat "${TMP}/link.conf.bak")" = "behind the link" ]
    # A dangling link in plain sight is absent, and root is not asked.
    run backup_file "${TMP}/dangling.conf"
    chmod 0700 "${TMP}/locked"
    [ "$status" -eq 0 ]
    [ ! -e "${TMP}/dangling.conf.bak" ]
    [ "$(_asked_root -f "${TMP}/dangling.conf")" -eq 0 ]
}

@test "backup_file copies what a symlink points to, not the link" {
    journal_init "test" "v1"
    printf 'the content\n' > "${TMP}/real.conf"
    chmod 0640 "${TMP}/real.conf"
    ln -s real.conf "${TMP}/link.conf"
    backup_file "${TMP}/link.conf"
    [ ! -L "${TMP}/link.conf.bak" ]
    [ -f "${TMP}/link.conf.bak" ]
    [ "$(stat -c %a "${TMP}/link.conf.bak")" = "640" ]
    # The point of a backup: it does not change when the original does.
    printf 'changed\n' > "${TMP}/real.conf"
    [ "$(cat "${TMP}/link.conf.bak")" = "the content" ]
    [ -L "${TMP}/link.conf" ]
}

@test "backup_file never writes the backup inside a directory that a .bak link points to" {
    journal_init "test" "v1"
    printf 'current\n' > "${TMP}/real.conf"
    mkdir "${TMP}/somewhere"
    ln -s somewhere "${TMP}/real.conf.bak"
    _then() { backup_file "$@"; echo "went on"; }
    run _then "${TMP}/real.conf"
    # Nothing landed in the directory, whichever way cp took the link.
    [ "$(find "${TMP}/somewhere" -mindepth 1 | wc -l)" -eq 0 ]
    if [[ "$status" -eq 0 ]]; then
        # Replaced (GNU cp): the backup is at its own path.
        [ ! -L "${TMP}/real.conf.bak" ]
        [ "$(cat "${TMP}/real.conf.bak")" = "current" ]
    else
        # Refused: then backup_file died, and the caller did not go on.
        [[ "$output" == *"Could not back up ${TMP}/real.conf"* ]]
        [[ "$output" != *"went on"* ]]
    fi
}

@test "backup_file dies rather than copy into a directory that is where the .bak goes" {
    journal_init "test" "v1"
    printf 'current\n' > "${TMP}/real.conf"
    mkdir "${TMP}/real.conf.bak"
    _then() { backup_file "$@"; echo "went on"; }
    run _then "${TMP}/real.conf"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Could not back up ${TMP}/real.conf"* ]]
    [[ "$output" != *"went on"* ]]
    [ "$(find "${TMP}/real.conf.bak" -mindepth 1 | wc -l)" -eq 0 ]
    # The copy that could not be renamed over the directory is gone too.
    [ "$(find "$TMP" -maxdepth 1 -name 'real.conf.bak.*' | wc -l)" -eq 0 ]
}

@test "the owner of an unsearchable ancestor is that of the directory a link points to" {
    [[ "$EUID" -eq 0 ]] && skip "root owns everything it makes"
    # A link the test user owns, to a directory root owns.
    ln -s / "${TMP}/to-root"
    [ "$(stat -c %u "${TMP}/to-root")" = "$(id -u)" ]
    run _backup_dir_owner "${TMP}/to-root"
    # Gone before anything can walk the tree.
    rm -f "${TMP}/to-root"
    [ "$status" -eq 0 ]
    [ "$output" = "0" ]
    run _backup_dir_owner "${TMP}/no-such-dir"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "backup_file replaces a .bak that is itself a link instead of writing through it" {
    journal_init "test" "v1"
    printf 'current\n' > "${TMP}/real.conf"
    printf 'unrelated\n' > "${TMP}/elsewhere"
    ln -s elsewhere "${TMP}/real.conf.bak"
    backup_file "${TMP}/real.conf"
    [ ! -L "${TMP}/real.conf.bak" ]
    [ "$(cat "${TMP}/real.conf.bak")" = "current" ]
    [ "$(cat "${TMP}/elsewhere")" = "unrelated" ]
    [ "$(find "$TMP" -maxdepth 1 -name 'real.conf.bak.*' | wc -l)" -eq 0 ]
}

@test "backup_file copies under a private name beside the backup, and leaves none behind when the copy fails" {
    [[ "$EUID" -eq 0 ]] && skip "root can read anything"
    journal_init "test" "v1"
    # The private name is what cp writes to: it is what mktemp made, beside
    # the backup, and gone once renamed into place.
    printf 'current\n' > "${TMP}/p.conf"
    chmod 0640 "${TMP}/p.conf"
    local seen=""
    # shellcheck disable=SC2317
    cp() { seen="$*"; command cp "$@"; }
    backup_file "${TMP}/p.conf"
    unset -f cp
    [[ "$seen" == *"${TMP}/p.conf ${TMP}/p.conf.bak."* ]]
    [[ "$seen" != *" ${TMP}/p.conf.bak" ]]
    [ "$(cat "${TMP}/p.conf.bak")" = "current" ]
    [ "$(stat -c %a "${TMP}/p.conf.bak")" = "640" ]
    [ "$(find "$TMP" -maxdepth 1 -name 'p.conf.bak.*' | wc -l)" -eq 0 ]

    # A copy that fails: the source cannot be read. No .bak, no leftover, and
    # the caller does not go on.
    printf 'secret\n' > "${TMP}/q.conf"
    chmod 0000 "${TMP}/q.conf"
    _then() { backup_file "$@"; echo "went on"; }
    run _then "${TMP}/q.conf"
    chmod 0644 "${TMP}/q.conf"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Could not back up ${TMP}/q.conf"* ]]
    [[ "$output" != *"went on"* ]]
    [ ! -e "${TMP}/q.conf.bak" ]
    [ "$(find "$TMP" -maxdepth 1 -name 'q.conf.bak*' | wc -l)" -eq 0 ]
}

@test "backup_file refuses a directory another account can write, and accepts a closed or sticky one" {
    journal_init "test" "v1"
    # The test tree itself passes: 0755, the invoking user's, under /tmp
    # (sticky, with protected symlinks on every host here).
    # On success it names the directory the backup goes into.
    run _backup_dir_closed "${TMP}/x.conf"
    [ "$status" -eq 0 ]
    [ "$output" = "$TMP" ]

    # Group-writable, not sticky: anyone in the group could swap the copy.
    mkdir -m 0775 "${TMP}/open"
    printf 'v\n' > "${TMP}/open/a.conf"
    run _backup_dir_closed "${TMP}/open/a.conf"
    [ "$status" -eq 1 ]
    [[ "$output" == "${TMP}/open is writable by group or other (mode 775)"* ]]
    _then() { backup_file "$@"; echo "went on"; }
    run _then "${TMP}/open/a.conf"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Could not back up ${TMP}/open/a.conf: ${TMP}/open is writable by group or other"* ]]
    [[ "$output" != *"went on"* ]]
    [ ! -e "${TMP}/open/a.conf.bak" ]
    [ "$(find "${TMP}/open" -name 'a.conf.bak*' | wc -l)" -eq 0 ]
    # Nothing was journalled for it.
    [[ "$(cat "$JOURNAL_FILE" 2>/dev/null)" != *"open/a.conf"* ]]

    # Other-writable, same.
    chmod 0757 "${TMP}/open"
    run _backup_dir_closed "${TMP}/open/a.conf"
    [ "$status" -eq 1 ]
    [[ "$output" == *"(mode 757)"* ]]

    # Sticky but only group-writable: the kernel protects nothing there.
    chmod 1775 "${TMP}/open"
    run _backup_dir_closed "${TMP}/open/a.conf"
    [ "$status" -eq 1 ]
    [[ "$output" == *"(mode 1775)"* ]]

    # Sticky and world-writable (what /tmp is): accepted exactly when the
    # kernel keeps root from following someone else's link there, or from
    # opening someone else's file.
    chmod 1777 "${TMP}/open"
    run _backup_dir_closed "${TMP}/open/a.conf"
    if [[ "$(cat /proc/sys/fs/protected_symlinks)" == 1 \
          && "$(cat /proc/sys/fs/protected_regular)" != 0 ]]; then
        [ "$status" -eq 0 ]
        backup_file "${TMP}/open/a.conf"
        [ "$(cat "${TMP}/open/a.conf.bak")" = "v" ]
    else
        [ "$status" -eq 1 ]
        [[ "$output" == *"not a sticky, world-writable directory"* ]]
    fi

    # The rule looks at every ancestor, not only the file's own directory.
    mkdir -m 0755 "${TMP}/open/deeper"
    chmod 0775 "${TMP}/open"
    printf 'w\n' > "${TMP}/open/deeper/b.conf"
    run _backup_dir_closed "${TMP}/open/deeper/b.conf"
    [ "$status" -eq 1 ]
    [[ "$output" == "${TMP}/open is writable"* ]]
    chmod 0755 "${TMP}/open"
    run _backup_dir_closed "${TMP}/open/deeper/b.conf"
    [ "$status" -eq 0 ]
    # A directory owned by a third account cannot be made without root; that
    # branch is covered by reading only.
}

@test "backup_file writes beside the canonical directory, not through a link someone else could repoint" {
    journal_init "test" "v1"
    # A link in an open directory points at a closed one. The rule judges
    # the closed target, and the backup is written there by its canonical
    # path, so repointing the link after the check changes nothing.
    mkdir -m 0755 "${TMP}/closed"
    mkdir -m 0777 "${TMP}/open"
    ln -s ../closed "${TMP}/open/link"
    printf 'c\n' > "${TMP}/closed/f.conf"
    run _backup_dir_closed "${TMP}/open/link/f.conf"
    [ "$status" -eq 0 ]
    [ "$output" = "${TMP}/closed" ]
    local seen=""
    # shellcheck disable=SC2317
    mv() { seen="$*"; command mv "$@"; }
    backup_file "${TMP}/open/link/f.conf"
    unset -f mv
    [[ "$seen" == *" ${TMP}/closed/f.conf.bak" ]]
    [[ "$seen" != *"open/link"* ]]
    [ "$(cat "${TMP}/closed/f.conf.bak")" = "c" ]
    grep -q "\"backup\":\"${TMP}/closed/f.conf.bak\"" "$JOURNAL_FILE"
    # A file in the open directory itself is still refused.
    printf 'o\n' > "${TMP}/open/g.conf"
    _then() { backup_file "$@"; echo "went on"; }
    run _then "${TMP}/open/g.conf"
    [ "$status" -eq 1 ]
    [[ "$output" == *"${TMP}/open is writable by group or other (mode 777)"* ]]
    [[ "$output" != *"went on"* ]]
}

@test "backup_file registers its temporary file for removal at exit, once, and the handler removes it" {
    journal_init "test" "v1"
    # cleanup.sh is not sourced in this process (see setup); a stand-in
    # records what the library would have registered.
    local -a pushed=()
    # shellcheck disable=SC2317
    cleanup_push() { pushed+=("$*"); }
    printf 'a\n' > "${TMP}/r.conf"
    backup_file "${TMP}/r.conf"
    backup_file "${TMP}/r.conf"
    [ "${#pushed[@]}" -eq 1 ]
    [ "${pushed[0]}" = "_backup_tmp_cleanup" ]
    # Nothing to do after a copy that completed...
    [ -z "$_BACKUP_TMP" ]
    _backup_tmp_cleanup
    # ...and a copy interrupted before the rename is removed by the handler.
    : > "${TMP}/r.conf.bak.LEFT0VER"
    _BACKUP_TMP="${TMP}/r.conf.bak.LEFT0VER"
    _backup_tmp_cleanup
    [ ! -e "${TMP}/r.conf.bak.LEFT0VER" ]
    [ -z "$_BACKUP_TMP" ]
}

@test "backup_file never overwrites a .orig it cannot see" {
    [[ "$EUID" -eq 0 ]] && skip "root can see anywhere"
    journal_init "test" "v1"
    _locked_dir
    printf 'as shipped\n' > "${TMP}/locked/app.conf"
    printf 'the first pristine copy\n' > "${TMP}/locked/app.conf.orig"
    # The packaging system shipped exactly the current content: pristine.
    printf 'as shipped\n' > "${TMP}/shipped"
    _maintainer_md5() { md5sum < "${TMP}/shipped" | cut -d' ' -f1; }
    chmod 0000 "${TMP}/locked"

    run backup_file "${TMP}/locked/app.conf"
    chmod 0700 "${TMP}/locked"
    [ "$status" -eq 0 ]
    [ "$(cat "${TMP}/locked/app.conf.orig")" = "the first pristine copy" ]
    [ "$(cat "${TMP}/locked/app.conf.bak")" = "as shipped" ]
}

@test "backup_file asks sudo nothing about a file it can see, or can see is absent" {
    journal_init "test" "v1"
    _locked_dir
    printf 'x\n' > "${TMP}/seen.conf"
    backup_file "${TMP}/seen.conf"
    backup_file "${TMP}/not-there.conf"
    backup_file "${TMP}/no-such-dir/deeper/not-there.conf"
    [ -f "${TMP}/seen.conf.bak" ]
    [ "$(grep -c '^sh -c' "${TMP}/sudo.calls")" -eq 0 ]
    [ "$(grep -c '^cp ' "${TMP}/sudo.calls")" -eq 1 ]
}

# ── apt_add_repo: signing-key fingerprints ────────────────────────────────────
# Since v1.5.0 a caller must pin the signing key (--fingerprint) or say
# explicitly that it will not (--no-fingerprint). Both a downloaded key and an
# existing keyring must hold only pinned primary keys; a keyring that does not
# is moved aside, never used. wget and apt-get are stubbed; the two fixture
# keys are generated once for the file.

setup_file() {
    export APTKEYS="${BATS_FILE_TMPDIR}/aptkeys"
    mkdir -p "${APTKEYS}/gnupg"
    chmod 700 "${APTKEYS}/gnupg"
    local k
    for k in a b; do
        GNUPGHOME="${APTKEYS}/gnupg" gpg --batch --quiet --passphrase '' \
            --quick-gen-key "Fixture ${k} <${k}@example.invalid>" ed25519 sign never 2>/dev/null
        GNUPGHOME="${APTKEYS}/gnupg" gpg --batch --armor --export "${k}@example.invalid" > "${APTKEYS}/${k}.asc"
        GNUPGHOME="${APTKEYS}/gnupg" gpg --batch --export "${k}@example.invalid" > "${APTKEYS}/${k}.gpg"
        GNUPGHOME="${APTKEYS}/gnupg" gpg --batch --with-colons --fingerprint "${k}@example.invalid" \
            | awk -F: '/^fpr:/ { print $10; exit }' > "${APTKEYS}/${k}.fpr"
    done
    cat "${APTKEYS}/a.asc" "${APTKEYS}/b.asc" > "${APTKEYS}/ab.asc"
}

# Point the library at the temp tree and stub the network and apt. WGET_SERVES
# names the fixture the stubbed wget returns; WGET_CALLED records a download.
_apt_env() {
    APT_KEYRING_DIR="${TMP}/keyrings"
    APT_SOURCES_DIR="${TMP}/sources"
    mkdir -p "$APT_SOURCES_DIR"
    FPR_A="$(cat "${APTKEYS}/a.fpr")"
    FPR_B="$(cat "${APTKEYS}/b.fpr")"
    WGET_CALLED="${TMP}/wget.called"
    # shellcheck disable=SC2317
    wget() {
        local out="" url=""
        while [[ $# -gt 0 ]]; do
            case "$1" in -qO) out="$2"; shift 2 ;; *) url="$1"; shift ;; esac
        done
        : > "$WGET_CALLED"
        cp "${APTKEYS}/${WGET_SERVES}" "$out"
    }
    _apt_stub
}

# A stub apt-get and dpkg, for everything in apt.sh that runs them. apt-get
# must be a real executable on PATH, not a shell function: the library goes
# through `sudo env … apt-get`, and env execs binaries directly, so a function
# is invisible to it. State lives under APT_STUB:
#   calls            one line per apt-get run: LC_ALL, DEBIAN_FRONTEND, arguments
#   sleeps           one line per sleep the library asked for (sleep is stubbed)
#   dpkg/<pkg>       "<status> <version>": what the stubbed dpkg -l reports
#   provided/<pkg>   install exits 0 without installing it (a provided package)
#   version          the version install installs (default 1.0)
#   lock-failures    N: the next N updates fail on the lists lock
#   update-fail      every update fails, not on a lock
#   update-stderr    every update fails, printing this file on stderr
#   tmp-probe        each run appends the number of entries in TMPDIR to tmp-count
#   plus-names       names ending in + that are real packages, one per line
#   validate-fail    a scoped update (Dir::Etc::sourcelist) fails as apt does
#                    for a suite the repository does not serve
#   validate-output  a scoped update prints this file on stderr and exits
#                    with the status in validate-exit (default 100)
#   change-fail      install, remove and purge fail, changing nothing
# LC_ALL and DEBIAN_FRONTEND are unset here so that what the stub logs is what
# the library passed, not what the test environment (a CI runner) exported.
_apt_stub() {
    export APT_STUB="${TMP}/aptstub"
    mkdir -p "${APT_STUB}/dpkg" "${APT_STUB}/provided" "${TMP}/bin"
    unset LC_ALL DEBIAN_FRONTEND
    cat > "${TMP}/bin/apt-get" <<'STUB'
#!/usr/bin/env bash
set -u
printf 'LC_ALL=%s DEBIAN_FRONTEND=%s %s\n' "${LC_ALL:-unset}" "${DEBIAN_FRONTEND:-unset}" "$*" \
    >> "${APT_STUB}/calls"
if [[ -e "${APT_STUB}/tmp-probe" ]]; then
    find "${TMPDIR:-/tmp}" -mindepth 1 | wc -l >> "${APT_STUB}/tmp-count"
fi
action="" skip=0 ended=0
pkgs=()
plain='^[a-z0-9][a-z0-9+.:-]*$'
for a in "$@"; do
    if [[ "$skip" -eq 1 ]]; then skip=0; continue; fi
    if [[ "$ended" -eq 0 ]]; then
        case "$a" in
            --) ended=1; continue ;;
            -o|-t|-c|--target-release) skip=1; continue ;;
            -*) continue ;;
        esac
    fi
    if [[ -z "$action" ]]; then action="$a"; continue; fi
    # Like apt, only a plain name is a package to install as named: not a
    # local file, a glob, or a <pkg>- / <pkg>+ suffix form (unless a package
    # really has that name: plus-names lists those).
    case "$a" in /*|./*|../*|*.deb) continue ;; esac
    a="${a%%[=/]*}"
    [[ "$a" =~ $plain && "$a" != *- ]] || continue
    if [[ "$a" == *+ ]] && ! grep -qxF -- "$a" "${APT_STUB}/plus-names" 2>/dev/null; then continue; fi
    pkgs+=("$a")
done
case "$action" in
    update)
        if [[ -f "${APT_STUB}/update-stderr" ]]; then
            cat "${APT_STUB}/update-stderr" >&2
            exit 100
        fi
        if [[ -f "${APT_STUB}/lock-failures" ]]; then
            n="$(cat "${APT_STUB}/lock-failures")"
            if [[ "$n" -gt 0 ]]; then
                echo "$(( n - 1 ))" > "${APT_STUB}/lock-failures"
                echo "E: Could not get lock /var/lib/apt/lists/lock. It is held by process 1 (apt-get)" >&2
                exit 100
            fi
        fi
        if [[ -e "${APT_STUB}/update-fail" ]] \
                || { [[ -e "${APT_STUB}/validate-fail" && "$*" == *Dir::Etc::sourcelist=* ]]; }; then
            # As apt prints it: the fetch on stdout, the error on stderr.
            echo "Ign:1 https://example.invalid/repo stable InRelease"
            echo "Err:2 https://example.invalid/repo stable Release"
            echo "  404  Not Found"
            echo "E: The repository 'https://example.invalid/repo stable Release' does not have a Release file." >&2
            exit 100
        fi
        if [[ -f "${APT_STUB}/validate-output" && "$*" == *Dir::Etc::sourcelist=* ]]; then
            cat "${APT_STUB}/validate-output" >&2
            exit "$(cat "${APT_STUB}/validate-exit" 2>/dev/null || echo 100)"
        fi
        echo "stub update done" ;;
    install|remove|purge)
        if [[ -e "${APT_STUB}/change-fail" ]]; then
            echo "E: Unable to correct problems, you have held broken packages." >&2
            exit 100
        fi
        version=1.0
        [[ -f "${APT_STUB}/version" ]] && version="$(cat "${APT_STUB}/version")"
        for p in ${pkgs[@]+"${pkgs[@]}"}; do
            case "$action" in
                install)
                    [[ -e "${APT_STUB}/provided/${p}" ]] \
                        || echo "ii ${version}" > "${APT_STUB}/dpkg/${p}" ;;
                remove)
                    if [[ -f "${APT_STUB}/dpkg/${p}" ]]; then
                        echo "rc ${version}" > "${APT_STUB}/dpkg/${p}"
                    fi ;;
                purge)
                    rm -f "${APT_STUB}/dpkg/${p}" ;;
            esac
        done ;;
esac
exit 0
STUB
    chmod +x "${TMP}/bin/apt-get"
    PATH="${TMP}/bin:${PATH}"

    # shellcheck disable=SC2317
    sleep() { printf 'sleep %s\n' "$*" >> "${APT_STUB}/sleeps"; }
    # The shape of `dpkg -l <pkg>`: header lines, then status, name, version.
    # shellcheck disable=SC2317
    dpkg() {
        local st ver listed
        [[ "${1:-}" == -l && -f "${APT_STUB}/dpkg/${2:-}" ]] || return 1
        read -r st ver listed < "${APT_STUB}/dpkg/$2"
        printf '%s\n' 'Desired=Unknown/Install/Remove/Purge/Hold' '||/ Name  Version  Architecture  Description'
        printf '%s  %s  %s  all  stub package\n' "$st" "${listed:-$2}" "$ver"
    }
}

# _pkg_is <package> <status> [version] [listed-as] — set what the stubbed dpkg
# reports when asked for <package>. dpkg lists a package with or without an
# architecture qualifier whichever form it was asked for; [listed-as] is the
# name in its listing when that differs from the name asked for.
_pkg_is() {
    echo "$2 ${3:-1.0} ${4:-}" > "${APT_STUB}/dpkg/$1"
}

# _verify — provision-report --verify over the test journal.
_verify() {
    run env JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 "${BIN}/provision-report" --verify
}

# _calls — the apt-get runs so far, one per line; _journal — the records.
_calls() { cat "${APT_STUB}/calls" 2>/dev/null || true; }
_journal() { cat "$JOURNAL_FILE" 2>/dev/null || true; }

_add() {
    apt_add_repo "$@" fixture 'https://example.invalid/key' 'https://example.invalid/repo' stable
}

@test "apt_add_repo refuses a call with neither --fingerprint nor --no-fingerprint" {
    _apt_env; WGET_SERVES=a.asc
    run _add
    [ "$status" -ne 0 ]
    [[ "$output" == *"pass --fingerprint"* ]]
    [ ! -e "$WGET_CALLED" ]
}

@test "apt_add_repo refuses --fingerprint together with --no-fingerprint" {
    _apt_env; WGET_SERVES=a.asc
    run _add --fingerprint "$FPR_A" --no-fingerprint
    [ "$status" -ne 0 ]
    [[ "$output" == *"mutually exclusive"* ]]
}

@test "apt_add_repo rejects a malformed fingerprint" {
    _apt_env; WGET_SERVES=a.asc
    run _add --fingerprint 'E158C569'
    [ "$status" -ne 0 ]
    [[ "$output" == *"not a key fingerprint"* ]]
}

@test "apt_add_repo installs a served key that matches the pin" {
    _apt_env; WGET_SERVES=a.asc
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    [ "$(apt_key_fingerprints "${APT_KEYRING_DIR}/fixture.gpg")" = "$FPR_A" ]
    grep -qxF "Signed-By: ${APT_KEYRING_DIR}/fixture.gpg" "${APT_SOURCES_DIR}/fixture.sources"
}

@test "apt_add_repo installs a binary (non-armoured) key as served" {
    _apt_env; WGET_SERVES=a.gpg
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    cmp "${APTKEYS}/a.gpg" "${APT_KEYRING_DIR}/fixture.gpg"
}

@test "apt_add_repo refuses a served key that is not pinned, and installs nothing" {
    _apt_env; WGET_SERVES=b.asc
    run _add --fingerprint "$FPR_A"
    [ "$status" -ne 0 ]
    [[ "$output" == *"not the pinned key"* ]]
    [ ! -e "${APT_KEYRING_DIR}/fixture.gpg" ]
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]
}

@test "apt_add_repo refuses a bundle carrying an extra, unpinned key" {
    _apt_env; WGET_SERVES=ab.asc
    run _add --fingerprint "$FPR_A"
    [ "$status" -ne 0 ]
    [ ! -e "${APT_KEYRING_DIR}/fixture.gpg" ]
}

@test "apt_add_repo accepts a bundle when every key is pinned, spaces and case ignored" {
    _apt_env; WGET_SERVES=ab.asc
    local list
    list="$(tr '[:upper:]' '[:lower:]' <<< "$FPR_A"), $(sed 's/.\{4\}/& /g' <<< "$FPR_B")"
    run _add --fingerprint "$list"
    [ "$status" -eq 0 ]
    [ "$(apt_key_fingerprints "${APT_KEYRING_DIR}/fixture.gpg" | sort | paste -sd, -)" = \
      "$(printf '%s\n' "$FPR_A" "$FPR_B" | sort | paste -sd, -)" ]
}

@test "apt_add_repo moves a mismatched existing keyring aside and fetches again" {
    _apt_env; WGET_SERVES=a.asc
    mkdir -p "$APT_KEYRING_DIR"
    cp "${APTKEYS}/b.gpg" "${APT_KEYRING_DIR}/fixture.gpg"
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    [ "$(apt_key_fingerprints "${APT_KEYRING_DIR}/fixture.gpg")" = "$FPR_A" ]
    ls "${APT_KEYRING_DIR}"/fixture.gpg.untrusted.* >/dev/null
    [ -e "$WGET_CALLED" ]
}

@test "apt_add_repo leaves a correctly configured, pinned repo alone" {
    _apt_env; WGET_SERVES=a.asc
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    rm -f "$WGET_CALLED"
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    [[ "$output" == *"already configured"* ]]
    [ ! -e "$WGET_CALLED" ]
}

@test "apt_add_repo refuses a glob as a fingerprint without expanding it" {
    _apt_env; WGET_SERVES=a.asc
    run _add --fingerprint '*'
    [ "$status" -ne 0 ]
    [[ "$output" == *"'*' is not a key fingerprint"* ]]
}

@test "apt_add_repo leaves the keyring world-readable under a restrictive umask" {
    _apt_env; WGET_SERVES=a.asc
    # run executes in a subshell, so the umask does not leak out of the test.
    _add_umask077() { umask 077; _add "$@"; }
    run _add_umask077 --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "${APT_KEYRING_DIR}/fixture.gpg")" = 644 ]
}

@test "apt_add_repo leaves the sources file world-readable under a restrictive umask" {
    _apt_env; WGET_SERVES=a.asc
    _add_umask077() { umask 077; _add "$@"; }
    run _add_umask077 --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "${APT_SOURCES_DIR}/fixture.sources")" = 644 ]
    # Readable, so the second call sees it is already configured as asked
    # instead of rewriting it.
    run _add_umask077 --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    [[ "$output" == *"already configured"* ]]
    [[ "$output" != *"different settings"* ]]
}

@test "apt_add_repo --no-fingerprint installs whatever is served, with a warning" {
    _apt_env; WGET_SERVES=b.asc
    run _add --no-fingerprint
    [ "$status" -eq 0 ]
    [[ "$output" == *"--no-fingerprint"* ]]
    [ "$(apt_key_fingerprints "${APT_KEYRING_DIR}/fixture.gpg")" = "$FPR_B" ]
}

# ── apt_install_list parsing ──────────────────────────────────────────────────

@test "apt_install_list skips comments, blanks and whitespace" {
    cat > "${TMP}/pkgs.list" <<'LIST'
# a comment
alpha

  beta
gamma   # trailing comment

#delta
LIST

    # The stub must be a real executable on PATH, not a shell function:
    # apt_install_list goes through `sudo env … apt-get`, and env execs
    # binaries directly, so an exported bash function is invisible to it.
    mkdir -p "${TMP}/bin"
    cat > "${TMP}/bin/apt-get" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@"
STUB
    chmod +x "${TMP}/bin/apt-get"
    PATH="${TMP}/bin:${PATH}"

    run apt_install_list "${TMP}/pkgs.list"
    [ "$status" -eq 0 ]
    [[ "$output" == *"3 packages"* ]]
    [[ "$output" == *alpha* && "$output" == *beta* && "$output" == *gamma* ]]
    [[ "$output" != *delta* ]]
}

@test "apt_install_list reads a last line that has no trailing newline" {
    printf 'alpha\nbeta' > "${TMP}/pkgs.list"
    mkdir -p "${TMP}/bin"
    cat > "${TMP}/bin/apt-get" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@"
STUB
    chmod +x "${TMP}/bin/apt-get"
    PATH="${TMP}/bin:${PATH}"

    run apt_install_list "${TMP}/pkgs.list"
    [ "$status" -eq 0 ]
    [[ "$output" == *"2 packages"* ]]
    [[ "$output" == *beta* ]]
}

@test "apt_install_list fails loudly on a missing manifest" {
    run apt_install_list "${TMP}/nope.list"
    [ "$status" -ne 0 ]
    [[ "$output" == *"Package list not found"* ]]
}

@test "apt_install_list waits for the dpkg lock and journals one record per package it installed" {
    _apt_stub
    journal_init "test" "v1"
    _pkg_is alpha ii
    printf '%s\n' alpha beta gamma > "${TMP}/pkgs.list"
    run apt_install_list "${TMP}/pkgs.list"
    [ "$status" -eq 0 ]
    [ "$(_calls | grep -c 'DPkg::Lock::Timeout=1200')" -eq 1 ]
    [ "$(_journal | wc -l)" -eq 2 ]
    [ "$(_journal | grep -c '"action":"install","target":"beta","detail":"package list pkgs.list ')" -eq 1 ]
    [ "$(_journal | grep -c '"action":"install","target":"gamma"')" -eq 1 ]
}

# ── apt locks ─────────────────────────────────────────────────────────────────
# On a freshly booted host another apt process usually holds one of apt's two
# locks. Installs, removes and purges pass apt's own dpkg-lock timeout; updates
# go through apt_update_wait, which retries on the lists lock.

@test "APT_LOCK_WAIT and APT_LOCK_RETRY default to 1200 and 10" {
    [ "$APT_LOCK_WAIT" -eq 1200 ]
    [ "$APT_LOCK_RETRY" -eq 10 ]
}

@test "APT_LOCK_WAIT and APT_LOCK_RETRY set before sourcing are kept" {
    run bash -c 'APT_LOCK_WAIT=60; APT_LOCK_RETRY=2; . "$1/log.sh"; . "$1/apt.sh"; echo "${APT_LOCK_WAIT} ${APT_LOCK_RETRY}"' _ "$LIB"
    [ "$status" -eq 0 ]
    [ "$output" = "60 2" ]
}

@test "apt_lock_wait_message names the wait in minutes" {
    APT_LOCK_WAIT=600
    run apt_lock_wait_message
    [ "$status" -eq 0 ]
    [[ "$output" == *"up to 10 minutes"* ]]
    [ "${#lines[@]}" -eq 1 ]
}

@test "apt_update_wait retries while apt reports the lists lock, says so once, then succeeds" {
    _apt_stub
    echo 2 > "${APT_STUB}/lock-failures"
    run apt_update_wait -qq
    [ "$status" -eq 0 ]
    [ "$(_calls | wc -l)" -eq 3 ]
    [ "$(_calls | grep -c '^LC_ALL=C DEBIAN_FRONTEND=unset update -qq$')" -eq 3 ]
    [ "$(grep -c '^sleep 10$' "${APT_STUB}/sleeps")" -eq 2 ]
    [ "$(grep -c 'holds the package lists lock' <<< "$output")" -eq 1 ]
    [[ "$output" == *"[INFO]"*"holds the package lists lock"* ]]
    [[ "$output" == *"stub update done"* ]]
    # The lock errors of the attempts that were retried are not shown.
    [[ "$output" != *"Could not get lock"* ]]
}

@test "apt_update_wait returns a failure that is not a lock at once, with apt's status" {
    _apt_stub
    : > "${APT_STUB}/update-fail"
    run apt_update_wait
    [ "$status" -eq 100 ]
    [ "$(_calls | wc -l)" -eq 1 ]
    [ ! -e "${APT_STUB}/sleeps" ]
    [[ "$output" == *"does not have a Release file"* ]]
    [[ "$output" != *"holds the package lists lock"* ]]
}

@test "apt_update_wait gives up after APT_LOCK_WAIT seconds of waiting, with apt's status" {
    _apt_stub
    echo 99 > "${APT_STUB}/lock-failures"
    APT_LOCK_WAIT=30
    APT_LOCK_RETRY=10
    run apt_update_wait
    [ "$status" -eq 100 ]
    [ "$(_calls | wc -l)" -eq 4 ]
    [ "$(grep -c '^sleep 10$' "${APT_STUB}/sleeps")" -eq 3 ]
    [ "$(grep -c 'holds the package lists lock' <<< "$output")" -eq 1 ]
    [ "$(grep -c 'Could not get lock' <<< "$output")" -eq 1 ]
}

@test "apt_update_wait sends the waiting line to APT_WAIT_NOTICE_FD when set" {
    _apt_stub
    echo 1 > "${APT_STUB}/lock-failures"
    local out
    { out="$(APT_WAIT_NOTICE_FD=4 apt_update_wait 2>&1)"; } 4> "${TMP}/notice"
    grep -q 'holds the package lists lock' "${TMP}/notice"
    [[ "$out" != *"holds the package lists lock"* ]]
    [[ "$out" == *"stub update done"* ]]
}

@test "apt_update_wait does not take the phrase in the middle of a line for a lock" {
    _apt_stub
    echo 'E: Failed to fetch https://example.invalid/InRelease  Could not get lock on the mirror' > "${APT_STUB}/update-stderr"
    run apt_update_wait
    [ "$status" -eq 100 ]
    [ "$(_calls | wc -l)" -eq 1 ]
    [ ! -e "${APT_STUB}/sleeps" ]
    [[ "$output" != *"holds the package lists lock"* ]]
    [[ "$output" == *"Failed to fetch"* ]]
}

@test "apt_update_wait retries on apt's lock line whichever path it names" {
    _apt_stub
    APT_LOCK_WAIT=10
    printf '%s\n' 'E: Could not get lock /var/lib/apt/lists/ - open (11: Resource temporarily unavailable)' \
        'E: Unable to lock directory /var/lib/apt/lists/' > "${APT_STUB}/update-stderr"
    run apt_update_wait
    [ "$status" -eq 100 ]
    [ "$(_calls | wc -l)" -eq 2 ]
    [ "$(grep -c '^sleep 10$' "${APT_STUB}/sleeps")" -eq 1 ]
}

@test "apt_update_wait does not retry when apt may not open the lock" {
    _apt_stub
    printf '%s\n' 'E: Could not open lock file /var/lib/apt/lists/lock - open (13: Permission denied)' \
        'E: Unable to lock directory /var/lib/apt/lists/' > "${APT_STUB}/update-stderr"
    run apt_update_wait
    [ "$status" -eq 100 ]
    [ "$(_calls | wc -l)" -eq 1 ]
    [ ! -e "${APT_STUB}/sleeps" ]
}

@test "apt_update_wait leaves no temporary file, during the update or after it" {
    _apt_stub
    export TMPDIR="${TMP}/tmpdir"
    mkdir -p "$TMPDIR"
    : > "${APT_STUB}/tmp-probe"
    echo 1 > "${APT_STUB}/lock-failures"
    run apt_update_wait
    [ "$status" -eq 0 ]
    # Nothing there while apt-get ran (an interrupt then leaves nothing)…
    [ "$(sort -u "${APT_STUB}/tmp-count" | tr -d ' ')" = "0" ]
    [ "$(wc -l < "${APT_STUB}/tmp-count")" -eq 2 ]
    # …and nothing after, on the failed path either.
    : > "${APT_STUB}/update-fail"
    run apt_update_wait
    [ "$status" -eq 100 ]
    [ "$(find "$TMPDIR" -mindepth 1 | wc -l)" -eq 0 ]
}

@test "APT_LOCK_RETRY=0 falls back to 10 with one warning instead of spinning" {
    _apt_stub
    echo 99 > "${APT_STUB}/lock-failures"
    _twice() { APT_LOCK_WAIT=20; APT_LOCK_RETRY=0; apt_update_wait; echo "first: $?"; apt_update_wait; echo "second: $?"; }
    run _twice
    [ "$status" -eq 0 ]
    [[ "$output" == *"first: 100"* ]]
    [[ "$output" == *"second: 100"* ]]
    [ "$(grep -c "APT_LOCK_RETRY='0' is not a positive number" <<< "$output")" -eq 1 ]
    # Two calls, each one attempt plus two retries ten seconds apart.
    [ "$(_calls | wc -l)" -eq 6 ]
    [ "$(grep -c '^sleep 10$' "${APT_STUB}/sleeps")" -eq 4 ]
    [ "$(wc -l < "${APT_STUB}/sleeps")" -eq 4 ]
}

@test "a non-numeric APT_LOCK_WAIT falls back to 1200 with a warning and never reaches apt or arithmetic" {
    _apt_stub
    # An array subscript in arithmetic would run the command substitution.
    APT_LOCK_WAIT="x[\$(touch ${TMP}/pwned)]"
    run apt_install alpha
    [ "$status" -eq 0 ]
    [ "$(grep -c "is not a number of seconds" <<< "$output")" -eq 1 ]
    _calls | grep -q ' install -y -o DPkg::Lock::Timeout=1200 alpha$'
    run apt_lock_wait_message
    [ "$status" -eq 0 ]
    [[ "$output" == *"up to 20 minutes"* ]]
    echo 1 > "${APT_STUB}/lock-failures"
    run apt_update_wait
    [ "$status" -eq 0 ]
    [[ "$output" == *"up to 20 minutes"* ]]
    [ ! -e "${TMP}/pwned" ]
}

@test "APT_LOCK_WAIT=08 and APT_LOCK_RETRY=08 fall back instead of breaking arithmetic as octal" {
    _apt_stub
    APT_LOCK_WAIT=08
    run apt_lock_wait_message
    [ "$status" -eq 0 ]
    [ "$(grep -c "APT_LOCK_WAIT='08' is not a number of seconds" <<< "$output")" -eq 1 ]
    [[ "$output" == *"up to 20 minutes"* ]]
    [[ "$output" != *"value too great for base"* ]]

    APT_LOCK_WAIT=1200
    APT_LOCK_RETRY=08
    echo 1 > "${APT_STUB}/lock-failures"
    run apt_update_wait
    [ "$status" -eq 0 ]
    [ "$(grep -c "APT_LOCK_RETRY='08' is not a positive number" <<< "$output")" -eq 1 ]
    [ "$(grep -c '^sleep 10$' "${APT_STUB}/sleeps")" -eq 1 ]
    [[ "$output" != *"value too great for base"* ]]

    # Out of range is refused too.
    APT_LOCK_RETRY=10
    APT_LOCK_WAIT=1000000
    run apt_install alpha
    [ "$status" -eq 0 ]
    _calls | grep -q ' -o DPkg::Lock::Timeout=1200 alpha$'
}

@test "a bad APT_LOCK_WAIT set before sourcing is corrected once, with one warning" {
    # shellcheck disable=SC2016
    run bash -c '
        APT_LOCK_WAIT=soon
        . "$1/log.sh"; . "$1/apt.sh"
        echo "after sourcing: ${APT_LOCK_WAIT}"
        first="$(apt_lock_wait_message)"
        second="$(apt_lock_wait_message)"
        echo "$second"
    ' _ "$LIB" 2>&1
    [ "$status" -eq 0 ]
    [[ "$output" == *"after sourcing: 1200"* ]]
    [[ "$output" == *"up to 20 minutes"* ]]
    [ "$(grep -c "APT_LOCK_WAIT='soon' is not a number of seconds" <<< "$output")" -eq 1 ]
}

@test "apt.sh sourced before log.sh corrects a bad APT_LOCK_WAIT without dying on a missing log_warn" {
    # shellcheck disable=SC2016
    run bash -c '
        set -euo pipefail
        APT_LOCK_WAIT=08
        APT_LOCK_RETRY=0
        . "$1/apt.sh"
        echo "sourced: ${APT_LOCK_WAIT} ${APT_LOCK_RETRY}"
    ' _ "$LIB" 2>&1
    [ "$status" -eq 0 ]
    [ "$output" = "sourced: 1200 10" ]
}

@test "apt_update_wait survives an APT_WAIT_NOTICE_FD that is not open, or not a number" {
    _apt_stub
    _strict() { set -euo pipefail; APT_WAIT_NOTICE_FD="$1" apt_update_wait; echo "returned $?"; }
    echo 1 > "${APT_STUB}/lock-failures"
    run _strict 97
    [ "$status" -eq 0 ]
    [[ "$output" == *"returned 0"* ]]
    [ "$(grep -c 'holds the package lists lock' <<< "$output")" -eq 1 ]
    echo 1 > "${APT_STUB}/lock-failures"
    run _strict '2; echo injected'
    [ "$status" -eq 0 ]
    [[ "$output" == *"returned 0"* ]]
    [ "$(grep -c 'holds the package lists lock' <<< "$output")" -eq 1 ]
    [[ "$output" != *injected* ]]
}

@test "apt_install passes the dpkg lock timeout, non-interactively" {
    _apt_stub
    run apt_install alpha
    [ "$status" -eq 0 ]
    [ "$(_calls | wc -l)" -eq 1 ]
    _calls | grep -q '^LC_ALL=unset DEBIAN_FRONTEND=noninteractive install -y -o DPkg::Lock::Timeout=1200 alpha$'
}

@test "apt_remove passes the dpkg lock timeout, non-interactively" {
    _apt_stub
    _pkg_is alpha ii
    APT_LOCK_WAIT=300
    run apt_remove alpha
    [ "$status" -eq 0 ]
    [ "$(_calls | wc -l)" -eq 1 ]
    _calls | grep -q '^LC_ALL=unset DEBIAN_FRONTEND=noninteractive remove -y -o DPkg::Lock::Timeout=300 alpha$'
}

@test "apt_purge passes the dpkg lock timeout, non-interactively" {
    _apt_stub
    _pkg_is alpha ii
    run apt_purge alpha
    [ "$status" -eq 0 ]
    [ "$(_calls | wc -l)" -eq 1 ]
    _calls | grep -q '^LC_ALL=unset DEBIAN_FRONTEND=noninteractive purge -y -o DPkg::Lock::Timeout=1200 alpha$'
}

# ── apt_change and its wrappers: journal only what changed ────────────────────
# apt-get exits 0 for a package it leaves alone, so "apt succeeded" is not
# "this was installed". The journal follows dpkg's state before and after.

@test "apt_pkg_state prints status and version, and nothing for an unknown package" {
    _apt_stub
    _pkg_is alpha ii 2.4-1
    run apt_pkg_state alpha
    [ "$status" -eq 0 ]
    [ "$output" = "ii 2.4-1" ]
    run apt_pkg_state nosuch
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "apt_pkg_state matches a name with or without the architecture qualifier on either side" {
    _apt_stub
    # Asked for with a qualifier, listed without one.
    _pkg_is alpha:amd64 ii 1.1 alpha
    run apt_pkg_state alpha:amd64
    [ "$status" -eq 0 ]
    [ "$output" = "ii 1.1" ]
    # Asked for without a qualifier, listed with one.
    _pkg_is beta ii 1.2 beta:amd64
    run apt_pkg_state beta
    [ "$status" -eq 0 ]
    [ "$output" = "ii 1.2" ]
    # Both qualified and the same.
    _pkg_is gamma:arm64 ii 1.3 gamma:arm64
    run apt_pkg_state gamma:arm64
    [ "$output" = "ii 1.3" ]
    # Two different architectures are not the same package.
    _pkg_is delta:arm64 ii 1.4 delta:amd64
    run apt_pkg_state delta:arm64
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    # A longer name that merely starts with the one asked for is not a match.
    _pkg_is eps ii 1.5 epsilon
    run apt_pkg_state eps
    [ -z "$output" ]
}

@test "apt_install sees a package asked for with an architecture that dpkg lists without one as installed" {
    _apt_stub
    journal_init "test" "v1"
    : > "${APT_STUB}/provided/alpha:amd64"
    _pkg_is alpha:amd64 ii 1.0 alpha
    run apt_install alpha:amd64
    [ "$status" -eq 0 ]
    [[ "$output" != *"did not install"* ]]
    [ "$(_journal | wc -l)" -eq 0 ]
}

@test "apt_install journals nothing for a package that is already installed" {
    _apt_stub
    journal_init "test" "v1"
    _pkg_is alpha ii
    run apt_install alpha
    [ "$status" -eq 0 ]
    [ "$(_calls | wc -l)" -eq 1 ]
    [ "$(_journal | wc -l)" -eq 0 ]
    [[ "$output" != *"[WARN]"* ]]
}

@test "apt_install journals one record, with both states, for each package it installed" {
    _apt_stub
    journal_init "test" "v1"
    _pkg_is alpha ii
    run apt_install alpha beta
    [ "$status" -eq 0 ]
    _calls | grep -q ' alpha beta$'
    [ "$(_journal | wc -l)" -eq 1 ]
    [ "$(_journal | grep -c '"action":"install","target":"beta"')" -eq 1 ]
    _journal | grep -qF '(dpkg: not known -> ii 1.0)'
    _journal | grep -qF '"operation":"install","before":"not known","after":"ii 1.0"'
}

@test "apt_install journals an upgrade: the version changed" {
    _apt_stub
    journal_init "test" "v1"
    _pkg_is alpha ii 0.9
    run apt_install alpha
    [ "$status" -eq 0 ]
    [ "$(_journal | wc -l)" -eq 1 ]
    _journal | grep -qF '"before":"ii 0.9","after":"ii 1.0"'
}

@test "apt_install warns about a provided package and does not record or die" {
    _apt_stub
    journal_init "test" "v1"
    : > "${APT_STUB}/provided/virtualpkg"
    run apt_install virtualpkg beta
    [ "$status" -eq 0 ]
    [[ "$output" == *"[WARN]"*"did not install 'virtualpkg'"* ]]
    [[ "$output" != *"did not install 'beta'"* ]]
    [ "$(_journal | wc -l)" -eq 1 ]
    [ "$(_journal | grep -c '"target":"virtualpkg"')" -eq 0 ]
    [ "$(_journal | grep -c '"target":"beta"')" -eq 1 ]
}

@test "apt_install passes the options before -- to apt-get, and tracks a versioned package by name" {
    _apt_stub
    journal_init "test" "v1"
    run apt_install --no-install-recommends --allow-downgrades -- alpha=1.0 beta
    [ "$status" -eq 0 ]
    _calls | grep -q ' install -y -o DPkg::Lock::Timeout=1200 --no-install-recommends --allow-downgrades -- alpha=1.0 beta$'
    [ "$(_journal | wc -l)" -eq 2 ]
    [ "$(_journal | grep -c '"action":"install","target":"alpha"')" -eq 1 ]
    [ "$(_journal | grep -c '"action":"install","target":"beta"')" -eq 1 ]
}

@test "apt_install --reason sets the journal detail and is not passed to apt-get" {
    _apt_stub
    journal_init "test" "v1"
    run apt_install --reason "needed by the widget" alpha
    [ "$status" -eq 0 ]
    [ "$(_calls | grep -c 'reason\|widget')" -eq 0 ]
    _calls | grep -q ' alpha$'
    _journal | grep -qF '"target":"alpha","detail":"needed by the widget (dpkg: not known -> ii 1.0)"'

    run apt_install --no-install-recommends --reason="second form" -- beta
    [ "$status" -eq 0 ]
    [ "$(_calls | grep -c 'reason\|second')" -eq 0 ]
    _calls | grep -q ' --no-install-recommends -- beta$'
    _journal | grep -qF '"target":"beta","detail":"second form (dpkg: not known -> ii 1.0)"'
}

@test "apt_install passes the caller's -- on to apt-get, and not when the caller gave none" {
    _apt_stub
    run apt_install -- alpha
    [ "$status" -eq 0 ]
    _calls | grep -q ' install -y -o DPkg::Lock::Timeout=1200 -- alpha$'
    run apt_remove --reason "gone" -- alpha
    [ "$status" -eq 0 ]
    _calls | grep -q ' remove -y -o DPkg::Lock::Timeout=1200 -- alpha$'
    run apt_purge -- alpha
    [ "$status" -eq 0 ]
    _calls | grep -q ' purge -y -o DPkg::Lock::Timeout=1200 -- alpha$'
    # The form without a -- is passed as it always was.
    run apt_install beta
    [ "$status" -eq 0 ]
    _calls | grep -q ' install -y -o DPkg::Lock::Timeout=1200 beta$'
}

@test "apt_install_list refuses a line that is not a package name, and runs nothing" {
    _apt_stub
    printf '%s\n' '# tools' alpha '-oFoo::Bar=1' beta > "${TMP}/pkgs.list"
    run apt_install_list "${TMP}/pkgs.list"
    [ "$status" -eq 1 ]
    [[ "$output" == *"${TMP}/pkgs.list: line 3 is not one package name: '-oFoo::Bar=1'"* ]]
    [ "$(_calls | wc -l)" -eq 0 ]
}

@test "apt_install_list refuses two names on one line, naming the line as written" {
    _apt_stub
    printf '%s\n' alpha '  foo bar  # two of them' beta > "${TMP}/pkgs.list"
    run apt_install_list "${TMP}/pkgs.list"
    [ "$status" -eq 1 ]
    [[ "$output" == *"${TMP}/pkgs.list: line 2 is not one package name: '  foo bar  # two of them'"* ]]
    [[ "$output" != *foobar* ]]
    [ "$(_calls | wc -l)" -eq 0 ]
}

@test "apt_install_list refuses a removal suffix, a glob, a path and an upper-case name" {
    _apt_stub
    local bad
    for bad in 'beta-' 'beta-=1.0' 'lib*' 'lib?' 'lib[ab]' './local.deb' '/tmp/x.deb' 'Alpha' 'alpha=1.0*' 'alpha/' 'alpha:'; do
        printf '%s\n' alpha "$bad" > "${TMP}/pkgs.list"
        run apt_install_list "${TMP}/pkgs.list"
        [ "$status" -eq 1 ]
        [[ "$output" == *"line 2 is not one package name: '${bad}'"* ]]
    done
    [ "$(_calls | wc -l)" -eq 0 ]
}

@test "apt_install_list accepts a name with an architecture, a version or a release" {
    _apt_stub
    printf '%s\n' 'alpha:amd64' ' beta=1:2.0-1~rc1+b2 ' 'gamma/some-backports  # pinned' 'g++' 'lib2.0-x' > "${TMP}/pkgs.list"
    run apt_install_list "${TMP}/pkgs.list"
    [ "$status" -eq 0 ]
    [[ "$output" == *"5 packages"* ]]
    _calls | grep -qF ' -- alpha:amd64 beta=1:2.0-1~rc1+b2 gamma/some-backports g++ lib2.0-x'
}

@test "apt_install_list passes its packages to apt-get after a --" {
    _apt_stub
    printf '%s\n' alpha beta > "${TMP}/pkgs.list"
    run apt_install_list "${TMP}/pkgs.list"
    [ "$status" -eq 0 ]
    _calls | grep -q ' install -y -o DPkg::Lock::Timeout=1200 -- alpha beta$'
}

@test "apt_change refuses --reason with no value before the --" {
    _apt_stub
    run apt_change install --reason -- alpha
    [ "$status" -eq 2 ]
    [[ "$output" == *"--reason needs a value"* ]]
    [ "$(_calls | wc -l)" -eq 0 ]
    run apt_change install --reason
    [ "$status" -eq 2 ]
    [[ "$output" == *"--reason needs a value"* ]]
}

@test "apt_change refuses a bare word before the --: a misplaced package" {
    _apt_stub
    run apt_change install --no-install-recommends alpha -- beta
    [ "$status" -eq 2 ]
    [[ "$output" == *"'alpha' is before the -- but is not an option"* ]]
    [ "$(_calls | wc -l)" -eq 0 ]
    # An option outside the four known to take a separate value needs it attached.
    run apt_change install --solver internal -- beta
    [ "$status" -eq 2 ]
    [[ "$output" == *"'internal' is before the -- but is not an option"* ]]
    [ "$(_calls | wc -l)" -eq 0 ]
}

@test "apt_change takes the separate value of -t, -o, -c and --target-release with its option" {
    _apt_stub
    journal_init "test" "v1"
    run apt_change install -t backports -o Foo::Bar=1 -c "${TMP}/apt.conf" --target-release other --solver=internal -- alpha
    [ "$status" -eq 0 ]
    _calls | grep -qF " -t backports -o Foo::Bar=1 -c ${TMP}/apt.conf --target-release other --solver=internal -- alpha"
    [ "$(_journal | wc -l)" -eq 1 ]
    [ "$(_journal | grep -c '"action":"install","target":"alpha"')" -eq 1 ]
    # One of them with nothing after it but the -- has no value.
    run apt_change install -t -- alpha
    [ "$status" -eq 2 ]
    [[ "$output" == *"-t needs a value"* ]]
}

@test "apt_install passes a local .deb, a glob and the - and + suffix forms untracked and unwarned" {
    _apt_stub
    journal_init "test" "v1"
    run apt_install -- ./local.deb "${TMP}/other.deb" 'lib*' beta- gamma+ alpha
    [ "$status" -eq 0 ]
    _calls | grep -qF " -- ./local.deb ${TMP}/other.deb lib* beta- gamma+ alpha"
    [[ "$output" != *"did not install"* ]]
    [ "$(_journal | wc -l)" -eq 1 ]
    [ "$(_journal | grep -c '"action":"install","target":"alpha"')" -eq 1 ]
}

@test "apt_install tracks a package whose name really ends in +" {
    _apt_stub
    journal_init "test" "v1"
    echo 'g++' > "${APT_STUB}/plus-names"
    run apt_install 'g++'
    [ "$status" -eq 0 ]
    [[ "$output" != *"did not install"* ]]
    [ "$(_journal | grep -c '"action":"install","target":"g++"')" -eq 1 ]
}

@test "apt_install still tracks <name>/<release> by name" {
    _apt_stub
    journal_init "test" "v1"
    run apt_install alpha/backports
    [ "$status" -eq 0 ]
    [ "$(_journal | grep -c '"action":"install","target":"alpha"')" -eq 1 ]
}

@test "apt_install with no packages runs nothing" {
    _apt_stub
    run apt_install
    [ "$status" -eq 0 ]
    run apt_install --reason "nothing to do" --
    [ "$status" -eq 0 ]
    [ "$(_calls | wc -l)" -eq 0 ]
}

@test "apt_change returns apt-get's status; apt_install, apt_remove and apt_purge die" {
    _apt_stub
    journal_init "test" "v1"
    : > "${APT_STUB}/change-fail"
    _after_change() { apt_change "$@" || echo "returned $?"; echo "still running"; }
    run _after_change install alpha
    [ "$status" -eq 0 ]
    [[ "$output" == *"returned 100"* ]]
    [[ "$output" == *"still running"* ]]

    _after_wrapper() { "$@"; echo "still running"; }
    run _after_wrapper apt_install alpha
    [ "$status" -eq 1 ]
    [[ "$output" == *"Failed to install: alpha"* ]]
    [[ "$output" != *"still running"* ]]
    run _after_wrapper apt_remove alpha
    [ "$status" -eq 1 ]
    [[ "$output" == *"Failed to remove: alpha"* ]]
    run _after_wrapper apt_purge alpha
    [ "$status" -eq 1 ]
    [[ "$output" == *"Failed to purge: alpha"* ]]
    [ "$(_journal | wc -l)" -eq 0 ]
}

@test "apt_change refuses an unknown action without running apt-get" {
    _apt_stub
    run apt_change upgrade alpha
    [ "$status" -eq 2 ]
    [[ "$output" == *"unknown action 'upgrade'"* ]]
    [ "$(_calls | wc -l)" -eq 0 ]
}

@test "apt_remove journals a removal, and nothing for a package that was not installed" {
    _apt_stub
    journal_init "test" "v1"
    _pkg_is alpha ii
    run apt_remove --reason "replaced" -- alpha beta
    [ "$status" -eq 0 ]
    [ "$(_journal | wc -l)" -eq 1 ]
    _journal | grep -qF '"action":"remove","target":"alpha","detail":"remove: replaced (dpkg: ii 1.0 -> rc 1.0)"'
    _journal | grep -qF '"operation":"remove","before":"ii 1.0","after":"rc 1.0"'
}

@test "apt_purge journals a purge with both states" {
    _apt_stub
    journal_init "test" "v1"
    _pkg_is alpha rc
    run apt_purge alpha
    [ "$status" -eq 0 ]
    [ "$(_journal | wc -l)" -eq 1 ]
    _journal | grep -qF '"action":"remove","target":"alpha","detail":"purge: apt-get purge (dpkg: rc 1.0 -> not known)"'
    _journal | grep -qF '"operation":"purge","before":"rc 1.0","after":"not known"'
}

# ── apt_add_repo / apt_remove_repo: backups and the journal ───────────────────
# A sources file that was there before the call is backed up before it is
# replaced or removed. One the call wrote itself is never backed up: that
# would overwrite an older backup with a file nobody has seen.

@test "apt_add_repo backs up a sources file it reconfigures and journals the backup path" {
    _apt_env; WGET_SERVES=a.asc
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    sed -i 's/^Suites: .*/Suites: old/' "${APT_SOURCES_DIR}/fixture.sources"
    journal_init "test" "v1"
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    grep -qxF 'Suites: stable' "${APT_SOURCES_DIR}/fixture.sources"
    grep -qxF 'Suites: old' "${APT_SOURCES_DIR}/fixture.sources.bak"
    [ "$(_journal | grep -c '"action":"repo"')" -eq 1 ]
    _journal | grep '"action":"repo"' | grep -qF "\"backup\":\"${APT_SOURCES_DIR}/fixture.sources.bak\""
    _journal | grep '"action":"repo"' | grep -qF 'reconfigured APT repo fixture'
}

@test "apt_add_repo journals a new sources file without a backup" {
    _apt_env; WGET_SERVES=a.asc
    journal_init "test" "v1"
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    [ "$(_journal | grep -c '"action":"repo"')" -eq 1 ]
    [ "$(_journal | grep -c '"backup"')" -eq 0 ]
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources.bak" ]
    # Validation and the refresh both went through apt_update_wait.
    [ "$(_calls | wc -l)" -eq 2 ]
    [ "$(_calls | grep -c '^LC_ALL=C DEBIAN_FRONTEND=unset update')" -eq 2 ]
}

@test "apt_add_repo does nothing at all for a repo that is already configured" {
    _apt_env; WGET_SERVES=a.asc
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    journal_init "test" "v1"
    : > "${APT_STUB}/calls"
    rm -f "$WGET_CALLED"
    # A write would replace the content or at least move the mtime.
    touch -d '2001-01-01 00:00:00' "${APT_SOURCES_DIR}/fixture.sources" "${APT_KEYRING_DIR}/fixture.gpg"
    local before
    before="$(stat -c '%Y %s %i' "${APT_SOURCES_DIR}/fixture.sources" "${APT_KEYRING_DIR}/fixture.gpg")"
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    [[ "$output" == *"already configured"* ]]
    [ "$(_calls | wc -l)" -eq 0 ]
    [ ! -e "$WGET_CALLED" ]
    [ "$(stat -c '%Y %s %i' "${APT_SOURCES_DIR}/fixture.sources" "${APT_KEYRING_DIR}/fixture.gpg")" = "$before" ]
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources.bak" ]
    [ "$(_journal | wc -l)" -eq 0 ]
}

@test "_apt_present asks root through backup.sh's _backup_exists when it is loaded, else tests the file itself" {
    _apt_env
    : > "${TMP}/plain"
    _backup_exists() { echo "asked $1 $2" >> "${TMP}/asked"; [[ "$2" == *answerless* ]] && return 2; [[ -f "$2" ]]; }
    run _apt_present "${TMP}/plain"
    [ "$status" -eq 0 ]
    run _apt_present "${TMP}/absent"
    [ "$status" -eq 1 ]
    run _apt_present "${TMP}/answerless"
    [ "$status" -eq 2 ]
    [ "$(cat "${TMP}/asked")" = "asked -f ${TMP}/plain
asked -f ${TMP}/absent
asked -f ${TMP}/answerless" ]
    unset -f _backup_exists
    run _apt_present "${TMP}/plain"
    [ "$status" -eq 0 ]
    run _apt_present "${TMP}/absent"
    [ "$status" -eq 1 ]
}

@test "apt_add_repo returns 2 and writes nothing when root gives no answer about the existing files" {
    _apt_env; WGET_SERVES=a.asc
    rm -f "$WGET_CALLED"
    : > "${APT_STUB}/calls"
    _backup_exists() { return 2; }
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 2 ]
    [[ "$output" == *"could not find out whether ${APT_KEYRING_DIR}/fixture.gpg and ${APT_SOURCES_DIR}/fixture.sources exist (sudo gave no answer); nothing was changed"* ]]
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]
    [ ! -e "${APT_KEYRING_DIR}/fixture.gpg" ]
    [ ! -e "$WGET_CALLED" ]
    [ "$(_calls | wc -l)" -eq 0 ]
}

@test "apt_remove_repo returns 1 and removes nothing when root gives no answer about the files" {
    _apt_env; WGET_SERVES=a.asc
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    : > "${APT_STUB}/calls"
    _backup_exists() { return 2; }
    _then() { apt_remove_repo "$@" || echo "returned $?"; }
    run _then fixture
    [[ "$output" == *"returned 1"* ]]
    [[ "$output" == *"Could not find out whether ${APT_SOURCES_DIR}/fixture.sources exists (sudo gave no answer); nothing was removed"* ]]
    grep -qxF 'Suites: stable' "${APT_SOURCES_DIR}/fixture.sources"
    cmp "${APTKEYS}/a.gpg" "${APT_KEYRING_DIR}/fixture.gpg"
    [ "$(_calls | wc -l)" -eq 0 ]
}

@test "apt_add_repo records a validated repo even when the full update after it fails, and a re-run is a no-op" {
    _apt_env; WGET_SERVES=a.asc
    journal_init "test" "v1"
    # The scoped validation passes; the full update after it does not.
    cat > "${TMP}/bin/apt-get.real" < "${TMP}/bin/apt-get"
    cat > "${TMP}/bin/apt-get" <<'STUB'
#!/usr/bin/env bash
if [[ "$*" != *Dir::Etc::sourcelist=* ]]; then : > "${APT_STUB}/update-fail"; fi
exec bash "$(dirname "$0")/apt-get.real" "$@"
STUB
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 2 ]
    [ "$(_calls | wc -l)" -eq 2 ]
    [[ "$output" == *"[WARN]"*"passed validation, but the full apt-get update after it failed"* ]]
    [[ "$output" == *"does not have a Release file"* ]]
    # The file is valid and stays, so it is recorded.
    [ -e "${APT_SOURCES_DIR}/fixture.sources" ]
    [ "$(_journal | grep -c '"action":"repo"')" -eq 1 ]
    _verify
    [[ "$output" != *MISSING* ]]
    # A re-run finds it configured and recorded, and does nothing more.
    rm -f "${APT_STUB}/update-fail"
    mv "${TMP}/bin/apt-get.real" "${TMP}/bin/apt-get"
    : > "${APT_STUB}/calls"
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    [[ "$output" == *"already configured"* ]]
    [ "$(_calls | wc -l)" -eq 0 ]
    [ "$(_journal | grep -c '"action":"repo"')" -eq 1 ]
}

@test "apt_add_repo and apt_remove_repo refuse a name that is not one plain file name" {
    _apt_env; WGET_SERVES=a.asc
    journal_init "test" "v1"
    mkdir -p "${TMP}/keyrings"
    echo 'not ours' > "${TMP}/x.sources"
    echo 'not ours' > "${TMP}/x.gpg"
    local bad
    for bad in '../x' '-x' 'a/b' '.hidden' 'a b'; do
        run apt_add_repo --fingerprint "$FPR_A" -- "$bad" 'https://example.invalid/key' 'https://example.invalid/repo' stable
        [ "$status" -eq 2 ]
        [[ "$output" == *"apt_add_repo: '${bad}' is not a usable repo name"* ]]
        run apt_remove_repo -- "$bad"
        [ "$status" -eq 1 ]
        [[ "$output" == *"apt_remove_repo: '${bad}' is not a usable repo name"* ]]
    done
    [ ! -e "$WGET_CALLED" ]
    [ "$(_calls | wc -l)" -eq 0 ]
    [ "$(_journal | wc -l)" -eq 0 ]
    [ "$(cat "${TMP}/x.sources")" = 'not ours' ]
    [ "$(cat "${TMP}/x.gpg")" = 'not ours' ]
    [ ! -e "${TMP}/x.sources.bak" ]
}

@test "apt_add_repo: a failed validation removes the file it created, journals nothing for it and leaves an earlier .bak alone" {
    _apt_env; WGET_SERVES=a.asc
    journal_init "test" "v1"
    echo 'from an earlier run' > "${APT_SOURCES_DIR}/fixture.sources.bak"
    : > "${APT_STUB}/validate-fail"
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 1 ]
    [[ "$output" == *"failed validation"* ]]
    [[ "$output" == *"does not have a Release file"* ]]
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]
    [ "$(cat "${APT_SOURCES_DIR}/fixture.sources.bak")" = 'from an earlier run' ]
    # Created and removed in one call: no change, so no record. The keyring
    # was installed and stays, and that is the only record.
    [ "$(_journal | grep -c 'fixture.sources')" -eq 0 ]
    [ "$(_journal | wc -l)" -eq 1 ]
    [ "$(_journal | grep -c "\"action\":\"create\",\"target\":\"${APT_KEYRING_DIR}/fixture.gpg\"")" -eq 1 ]
    # Nothing in the journal names a file that is no longer there.
    _verify
    [ "$status" -eq 0 ]
    [[ "$output" != *MISSING* ]]
    [[ "$output" != *CHANGED* ]]
}

@test "apt_add_repo: a failed validation after reconfiguring keeps the .bak of the version before the call" {
    _apt_env; WGET_SERVES=a.asc
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    sed -i 's/^Suites: .*/Suites: old/' "${APT_SOURCES_DIR}/fixture.sources"
    journal_init "test" "v1"
    : > "${APT_STUB}/validate-fail"
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 1 ]
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]
    grep -qxF 'Suites: old' "${APT_SOURCES_DIR}/fixture.sources.bak"
    [ "$(_journal | grep -c '"action":"repo"')" -eq 0 ]
    [ "$(_journal | grep -c '"action":"backup"')" -eq 1 ]
    [ "$(_journal | grep -c '"action":"delete"')" -eq 1 ]
    _journal | grep '"action":"delete"' | grep -qF 'the version before this call is the backup'
    _journal | grep '"action":"delete"' | grep -qF "\"backup\":\"${APT_SOURCES_DIR}/fixture.sources.bak\""
    # The call's own record does not name a missing file as one to check.
    # (backup_file's `backup` record for the same path is not asserted on.)
    _verify
    [ "$status" -eq 0 ]
    [ "$(grep -c ' delete ' <<< "$output")" -eq 1 ]
    [ "$(grep ' delete ' <<< "$output" | grep -c 'MISSING')" -eq 0 ]
    # The action column is padded; "APT repo fixture" in a detail is not.
    [ "$(grep -c '  repo  ' <<< "$output")" -eq 0 ]
}

@test "apt_add_repo: a lock held for the whole wait is reported as not validated, not as a repo that does not publish" {
    _apt_env; WGET_SERVES=a.asc
    journal_init "test" "v1"
    echo 99 > "${APT_STUB}/lock-failures"
    APT_LOCK_WAIT=10
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 2 ]
    [[ "$output" == *"[WARN]"*"was not validated: another apt process held the package lists lock for the whole wait"* ]]
    [[ "$output" != *"does not publish"* ]]
    [[ "$output" != *"failed validation"* ]]
    [[ "$output" == *"E: Could not get lock"* ]]
    # The previous state is restored: a file this call created is removed.
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]
    [ "$(_journal | grep -c 'fixture.sources')" -eq 0 ]
    # One attempt and one retry; no refresh to sit through the same wait again.
    [ "$(_calls | wc -l)" -eq 2 ]
}

@test "apt_add_repo: a lock held for the whole wait after a reconfigure keeps the .bak and journals why" {
    _apt_env; WGET_SERVES=a.asc
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    sed -i 's/^Suites: .*/Suites: old/' "${APT_SOURCES_DIR}/fixture.sources"
    journal_init "test" "v1"
    echo 99 > "${APT_STUB}/lock-failures"
    APT_LOCK_WAIT=10
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 2 ]
    [[ "$output" != *"does not publish"* ]]
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]
    grep -qxF 'Suites: old' "${APT_SOURCES_DIR}/fixture.sources.bak"
    [ "$(_journal | grep -c '"action":"delete"')" -eq 1 ]
    _journal | grep '"action":"delete"' | grep -qF 'which could not be validated (the package lists lock was held for the whole wait)'
    _journal | grep '"action":"delete"' | grep -qF "\"backup\":\"${APT_SOURCES_DIR}/fixture.sources.bak\""
}

@test "apt_add_repo waits for the lists lock during validation and still shows the waiting line" {
    _apt_env; WGET_SERVES=a.asc
    echo 1 > "${APT_STUB}/lock-failures"
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    [ -e "${APT_SOURCES_DIR}/fixture.sources" ]
    [ "$(grep -c 'holds the package lists lock' <<< "$output")" -eq 1 ]
    [ "$(grep -c '^sleep 10$' "${APT_STUB}/sleeps")" -eq 1 ]
}

@test "apt_add_repo returns 1 only for a failed validation, and 2 for every other failure" {
    _apt_env; WGET_SERVES=a.asc
    # What a caller that falls back to distro packages does with the status.
    _try() { local rc=0; ( _add "$@" ) || rc=$?; echo "status ${rc}"; }

    # Wrong as written: fatal, and never 1.
    run _add
    [ "$status" -eq 2 ]
    run _add --fingerprint 'E158C569'
    [ "$status" -eq 2 ]
    run _add --fingerprint "$FPR_A" --no-fingerprint
    [ "$status" -eq 2 ]
    run _add --bogus
    [ "$status" -eq 2 ]
    _after() { _add; echo "still running"; }
    run _after
    [ "$status" -eq 2 ]
    [[ "$output" != *"still running"* ]]

    # The key served is not the pinned one.
    WGET_SERVES=b.asc
    run _try --fingerprint "$FPR_A"
    [[ "$output" == *"not the pinned key"* ]]
    [[ "$output" == *"status 2"* ]]
    [ ! -e "${APT_KEYRING_DIR}/fixture.gpg" ]
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]

    # The key cannot be fetched.
    WGET_SERVES="no-such-fixture"
    run _try --fingerprint "$FPR_A"
    [[ "$output" == *"Failed to fetch the signing key"* ]]
    [[ "$output" == *"status 2"* ]]
    [ ! -e "${APT_KEYRING_DIR}/fixture.gpg" ]

    # The repository does not serve the suite: the one case for a fallback.
    WGET_SERVES=a.asc
    : > "${APT_STUB}/validate-fail"
    run _try --fingerprint "$FPR_A"
    [[ "$output" == *"failed validation"* ]]
    [[ "$output" == *"status 1"* ]]
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]
    [ "$(apt_key_fingerprints "${APT_KEYRING_DIR}/fixture.gpg")" = "$FPR_A" ]

    # And success.
    rm -f "${APT_STUB}/validate-fail"
    run _try --fingerprint "$FPR_A"
    [[ "$output" == *"status 0"* ]]
}

@test "apt_add_repo returns 2 when the sources file cannot be written, and when it cannot be backed up" {
    [[ "$EUID" -eq 0 ]] && skip "root can write anywhere"
    _apt_env; WGET_SERVES=a.asc
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    sed -i 's/^Suites: .*/Suites: old/' "${APT_SOURCES_DIR}/fixture.sources"
    : > "${APT_STUB}/calls"

    # The directory takes no new file, so the .bak cannot be made.
    chmod 0555 "$APT_SOURCES_DIR"
    _try() { local rc=0; ( _add "$@" ) || rc=$?; echo "status ${rc}"; }
    run _try --fingerprint "$FPR_A"
    chmod 0755 "$APT_SOURCES_DIR"
    [[ "$output" == *"status 2"* ]]
    grep -qxF 'Suites: old' "${APT_SOURCES_DIR}/fixture.sources"
    [ "$(_calls | wc -l)" -eq 0 ]

    # A new repo whose sources file cannot be created.
    rm -f "${APT_SOURCES_DIR}/fixture.sources"
    chmod 0555 "$APT_SOURCES_DIR"
    run _try --fingerprint "$FPR_A"
    chmod 0755 "$APT_SOURCES_DIR"
    [[ "$output" == *"Failed to write"* ]]
    [[ "$output" == *"status 2"* ]]
    [ "$(_calls | wc -l)" -eq 0 ]
}

# _sudo_fails <command> — the sudo stand-in refuses that one command (by its
# first word) and runs every other as setup's does.
_sudo_fails() {
    SUDO_FAILS="$1"
    # shellcheck disable=SC2317
    sudo() {
        case "${1:-}" in -v|-n) shift ;; esac
        [[ $# -eq 0 ]] && return 0
        [[ "$1" == "$SUDO_FAILS" ]] && return 1
        "$@"
    }
}

@test "apt_add_repo returns 2 when a mismatched keyring cannot be moved aside, and leaves it in place" {
    _apt_env; WGET_SERVES=a.asc
    mkdir -p "$APT_KEYRING_DIR"
    cp "${APTKEYS}/b.gpg" "${APT_KEYRING_DIR}/fixture.gpg"
    _sudo_fails mv
    _try() { local rc=0; ( _add "$@" ) || rc=$?; echo "status ${rc}"; }
    run _try --fingerprint "$FPR_A"
    [[ "$output" == *"could not move the unpinned keyring"* ]]
    [[ "$output" == *"status 2"* ]]
    # The keyring apt trusts is the one that was there, and nothing else
    # happened: no key fetched, no sources file.
    [ "$(apt_key_fingerprints "${APT_KEYRING_DIR}/fixture.gpg")" = "$FPR_B" ]
    [ -z "$(ls "${APT_KEYRING_DIR}"/fixture.gpg.untrusted.* 2>/dev/null)" ]
    [ ! -e "$WGET_CALLED" ]
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]
}

@test "apt_add_repo returns 2 when the keyring directory cannot be created" {
    _apt_env; WGET_SERVES=a.asc
    [ ! -d "$APT_KEYRING_DIR" ]
    _sudo_fails mkdir
    _try() { local rc=0; ( _add "$@" ) || rc=$?; echo "status ${rc}"; }
    run _try --fingerprint "$FPR_A"
    [[ "$output" == *"could not create ${APT_KEYRING_DIR}"* ]]
    [[ "$output" == *"status 2"* ]]
    [ ! -d "$APT_KEYRING_DIR" ]
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]
    [ "$(_calls | wc -l)" -eq 0 ]
}

@test "apt_add_repo returns 2, not 1, when the sources file of a failed validation cannot be removed" {
    _apt_env; WGET_SERVES=a.asc
    : > "${APT_STUB}/validate-fail"
    _sudo_fails rm
    _try() { local rc=0; ( _add "$@" ) || rc=$?; echo "status ${rc}"; }
    run _try --fingerprint "$FPR_A"
    [[ "$output" == *"failed validation"* ]]
    [[ "$output" == *"Could not remove ${APT_SOURCES_DIR}/fixture.sources"* ]]
    # Status 1 would invite a fallback with the unvalidated repo still configured.
    [[ "$output" == *"status 2"* ]]
    [[ "$output" != *"status 1"* ]]
    [ -f "${APT_SOURCES_DIR}/fixture.sources" ]
    # Not journalled: nothing this call did is settled.
    [[ "$(_journal)" != *"fixture.sources"* ]]
}

@test "apt_add_repo registers its temporary files for removal at exit, and each is gone when it returns" {
    _apt_env; WGET_SERVES=a.asc
    export TMPDIR="${TMP}/tmpdir"
    mkdir -p "$TMPDIR"
    local -a pushed=()
    # shellcheck disable=SC2317
    cleanup_push() { pushed+=("$*"); }
    _add --fingerprint "$FPR_A"
    # One handler, registered once, for all of them.
    [ "${#pushed[@]}" -eq 1 ]
    [ "${pushed[0]}" = "_apt_tmp_cleanup" ]
    # The fetched key and the readable copy of the installed keyring were
    # registered, in TMPDIR, and have been removed already.
    [ "${#_APT_TMPS[@]}" -eq 2 ]
    local t
    for t in "${_APT_TMPS[@]}"; do
        [[ "$t" == "${TMPDIR}/"* ]]
        [ ! -e "$t" ]
    done
    [ "$(find "$TMPDIR" -mindepth 1 | wc -l)" -eq 0 ]
    # The handler removes what an interrupted run would have left.
    : > "${TMPDIR}/left"
    _APT_TMPS+=("${TMPDIR}/left")
    _apt_tmp_cleanup
    [ ! -e "${TMPDIR}/left" ]
    [ "${#_APT_TMPS[@]}" -eq 0 ]
    # A second call does not register the handler again.
    _add --fingerprint "$FPR_A"
    [ "${#pushed[@]}" -eq 1 ]
}

@test "apt_key_fingerprints removes its GNUPGHOME when interrupted while gpg runs" {
    _apt_env
    export TMPDIR="${TMP}/tmpdir"
    mkdir -p "$TMPDIR" "${TMP}/bin"
    # A gpg that reports it started and then takes its time.
    cat > "${TMP}/bin/gpg" <<'STUB'
#!/usr/bin/env bash
: > "${APT_STUB}/gpg-started"
sleep 10
STUB
    chmod +x "${TMP}/bin/gpg"
    export APT_STUB="${TMP}/aptstub"
    mkdir -p "$APT_STUB"
    # Not `… &`: a job a non-interactive shell starts in the background has
    # SIGINT ignored, and a signal ignored on entry can be neither trapped
    # nor reset, so the interrupt would never arrive and gpg would simply
    # finish. timeout runs the command in the foreground of this test and,
    # after one second, sends INT to its whole process group — the function's
    # subshell and gpg alike, as Ctrl-C at a terminal does.
    local started rc=0
    started=$(date +%s)
    PATH="${TMP}/bin:${PATH}" timeout -s INT 1 bash -c "
        . '${LIB}/log.sh'; . '${LIB}/apt.sh'
        apt_key_fingerprints '${APTKEYS}/a.asc'" >/dev/null 2>&1 || rc=$?
    # 124: timeout fired. The stub sleeps 10 s, so a run that outlived its
    # interrupt shows here, not as a passing test.
    [ "$rc" -eq 124 ]
    [ -e "${APT_STUB}/gpg-started" ]
    [ $(( $(date +%s) - started )) -lt 5 ]
    # The home is gone once the interrupt has been handled.
    [ "$(find "$TMPDIR" -mindepth 1 | wc -l)" -eq 0 ]
}

# The scoped validation: what apt printed decides the status. Only "no Release
# file for the suite" is status 1; the lines are apt's own (3.2.0), with the
# older "GPG error" wording as well.
#
# _validation <exit status> <line>... — the scoped update prints these lines
# and exits with that status.
_validation() {
    echo "$1" > "${APT_STUB}/validate-exit"
    shift
    printf '%s\n' "$@" > "${APT_STUB}/validate-output"
}

@test "apt_add_repo: a repository signed by a key that is not the pinned one is status 2, never a fallback" {
    _apt_env; WGET_SERVES=a.asc
    journal_init "test" "v1"
    _validation 100 \
        "Err:1 https://example.invalid/repo stable InRelease" \
        "  The following signatures couldn't be verified because the public key is not available: NO_PUBKEY 0123456789ABCDEF" \
        "W: OpenPGP signature verification failed: https://example.invalid/repo stable InRelease: The following signatures couldn't be verified because the public key is not available: NO_PUBKEY 0123456789ABCDEF" \
        "E: The repository 'https://example.invalid/repo stable InRelease' is not signed."
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 2 ]
    [[ "$output" == *"[ERROR]"*"the repository's signature could not be verified against the pinned key"* ]]
    [[ "$output" == *"$FPR_A"* ]]
    [[ "$output" == *"NO_PUBKEY 0123456789ABCDEF"* ]]
    [[ "$output" != *"does not publish"* ]]
    # An unvalidated source does not stay configured, and is not recorded.
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]
    [ "$(_journal | grep -c 'fixture.sources')" -eq 0 ]
    # The scoped update, then the refresh after the removal.
    [ "$(_calls | wc -l)" -eq 2 ]
}

@test "apt_add_repo: every wording of a signature failure is status 2" {
    _apt_env; WGET_SERVES=a.asc
    local said
    for said in \
        "W: GPG error: https://example.invalid/repo stable InRelease: The following signatures couldn't be verified because the public key is not available: NO_PUBKEY 0123456789ABCDEF" \
        "E: The repository 'https://example.invalid/repo stable Release' is not signed." \
        "W: OpenPGP signature verification failed: https://example.invalid/repo stable InRelease: The following signatures were invalid: EXPKEYSIG 0123456789ABCDEF Fixture" \
        "W: An error occurred during the signature verification. The repository is not updated and the previous index files will be used. OpenPGP signature verification failed: https://example.invalid/repo stable InRelease: The following signatures were invalid: BADSIG 0123456789ABCDEF Fixture"; do
        _validation 100 "$said"
        run _add --fingerprint "$FPR_A"
        [ "$status" -eq 2 ]
        [[ "$output" == *"signature could not be verified against the pinned key"* ]]
        [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]
    done
    # apt calls some signature failures transient and exits 0, keeping old
    # index files: still not a validated repository.
    _validation 0 "$said"
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 2 ]
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]
    # A missing Release file alongside a signature failure is not status 1.
    _validation 100 \
        "W: GPG error: https://example.invalid/repo stable InRelease: NO_PUBKEY 0123456789ABCDEF" \
        "E: The repository 'https://example.invalid/repo stable Release' does not have a Release file."
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 2 ]
}

@test "apt_add_repo: a repository that cannot be reached is status 2, whether or not apt calls it an error" {
    _apt_env; WGET_SERVES=a.asc
    journal_init "test" "v1"
    # With Error-Mode=any: errors and a failing exit.
    _validation 100 \
        "E: Failed to fetch https://example.invalid/repo/dists/stable/InRelease  Could not resolve 'example.invalid'" \
        "E: Some index files failed to download. They have been ignored, or old ones used instead."
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 2 ]
    [[ "$output" == *"[ERROR]"*"the repository at https://example.invalid/repo could not be reached"* ]]
    [[ "$output" != *"does not publish"* ]]
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]
    # The validation asks apt to treat a transient failure as an error.
    [ "$(_calls | grep -c 'Dir::Etc::sourcelist=.* -o APT::Update::Error-Mode=any$')" -eq 1 ]

    # An apt that only warns and exits 0 has still not reached it.
    _validation 0 \
        "W: Failed to fetch https://example.invalid/repo/dists/stable/InRelease  Unable to connect to example.invalid:443:" \
        "W: Some index files failed to download. They have been ignored, or old ones used instead."
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 2 ]
    [[ "$output" == *"could not be reached"* ]]
    [[ "$output" != *"configured"*"[SUCCESS]"* ]]
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]
    [ "$(_journal | grep -c '"action":"repo"')" -eq 0 ]
}

@test "apt_add_repo: a validation failure it does not recognise is status 2" {
    _apt_env; WGET_SERVES=a.asc
    _validation 100 "E: Something this function has never heard of."
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 2 ]
    [[ "$output" == *"for a reason this function does not recognise"* ]]
    [[ "$output" == *"Something this function has never heard of"* ]]
    [[ "$output" != *"does not publish"* ]]
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]
    # The suite line must be apt's own, at the start of a line.
    _validation 100 "E: Failed: The repository 'x' does not have a Release file. (quoted by something else)"
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 2 ]
}

@test "apt_add_repo: a missing Release file is status 1 only when the server answered 404, or there is no HTTP at all" {
    _apt_env; WGET_SERVES=a.asc
    local rel="E: The repository 'https://example.invalid/repo stable Release' does not have a Release file."

    _validation 100 "Err:2 https://example.invalid/repo stable Release" "  404  Not Found [IP: host 443]" "$rel"
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 1 ]
    [[ "$output" == *"it probably does not publish"* ]]

    # Lists left from an earlier update change apt's wording, not the meaning.
    _validation 100 "Err:2 https://example.invalid/repo stable Release" "  404  Not Found" \
        "E: The repository 'https://example.invalid/repo stable Release' no longer has a Release file."
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 1 ]

    # A file: repository has no HTTP status to give.
    _validation 100 "Err:2 file:/srv/repo stable Release" \
        "  File not found - /srv/repo/dists/stable/Release (2: No such file or directory)" \
        "E: The repository 'file:/srv/repo stable Release' does not have a Release file."
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 1 ]

    # The line with no 404 behind it says nothing about the suite.
    _validation 100 "$rel"
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 2 ]
    [[ "$output" != *"does not publish"* ]]
    _validation 100 "E: The repository 'https://example.invalid/repo stable Release' no longer has a Release file."
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 2 ]

    # Any other HTTP status for it: the server was not in a state to say.
    _validation 100 "Err:2 https://example.invalid/repo stable Release" "  500  Internal Server Error" "$rel"
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 2 ]
    [[ "$output" == *"could not be reached (the server answered HTTP 500)"* ]]
    [[ "$output" != *"does not publish"* ]]
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]
}

@test "apt_add_repo: a server that refuses access (401, 403) is status 2, and not called a signature failure" {
    _apt_env; WGET_SERVES=a.asc
    journal_init "test" "v1"
    local code phrase
    for code in 401 403; do
        phrase=Forbidden
        if [[ "$code" == 401 ]]; then
            phrase=Unauthorized
        fi
        # What apt prints for it, "is not signed" included.
        _validation 100 \
            "Err:1 https://example.invalid/repo stable InRelease" \
            "  ${code}  ${phrase}" \
            "E: Failed to fetch https://example.invalid/repo/dists/stable/InRelease  ${code}  ${phrase}" \
            "E: The repository 'https://example.invalid/repo stable InRelease' is not signed."
        run _add --fingerprint "$FPR_A"
        [ "$status" -eq 2 ]
        [[ "$output" == *"[ERROR]"*"could not be reached: the server refused access (HTTP ${code})"* ]]
        [[ "$output" != *"signature could not be verified"* ]]
        [[ "$output" != *"does not publish"* ]]
        [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]
    done
    [ "$(_journal | grep -c 'fixture.sources')" -eq 0 ]
}

@test "apt_add_repo: a repository that is no longer signed is a signature failure" {
    _apt_env; WGET_SERVES=a.asc
    _validation 100 "E: The repository 'https://example.invalid/repo stable Release' is no longer signed."
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 2 ]
    [[ "$output" == *"signature could not be verified against the pinned key"* ]]
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]
}

@test "apt_add_repo: a host that accepts unsigned repositories cannot make one validate" {
    _apt_env; WGET_SERVES=a.asc
    journal_init "test" "v1"
    # The validation turns the host's setting off for its own update.
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    [ "$(_calls | grep -c 'Dir::Etc::sourcelist=.* -o Acquire::AllowInsecureRepositories=0 -o Acquire::AllowDowngradeToInsecureRepositories=0 ')" -eq 1 ]
    run apt_remove_repo fixture
    [ "$status" -eq 0 ]
    : > "$JOURNAL_FILE"

    # And if apt still only warns that there is no Release file, and exits 0:
    _validation 0 "W: The repository 'https://example.invalid/repo stable Release' does not have a Release file."
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 2 ]
    [[ "$output" == *"[ERROR]"*"unsigned repository accepted by host configuration"* ]]
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]
    [ "$(_journal | grep -c '"action":"repo"')" -eq 0 ]

    # As apt 3.2.0 goes on with that setting: it tries the index files.
    _validation 100 \
        "W: The repository 'https://example.invalid/repo stable Release' does not have a Release file." \
        "E: Failed to fetch https://example.invalid/repo/dists/stable/main/binary-amd64/Packages  404  Not Found" \
        "E: Some index files failed to download. They have been ignored, or old ones used instead."
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 2 ]
    [[ "$output" == *"unsigned repository accepted by host configuration"* ]]

    # An unsigned repository it only warns about is a signature failure.
    _validation 0 "W: The repository 'https://example.invalid/repo stable Release' is not signed."
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 2 ]
    [[ "$output" == *"signature could not be verified against the pinned key"* ]]
}

@test "apt_add_repo: a signature failure after a reconfigure keeps the .bak and journals why" {
    _apt_env; WGET_SERVES=a.asc
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    sed -i 's/^Suites: .*/Suites: old/' "${APT_SOURCES_DIR}/fixture.sources"
    journal_init "test" "v1"
    _validation 100 "E: The repository 'https://example.invalid/repo stable InRelease' is not signed."
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 2 ]
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]
    grep -qxF 'Suites: old' "${APT_SOURCES_DIR}/fixture.sources.bak"
    [ "$(_journal | grep -c '"action":"delete"')" -eq 1 ]
    _journal | grep '"action":"delete"' | grep -qF 'its signature could not be verified against the pinned key'
    _journal | grep '"action":"delete"' | grep -qF "\"backup\":\"${APT_SOURCES_DIR}/fixture.sources.bak\""
}

@test "apt_remove_repo returns 1 and removes nothing when a file cannot be backed up" {
    [[ "$EUID" -eq 0 ]] && skip "root can write anywhere"
    _apt_env; WGET_SERVES=a.asc
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    journal_init "test" "v1"
    : > "${APT_STUB}/calls"
    # No new file can be made next to the sources file, so no .bak.
    chmod 0555 "$APT_SOURCES_DIR"
    _then() { apt_remove_repo "$@" || echo "returned $?"; echo "still running"; }
    run _then fixture
    chmod 0755 "$APT_SOURCES_DIR"
    [ "$status" -eq 0 ]
    [[ "$output" == *"returned 1"* ]]
    [[ "$output" == *"still running"* ]]
    [[ "$output" == *"Could not back up ${APT_SOURCES_DIR}/fixture.sources; it is untouched"* ]]
    grep -qxF 'Suites: stable' "${APT_SOURCES_DIR}/fixture.sources"
    cmp "${APTKEYS}/a.gpg" "${APT_KEYRING_DIR}/fixture.gpg"
    [ "$(_journal | grep -c '"action":"delete"')" -eq 0 ]
    [ "$(_calls | wc -l)" -eq 0 ]
}

@test "apt_repo_keyring_pinned says whether the installed keyring holds only pinned keys" {
    _apt_env; WGET_SERVES=a.asc
    # No keyring yet.
    run apt_repo_keyring_pinned fixture "$FPR_A"
    [ "$status" -eq 1 ]

    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    : > "${APT_STUB}/calls"
    run apt_repo_keyring_pinned fixture "$FPR_A"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    # Spaces and case are ignored, and a longer list still pins it.
    run apt_repo_keyring_pinned fixture "$(tr '[:upper:]' '[:lower:]' <<< "$FPR_B"), $(sed 's/.\{4\}/& /g' <<< "$FPR_A")"
    [ "$status" -eq 0 ]
    # Another key is not this one.
    run apt_repo_keyring_pinned fixture "$FPR_B"
    [ "$status" -eq 1 ]
    # A keyring holding an extra key is not pinned by one of them.
    cat "${APTKEYS}/a.gpg" "${APTKEYS}/b.gpg" > "${APT_KEYRING_DIR}/fixture.gpg"
    run apt_repo_keyring_pinned fixture "$FPR_A"
    [ "$status" -eq 1 ]
    run apt_repo_keyring_pinned fixture "${FPR_A},${FPR_B}"
    [ "$status" -eq 0 ]
    # It only looks: no apt-get, nothing moved aside.
    [ "$(_calls | wc -l)" -eq 0 ]
    [ "$(find "$APT_KEYRING_DIR" -name '*.untrusted.*' | wc -l)" -eq 0 ]
}

@test "apt_repo_keyring_pinned reads a keyring the invoking user cannot read, and refuses bad arguments" {
    [[ "$EUID" -eq 0 ]] && skip "root can read anything"
    _apt_env; WGET_SERVES=a.asc
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    # Root-only keyring; the stand-in for root opens it for the one read.
    chmod 0000 "${APT_KEYRING_DIR}/fixture.gpg"
    # shellcheck disable=SC2317
    sudo() {
        case "${1:-}" in -v|-n) shift ;; esac
        local rc=0
        chmod 0600 "${APT_KEYRING_DIR}/fixture.gpg"
        "$@" || rc=$?
        chmod 0000 "${APT_KEYRING_DIR}/fixture.gpg"
        return "$rc"
    }
    run apt_repo_keyring_pinned fixture "$FPR_A"
    [ "$status" -eq 0 ]
    run apt_repo_keyring_pinned fixture "$FPR_B"
    [ "$status" -eq 1 ]

    run apt_repo_keyring_pinned '../fixture' "$FPR_A"
    [ "$status" -eq 2 ]
    run apt_repo_keyring_pinned fixture 'E158C569'
    [ "$status" -eq 2 ]
    [[ "$output" == *"not a key fingerprint"* ]]
    run apt_repo_keyring_pinned fixture
    [ "$status" -eq 2 ]
}

@test "apt_remove_repo backs up the sources file and the keyring, and journals both removals" {
    _apt_env; WGET_SERVES=a.asc
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    journal_init "test" "v1"
    : > "${APT_STUB}/calls"
    run apt_remove_repo fixture
    [ "$status" -eq 0 ]
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]
    [ ! -e "${APT_KEYRING_DIR}/fixture.gpg" ]
    grep -qxF 'Suites: stable' "${APT_SOURCES_DIR}/fixture.sources.bak"
    cmp "${APTKEYS}/a.gpg" "${APT_KEYRING_DIR}/fixture.gpg.bak"
    [ "$(_journal | grep -c '"action":"delete"')" -eq 2 ]
    _journal | grep -qF "\"action\":\"delete\",\"target\":\"${APT_SOURCES_DIR}/fixture.sources\",\"detail\":\"removed APT repo fixture\",\"backup\":\"${APT_SOURCES_DIR}/fixture.sources.bak\""
    _journal | grep -F '"action":"delete"' | grep -F "\"target\":\"${APT_KEYRING_DIR}/fixture.gpg\"" | grep -qF "\"backup\":\"${APT_KEYRING_DIR}/fixture.gpg.bak\""
    [ "$(_calls | grep -c '^LC_ALL=C DEBIAN_FRONTEND=unset update -qq$')" -eq 1 ]
}

@test "apt_remove_repo --keep-key removes the sources file and leaves the keyring" {
    _apt_env; WGET_SERVES=a.asc
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    journal_init "test" "v1"
    : > "${APT_STUB}/calls"
    run apt_remove_repo --keep-key fixture
    [ "$status" -eq 0 ]
    [ ! -e "${APT_SOURCES_DIR}/fixture.sources" ]
    grep -qxF 'Suites: stable' "${APT_SOURCES_DIR}/fixture.sources.bak"
    cmp "${APTKEYS}/a.gpg" "${APT_KEYRING_DIR}/fixture.gpg"
    [ ! -e "${APT_KEYRING_DIR}/fixture.gpg.bak" ]
    [ "$(_journal | grep -c '"action":"delete"')" -eq 1 ]
    [ "$(_journal | grep -c 'fixture.gpg')" -eq 0 ]
    [ "$(_calls | wc -l)" -eq 1 ]
}

@test "apt_remove_repo removes a keyring left behind without its sources file, with a backup" {
    _apt_env; WGET_SERVES=a.asc
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    rm -f "${APT_SOURCES_DIR}/fixture.sources"
    journal_init "test" "v1"
    : > "${APT_STUB}/calls"
    run apt_remove_repo fixture
    [ "$status" -eq 0 ]
    [ ! -e "${APT_KEYRING_DIR}/fixture.gpg" ]
    cmp "${APTKEYS}/a.gpg" "${APT_KEYRING_DIR}/fixture.gpg.bak"
    [ "$(_journal | grep -c '"action":"delete"')" -eq 1 ]
    _journal | grep -F '"action":"delete"' | grep -F "\"target\":\"${APT_KEYRING_DIR}/fixture.gpg\"" | grep -qF "\"backup\":\"${APT_KEYRING_DIR}/fixture.gpg.bak\""
    # No sources file went away, so there is nothing for apt to forget.
    [ "$(_calls | wc -l)" -eq 0 ]
}

@test "apt_remove_repo --keep-key leaves a keyring without a sources file alone" {
    _apt_env; WGET_SERVES=a.asc
    run _add --fingerprint "$FPR_A"
    [ "$status" -eq 0 ]
    rm -f "${APT_SOURCES_DIR}/fixture.sources"
    journal_init "test" "v1"
    run apt_remove_repo --keep-key fixture
    [ "$status" -eq 0 ]
    cmp "${APTKEYS}/a.gpg" "${APT_KEYRING_DIR}/fixture.gpg"
    [ "$(_journal | wc -l)" -eq 0 ]
}

@test "apt_remove_repo refuses a missing name and an unknown option" {
    _apt_env
    run apt_remove_repo
    [ "$status" -eq 1 ]
    [[ "$output" == *"apt_remove_repo: name is required"* ]]
    run apt_remove_repo --keep-key
    [ "$status" -eq 1 ]
    [[ "$output" == *"apt_remove_repo: name is required"* ]]
    run apt_remove_repo --purge fixture
    [ "$status" -eq 1 ]
    [[ "$output" == *"unknown option '--purge'"* ]]
    [ "$(_calls | wc -l)" -eq 0 ]
}

@test "apt_remove_repo does nothing when the repo is not configured" {
    _apt_env
    journal_init "test" "v1"
    run apt_remove_repo fixture
    [ "$status" -eq 0 ]
    [ "$(_calls | wc -l)" -eq 0 ]
    [ "$(_journal | wc -l)" -eq 0 ]
}

# ── provision-report field extraction ─────────────────────────────────────────

@test "provision-report reads back what journal_record wrote" {
    journal_init "reporter" "v9"
    printf 'x\n' > "${TMP}/target.conf"
    journal_record modify "${TMP}/target.conf" "a detail"

    run env JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 "${BIN}/provision-report"
    [ "$status" -eq 0 ]
    [[ "$output" == *reporter* ]]
    [[ "$output" == *"a detail"* ]]
    [[ "$output" == *"${TMP}/target.conf"* ]]
}

@test "provision-report --verify reports OK for an unchanged file" {
    journal_init "reporter" "v9"
    printf 'x\n' > "${TMP}/stable.conf"
    journal_record modify "${TMP}/stable.conf" "unchanged since"

    run env JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 "${BIN}/provision-report" --verify
    [[ "$output" == *"OK"* ]]
    [[ "$output" == *"1 ok"* ]]
}

@test "provision-report --verify reports CHANGED after the file is edited" {
    journal_init "reporter" "v9"
    printf 'before\n' > "${TMP}/drift.conf"
    journal_record modify "${TMP}/drift.conf" "recorded"
    printf 'after\n' > "${TMP}/drift.conf"

    run env JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 "${BIN}/provision-report" --verify
    [[ "$output" == *"CHANGED"* ]]
    [[ "$output" == *"1 changed"* ]]
}

@test "provision-report --verify reports MISSING for a deleted file" {
    journal_init "reporter" "v9"
    printf 'x\n' > "${TMP}/gone.conf"
    journal_record modify "${TMP}/gone.conf" "recorded"
    rm -f "${TMP}/gone.conf"

    run env JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 "${BIN}/provision-report" --verify
    [[ "$output" == *"MISSING"* ]]
    [[ "$output" == *"1 missing"* ]]
}

@test "provision-report --verify matches a file named with a backslash and a newline" {
    # sha256sum given such a name prefixes its line with a backslash; verify
    # must hash the way journal_record did, or it reports CHANGED forever.
    journal_init "reporter" "v9"
    local f="${TMP}/"$'odd\\name\nhere.conf'
    printf 'before\n' > "$f"
    journal_record modify "$f" "recorded"

    run env JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 "${BIN}/provision-report" --verify
    [ "$status" -eq 0 ]
    [[ "$output" == *"1 ok, 0 changed"* ]]

    printf 'after\n' > "$f"
    run env JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 "${BIN}/provision-report" --verify
    [ "$status" -eq 0 ]
    [[ "$output" == *"0 ok, 1 changed"* ]]
}

@test "provision-report decodes escapes in one pass" {
    # A backslash followed by "n" is not a newline, and \u00XX is a control
    # character; decoding one escape kind at a time got the first wrong.
    journal_init "reporter" "v9"
    local t=$'/etc/a\\new\001x\\\\"q'
    journal_record modify "$t" "d"
    run env JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 "${BIN}/provision-report" --targets
    [ "$status" -eq 0 ]
    # --targets is display output: the \u0001 decodes to a control character,
    # which is then shown as \x01.
    [ "$output" = '/etc/a\new\x01x\\"q' ]
}

@test "provision-report shows control characters in journalled strings visibly" {
    journal_init "reporter" "v9"
    journal_record modify $'/etc/a\033[31mred' $'detail \033]0;title\007'
    run env JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 "${BIN}/provision-report"
    [ "$status" -eq 0 ]
    [[ "$output" != *$'\033'* && "$output" != *$'\007'* ]]
    [[ "$output" == *'/etc/a\x1b[31mred'* ]]
    [[ "$output" == *'detail \x1b]0;title\x07'* ]]
    run env JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 "${BIN}/provision-report" --targets
    [ "$output" = '/etc/a\x1b[31mred' ]
}

@test "provision-report shows command= and selected_by= under a step record" {
    journal_init "reporter" "v9"
    journal_record step "install_nfs_server:ab12" "checklist step completed" \
        "command=install_nfs_server /srv/share 10.0.0.0/24" \
        "selected_by=profile:/etc/sys-bld/profiles/nas.profile"
    run env JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 "${BIN}/provision-report"
    [ "$status" -eq 0 ]
    [[ "$output" == *$'\n            command: install_nfs_server /srv/share 10.0.0.0/24\n'* ]]
    [[ "$output" == *$'\n            selected by: profile:/etc/sys-bld/profiles/nas.profile\n'* ]]
    # The step line itself is unchanged: action, target, detail.
    [[ "$output" == *"step     install_nfs_server:ab12"* ]]
    [[ "$output" == *"checklist step completed"* ]]
}

@test "provision-report prints neither line for a record without the keys" {
    journal_init "reporter" "v9"
    printf 'x\n' > "${TMP}/plain.conf"
    journal_record modify "${TMP}/plain.conf" "no extras"
    journal_record step "only_command:cd34" "checklist step completed" "command=only_command"
    run env JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 "${BIN}/provision-report"
    [ "$status" -eq 0 ]
    [[ "$output" != *"selected by:"* ]]
    [ "$(printf '%s\n' "$output" | grep -c '^ *command: ')" -eq 1 ]
    # --raw and --targets are untouched by the display-only change.
    run env JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 "${BIN}/provision-report" --targets
    [ "$status" -eq 0 ]
    [ "$output" = "${TMP}/plain.conf"$'\n'"only_command:cd34" ]
    run env JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 "${BIN}/provision-report" --raw
    [ "$status" -eq 0 ]
    [[ "$output" != *"command: "* && "$output" != *"selected by:"* ]]
    [[ "$output" == *'"command":"only_command"'* ]]
}

@test "provision-report renders a hostile command= and selected_by= as one visible line each" {
    journal_init "reporter" "v9"
    journal_record step "s:ef56" "checklist step completed" \
        $'command=f "a b" * \'q\'\nrm -rf /' \
        $'selected_by=profile:/tmp/with space/*\033[31m.profile'
    run env JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 "${BIN}/provision-report"
    [ "$status" -eq 0 ]
    [[ "$output" != *$'\033'* ]]
    [[ "$output" == *$'\n            command: f "a b" * \'q\'\\x0arm -rf /\n'* ]]
    [[ "$output" == *$'\n            selected by: profile:/tmp/with space/*\\x1b[31m.profile\n'* ]]
    [ "$(printf '%s\n' "$output" | grep -c 'rm -rf')" -eq 1 ]
}

@test "provision-report falls back to the default hash timeout for 0" {
    printf 'x\n' > "${TMP}/pub.conf"
    journal_init "reporter" "v9"
    journal_record modify "${TMP}/pub.conf" "d"
    local real
    real="$(command -v timeout)"
    mkdir "${TMP}/stub"
    cat > "${TMP}/stub/timeout" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "${TMP}/timeout.calls"
exec "${real}" "\$@"
STUB
    chmod 0755 "${TMP}/stub/timeout"
    run env PATH="${TMP}/stub:$PATH" JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 \
        _JOURNAL_HASH_TIMEOUT=0 "${BIN}/provision-report" --verify
    [[ "$output" == *"1 ok"* ]]
    grep -q '^-k 2 60 dd ' "${TMP}/timeout.calls"
}

@test "provision-report escapes a UTF-8 C1 control under the C locale" {
    # C2 9B is U+009B, CSI. Under LC_ALL=C bash sees two bytes, neither of
    # them [[:cntrl:]], but a UTF-8 terminal still decodes the pair as CSI.
    journal_init "reporter" "v9"
    journal_record modify $'/etc/a\xc2\x9b31mred' "d"
    run env LC_ALL=C JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 "${BIN}/provision-report" --targets
    [ "$status" -eq 0 ]
    [[ "$output" != *$'\x9b'* ]]
    [ "$output" = '/etc/a'$'\xc2''\x9b31mred' ]
}

@test "provision-report keeps printable multibyte names intact under a UTF-8 locale" {
    journal_init "reporter" "v9"
    journal_record modify $'/etc/caf\u00e9-\u00db\u009b' "d"
    run env LC_ALL=C.UTF-8 JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 "${BIN}/provision-report" --targets
    [ "$status" -eq 0 ]
    [ "$output" = $'/etc/caf\u00e9-\u00db''\u009b' ]
}

@test "provision-report --verify will not hash a bare name, a private symlink target or a FIFO" {
    printf 'content\n' > "${TMP}/public"
    printf 'content\n' > "${TMP}/shadow"
    chmod 0600 "${TMP}/shadow"
    local sha
    sha="$(sha256sum < "${TMP}/public")"; sha="${sha%% *}"
    mkdir "${TMP}/cwd"
    # Resolved against the working directory, the bare name would match.
    ln -s "${TMP}/public" "${TMP}/cwd/lxd"
    ln -s "${TMP}/shadow" "${TMP}/to-shadow"
    mkfifo -m 0644 "${TMP}/fifo"
    # Records as a forged or older journal might hold them, each with a hash.
    mkdir -p "$JOURNAL_DIR"
    local t
    for t in lxd "${TMP}/to-shadow" "${TMP}/fifo"; do
        printf '{"ts":"2026-01-01T00:00:00Z","run":"r1","script":"s","action":"modify","target":"%s","detail":"d","sha256_after":"%s"}\n' \
            "$t" "$sha" >> "$JOURNAL_FILE"
    done
    run bash -c 'cd "$1" && JOURNAL_FILE="$2" NO_COLOR=1 timeout 20 "$3/provision-report" --verify' \
        _ "${TMP}/cwd" "$JOURNAL_FILE" "$BIN"
    # 124 would be timeout(1) killing a hung read.
    [ "$status" -eq 0 ]
    [[ "$output" == *"0 ok, 0 changed, 0 missing, 3 unreadable, 0 present"* ]]
}

@test "provision-report --verify tracks a private file by presence: PRESENT, then MISSING" {
    printf 'secret\n' > "${TMP}/key"
    chmod 0600 "${TMP}/key"
    journal_init "reporter" "v9"
    journal_record create "${TMP}/key" "private key"
    journal_record delete "${TMP}/old.conf" "removed"
    run ! grep -q '"sha256_after"' "$JOURNAL_FILE"

    run env JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 "${BIN}/provision-report" --verify
    [ "$status" -eq 0 ]
    [[ "$output" == *"PRESENT"* ]]
    # The deletion is not a missing file: nothing to check.
    [[ "$output" == *"0 ok, 0 changed, 0 missing, 0 unreadable, 1 present"* ]]

    rm -f "${TMP}/key"
    run env JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 "${BIN}/provision-report" --verify
    [[ "$output" == *"0 ok, 0 changed, 1 missing, 0 unreadable, 0 present"* ]]
}

@test "provision-report --verify checks a root-only file's presence by asking root for a yes or no" {
    [[ "$EUID" -eq 0 ]] && skip "root can see anywhere"
    mkdir -m 0700 "${TMP}/rootonly"
    printf 'x\n' > "${TMP}/rootonly/kept.conf"
    printf 'x\n' > "${TMP}/rootonly/gone.conf"
    journal_init "reporter" "v9"
    journal_record modify "${TMP}/rootonly/kept.conf" "recorded"
    journal_record modify "${TMP}/rootonly/gone.conf" "recorded"
    run ! grep -q '"sha256_after"' "$JOURNAL_FILE"
    rm -f "${TMP}/rootonly/gone.conf"
    chmod 0000 "${TMP}/rootonly"
    # Stand-in for root: opens the directory for the one command it runs, and
    # logs it. Content must never be read through it.
    mkdir "${TMP}/stub"
    cat > "${TMP}/stub/sudo" <<'STUB'
#!/usr/bin/env bash
[[ "${1:-}" == -n ]] && shift
printf '%s\n' "$*" >> "${TMP}/sudo.calls"
[[ -n "${SUDO_BROKEN:-}" ]] && exit 1
# A sudo that can run `true` but refuses the probe: exit 1, no words.
[[ -n "${SUDO_PROBE_REFUSED:-}" && "$1" != true ]] && exit 1
chmod 0700 "${TMP}/rootonly"; rc=0; "$@" || rc=$?; chmod 0000 "${TMP}/rootonly"
exit "$rc"
STUB
    chmod 0755 "${TMP}/stub/sudo"
    unset -f sudo

    run env PATH="${TMP}/stub:$PATH" TMP="$TMP" JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 \
        "${BIN}/provision-report" --verify
    [ "$status" -eq 0 ]
    [[ "$output" == *"0 ok, 0 changed, 1 missing, 0 unreadable, 1 present"* ]]
    # Root is asked in words (yes/no), the way backup.sh asks; content is
    # never read through it.
    run ! grep -qv '^true$\|^sh -c if test -e ' "${TMP}/sudo.calls"
    # Whether sudo can run is asked once for the whole journal, not per path.
    [ "$(grep -c '^true$' "${TMP}/sudo.calls")" -eq 1 ]
    [ "$(grep -c '^sh -c if test -e ' "${TMP}/sudo.calls")" -eq 2 ]

    # Without a working sudo the answer is unknown, never MISSING.
    run env PATH="${TMP}/stub:$PATH" TMP="$TMP" SUDO_BROKEN=1 JOURNAL_FILE="$JOURNAL_FILE" \
        NO_COLOR=1 "${BIN}/provision-report" --verify
    [[ "$output" == *"0 ok, 0 changed, 0 missing, 2 unreadable, 0 present"* ]]

    # A sudo that runs `true` but refuses the probe (lapsed timestamp, a
    # policy without sh) exits 1 with no answer: NOREAD, never MISSING. The
    # regression this guards: an exit status of 1 used to be read as "absent".
    run env PATH="${TMP}/stub:$PATH" TMP="$TMP" SUDO_PROBE_REFUSED=1 JOURNAL_FILE="$JOURNAL_FILE" \
        NO_COLOR=1 "${BIN}/provision-report" --verify
    chmod 0700 "${TMP}/rootonly"
    [[ "$output" == *"0 ok, 0 changed, 0 missing, 2 unreadable, 0 present"* ]]
}

# ── provision-report --verify: superseded records and backups ─────────────────
# Only the latest record for a path describes the file as it should be now.
# An earlier one is SUPERSEDED, not judged against a file a later record
# changed or removed. _row <action> prints the report's line(s) for records
# with that action under ${TMP}.

_row() { grep -E "  $1 +${TMP}/" <<< "$output" || true; }

@test "provision-report --verify: a backup followed by a delete is SUPERSEDED, and nothing is MISSING" {
    journal_init "reporter" "v9"
    printf 'x\n' > "${TMP}/gone.conf"
    backup_file "${TMP}/gone.conf" "removing it"
    rm -f "${TMP}/gone.conf"
    journal_record delete "${TMP}/gone.conf" "removed" "backup=${TMP}/gone.conf.bak"

    _verify
    [ "$status" -eq 0 ]
    [[ "$(_row backup)" == *SUPERSEDED* ]]
    [[ "$(_row delete)" == "     -    "* ]]
    [[ "$output" != *MISSING* ]]
    [[ "$output" == *"2 record(s)"*"0 ok, 0 changed, 0 missing, 0 unreadable, 0 present, 1 superseded"* ]]
}

@test "provision-report --verify: a create followed by a journalled modify is SUPERSEDED, then OK" {
    journal_init "reporter" "v9"
    printf 'one\n' > "${TMP}/two.conf"
    journal_record create "${TMP}/two.conf" "written"
    printf 'two\n' > "${TMP}/two.conf"
    journal_record modify "${TMP}/two.conf" "rewritten"

    _verify
    [[ "$(_row create)" == *SUPERSEDED* ]]
    [[ "$(_row modify)" == *" OK "* ]]
    [[ "$output" != *CHANGED* ]]
    [[ "$output" == *"1 ok, 0 changed, 0 missing, 0 unreadable, 0 present, 1 superseded"* ]]
}

@test "provision-report --verify: a delete followed by a re-create is SUPERSEDED, and the create is checked" {
    journal_init "reporter" "v9"
    journal_record delete "${TMP}/back.conf" "removed"
    printf 'again\n' > "${TMP}/back.conf"
    journal_record create "${TMP}/back.conf" "written again"

    _verify
    [[ "$(_row delete)" == *SUPERSEDED* ]]
    [[ "$(_row create)" == *" OK "* ]]
    rm -f "${TMP}/back.conf"
    _verify
    [[ "$(_row delete)" == *SUPERSEDED* ]]
    [[ "$(_row create)" == *MISSING* ]]
    [[ "$output" == *"0 ok, 0 changed, 1 missing, 0 unreadable, 0 present, 1 superseded"* ]]
}

@test "provision-report --verify --run: an earlier run's record is SUPERSEDED by a later run that is not shown" {
    journal_init "first" "v1"
    local first="$_JOURNAL_RUN_ID"
    printf 'one\n' > "${TMP}/runs.conf"
    journal_record create "${TMP}/runs.conf" "written"
    journal_init "second" "v1"
    printf 'two\n' > "${TMP}/runs.conf"
    journal_record modify "${TMP}/runs.conf" "rewritten"

    run env JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 "${BIN}/provision-report" --verify --run "$first"
    [ "$status" -eq 0 ]
    [[ "$(_row create)" == *SUPERSEDED* ]]
    [ -z "$(_row modify)" ]
    [[ "$output" != *CHANGED* ]]
    [[ "$output" == *"1 record(s)"*"0 ok, 0 changed, 0 missing, 0 unreadable, 0 present, 1 superseded"* ]]

    run env JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 "${BIN}/provision-report" --verify --script first
    [[ "$(_row create)" == *SUPERSEDED* ]]
}

@test "provision-report --verify: real drift on the latest record is still CHANGED or MISSING" {
    journal_init "reporter" "v9"
    printf 'one\n' > "${TMP}/drift2.conf"
    journal_record create "${TMP}/drift2.conf" "written"
    printf 'two\n' > "${TMP}/drift2.conf"
    journal_record modify "${TMP}/drift2.conf" "rewritten"
    printf 'three\n' > "${TMP}/drift2.conf"

    _verify
    [[ "$(_row create)" == *SUPERSEDED* ]]
    [[ "$(_row modify)" == *CHANGED* ]]
    [[ "$output" == *"0 ok, 1 changed, 0 missing, 0 unreadable, 0 present, 1 superseded"* ]]

    rm -f "${TMP}/drift2.conf"
    _verify
    [[ "$(_row create)" == *SUPERSEDED* ]]
    [[ "$(_row modify)" == *MISSING* ]]
    [[ "$output" == *"0 ok, 0 changed, 1 missing, 0 unreadable, 0 present, 1 superseded"* ]]
}

@test "provision-report --verify: a path with a space and a newline is superseded like any other" {
    journal_init "reporter" "v9"
    local odd="${TMP}/odd name"$'\n'"x.conf"
    printf 'one\n' > "$odd"
    journal_record create "$odd" "written"
    printf 'two\n' > "$odd"
    journal_record modify "$odd" "rewritten"
    # A different path that only shares the first line is not the same target.
    printf 'other\n' > "${TMP}/odd name"
    journal_record create "${TMP}/odd name" "another file"

    _verify
    [ "$status" -eq 0 ]
    [[ "$output" == *"2 ok, 0 changed, 0 missing, 0 unreadable, 0 present, 1 superseded"* ]]
    [ "$(grep -c 'SUPERSEDED' <<< "$output")" -eq 1 ]
    [[ "$(grep 'SUPERSEDED' <<< "$output")" == *" create "* ]]
}

@test "provision-report --verify: repeated and trailing slashes do not make a path a different target" {
    journal_init "reporter" "v9"
    mkdir -p "${TMP}/sl"
    printf 'one\n' > "${TMP}/sl/n.conf"
    journal_record create "${TMP}//sl///n.conf" "written"
    printf 'two\n' > "${TMP}/sl/n.conf"
    journal_record modify "${TMP}/sl/n.conf" "rewritten"
    journal_record create "${TMP}/sl/" "made the directory"
    journal_record modify "${TMP}/sl" "changed its mode"

    _verify
    [ "$status" -eq 0 ]
    [ "$(grep -c 'SUPERSEDED' <<< "$output")" -eq 2 ]
    [[ "$(_row create)" != *" OK "* ]]
    # The journalled spelling is what is shown.
    [[ "$output" == *"create   ${TMP}//sl///n.conf"* ]]
    [[ "$output" == *"create   ${TMP}/sl/"* ]]
    [[ "$output" == *"1 ok, 0 changed, 0 missing, 0 unreadable, 1 present, 2 superseded"* ]]
}

@test "provision-report --verify: package and other non-path targets are never SUPERSEDED" {
    journal_init "reporter" "v9"
    journal_record install some-package "installed"
    journal_record remove some-package "removed"
    journal_record install some-package "installed again"

    _verify
    [[ "$output" != *SUPERSEDED* ]]
    [[ "$output" == *"3 record(s)"*"0 ok, 0 changed, 0 missing, 0 unreadable, 0 present, 0 superseded"* ]]
}

@test "provision-report --verify shows whether a record's backup is present, missing or unknown" {
    journal_init "reporter" "v9"
    printf 'now\n' > "${TMP}/kept.conf"
    printf 'then\n' > "${TMP}/kept.conf.bak"
    journal_record modify "${TMP}/kept.conf" "edited" "backup=${TMP}/kept.conf.bak"

    _verify
    [ "$status" -eq 0 ]
    [[ "$output" == *"backup: ${TMP}/kept.conf.bak  [present]"* ]]
    [[ "$output" == *"1 ok, 0 changed, 0 missing, 0 unreadable, 0 present, 0 superseded  —  0 backup(s) missing"* ]]

    # A missing backup is counted on its own; the record itself is still OK.
    rm -f "${TMP}/kept.conf.bak"
    _verify
    [ "$status" -eq 0 ]
    [[ "$output" == *"backup: ${TMP}/kept.conf.bak  [missing]"* ]]
    [[ "$(_row modify)" == *" OK "* ]]
    [[ "$output" != *MISSING* ]]
    [[ "$output" == *"1 ok, 0 changed, 0 missing, 0 unreadable, 0 present, 0 superseded  —  1 backup(s) missing"* ]]
}

@test "provision-report --verify calls a relative backup path unknown, and checks a superseded record's backup too" {
    journal_init "reporter" "v9"
    printf 'now\n' > "${TMP}/rel.conf"
    journal_record modify "${TMP}/rel.conf" "edited" "backup=rel.conf.bak"
    journal_record modify "${TMP}/rel.conf" "edited again" "backup=${TMP}/rel.conf.gone"
    journal_record modify "${TMP}/rel.conf" "and again"
    # A file of that name in the working directory must not be consulted.
    printf 'decoy\n' > "${TMP}/rel.conf.bak"

    run bash -c 'cd "$1" && JOURNAL_FILE="$2" NO_COLOR=1 "$3/provision-report" --verify' _ "$TMP" "$JOURNAL_FILE" "$BIN"
    [ "$status" -eq 0 ]
    [[ "$output" == *"backup: rel.conf.bak  [unknown]"* ]]
    [[ "$output" == *"backup: ${TMP}/rel.conf.gone  [missing]"* ]]
    [[ "$output" == *"1 ok, 0 changed, 0 missing, 0 unreadable, 0 present, 2 superseded  —  1 backup(s) missing"* ]]
}

@test "provision-report without --verify prints exactly what it always has" {
    mkdir -p "$JOURNAL_DIR"
    printf '%s\n' \
        '{"ts":"2026-01-02T03:04:05Z","run":"abcd1234","script":"s","version":"v1","host":"h","user":"u","action":"modify","target":"/etc/example.conf","detail":"a detail","backup":"/etc/example.conf.bak"}' \
        '{"ts":"2026-01-02T03:04:06Z","run":"abcd1234","script":"s","version":"v1","host":"h","user":"u","action":"delete","target":"/etc/example.conf","detail":"gone"}' \
        '{"ts":"2026-01-02T03:04:07Z","run":"ef567890","script":"t","version":"v2","host":"h","user":"u","action":"install","target":"some-package","detail":""}' \
        > "$JOURNAL_FILE"
    local expected
    expected="$(printf '%s\n' \
        '● run abcd1234  s  v1' \
        '  2026-01-02T03:04:05  modify   /etc/example.conf' \
        '            a detail' \
        '            backup: /etc/example.conf.bak' \
        '  2026-01-02T03:04:06  delete   /etc/example.conf' \
        '            gone' \
        '' \
        '● run ef567890  t  v2' \
        '  2026-01-02T03:04:07  install  some-package' \
        '' \
        '3 record(s)')"
    run env JOURNAL_FILE="$JOURNAL_FILE" NO_COLOR=1 "${BIN}/provision-report"
    [ "$status" -eq 0 ]
    [ "$output" = "$expected" ]
}

@test "provision-report --help describes SUPERSEDED and the backup check" {
    run "${BIN}/provision-report" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *SUPERSEDED* ]]
    [[ "$output" == *"[missing]"* ]]
}

# ── cleanup stack ─────────────────────────────────────────────────────────────

@test "cleanup handlers run in reverse registration order" {
    run bash -c "
        . '${LIB}/log.sh'
        . '${LIB}/cleanup.sh'
        cleanup_push 'echo first'
        cleanup_push 'echo second'
        exit 0
    "
    [ "${lines[0]}" = "second" ]
    [ "${lines[1]}" = "first" ]
}

@test "a failing cleanup handler does not mask the exit code" {
    run bash -c "
        . '${LIB}/log.sh'
        . '${LIB}/cleanup.sh'
        cleanup_push 'false'
        exit 42
    "
    [ "$status" -eq 42 ]
}

@test "SIGHUP runs the cleanup handlers and exits 129" {
    run bash -c "
        . '${LIB}/log.sh'
        . '${LIB}/cleanup.sh'
        cleanup_push 'echo cleaned'
        kill -HUP \$\$
        sleep 5
        echo not-reached
    "
    [ "$status" -eq 129 ]
    [ "$output" = "cleaned" ]
}

@test "a signal during cleanup does not cut the remaining handlers short" {
    # First handler to run signals the shell three ways, as a second Ctrl-C
    # or a closing terminal would; the handler registered before it must
    # still run and the original exit code must stand.
    run bash -c "
        . '${LIB}/log.sh'
        . '${LIB}/cleanup.sh'
        cleanup_push 'echo last'
        cleanup_push 'kill -INT \$\$; kill -HUP \$\$; kill -TERM \$\$; sleep 0.2; echo first'
        exit 7
    "
    [ "$status" -eq 7 ]
    [ "${lines[0]}" = "first" ]
    [ "${lines[1]}" = "last" ]
}

@test "a log line to a closed pipe during cleanup does not stop the handlers" {
    # The reader is gone before teardown starts; the first handler's output
    # hits a dead pipe, the second must still run.
    run bash -c "
        bash -c \"
            . '${LIB}/log.sh'
            . '${LIB}/cleanup.sh'
            cleanup_push 'touch ${BATS_TEST_TMPDIR}/second-ran'
            cleanup_push 'echo to-a-dead-pipe; echo again'
            sleep 0.5
            exit 3
        \" 2>/dev/null | true
        echo \"rc=\${PIPESTATUS[0]}\"
    "
    [ "$output" = "rc=3" ]
    [ -e "${BATS_TEST_TMPDIR}/second-ran" ]
}

@test "commands started by a cleanup handler ignore INT, TERM and HUP too" {
    run bash -c "
        . '${LIB}/log.sh'
        . '${LIB}/cleanup.sh'
        cleanup_push 'bash -c \"kill -HUP \\\$\\\$; kill -INT \\\$\\\$; kill -TERM \\\$\\\$; echo child-survived\"'
        kill -INT \$\$
        sleep 5
    "
    [ "$status" -eq 130 ]
    [ "$output" = "child-survived" ]
}

# ── net.sh ────────────────────────────────────────────────────────────────────

@test "mask_to_cidr converts common masks" {
    . "${LIB}/net.sh"
    [ "$(mask_to_cidr 255.255.255.0)" = "24" ]
    [ "$(mask_to_cidr 255.255.0.0)"   = "16" ]
    [ "$(mask_to_cidr 255.255.255.252)" = "30" ]
    [ "$(mask_to_cidr 255.255.255.255)" = "32" ]
    [ "$(mask_to_cidr 0.0.0.0)"       = "0" ]
}

@test "derive_network_addr masks an address to its network" {
    . "${LIB}/net.sh"
    [ "$(derive_network_addr 10.1.2.3 16)"     = "10.1.0.0" ]
    [ "$(derive_network_addr 192.168.7.99 24)" = "192.168.7.0" ]
    [ "$(derive_network_addr 172.16.30.5 12)"  = "172.16.0.0" ]
    [ "$(derive_network_addr 10.9.9.9 32)"     = "10.9.9.9" ]
    [ "$(derive_network_addr 10.9.9.9 0)"      = "0.0.0.0" ]
}

@test "ranges_overlap detects identical, containing and partial overlaps" {
    . "${LIB}/net.sh"
    ranges_overlap 10.0.0.0 16 10.0.0.0  16   # identical
    ranges_overlap 10.0.0.0 16 10.0.5.0  24   # containment
    ranges_overlap 10.0.0.0 15 10.1.0.0  16   # partial
}

@test "ranges_overlap rejects disjoint ranges" {
    . "${LIB}/net.sh"
    run ! ranges_overlap 10.0.0.0  16 10.1.0.0    16
    run ! ranges_overlap 192.168.1.0 24 192.168.2.0 24
    ! ranges_overlap 10.8.0.0  24 172.16.0.0  16
}

@test "ip_in_range decides membership" {
    . "${LIB}/net.sh"
    ip_in_range 10.0.5.7 10.0.0.0 16
    ! ip_in_range 10.1.5.7 10.0.0.0 16
}

@test "derive_network_addr rejects a non-canonical prefix instead of computing a wrong network" {
    . "${LIB}/net.sh"
    local c
    for c in 09 08 33 40 00 '' -1 1.5 ' 8'; do
        run derive_network_addr 10.0.0.1 "$c"
        [ "$status" -ne 0 ]
        [ -z "$output" ]
    done
    [ "$(derive_network_addr 10.0.0.1 8)"  = "10.0.0.0" ]
    [ "$(derive_network_addr 10.0.0.1 0)"  = "0.0.0.0" ]
    [ "$(derive_network_addr 10.0.0.1 32)" = "10.0.0.1" ]
}

# The address half of FA-bash-includes-021, found by the v1.18.0 review: the
# octets went into $(( )) unchecked, so an address could run a command, a
# short one counted its missing octets as 0 and 010 was read as octal 8.
# Mutation: the _net_ipv4_ok line out of derive_network_addr → the marker
# file appears and "10.1" masks to 10.0.0.0.
@test "derive_network_addr refuses an address that is not four plain decimal octets, and runs nothing from it" {
    . "${LIB}/net.sh"
    local a
    cd "${TMP}"
    for a in '10.0.0.a[$(touch pwned)]' 'a[$(touch pwned)].0.0.1' '10.1' '10.1.2' '10.1.2.3.4' '' \
             '010.1.1.1' '10.01.1.1' '256.0.0.1' '10.0.0.256' '1000.0.0.1' '10.0.0.-1' '10.0.0.0x1' \
             ' 10.0.0.1' '10.0.0.1 ' '10..0.1' '10.0.0.1/8' $'10.0.0.1\n10.0.0.2'; do
        run derive_network_addr "$a" 8
        [ "$status" -eq 1 ] || { echo "accepted: '$a' -> $output"; false; }
        [ -z "$output" ]
    done
    [ ! -e "${TMP}/pwned" ]
    [ "$(derive_network_addr 0.0.0.0 0)" = "0.0.0.0" ]
    [ "$(derive_network_addr 255.255.255.255 32)" = "255.255.255.255" ]
    [ "$(derive_network_addr 100.64.0.9 10)" = "100.64.0.0" ]
}

@test "ip_in_range answers 2 for an address it cannot read: a short or octal-looking one is not 'inside'" {
    . "${LIB}/net.sh"
    cd "${TMP}"
    # Each of these was 0 (inside) before.
    run ip_in_range 10.1 10.1.0.0 16
    [ "$status" -eq 2 ]
    run ip_in_range '' 0.0.0.0 0
    [ "$status" -eq 2 ]
    run ip_in_range 010.1.1.1 8.1.0.0 16
    [ "$status" -eq 2 ]
    run ip_in_range 10.1.2.3 10.1 16
    [ "$status" -eq 2 ]
    run ip_in_range '10.1.0.a[$(touch pwned)]' 10.1.0.0 16
    [ "$status" -eq 2 ]
    [ ! -e "${TMP}/pwned" ]
    # Called directly, not through run: the status is the function's own.
    local rc=0
    ip_in_range 09.1.1.1 9.1.0.0 16 || rc=$?
    [ "$rc" -eq 2 ]
}

@test "mask_to_cidr and ranges_overlap refuse what is not an address or a prefix, and run nothing from it" {
    . "${LIB}/net.sh"
    local m rc
    cd "${TMP}"
    for m in '255.255.x[$(touch pwned)].0' '255.255.255' '255.255.255.0.0' '' '255.255.0255.0' '255.256.0.0'; do
        run mask_to_cidr "$m"
        [ "$status" -eq 1 ] || { echo "accepted: '$m' -> $output"; false; }
        [ -z "$output" ]
    done
    # 2, not 0 or 1: an overlap test that cannot read its arguments has not
    # found the ranges apart.
    run ranges_overlap 10.0.0.0 16 10.0.5.0 'a[$(touch pwned)]'
    [ "$status" -eq 2 ]
    run ranges_overlap 10.0.0.0 'x[$(touch pwned)]' 10.0.5.0 24
    [ "$status" -eq 2 ]
    run ranges_overlap 10.0.0.0 16 10.0 16
    [ "$status" -eq 2 ]
    run ranges_overlap '10.0.0.a[$(touch pwned)]' 16 10.0.0.0 16
    [ "$status" -eq 2 ]
    run ranges_overlap 10.0.0.0 08 10.0.0.0 16
    [ "$status" -eq 2 ]
    run ranges_overlap 10.0.0.0 16 10.0.0.0 33
    [ "$status" -eq 2 ]
    [ ! -e "${TMP}/pwned" ]
    rc=0; ranges_overlap 10.0.0.0 16 10.1.0.0 16 || rc=$?
    [ "$rc" -eq 1 ]
    ranges_overlap 10.0.0.0 15 10.1.0.0 16
}

@test "ip_in_range answers 2 (not 'inside') for a prefix the arithmetic cannot read" {
    . "${LIB}/net.sh"
    # The bug: an outside address read as inside because both sides came back empty.
    run ip_in_range 203.0.113.9 10.0.0.0 09
    [ "$status" -eq 2 ]
    run ip_in_range 203.0.113.9 192.128.0.0 09
    [ "$status" -eq 2 ]
    # A canonical prefix still decides membership, 0 in and 1 out.
    run ip_in_range 10.0.5.7 10.0.0.0 16
    [ "$status" -eq 0 ]
    run ip_in_range 203.0.113.9 10.0.0.0 16
    [ "$status" -eq 1 ]
}

# ── oui.sh ────────────────────────────────────────────────────────────────────

@test "oui_normalize accepts every common separator style" {
    . "${LIB}/oui.sh"
    [ "$(oui_normalize 00:11:22:33:44:55)" = "001122" ]
    [ "$(oui_normalize 00-11-22)"          = "001122" ]
    [ "$(oui_normalize 0011.2233.4455)"    = "001122" ]
    [ "$(oui_normalize '00 11 22')"        = "001122" ]
    [ "$(oui_normalize aabbccddeeff)"      = "AABBCC" ]
}

@test "oui_normalize rejects short and non-hex input" {
    . "${LIB}/oui.sh"
    run oui_normalize "00:11"
    [ "$status" -ne 0 ]
    run oui_normalize "zz:11:22"
    [ "$status" -ne 0 ]
}

@test "oui_format produces the IEEE record prefix" {
    . "${LIB}/oui.sh"
    [ "$(oui_format 001122)" = "00-11-22" ]
    [ "$(oui_format AABBCC)" = "AA-BB-CC" ]
}

@test "oui_lookup finds a vendor and reports an unassigned prefix" {
    . "${LIB}/oui.sh"
    export OUI_FILE="${TMP}/oui.txt"
    printf '%s\n' \
        '00-11-22   (hex)		CIMSYS Inc' \
        '' \
        '001122     (base 16)		CIMSYS Inc' \
        'AA-BB-CC   (hex)		Example Corp' \
        'AABBCC     (base 16)		Example Corp' > "$OUI_FILE"

    run oui_lookup 00:11:22:33:44:55
    [ "$status" -eq 0 ]
    [[ "$output" == *"CIMSYS"* ]]

    run oui_lookup ff:ff:ff:00:00:00
    [ "$status" -eq 1 ]

    # The prefix is matched as text at the start of the line only: a record
    # that merely contains it, before the real one, is not the answer, and
    # only the first record is printed.
    printf '%s\n' \
        'DD-EE-FF   (hex)		Reseller of 00-11-22 parts' \
        '00-11-22   (hex)		CIMSYS Inc' \
        '00-11-22   (hex)		CIMSYS Inc duplicate' > "$OUI_FILE"
    run oui_lookup 00:11:22:33:44:55
    [ "$status" -eq 0 ]
    [ "$output" = '00-11-22   (hex)		CIMSYS Inc' ]
}

@test "oui_vendor extracts just the organisation name" {
    . "${LIB}/oui.sh"
    export OUI_FILE="${TMP}/oui.txt"
    printf '%s\n' '00-11-22   (hex)		CIMSYS Inc' > "$OUI_FILE"
    run oui_vendor 001122334455
    [ "$output" = "CIMSYS Inc" ]
}

@test "oui_random_for_vendor matches the vendor field, not the address" {
    . "${LIB}/oui.sh"
    export OUI_FILE="${TMP}/oui.txt"
    # The second record is a different company on a street named "Acme" —
    # a whole-line match would wrongly return its prefix.
    printf '%s\n' \
        'AA1111     (base 16)		Acme Networks' \
        'BB2222     (base 16)		Globex Ltd' \
        '				12 Acme Street' > "$OUI_FILE"

    for _ in 1 2 3 4 5; do
        run oui_random_for_vendor acme
        [ "$status" -eq 0 ]
        [ "$output" = "AA1111" ]
    done
}

@test "oui_random_for_vendor fails cleanly on an unknown vendor" {
    . "${LIB}/oui.sh"
    export OUI_FILE="${TMP}/oui.txt"
    printf '%s\n' 'AA1111     (base 16)		Acme Networks' > "$OUI_FILE"
    run oui_random_for_vendor nosuchvendor
    [ "$status" -ne 0 ]
}

@test "oui_update: with the ieee-data package's updater present and the package's file, it runs update-ieee-data -f -q and nothing is downloaded" {
    . "${LIB}/journal.sh"
    . "${LIB}/oui.sh"
    export _OUI_PKG_DIR="${TMP}/ieee" OUI_FILE="${TMP}/ieee/oui.txt"
    mkdir -p "${TMP}/ieee" "${TMP}/bin"
    printf '%s\n' '00-11-22   (hex)		Old Corp' > "$OUI_FILE"
    cat > "${TMP}/bin/update-ieee-data" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "${TMP}/updater.calls"
printf '%s\n' '00-11-22   (hex)		New Corp' '001122     (base 16)		New Corp' > "${OUI_FILE}"
EOF
    chmod +x "${TMP}/bin/update-ieee-data"
    # shellcheck disable=SC2317
    curl() { echo "curl $*" >> "${TMP}/curl.calls"; return 1; }
    # shellcheck disable=SC2317
    wget() { echo "wget $*" >> "${TMP}/curl.calls"; return 1; }
    export -f curl wget
    PATH="${TMP}/bin:${PATH}" run oui_update
    [ "$status" -eq 0 ]
    [ "$(cat "${TMP}/updater.calls")" = "-f -q" ]
    [ ! -e "${TMP}/curl.calls" ]
    grep -q 'New Corp' "$OUI_FILE"
    [[ "$output" == *"update-ieee-data"* ]]
    [[ "$output" == *"OUI database updated"* ]]
    # A failing updater is reported and nothing else is tried.
    printf '#!/usr/bin/env bash\nexit 3\n' > "${TMP}/bin/update-ieee-data"
    PATH="${TMP}/bin:${PATH}" run oui_update
    [ "$status" -eq 1 ]
    [[ "$output" == *"update-ieee-data failed"* ]]
    [ ! -e "${TMP}/curl.calls" ]
}

@test "oui_update: with no package updater, or an OUI_FILE outside the package directory, the download path is used and a bad download never replaces the database" {
    . "${LIB}/oui.sh"
    export _OUI_PKG_DIR="${TMP}/ieee" OUI_FILE="${TMP}/elsewhere/oui.txt" OUI_URL="https://example.invalid/oui.txt"
    mkdir -p "${TMP}/elsewhere" "${TMP}/bin"
    printf '%s\n' '00-11-22   (hex)		Old Corp' > "$OUI_FILE"
    # An updater exists, but the file is not the package's: it must not be used.
    printf '#!/usr/bin/env bash\necho used >> "%s/updater.calls"\n' "$TMP" > "${TMP}/bin/update-ieee-data"
    chmod +x "${TMP}/bin/update-ieee-data"
    # shellcheck disable=SC2317
    curl() { local out; while [[ $# -gt 0 ]]; do [[ "$1" == -o ]] && out="$2"; shift; done; printf '%s\n' "${CURL_BODY}" > "$out"; }
    # The real path installs root-owned through sudo; here sudo is the identity
    # stub, so `install -o root` would fail on ownership. Copy instead.
    # shellcheck disable=SC2317
    install() { cp -- "${@: -2:1}" "${@: -1}"; }
    export -f curl install
    CURL_BODY=$'AA-BB-CC   (hex)\t\tNew Corp\nAABBCC     (base 16)\t\tNew Corp' PATH="${TMP}/bin:${PATH}" run oui_update
    [ "$status" -eq 0 ]
    [ ! -e "${TMP}/updater.calls" ]
    grep -q 'New Corp' "$OUI_FILE"
    # A stub that is not an OUI file is refused and the database stays.
    CURL_BODY='<html>moved</html>' run oui_update
    [ "$status" -eq 1 ]
    [[ "$output" == *"does not look like an OUI database"* ]]
    grep -q 'New Corp' "$OUI_FILE"
}

# ── host.sh: set_hostname ─────────────────────────────────────────────────────
# hostnamectl is stubbed as a real executable on PATH rather than a shell
# function: set_hostname reaches it through `sudo`, and while this suite's sudo
# stub is a function that would see one, a binary stub is what actually models
# the call and cannot be silently bypassed.

_stub_hostnamectl() {
    # $1 = the static hostname to report, $2 = exit status for set-hostname
    mkdir -p "${TMP}/bin"
    cat > "${TMP}/bin/hostnamectl" <<STUB
#!/usr/bin/env bash
case "\$1" in
    --static)      printf '%s\n' '${1}' ;;
    set-hostname)  printf '%s\n' "\$2" > "${TMP}/set-to"; exit ${2:-0} ;;
esac
STUB
    chmod +x "${TMP}/bin/hostnamectl"
    PATH="${TMP}/bin:${PATH}"
}

@test "hostname_is_valid accepts ordinary names" {
    . "${LIB}/host.sh"
    for n in host1 my-host web01.example.com a A9 my_host; do
        run hostname_is_valid "$n"
        [ "$status" -eq 0 ]
    done
}

@test "hostname_is_valid allows underscores" {
    # DNS discourages them, systemd accepts them, and they appear in real
    # deployments — rejecting one would break a working setup.
    . "${LIB}/host.sh"
    run hostname_is_valid my_host
    [ "$status" -eq 0 ]
}

@test "hostname_is_valid rejects the unambiguously invalid" {
    . "${LIB}/host.sh"
    for n in "" "-lead" "trail-" ".lead" "trail." "a..b" "has space" \
             "bad!char" "tab	here" "new
line"; do
        run hostname_is_valid "$n"
        [ "$status" -ne 0 ]
    done
}

@test "hostname_is_valid enforces HOST_NAME_MAX" {
    # 64 on Linux, per `getconf HOST_NAME_MAX`.
    . "${LIB}/host.sh"
    run hostname_is_valid "$(printf '%064d' 0)"
    [ "$status" -eq 0 ]
    run hostname_is_valid "$(printf '%065d' 0)"
    [ "$status" -ne 0 ]
}

@test "set_hostname rejects an invalid name before touching the system" {
    . "${LIB}/host.sh"
    _stub_hostnamectl oldname
    journal_init "t" "v1"

    run set_hostname "bad name"
    [ "$status" -ne 0 ]
    [[ "$output" == *"Invalid hostname"* ]]
    # Nothing was attempted and nothing was recorded.
    [ ! -f "${TMP}/set-to" ]
    [ ! -s "$JOURNAL_FILE" ] || ! grep -q '/etc/hostname' "$JOURNAL_FILE"
}

@test "set_hostname still treats empty as a skip, not an invalid name" {
    # The empty check must stay AHEAD of validation: sys-bld's checklist
    # depends on an unfilled step skipping rather than dying.
    . "${LIB}/host.sh"
    _stub_hostnamectl oldname
    journal_init "t" "v1"

    run set_hostname ""
    [ "$status" -eq 0 ]
    [[ "$output" == *skipping* ]]
    [[ "$output" != *"Invalid hostname"* ]]
}

@test "set_hostname surfaces hostnamectl's own error text" {
    # "Failed to set hostname" alone says nothing about why; the usual causes
    # (polkit, read-only /etc, hostnamed not running) are distinguishable only
    # from hostnamectl's output.
    mkdir -p "${TMP}/bin"
    cat > "${TMP}/bin/hostnamectl" <<'STUB'
#!/usr/bin/env bash
case "$1" in
    --static)     printf 'oldname\n' ;;
    set-hostname) echo "Could not contact systemd-hostnamed" >&2; exit 1 ;;
esac
STUB
    chmod +x "${TMP}/bin/hostnamectl"
    PATH="${TMP}/bin:${PATH}"

    . "${LIB}/host.sh"
    journal_init "t" "v1"
    run set_hostname newname
    [ "$status" -ne 0 ]
    [[ "$output" == *"systemd-hostnamed"* ]]
}

@test "set_hostname skips an empty name instead of failing" {
    # sys-bld's checklist calls `set_hostname ""` for a step you fill in per
    # machine, so an unfilled step must skip rather than abort the whole run.
    . "${LIB}/host.sh"
    _stub_hostnamectl oldname
    journal_init "t" "v1"

    run set_hostname ""
    [ "$status" -eq 0 ]
    [[ "$output" == *skipping* ]]
    [ ! -f "${TMP}/set-to" ]
}

@test "set_hostname is a no-op when the name already matches" {
    . "${LIB}/host.sh"
    _stub_hostnamectl alreadyset
    journal_init "t" "v1"

    run set_hostname alreadyset
    [ "$status" -eq 0 ]
    [[ "$output" == *"already alreadyset"* ]]
    [ ! -f "${TMP}/set-to" ]
}

@test "set_hostname sets a new name and journals the change" {
    . "${LIB}/host.sh"
    _stub_hostnamectl oldname
    journal_init "t" "v1"

    run set_hostname newname
    [ "$status" -eq 0 ]
    [ "$(cat "${TMP}/set-to")" = "newname" ]

    grep -q '"target":"/etc/hostname"' "$JOURNAL_FILE"
    grep -q 'oldname -> newname' "$JOURNAL_FILE"
}

@test "set_hostname records no journal entry when nothing changed" {
    # Re-running a provisioning checklist must not append a fresh entry each
    # time — the journal answers "what was done to this box", not "what ran".
    . "${LIB}/host.sh"
    _stub_hostnamectl samename
    journal_init "t" "v1"

    set_hostname samename >/dev/null
    [ ! -s "$JOURNAL_FILE" ] || ! grep -q '/etc/hostname' "$JOURNAL_FILE"
}

@test "set_hostname dies when hostnamectl fails" {
    . "${LIB}/host.sh"
    _stub_hostnamectl oldname 1
    journal_init "t" "v1"

    run set_hostname newname
    [ "$status" -ne 0 ]
    [[ "$output" == *"Failed to set hostname"* ]]
}

@test "set_hostname does not journal a failed change" {
    . "${LIB}/host.sh"
    _stub_hostnamectl oldname 1
    journal_init "t" "v1"

    run set_hostname newname
    [ "$status" -ne 0 ]
    [ ! -s "$JOURNAL_FILE" ] || ! grep -q '/etc/hostname' "$JOURNAL_FILE"
}

# ── bld: version stamping ─────────────────────────────────────────────────────
# Regression cover for the per-file stamp bug. bld is invoked with several
# sources at once, and writing dist/<first>.sh dirties the working tree — so a
# `git describe --dirty` evaluated per file stamped artifact one clean and
# every later one -dirty, from a pristine checkout. The stamp is the only
# record of which source produced a shipped artifact, and shell-ci now fails a
# committed dist/ carrying a -dirty stamp, so this must not regress.
#
# Nothing here cd's the test process into $TMP: teardown removes that tree, and
# a bats run whose cwd has been deleted aborts without reporting the failing
# test at all. bld is invoked in a subshell instead.

_bld_fixture_repo() {
    local repo="${TMP}/bldrepo" n
    mkdir -p "${repo}/dist"
    git -C "${repo}" init -q .
    git -C "${repo}" config user.email 'test@example.invalid'
    git -C "${repo}" config user.name 'test'

    for n in one two; do
        cat > "${repo}/${n}.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
# >>> bash-includes >>>
# include: log.sh
_bootstrap_lib() { . "${LIB}/log.sh"; }
_bootstrap_lib
# <<< bash-includes <<<
SCRIPT_VERSION="\${SCRIPT_VERSION:-dev}"
EOF
        # A committed placeholder, so that bld writing the real artifact makes
        # the tree dirty. Without it the bug is invisible: nothing tracked
        # changes and every stamp comes out clean either way.
        printf 'placeholder\n' > "${repo}/dist/${n}.sh"
    done

    git -C "${repo}" add -A
    git -C "${repo}" commit -qm 'fixture'
}

_bld_run() {
    ( cd "${TMP}/bldrepo" && "${BIN}/bld" -L "${LIB}" -o dist "$@" )
}

_bld_stamp() {
    sed -n 's/^SCRIPT_VERSION="\(.*\)"$/\1/p' "${TMP}/bldrepo/dist/$1" | head -1
}

@test "bld stamps every artifact in a run with the same version" {
    _bld_fixture_repo
    run _bld_run one.sh two.sh
    [ "$status" -eq 0 ]

    first="$(_bld_stamp one.sh)"
    second="$(_bld_stamp two.sh)"

    [ -n "$first" ]
    [ "$first" = "$second" ]
}

@test "bld does not stamp -dirty for artifacts written after the first" {
    _bld_fixture_repo
    run _bld_run one.sh two.sh
    [ "$status" -eq 0 ]

    # The tree was clean when the run began, so neither artifact may claim
    # otherwise — including the second, written after dist/one.sh dirtied it.
    [[ "$(_bld_stamp one.sh)" != *-dirty ]]
    [[ "$(_bld_stamp two.sh)" != *-dirty ]]
}

@test "bld strips the development bootstrap from the artifact" {
    _bld_fixture_repo
    run _bld_run one.sh
    [ "$status" -eq 0 ]

    # The marker block and its bootstrap must not survive into dist/: that is
    # what makes the artifact standalone.
    run ! grep -q '_bootstrap_lib' "${TMP}/bldrepo/dist/one.sh"
    run ! grep -q '>>> bash-includes >>>' "${TMP}/bldrepo/dist/one.sh"
    # ...and the library it asked for must actually be inlined.
    grep -q 'log_open_transcript()' "${TMP}/bldrepo/dist/one.sh"
}


# ── bld: embedded files ───────────────────────────────────────────────────────
# A text file is embedded as a heredoc, and the closing delimiter must start a
# line. A file whose last line has no newline used to get the delimiter glued
# onto that line, so the artifact's heredoc never closed: it swallowed the rest
# of the script, and the extracted file was wrong. Found building openvpn-bld.
# Every embedded file must come back byte-for-byte, whatever its last byte.

_bld_embed_fixture() {
    local repo="${TMP}/bldembed"
    mkdir -p "${repo}/data" "${repo}/dist"
    git -C "${repo}" init -q .
    git -C "${repo}" config user.email 'test@example.invalid'
    git -C "${repo}" config user.name 'test'

    printf 'line one\nline two\n' > "${repo}/data/withnl.txt"
    printf 'line one\nlast line, no newline' > "${repo}/data/nonl.txt"
    : > "${repo}/data/empty.txt"

    cat > "${repo}/emb.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
# >>> bash-includes >>>
# embed: data/*.txt
_bootstrap_lib() { :; }
_bootstrap_lib
# <<< bash-includes <<<
cat "\${BLD_EMBED_DIR}/data/\$1"
EOF
    git -C "${repo}" add -A
    git -C "${repo}" commit -qm 'fixture'
    ( cd "${repo}" && "${BIN}/bld" -L "${LIB}" -o dist emb.sh )
}

@test "bld embeds a text file without a trailing newline intact" {
    _bld_embed_fixture
    local repo="${TMP}/bldembed"
    bash -n "${repo}/dist/emb.sh"
    bash "${repo}/dist/emb.sh" nonl.txt > "${TMP}/out"
    cmp "${repo}/data/nonl.txt" "${TMP}/out"
}

@test "bld still embeds ordinary and empty text files byte-for-byte" {
    _bld_embed_fixture
    local repo="${TMP}/bldembed" f
    for f in withnl.txt empty.txt; do
        bash "${repo}/dist/emb.sh" "$f" > "${TMP}/out"
        cmp "${repo}/data/${f}" "${TMP}/out"
    done
    # An ordinary text file stays a readable heredoc in the artifact.
    grep -qx 'line two' "${repo}/dist/emb.sh"
}


# FA-bash-includes-020: the embedded-data block runs ahead of the consumer's
# own strict mode. An unchecked `mktemp -d` left BLD_EMBED_DIR empty when
# TMPDIR was full, read-only or missing, and the next lines wrote
# "/<embed path>" at the filesystem root. Every step now stops the script.
@test "bld's embed block stops the artifact when the temp directory cannot be made" {
    _bld_embed_fixture
    local repo="${TMP}/bldembed"
    run env TMPDIR="${TMP}/no-such-dir" bash "${repo}/dist/emb.sh" withnl.txt
    [ "$status" -eq 1 ]
    [[ "$output" == *"emb.sh: cannot unpack the embedded data under ${TMP}/no-such-dir"* ]]
    # The script body never ran, and nothing was attempted at the root.
    [[ "$output" != *"line one"* ]]
    [[ "$output" != *"mkdir:"* ]]
    [[ "$output" != *"/data/"* ]]
}

@test "bld's embed block stops when mktemp answers success with nothing, or a path that is not a directory" {
    _bld_embed_fixture
    local repo="${TMP}/bldembed"
    mkdir -p "${TMP}/stub"
    printf '#!/bin/sh\nexit 0\n' > "${TMP}/stub/mktemp"
    chmod +x "${TMP}/stub/mktemp"
    run env PATH="${TMP}/stub:${PATH}" bash "${repo}/dist/emb.sh" withnl.txt
    [ "$status" -eq 1 ]
    [[ "$output" == *"cannot unpack the embedded data"* ]]
    [[ "$output" != *"line one"* ]]

    printf '#!/bin/sh\necho "%s"\n' "${TMP}/not-a-dir" > "${TMP}/stub/mktemp"
    run env PATH="${TMP}/stub:${PATH}" bash "${repo}/dist/emb.sh" withnl.txt
    [ "$status" -eq 1 ]
    [[ "$output" == *"cannot unpack the embedded data"* ]]
    [ ! -e "${TMP}/not-a-dir" ]
}

# The cleanup command is text the shell reads again at exit, and the path in
# it carries TMPDIR. Unquoted inside "…", a TMPDIR named with $( ) ran that
# command at exit (through cleanup.sh's eval), and one with a quote in it left
# the directory behind. Both branches: the bare trap, and cleanup_push.
# Mutation: %q back to "\"$BLD_EMBED_DIR\"" in the emitted line → the marker
# appears in the cleanup_push half and the directory stays in both.
@test "bld's embed block removes its directory, and runs nothing, under a TMPDIR whose name has a quote, a blank and a \$( )" {
    _bld_embed_fixture
    local repo="${TMP}/bldembed" odd left
    odd="${TMP}/a b\"c\$(touch pwned)'d"
    mkdir -p "${odd}"
    cd "${TMP}"
    run env TMPDIR="${odd}" bash "${repo}/dist/emb.sh" withnl.txt
    [ "$status" -eq 0 ]
    [[ "$output" == *"line two"* ]]
    [ ! -e "${TMP}/pwned" ]
    left="$(find "${odd}" -mindepth 1 | wc -l)"
    [ "$left" -eq 0 ]

    # The same artifact with cleanup.sh's stack in front of it.
    {
        printf '#!/usr/bin/env bash\n'
        cat "${LIB}/cleanup.sh"
        sed 1d "${repo}/dist/emb.sh"
    } > "${TMP}/emb-stack.sh"
    grep -q 'cleanup_push "\$_bld_embed_rm"' "${TMP}/emb-stack.sh"
    run env TMPDIR="${odd}" bash "${TMP}/emb-stack.sh" withnl.txt
    [ "$status" -eq 0 ]
    [[ "$output" == *"line two"* ]]
    [ ! -e "${TMP}/pwned" ]
    left="$(find "${odd}" -mindepth 1 | wc -l)"
    [ "$left" -eq 0 ]
}

@test "bld's embed block stops when a directory or a file cannot be written (full or read-only TMPDIR)" {
    [ "$EUID" -ne 0 ] || skip "root writes through a 0500 directory"
    _bld_embed_fixture
    local repo="${TMP}/bldembed"
    # mktemp succeeds, then the directory turns read-only: the mkdir fails.
    mkdir -p "${TMP}/stub" "${TMP}/ro"
    chmod 0500 "${TMP}/ro"
    printf '#!/bin/sh\necho "%s"\n' "${TMP}/ro" > "${TMP}/stub/mktemp"
    chmod +x "${TMP}/stub/mktemp"
    run env PATH="${TMP}/stub:${PATH}" bash "${repo}/dist/emb.sh" withnl.txt
    # (The artifact's own EXIT handler has removed the directory by now.)
    [ ! -e "${TMP}/ro" ] || chmod 0700 "${TMP}/ro"
    [ "$status" -eq 1 ]
    [[ "$output" == *"cannot unpack the embedded data"* ]]
    [[ "$output" != *"line one"* ]]

    # The directory exists but its files cannot be created: the write fails.
    mkdir -p "${TMP}/ro2/data"
    chmod 0500 "${TMP}/ro2/data"
    printf '#!/bin/sh\necho "%s"\n' "${TMP}/ro2" > "${TMP}/stub/mktemp"
    run env PATH="${TMP}/stub:${PATH}" bash "${repo}/dist/emb.sh" withnl.txt
    [ ! -e "${TMP}/ro2/data" ] || chmod 0700 "${TMP}/ro2/data"
    [ "$status" -eq 1 ]
    [[ "$output" == *"cannot unpack the embedded data"* ]]
    [[ "$output" != *"line one"* ]]
}

@test "bld guards every line of the embed block, heredoc and base64 alike" {
    _bld_embed_fixture
    local dist="${TMP}/bldembed/dist/emb.sh"
    # Both encodings are in the fixture (nonl.txt takes the base64 path).
    grep -q '^cat > "\$BLD_EMBED_DIR/' "$dist"
    grep -q '^base64 -d > "\$BLD_EMBED_DIR/' "$dist"
    run grep -E '^(BLD_EMBED_DIR=|mkdir -p "\$BLD_EMBED_DIR|cat > "\$BLD_EMBED_DIR|base64 -d > "\$BLD_EMBED_DIR)' "$dist"
    [ "$status" -eq 0 ]
    while IFS= read -r line; do
        [[ "$line" == *" || _bld_embed_fail" ]]
    done <<< "$output"
}


# ── bld: embed order and directive parsing ────────────────────────────────────
# Pathname expansion sorts a glob's matches in the caller's collation, so a
# glob matching several files embedded them in locale-dependent order: under
# en_US.UTF-8 punctuation is ignored and policies.json sorts first, under C
# '-' < '.' and policies-no-lookups.json does. A dist/ built on a workstation
# then failed CI's freshness check (FA-bash-includes-016). bld now sorts each
# glob's matches under C itself, whatever locale it runs in.
#
# The directives were read with `grep -oP ... || true`: PCRE grep differs on
# aarch64, and on a grep without -P the `|| true` turned the error into a
# build with no library in it. They are a bash regex now, with the old \S+
# tolerance for what follows the name (trailing spaces, a CR from a CRLF
# source) kept.

_bld_directive_fixture() {
    local repo="${TMP}/blddir"
    mkdir -p "${repo}/data" "${repo}/dist"
    git -C "${repo}" init -q .
    git -C "${repo}" config user.email 'test@example.invalid'
    git -C "${repo}" config user.name 'test'

    printf '{"lookups": true}\n'  > "${repo}/data/policies.json"
    printf '{"lookups": false}\n' > "${repo}/data/policies-no-lookups.json"
    printf 'present\n' > "${repo}/data/opt-present.txt"

    # Trailing spaces after the include name and a CR after the first optional
    # embed's glob, as a source edited on the wrong platform would carry. The
    # `# include:` after the close marker is prose, not a directive.
    {
        printf '#!/usr/bin/env bash\n'
        printf 'set -euo pipefail\n'
        printf '# >>> bash-includes >>>\n'
        printf '# include: log.sh   \n'
        printf '# embed: data/policies*.json\n'
        printf '# embed?: data/opt-*.txt\r\n'
        printf '# embed?: data/absent-*.txt\n'
        printf '_bootstrap_lib() { . "%s/log.sh"; }\n' "$LIB"
        printf '_bootstrap_lib\n'
        printf '# <<< bash-includes <<<\n'
        printf '# A note for readers, outside the marker block, so not a directive:\n'
        printf '# include: journal.sh\n'
        printf 'cat "${BLD_EMBED_DIR}/data/$1"\n'
    } > "${repo}/dir.sh"
    git -C "${repo}" add -A
    git -C "${repo}" commit -qm 'fixture'
}

# bld on the fixture above, run under the given locale.
_bld_directive_run() {
    ( cd "${TMP}/blddir" && LC_ALL="$1" "${BIN}/bld" -L "${LIB}" -o dist dir.sh )
}

# The policies files in the order the artifact extracts them.
_bld_embed_order() {
    sed -n 's|^cat > "\$BLD_EMBED_DIR/data/\(policies[^"]*\)" <<.*|\1|p' "${TMP}/blddir/dist/dir.sh"
}

@test "bld embeds a glob's several matches in C order" {
    _bld_directive_fixture
    run _bld_directive_run C
    [ "$status" -eq 0 ]
    [ "$(_bld_embed_order)" = "policies-no-lookups.json
policies.json" ]
}

@test "bld embeds a glob's matches in the same C order when run under en_US.UTF-8" {
    locale -a 2>/dev/null | grep -qiE '^en_US\.utf-?8$' \
        || skip "en_US.UTF-8 locale is not installed"
    _bld_directive_fixture
    run _bld_directive_run en_US.UTF-8
    [ "$status" -eq 0 ]
    [ "$(_bld_embed_order)" = "policies-no-lookups.json
policies.json" ]
}

@test "bld resolves includes and optional embeds without PCRE, and leaves a prose include alone" {
    _bld_directive_fixture
    run _bld_directive_run C
    [ "$status" -eq 0 ]
    # The optional embed matching nothing was noted and skipped, not fatal.
    [[ "$output" == *"optional embed 'data/absent-*.txt' matched nothing"* ]]
    local out="${TMP}/blddir/dist/dir.sh"

    # The include, trailing spaces and all, was resolved and inlined...
    grep -q '^# Library: log.sh $' "$out"
    grep -q 'log_open_transcript()' "$out"
    # ...and the one mentioned in prose below the markers was not.
    run ! grep -q 'journal_init()' "$out"

    # The optional embed whose glob ended in CR still matched and extracts
    # byte-for-byte, and the CR reached neither the glob nor the artifact.
    bash "$out" opt-present.txt > "${TMP}/out"
    cmp "${TMP}/blddir/data/opt-present.txt" "${TMP}/out"
    run ! grep -q $'\r' "$out"
}


# ── git.sh ────────────────────────────────────────────────────────────────────

@test "git_identity_config sets name, email and the default branch" {
    _git_home
    git_identity_config "Test User" "test@example.com"
    [ "$(git config --global user.name)"  = "Test User" ]
    [ "$(git config --global user.email)" = "test@example.com" ]
    [ "$(git config --global init.defaultBranch)" = "main" ]
}

@test "git_identity_config creates an empty global ignore and points at it" {
    _git_home
    git_identity_config "Test User" "test@example.com"
    ignore="$(git config --global core.excludesfile)"
    [ -f "$ignore" ]
    # Created empty of patterns: a comment line only.
    [ "$(grep -cv '^#' "$ignore")" -eq 0 ]
}

@test "git_identity_config refuses a missing name or email" {
    _git_home
    run git_identity_config "" "test@example.com"
    [ "$status" -ne 0 ]
    run git_identity_config "Test User" ""
    [ "$status" -ne 0 ]
}

@test "git_identity_config does not clobber an ignore file that already exists" {
    _git_home
    mkdir -p "${HOME}/.config/git"
    printf 'node_modules/\n' > "${HOME}/.config/git/ignore"
    git_identity_config "Test User" "test@example.com"
    grep -qx 'node_modules/' "${HOME}/.config/git/ignore"
}

@test "git_ensure_key generates an ed25519 key when none is there" {
    _git_home
    git_ensure_key "${HOME}/.ssh/git@github.com" "test@example.com"
    [ -f "${HOME}/.ssh/git@github.com" ]
    ssh-keygen -lf "${HOME}/.ssh/git@github.com" | grep -q ED25519
    [ "$(stat -c %a "${HOME}/.ssh/git@github.com")" = "600" ]
    [ "$(stat -c %a "${HOME}/.ssh/git@github.com.pub")" = "644" ]
    [ "$(stat -c %a "${HOME}/.ssh")" = "700" ]
}

@test "git_ensure_key leaves an existing key alone but fixes its mode" {
    _git_home
    mkdir -p "${HOME}/.ssh"
    printf 'NOT A REAL KEY\n' > "${HOME}/.ssh/git@github.com"
    chmod 0644 "${HOME}/.ssh/git@github.com"
    git_ensure_key "${HOME}/.ssh/git@github.com"
    [ "$(cat "${HOME}/.ssh/git@github.com")" = "NOT A REAL KEY" ]
    [ "$(stat -c %a "${HOME}/.ssh/git@github.com")" = "600" ]
}

@test "git_ensure_key needs a path" {
    _git_home
    run git_ensure_key ""
    [ "$status" -ne 0 ]
}

@test "_git_strip_github_host_block removes a Host github block" {
    _git_home
    printf 'Host github\n    User git\n\nHost other\n    User bob\n' > "${TMP}/cfg"
    run _git_strip_github_host_block "${TMP}/cfg"
    [ "$status" -eq 0 ]
    echo "$output" | grep -q 'Host other'
    [[ "$output" != *'Host github'* ]]
    echo "$output" | grep -q 'User bob'
}

@test "_git_strip_github_host_block removes a Host github.com block too" {
    _git_home
    printf 'Host github.com\n    User git\n' > "${TMP}/cfg"
    run _git_strip_github_host_block "${TMP}/cfg"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "_git_strip_github_host_block keeps a host that merely resembles github" {
    _git_home
    printf 'Host githubbery\n    User git\n' > "${TMP}/cfg"
    run _git_strip_github_host_block "${TMP}/cfg"
    [ "$status" -ne 0 ]
}

@test "_git_strip_github_host_block reports nothing to do" {
    _git_home
    printf 'Host other\n    User bob\n' > "${TMP}/cfg"
    run _git_strip_github_host_block "${TMP}/cfg"
    [ "$status" -ne 0 ]
}

@test "git_github_ssh_stanza writes a 0600 stanza and includes it first" {
    _git_home
    git_github_ssh_stanza "${HOME}/.ssh/git@github.com"
    [ "$(stat -c %a "${HOME}/.ssh/config.d/10-github.conf")" = "600" ]
    grep -qx 'Host github' "${HOME}/.ssh/config.d/10-github.conf"
    grep -q 'AddKeysToAgent no' "${HOME}/.ssh/config.d/10-github.conf"
    grep -q 'HostKeyAlgorithms ssh-ed25519' "${HOME}/.ssh/config.d/10-github.conf"
    [ "$(head -1 "${HOME}/.ssh/config")" = 'Include ~/.ssh/config.d/*.conf' ]
}

@test "git_github_ssh_stanza is idempotent" {
    _git_home
    git_github_ssh_stanza
    before="$(cat "${HOME}/.ssh/config")"
    git_github_ssh_stanza
    [ "$(cat "${HOME}/.ssh/config")" = "$before" ]
    [ "$(grep -c 'Include' "${HOME}/.ssh/config")" -eq 1 ]
}

@test "git_github_ssh_stanza migrates a stanza appended to ~/.ssh/config" {
    _git_home
    mkdir -p "${HOME}/.ssh"
    printf 'Host other\n    User bob\n\nHost github\n    User git\n    AddKeysToAgent yes\n' \
        > "${HOME}/.ssh/config"
    git_github_ssh_stanza
    # The appended copy is gone from config, the unrelated host survives, and
    # the real stanza is now the file under config.d.
    run ! grep -q 'Host github' "${HOME}/.ssh/config"
    grep -q 'Host other' "${HOME}/.ssh/config"
    grep -qx 'Host github' "${HOME}/.ssh/config.d/10-github.conf"
}

@test "git_github_ssh_stanza puts the include ahead of an existing Host block" {
    _git_home
    mkdir -p "${HOME}/.ssh"
    printf 'Host *\n    ServerAliveInterval 60\n' > "${HOME}/.ssh/config"
    git_github_ssh_stanza
    [ "$(head -1 "${HOME}/.ssh/config")" = 'Include ~/.ssh/config.d/*.conf' ]
    grep -q 'ServerAliveInterval 60' "${HOME}/.ssh/config"
}

@test "git_pin_github_host_key writes a key matching its own fingerprint" {
    _git_home
    git_pin_github_host_key
    grep -qxF "$GITHUB_HOST_KEY" "${HOME}/.ssh/known_hosts"
    got="$(ssh-keygen -lf "${HOME}/.ssh/known_hosts" | awk '{print $2}')"
    [ "$got" = "$GITHUB_HOST_FPR" ]
}

@test "git_pin_github_host_key is idempotent" {
    _git_home
    git_pin_github_host_key
    git_pin_github_host_key
    [ "$(grep -c 'ssh-ed25519' "${HOME}/.ssh/known_hosts")" -eq 1 ]
}

@test "git_pin_github_host_key replaces an entry acquired by trust-on-first-use" {
    _git_home
    mkdir -p "${HOME}/.ssh"
    ssh-keygen -t ed25519 -f "${TMP}/tofu" -N "" -q
    printf 'github.com %s\n' "$(cut -d" " -f1,2 < "${TMP}/tofu.pub")" \
        > "${HOME}/.ssh/known_hosts"
    git_pin_github_host_key
    grep -qxF "$GITHUB_HOST_KEY" "${HOME}/.ssh/known_hosts"
    [ "$(grep -c 'ssh-ed25519' "${HOME}/.ssh/known_hosts")" -eq 1 ]
}

@test "git_pin_github_host_key refuses a key that contradicts its fingerprint" {
    _git_home
    ssh-keygen -t ed25519 -f "${TMP}/wrong" -N "" -q
    GITHUB_HOST_KEY="github.com $(cut -d" " -f1,2 < "${TMP}/wrong.pub")"
    run git_pin_github_host_key
    [ "$status" -ne 0 ]
    [ ! -f "${HOME}/.ssh/known_hosts" ]
}

@test "git_pin_github_host_key leaves other hosts in known_hosts alone" {
    _git_home
    mkdir -p "${HOME}/.ssh"
    ssh-keygen -t ed25519 -f "${TMP}/elsewhere" -N "" -q
    printf 'example.com %s\n' "$(cut -d" " -f1,2 < "${TMP}/elsewhere.pub")" \
        > "${HOME}/.ssh/known_hosts"
    git_pin_github_host_key
    grep -q '^example.com ' "${HOME}/.ssh/known_hosts"
    grep -qxF "$GITHUB_HOST_KEY" "${HOME}/.ssh/known_hosts"
}

# ── require_unprivileged ──────────────────────────────────────────────────────
#
# These replace setup()'s permissive sudo stub with one that records how it was
# called and simulates a specific sudo configuration. The point of every test
# is which sudo invocations happen, not what they return: `sudo -v`
# authenticates even under NOPASSWD:ALL, so calling it when the non-interactive
# probe already succeeded is what produced a password prompt on every run of a
# correctly configured machine.

_sudo_calls() { cat "${TMP}/sudo.calls" 2>/dev/null; }

# Passwordless sudo available: `sudo -n true` succeeds.
_stub_sudo_nopasswd() {
    # shellcheck disable=SC2317
    sudo() {
        printf '%s\n' "$*" >> "${TMP}/sudo.calls"
        case "$1" in
            -n) return 0 ;;
            -v) return 0 ;;
            *)  return 0 ;;
        esac
    }
    export -f sudo
}

# Ordinary password sudo: the non-interactive probe fails, -v can still prompt.
_stub_sudo_password() {
    # shellcheck disable=SC2317
    sudo() {
        printf '%s\n' "$*" >> "${TMP}/sudo.calls"
        case "$1" in
            -n) return 1 ;;
            -v) return 0 ;;
            *)  return 0 ;;
        esac
    }
    export -f sudo
}

# No terminal and no NOPASSWD rule: both fail, as sudo does in a pipeline.
_stub_sudo_unavailable() {
    # shellcheck disable=SC2317
    sudo() {
        printf '%s\n' "$*" >> "${TMP}/sudo.calls"
        return 1
    }
    export -f sudo
}

@test "require_unprivileged does not run 'sudo -v' when sudo is already passwordless" {
    _stub_sudo_nopasswd
    run require_unprivileged
    [ "$status" -eq 0 ]
    # The regression this guards: -v authenticates despite NOPASSWD:ALL, so
    # reaching it here is a password prompt on a machine that needs none.
    [[ "$(_sudo_calls)" != *-v* ]]
    _sudo_calls | grep -q -- '-n true'
}

@test "require_unprivileged primes the timestamp when the probe fails" {
    _stub_sudo_password
    run require_unprivileged
    [ "$status" -eq 0 ]
    _sudo_calls | grep -q -- '-n true'
    _sudo_calls | grep -q -- '-v'
}

@test "require_unprivileged dies when sudo is unavailable altogether" {
    _stub_sudo_unavailable
    run require_unprivileged
    [ "$status" -ne 0 ]
    [[ "$output" == *"sudo access is required"* ]]
}

@test "require_unprivileged says how to fix a run with no terminal" {
    _stub_sudo_unavailable
    run require_unprivileged
    [[ "$output" == *"NOPASSWD"* ]]
}

@test "require_unprivileged refuses to run as root" {
    # EUID is readonly, so the root branch can only be reached by having bash
    # inherit EUID from the environment. bash 5.3 does; older releases ignore
    # it and set EUID from the real process. Skipping beats asserting on a
    # branch that never ran — the failure mode this suite is meant to avoid is
    # a test that passes locally and means nothing in CI.
    [ "$(env EUID=0 bash -c 'echo $EUID')" = "0" ] \
        || skip "this bash does not inherit EUID from the environment"

    _stub_sudo_nopasswd
    run env EUID=0 bash -c '
        . "'"${LIB}"'/log.sh"
        . "'"${LIB}"'/privilege.sh"
        EUID=0 SUDO_USER=someone require_unprivileged
    '
    [ "$status" -ne 0 ]
    [[ "$output" == *"not as root"* ]]
}

# ── sudo wrapper ──────────────────────────────────────────────────────────────
#
# Each test runs a fresh bash with no sudo function in its environment (setup's
# stub is exported, and the wrapper stands down for one) and a fake `sudo`
# first on PATH that exits with the status in FAKE_RC.

_sudo_wrapper_run() {   # _sudo_wrapper_run <FAKE_RC> <script body>
    mkdir -p "${TMP}/fakebin"
    printf '#!/bin/sh\necho "fake sudo: $*"\nexit "${FAKE_RC:-0}"\n' > "${TMP}/fakebin/sudo"
    chmod +x "${TMP}/fakebin/sudo"
    run env -u BASH_FUNC_sudo%% FAKE_RC="$1" PATH="${TMP}/fakebin:${PATH}" bash -c '
        . "'"${LIB}"'/log.sh"
        . "'"${LIB}"'/privilege.sh"
        '"$2"
}

@test "sudo wrapper: a sudo that returns 130 interrupts the script" {
    _sudo_wrapper_run 130 '
        trap "echo TRAP-INT; exit 130" INT
        sudo -n true
        echo CARRIED-ON'
    [ "$status" -eq 130 ]
    [[ "$output" == *"fake sudo: -n true"* ]]
    [[ "$output" == *"TRAP-INT"* ]]
    [[ "$output" != *"CARRIED-ON"* ]]
}

@test "sudo wrapper: with no INT trap the script dies of the signal" {
    _sudo_wrapper_run 130 'sudo true; echo CARRIED-ON'
    [ "$status" -eq 130 ]
    [[ "$output" != *"CARRIED-ON"* ]]
}

@test "sudo wrapper: inside a command substitution the subshell stops too" {
    _sudo_wrapper_run 130 '
        trap "echo TRAP-INT; exit 130" INT
        x="$(sudo true; echo SUBSHELL-CARRIED-ON >&2)" 2>&1
        echo CARRIED-ON'
    [ "$status" -eq 130 ]
    [[ "$output" == *"TRAP-INT"* ]]
    [[ "$output" != *"CARRIED-ON"* ]]
}

@test "sudo wrapper: any other status is returned and nothing is signalled" {
    _sudo_wrapper_run 0 'trap "echo TRAP-INT; exit 130" INT; sudo true; echo "rc=$?"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=0"* ]]
    for rc in 1 2 129 131 143; do
        _sudo_wrapper_run "$rc" 'trap "echo TRAP-INT; exit 130" INT; sudo true || echo "rc=$?"; echo CARRIED-ON'
        [ "$status" -eq 0 ]
        [[ "$output" == *"rc=${rc}"* ]]
        [[ "$output" == *"CARRIED-ON"* ]]
        [[ "$output" != *"TRAP-INT"* ]]
    done
}

@test "sudo wrapper: while SIGINT is ignored (a teardown) a 130 is only a status" {
    _sudo_wrapper_run 130 'trap "" INT; sudo true || echo "rc=$?"; echo CARRIED-ON'
    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=130"* ]]
    [[ "$output" == *"CARRIED-ON"* ]]
}

@test "sudo wrapper: 'command sudo' bypasses it" {
    _sudo_wrapper_run 130 'trap "echo TRAP-INT; exit 130" INT; command sudo true || echo "rc=$?"; echo CARRIED-ON'
    [ "$status" -eq 0 ]
    [[ "$output" == *"rc=130"* ]]
    [[ "$output" != *"TRAP-INT"* ]]
}

@test "sudo wrapper: an existing sudo function is left in charge" {
    mkdir -p "${TMP}/fakebin"
    printf '#!/bin/sh\necho REAL-SUDO-RAN\nexit 130\n' > "${TMP}/fakebin/sudo"
    chmod +x "${TMP}/fakebin/sudo"
    # setup's stub is exported: the child bash imports it before sourcing.
    run env PATH="${TMP}/fakebin:${PATH}" bash -c '
        . "'"${LIB}"'/log.sh"
        . "'"${LIB}"'/privilege.sh"
        echo "wrapped=${_SUDO_WRAPPER:+1}"
        sudo echo STUB-RAN'
    [ "$status" -eq 0 ]
    [[ "$output" == *"wrapped="$'\n'* ]]
    [[ "$output" == *"STUB-RAN"* ]]
    [[ "$output" != *"REAL-SUDO-RAN"* ]]
}

@test "require_unprivileged: with the wrapper defined, a missing sudo binary is still reported" {
    mkdir -p "${TMP}/nosudo"
    for t in bash id date; do ln -s "$(type -P "$t")" "${TMP}/nosudo/$t"; done
    run env -u BASH_FUNC_sudo%% PATH="${TMP}/nosudo" bash -c '
        . "'"${LIB}"'/log.sh"
        . "'"${LIB}"'/privilege.sh"
        echo "wrapped=${_SUDO_WRAPPER:+1}"
        require_unprivileged'
    [ "$status" -ne 0 ]
    [[ "$output" == *"wrapped=1"* ]]
    [[ "$output" == *"sudo is required but is not installed"* ]]
}

@test "require_unprivileged: a sudo stub defined after sourcing counts as sudo, binary or not" {
    mkdir -p "${TMP}/nosudo"
    for t in bash id date; do ln -s "$(type -P "$t")" "${TMP}/nosudo/$t"; done
    run env -u BASH_FUNC_sudo%% PATH="${TMP}/nosudo" bash -c '
        . "'"${LIB}"'/log.sh"
        . "'"${LIB}"'/privilege.sh"
        sudo() { return 0; }
        require_unprivileged && echo PASSED'
    [ "$status" -eq 0 ]
    [[ "$output" == *"PASSED"* ]]
}

@test "sudo wrapper: a trap that does not exit runs, and the script goes on from there" {
    _sudo_wrapper_run 130 'n=0; trap "n=\$(( n + 1 ))" INT; sudo true || true; echo "traps=$n"'
    [ "$status" -eq 0 ]
    [[ "$output" == *"traps=1"* ]]
}

# ── log.sh: transcripts ───────────────────────────────────────────────────────

@test "log_transcript_path builds <root>/<tool>/<label>-<UTC stamp>.log" {
    run bash -c '. "$1/log.sh"; LOG_TRANSCRIPT_ROOT=/x/y; log_transcript_path my-tool; log_transcript_path my-tool deploy' _ "$LIB"
    [ "$status" -eq 0 ]
    [[ "${lines[0]}" =~ ^/x/y/my-tool/run-[0-9]{8}T[0-9]{6}Z\.log$ ]]
    [[ "${lines[1]}" =~ ^/x/y/my-tool/deploy-[0-9]{8}T[0-9]{6}Z\.log$ ]]
}

@test "log_transcript_path defaults to /var/lib/provision/log, not /var/log" {
    run bash -c 'unset LOG_TRANSCRIPT_ROOT; . "$1/log.sh"; log_transcript_path t' _ "$LIB"
    [[ "$output" == /var/lib/provision/log/t/run-* ]]
}

@test "log_transcript_path refuses a name that is not one plain path component" {
    for bad in '' '../x' 'a/b' '.hidden' '-dash' 'a b' 'a$b'; do
        run bash -c '. "$1/log.sh"; log_transcript_path "$2"' _ "$LIB" "$bad"
        [ "$status" -ne 0 ]
        [ -z "$output" ]
        run bash -c '. "$1/log.sh"; log_transcript_path ok "$2"' _ "$LIB" "$bad"
        # An empty label means the default, so only the non-empty ones fail.
        if [ -n "$bad" ]; then [ "$status" -ne 0 ]; fi
    done
}

@test "_log_others_can_write reads the group and other write bits, and distrusts what it cannot parse" {
    for m in 775 757 777 1777 2775 022 702; do
        run _log_others_can_write "$m"
        [ "$status" -eq 0 ]
    done
    for m in 755 750 700 2755 1755 500 644; do
        run _log_others_can_write "$m"
        [ "$status" -ne 0 ]
    done
    run _log_others_can_write "garbage"
    [ "$status" -eq 0 ]
}

@test "_log_chain lists a directory and every ancestor, root first, newline in a name or not" {
    _log_chain /var/lib/provision/log/tool
    [ "${LOG_CHAIN[0]}" = "/" ]
    [ "${LOG_CHAIN[1]}" = "/var" ]
    [ "${LOG_CHAIN[4]}" = "/var/lib/provision/log" ]
    [ "${LOG_CHAIN[5]}" = "/var/lib/provision/log/tool" ]
    [ "${#LOG_CHAIN[@]}" -eq 6 ]
    _log_chain /
    [ "${#LOG_CHAIN[@]}" -eq 1 ]
    _log_chain $'/a/b\nc/d'
    [ "${#LOG_CHAIN[@]}" -eq 4 ]
    [ "${LOG_CHAIN[2]}" = $'/a/b\nc' ]
}

@test "_log_kind reads the file type from stat's raw mode" {
    [ "$(_log_kind 41ed)" = "directory" ]
    [ "$(_log_kind 43ff)" = "directory" ]
    [ "$(_log_kind 81a4)" = "file" ]
    [ "$(_log_kind a1ff)" = "link" ]
    [ "$(_log_kind 11a4)" = "other" ]
    [ "$(_log_kind '')" = "other" ]
    [ "$(_log_kind directory)" = "other" ]
    # The real thing agrees.
    [ "$(_log_kind "$(stat -c %f "$TMP")")" = "directory" ]
    ln -s "$TMP" "${TMP}/l"; : > "${TMP}/f"
    [ "$(_log_kind "$(stat -c %f "${TMP}/l")")" = "link" ]
    [ "$(_log_kind "$(stat -c %f "${TMP}/f")")" = "file" ]
}

# A directory of the invoking user's own: no privilege involved. The sudo
# stub records any call, and there must be none.
_no_sudo() {
    # shellcheck disable=SC2317
    sudo() { printf '%s\n' "$*" >> "${TMP}/sudo.calls"; "$@"; }
    export -f sudo
}

@test "log_open_transcript: in the user's own directory it creates the tree and the file without sudo" {
    _no_sudo
    log_open_transcript "${TMP}/state/tool/run-1.log"
    log_info "line one"
    [ "$_LOG_FILE" = "${TMP}/state/tool/run-1.log" ]
    grep -q 'line one' "${TMP}/state/tool/run-1.log"
    [ "$(stat -c %a "${TMP}/state/tool/run-1.log")" = "640" ]
    [ ! -e "${TMP}/sudo.calls" ]
}

@test "log_open_transcript: reuses its own regular file, appending" {
    _no_sudo
    mkdir -p "${TMP}/state"; echo earlier > "${TMP}/state/run.log"
    log_open_transcript "${TMP}/state/run.log"
    log_info "later"
    [ "$(head -1 "${TMP}/state/run.log")" = "earlier" ]
    grep -q 'later' "${TMP}/state/run.log"
}

@test "log_open_transcript: never writes through a symlink at the file path" {
    _no_sudo
    mkdir -p "${TMP}/state"; echo secret > "${TMP}/victim"; ln -s "${TMP}/victim" "${TMP}/state/run.log"
    run log_open_transcript "${TMP}/state/run.log"
    [ "$status" -eq 0 ]
    [[ "$output" == *"something else is already there"* ]]
    [ "$(cat "${TMP}/victim")" = "secret" ]
    log_open_transcript "${TMP}/state/run.log" 2>/dev/null
    [ -z "$_LOG_FILE" ]
}

@test "log_open_transcript: refuses its own directory when group or other can write it" {
    _no_sudo
    mkdir -p "${TMP}/shared"; chmod 0777 "${TMP}/shared"
    run log_open_transcript "${TMP}/shared/run.log"
    [ "$status" -eq 0 ]
    [[ "$output" == *"writable by group or other"* ]]
    [ ! -e "${TMP}/shared/run.log" ]
}

@test "log_open_transcript: refuses a symlinked directory" {
    _no_sudo
    mkdir -p "${TMP}/real"; ln -s "${TMP}/real" "${TMP}/link"
    run log_open_transcript "${TMP}/link/run.log"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Not writing a transcript"* ]]
    [ ! -e "${TMP}/real/run.log" ]
}

@test "log_open_transcript: refuses a relative or unplain path and stays non-fatal" {
    for p in 'rel/run.log' '/a/../b/run.log' '/a//b/run.log' '/a/b/' ''; do
        run log_open_transcript "$p"
        [ "$status" -eq 0 ]
        [[ "$output" == *"must be absolute and plain"* ]]
    done
}

# The privileged path's decision logic, against a pretend filesystem: the
# sudo stub answers `test`, `stat` and `install -d` from ${TMP}/fs, one
# "<path> <uid> <mode> <kind>" line per entry. What is under test is which
# chains are accepted, what gets created and in what order — the real thing
# is exercised by the LIB_TEST_REAL_ROOT tests below.
_fake_fs() {
    # As root the library runs commands directly, not through sudo, so the
    # stub would be bypassed and the real filesystem touched.
    [ "$EUID" -ne 0 ] || skip "the pretend filesystem needs a non-root run"
    : > "${TMP}/fs"
    local e
    for e in "$@"; do printf '%s\n' "$e" >> "${TMP}/fs"; done
    # shellcheck disable=SC2317
    sudo() {
        [[ "${1:-}" == "-n" ]] && shift
        local target="${*: -1}" line
        line="$(awk -v p="$target" '$1 == p { $1 = ""; sub(/^ /, ""); print; exit }' "${TMP}/fs")"
        case "$1" in
            true)    return 0 ;;
            test)    [[ -n "$line" ]] ;;
            stat)    [[ -n "$line" ]] && printf '%s\n' "$line" ;;
            install) printf 'install %s\n' "${*:2}" >> "${TMP}/sudo.calls"
                     if [[ "$2" == "-d" ]]; then
                         printf '%s %s 755 41ed\n' "$target" "${FAKE_MKDIR_OWNER:-0}" >> "${TMP}/fs"
                     else
                         printf '%s %s 640 81a0\n' "$target" "$(id -u)" >> "${TMP}/fs"
                     fi ;;
            *)       return 1 ;;
        esac
    }
    export -f sudo
}

@test "_log_root_only_dir: accepts an all-root chain and creates what is missing, parent first" {
    _fake_fs "/ 0 755 41ed" "/var 0 755 41ed" "/var/lib 0 755 41ed"
    run _log_root_only_dir /var/lib/provision/log/tool
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(sed 's/.* -- //' "${TMP}/sudo.calls" | tr '\n' ' ')" = "/var/lib/provision /var/lib/provision/log /var/lib/provision/log/tool " ]
    # Every one root:root 0755, by an explicit mode rather than a umask.
    [ "$(grep -c -- '^install -d -m 0755 -o root -g root -- ' "${TMP}/sudo.calls")" -eq 3 ]
}

@test "_log_root_only_dir: checks what it has just created, and stops if that is not root's" {
    _fake_fs "/ 0 755 41ed" "/var 0 755 41ed"
    export FAKE_MKDIR_OWNER=104
    run _log_root_only_dir /var/a/b
    [ "$status" -ne 0 ]
    [ "$output" = "/var/a is not owned by root" ]
    # Nothing was created beneath the component that failed.
    [ "$(grep -c '^install -d' "${TMP}/sudo.calls")" -eq 1 ]
}

@test "_log_root_only_dir: refuses a group-writable ancestor before creating anything under it" {
    _fake_fs "/ 0 755 41ed" "/var 0 755 41ed" "/var/log 0 775 41fd"
    run _log_root_only_dir /var/log/tool
    [ "$status" -ne 0 ]
    [ "$output" = "/var/log is writable by group or other (mode 775)" ]
    [ ! -e "${TMP}/sudo.calls" ]
}

@test "_log_root_only_dir: refuses a directory someone else already made, a symlink, and a sticky world-writable parent" {
    _fake_fs "/ 0 755 41ed" "/var 0 755 41ed" "/var/x 0 755 41ed" "/var/x/tool 104 755 41ed"
    run _log_root_only_dir /var/x/tool
    [ "$status" -ne 0 ]
    [ "$output" = "/var/x/tool is not owned by root" ]
    _fake_fs "/ 0 755 41ed" "/var 0 755 41ed" "/var/x 0 777 a1ff"
    run _log_root_only_dir /var/x/tool
    [ "$status" -ne 0 ]
    [[ "$output" == "/var/x is not a directory (link)" ]]
    _fake_fs "/ 0 755 41ed" "/tmp 0 1777 43ff"
    run _log_root_only_dir /tmp/tool
    [ "$status" -ne 0 ]
    [[ "$output" == "/tmp is writable by group or other (mode 1777)" ]]
}

# log_open_transcript's privileged branch against the same pretend filesystem.
# The path is one the test user does not own any ancestor of, so the branch is
# chosen the way it would be for /var/lib/provision/log.
@test "log_open_transcript (privileged, pretend fs): creates the file 0640 for the caller by uid and gid" {
    _fake_fs "/ 0 755 41ed" "/var 0 755 41ed" "/var/lib 0 755 41ed"
    run log_open_transcript /var/lib/provision/log/tool/run-1.log
    [ "$status" -eq 0 ]
    [[ "$output" == *"Transcript: /var/lib/provision/log/tool/run-1.log"* ]]
    grep -qx -- "install -T -m 0640 -o $(id -u) -g $(id -g) -- /dev/null /var/lib/provision/log/tool/run-1.log" "${TMP}/sudo.calls"
}

@test "log_open_transcript (privileged, pretend fs): reuses the caller's own regular file, creating nothing" {
    _fake_fs "/ 0 755 41ed" "/var 0 755 41ed" "/var/t 0 755 41ed" "/var/t/run.log $(id -u) 640 81a0"
    run log_open_transcript /var/t/run.log
    [[ "$output" == *"Transcript: /var/t/run.log"* ]]
    [ ! -e "${TMP}/sudo.calls" ]
}

@test "log_open_transcript (privileged, pretend fs): refuses a file that is someone else's, a link, or a directory" {
    for entry in "0 600 8180" "$(id -u) 777 a1ff" "$(id -u) 755 41ed"; do
        _fake_fs "/ 0 755 41ed" "/var 0 755 41ed" "/var/t 0 755 41ed" "/var/t/run.log ${entry}"
        rm -f "${TMP}/sudo.calls"
        run log_open_transcript /var/t/run.log
        [ "$status" -eq 0 ]
        [[ "$output" == *"something else is already there"* ]]
        [ ! -e "${TMP}/sudo.calls" ]
    done
}

@test "log_open_transcript (privileged): says so when sudo will not run without a prompt, and creates nothing" {
    [ "$EUID" -ne 0 ] || skip "root does not go through sudo"
    # shellcheck disable=SC2317
    sudo() { printf '%s\n' "$*" >> "${TMP}/sudo.calls"; return 1; }
    export -f sudo
    run log_open_transcript /var/lib/provision/log/tool/run-1.log
    [ "$status" -eq 0 ]
    [[ "$output" == *"sudo is not available without a prompt"* ]]
    # Only the probe ran, and with -n.
    [ "$(cat "${TMP}/sudo.calls")" = "-n true" ]
}

@test "log_open_transcript: refuses its own directory under an ancestor others can rearrange" {
    _no_sudo
    mkdir -p "${TMP}/shared"; chmod 0777 "${TMP}/shared"
    run log_open_transcript "${TMP}/shared/a/b/run.log"
    [ "$status" -eq 0 ]
    [[ "$output" == *"${TMP}/shared is writable by group or other and not sticky"* ]]
    # Refused before anything was made under it.
    [ ! -e "${TMP}/shared/a" ]
    # The same ancestor with the sticky bit is /tmp's arrangement, and fine.
    chmod 1777 "${TMP}/shared"
    log_open_transcript "${TMP}/shared/a/b/run.log"
    [ "$_LOG_FILE" = "${TMP}/shared/a/b/run.log" ]
}

@test "log_open_transcript: refuses a symlinked ancestor and a setgid world-writable one in its own chain" {
    _no_sudo
    mkdir -p "${TMP}/real/sub"; ln -s "${TMP}/real" "${TMP}/alias"
    run log_open_transcript "${TMP}/alias/sub/run.log"
    [[ "$output" == *"${TMP}/alias is not a directory (link)"* ]]
    [ ! -e "${TMP}/real/sub/run.log" ]
    mkdir -p "${TMP}/grp/sub"; chmod 2777 "${TMP}/grp"
    run log_open_transcript "${TMP}/grp/sub/run.log"
    [[ "$output" == *"${TMP}/grp is writable by group or other and not sticky (mode 2777)"* ]]
    [ ! -e "${TMP}/grp/sub/run.log" ]
}

@test "log_open_transcript: refuses a FIFO or a directory at the file path, and a path with a control character" {
    _no_sudo
    mkdir -p "${TMP}/state/run.log.d"; mkfifo "${TMP}/state/pipe.log"
    run log_open_transcript "${TMP}/state/pipe.log"
    [[ "$output" == *"something else is already there"* ]]
    run log_open_transcript "${TMP}/state/run.log.d"
    [[ "$output" == *"something else is already there"* ]]
    mkdir -p "${TMP}/a"$'\n'"b"; chmod 0777 "${TMP}/a"$'\n'"b"
    run log_open_transcript "${TMP}/a"$'\n'"b/run.log"
    [[ "$output" == *"must be absolute and plain"* ]]
    [ ! -e "${TMP}/a"$'\n'"b/run.log" ]
}

@test "log_open_transcript: creates its own missing directories one at a time, each 0755 whatever the umask" {
    _no_sudo
    umask 077
    log_open_transcript "${TMP}/s1/s2/s3/run.log"
    [ "$_LOG_FILE" = "${TMP}/s1/s2/s3/run.log" ]
    [ "$(stat -c %a "${TMP}/s1" "${TMP}/s1/s2" "${TMP}/s1/s2/s3" | tr '\n' ' ')" = "755 755 755 " ]
    [ "$(stat -c %a "${TMP}/s1/s2/s3/run.log")" = "640" ]
}

@test "log_transcript_path treats a root given with a trailing slash as the same root" {
    run bash -c '. "$1/log.sh"; LOG_TRANSCRIPT_ROOT=/x/y/; log_transcript_path t' _ "$LIB"
    [[ "$output" =~ ^/x/y/t/run-[0-9TZ]+\.log$ ]]
}

# The real thing: real sudo, the real /var/lib/provision/log and, on Ubuntu,
# the real syslog-writable /var/log. Changes the host (and cleans up), so it
# runs only when asked: LIB_TEST_REAL_ROOT=1 with passwordless sudo.
_real_root() {
    [ "${LIB_TEST_REAL_ROOT:-}" = 1 ] || skip "set LIB_TEST_REAL_ROOT=1 to run against the real filesystem"
    command sudo -n true 2>/dev/null || skip "needs passwordless sudo"
    unset -f sudo
    REAL_TOOL="bats-libtest-$$-${RANDOM}"
    REAL_HAD_PROVISION=0
    [ -d /var/lib/provision ] && REAL_HAD_PROVISION=1
    return 0
}
# Removes what the test made and nothing that was there before: the two
# parents go only if they are empty, and /var/lib/provision only if the test
# created it.
_real_root_cleanup() {
    command sudo rm -rf -- "/var/lib/provision/log/${REAL_TOOL}" "/var/log/${REAL_TOOL}"
    command sudo rmdir -- /var/lib/provision/log 2>/dev/null || true
    if [ "$REAL_HAD_PROVISION" -eq 0 ]; then
        command sudo rmdir -- /var/lib/provision 2>/dev/null || true
    fi
}

@test "log_open_transcript (real root): creates a root-owned directory and a 0640 file owned by the caller" {
    _real_root
    run bash -c 'set -euo pipefail; . "$1/log.sh"; p="$(log_transcript_path "$2")"; log_open_transcript "$p"; log_info "hello"
        printf "%s|%s|%s\n" "$(stat -c "%U:%G %a" -- "${p%/*}")" "$(stat -c "%U %a" -- "$p")" "$(grep -c hello "$p")"' _ "$LIB" "$REAL_TOOL"
    _real_root_cleanup
    [ "$status" -eq 0 ]
    [ "${lines[-1]}" = "root:root 755|$(id -un) 640|1" ]
}

@test "log_open_transcript (real root): refuses /var/log/<tool> where /var/log is writable by a group, creating nothing" {
    _real_root
    if ! _log_others_can_write "$(stat -c %a /var/log)"; then _real_root_cleanup; skip "/var/log is root-only on this host"; fi
    run bash -c 'set -euo pipefail; . "$1/log.sh"; log_open_transcript "/var/log/$2/run-1.log" 2>&1; echo "file=[$_LOG_FILE]"' _ "$LIB" "$REAL_TOOL"
    local made=0; command sudo test -e "/var/log/${REAL_TOOL}" && made=1
    _real_root_cleanup
    [ "$status" -eq 0 ]
    [[ "$output" == *"/var/log is writable by group or other"* ]]
    [[ "$output" == *"file=[]"* ]]
    [ "$made" -eq 0 ]
}

@test "log_open_transcript (real root): will not hand over a file that is already there and not the caller's" {
    _real_root
    # shellcheck disable=SC2033  # the real binary, not the stub function of that name above
    command sudo install -d -m 0755 -o root -g root "/var/lib/provision/log" "/var/lib/provision/log/${REAL_TOOL}"
    # shellcheck disable=SC2033  # the real binary, not the stub function of that name above
    command sudo install -m 0600 -o root -g root /dev/null "/var/lib/provision/log/${REAL_TOOL}/run-1.log"
    run bash -c 'set -euo pipefail; . "$1/log.sh"; log_open_transcript "/var/lib/provision/log/$2/run-1.log" 2>&1; echo "file=[$_LOG_FILE]"' _ "$LIB" "$REAL_TOOL"
    local owner
    # shellcheck disable=SC2033  # the real binary, not the stub function of that name above
    owner="$(command sudo stat -c '%U %a' "/var/lib/provision/log/${REAL_TOOL}/run-1.log")"
    _real_root_cleanup
    [[ "$output" == *"something else is already there"* ]]
    [[ "$output" == *"file=[]"* ]]
    [ "$owner" = "root 600" ]
}

# ── teardown.sh ───────────────────────────────────────────────────────────────
# install -o root -g root cannot run unprivileged; the stubbed sudo runs this
# function instead, which drops the owner and keeps the rest.
_teardown_env() {
    # shellcheck disable=SC2317
    install() {
        local -a a=()
        while (( $# )); do
            case "$1" in -o|-g) shift 2 ;; *) a+=("$1"); shift ;; esac
        done
        command install "${a[@]}"
    }
    # shellcheck source=/dev/null
    . "${LIB}/teardown.sh"
    journal_init "test" "v1"
    SRC="${TMP}/etc/vpn"
    ROOT="${TMP}/opt/backups"
    mkdir -p "${SRC}/work/sub"
    echo key > "${SRC}/server.key"; chmod 0600 "${SRC}/server.key"
    echo conf > "${SRC}/server.conf"
    echo deep > "${SRC}/work/sub/file"
    ln -s server.conf "${SRC}/link"
}

@test "snapshot: copies, then removes, and journals each with where the copy is" {
    _teardown_env
    snapshot_create "$ROOT" home
    snapshot_add "${SRC}/work" work_dir
    snapshot_add "${SRC}/server.key"
    snapshot_add "${SRC}/server.conf"
    snapshot_add "${SRC}/link"
    [ "$(stat -c %a "$ROOT")" = 700 ]
    [ "$(stat -c %a "$SNAPSHOT_DIR")" = 700 ]
    [[ "$SNAPSHOT_DIR" =~ ^${ROOT}/home-[0-9]{8}-[0-9]{6}$ ]]
    # Nothing is removed by the copy phase.
    [ -f "${SRC}/server.key" ] && [ -d "${SRC}/work" ]

    snapshot_remove_all "removed by --force-rebuild"
    [ ! -e "${SRC}/work" ]
    [ ! -e "${SRC}/server.key" ]
    [ ! -e "${SRC}/server.conf" ]
    [ ! -L "${SRC}/link" ]
    [ "$(cat "${SNAPSHOT_DIR}/work_dir/sub/file")" = deep ]
    [ "$(stat -c %a "${SNAPSHOT_DIR}/server.key")" = 600 ]
    [ -L "${SNAPSHOT_DIR}/link" ]
    [ "${#SNAPSHOT_REMOVED_SRC[@]}" -eq 4 ]
    [ "$(grep -c '"action":"backup"' "$JOURNAL_FILE")" -eq 4 ]
    [ "$(grep -c '"action":"delete"' "$JOURNAL_FILE")" -eq 4 ]
    grep -F '"action":"delete"' "$JOURNAL_FILE" | grep -F "\"target\":\"${SRC}/work\"" \
        | grep -F '"detail":"removed by --force-rebuild"' | grep -qF "\"backup\":\"${SNAPSHOT_DIR}/work_dir\""
}

@test "snapshot: a path that is not there is neither copied nor removed, and is not an error" {
    _teardown_env
    snapshot_create "$ROOT" home
    snapshot_add "${SRC}/absent"
    snapshot_add "${SRC}/server.conf"
    snapshot_remove_all
    [ ! -e "${SNAPSHOT_DIR}/absent" ]
    [ ! -e "${SRC}/server.conf" ]
    [ "${#SNAPSHOT_REMOVED_SRC[@]}" -eq 1 ]
}

@test "snapshot: a path that appeared after the copy stops the removal there, with a recovery list" {
    _teardown_env
    run bash -c 'set -euo pipefail
        '"$(declare -f sudo install)"'
        . "$1/log.sh"; . "$1/journal.sh"; . "$1/teardown.sh"; journal_init t v1
        snapshot_create "$2" home
        snapshot_add "$3/server.conf"
        snapshot_add "$3/late"
        snapshot_add "$3/server.key"
        echo new > "$3/late"
        snapshot_remove_all 2>&1
        echo reached' _ "$LIB" "$ROOT" "$SRC"
    [ "$status" -eq 1 ]
    [[ "$output" != *reached* ]]
    [[ "$output" == *"Not removing ${SRC}/late: its copy"*"is not in the snapshot"* ]]
    [[ "$output" == *"sudo cp -a -T -- '${ROOT}/home-"*"/server.conf' '${SRC}/server.conf'"* ]]
    [ ! -e "${SRC}/server.conf" ]
    [ -f "${SRC}/late" ]
    # What follows the failure in the list is left alone.
    [ -f "${SRC}/server.key" ]
}

@test "snapshot: SNAPSHOT_ON_FAIL gets the failed path and its copy, and sees what is already gone" {
    _teardown_env
    run bash -c 'set -euo pipefail
        '"$(declare -f sudo install)"'
        . "$1/log.sh"; . "$1/journal.sh"; . "$1/teardown.sh"; journal_init t v1
        rm() { if [[ "${*: -1}" == */work ]]; then return 1; fi; command rm "$@"; }
        on_fail() { echo "handler: $1"; echo "partial=[$2] copy=[$3]"; echo "gone=${SNAPSHOT_REMOVED_SRC[*]}"; }
        SNAPSHOT_ON_FAIL=on_fail
        snapshot_create "$2" home
        snapshot_add "$3/server.conf"
        snapshot_add "$3/work" work_dir
        snapshot_add "$3/server.key"
        snapshot_remove_all 2>&1
        echo reached' _ "$LIB" "$ROOT" "$SRC"
    # The handler returned instead of exiting: the run still ends, status 1.
    [ "$status" -eq 1 ]
    [[ "$output" != *reached* ]]
    [[ "$output" == *"handler: Failed to remove ${SRC}/work"* ]]
    [[ "$output" == *"partial=[${SRC}/work] copy=[${ROOT}/home-"*"/work_dir]"* ]]
    [[ "$output" == *"gone=${SRC}/server.conf"* ]]
    [ -f "${SRC}/server.key" ]
    [ "$(grep -c '"action":"delete"' "$JOURNAL_FILE")" -eq 1 ]
}

@test "snapshot: a handler can give the generic report and add to it" {
    _teardown_env
    run bash -c 'set -euo pipefail
        '"$(declare -f sudo install)"'
        . "$1/log.sh"; . "$1/journal.sh"; . "$1/teardown.sh"; journal_init t v1
        rm() { if [[ "${*: -1}" == */server.key ]]; then return 1; fi; command rm "$@"; }
        on_fail() { snapshot_failure_report "$@"; log_error "Then: sudo systemctl enable --now vpn"; }
        SNAPSHOT_ON_FAIL=on_fail
        snapshot_create "$2" home
        snapshot_add "$3/server.conf"
        snapshot_add "$3/server.key"
        snapshot_remove_all 2>&1' _ "$LIB" "$ROOT" "$SRC"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Failed to remove ${SRC}/server.key"* ]]
    [[ "$output" == *"sudo cp -a -T -- '${ROOT}/home-"*"/server.conf' '${SRC}/server.conf'"* ]]
    [[ "$output" == *"sudo rm -rf -- '${SRC}/server.key'"* ]]
    [[ "${lines[-1]}" == *"Then: sudo systemctl enable --now vpn" ]]
}

@test "snapshot: a failed copy is fatal, carries the caller's note, and removes nothing" {
    _teardown_env
    run bash -c 'set -euo pipefail
        '"$(declare -f sudo install)"'
        . "$1/log.sh"; . "$1/journal.sh"; . "$1/teardown.sh"; journal_init t v1
        cp() { return 1; }
        SNAPSHOT_FAIL_NOTE="no files have been removed and the service was not touched"
        snapshot_create "$2" home
        snapshot_add "$3/server.conf" 2>&1
        echo reached' _ "$LIB" "$ROOT" "$SRC"
    [ "$status" -eq 1 ]
    [[ "$output" != *reached* ]]
    [[ "$output" == *"Could not back up ${SRC}/server.conf to "*"; no files have been removed and the service was not touched"* ]]
    [ -f "${SRC}/server.conf" ]
}

@test "snapshot: two paths that would share a name in the snapshot are refused" {
    _teardown_env
    mkdir -p "${SRC}/other"; echo x > "${SRC}/other/server.conf"
    snapshot_create "$ROOT" home
    snapshot_add "${SRC}/server.conf"
    run snapshot_add "${SRC}/other/server.conf"
    [ "$status" -eq 1 ]
    [[ "$output" == *"is already in the snapshot"* ]]
    [ "$(cat "${SNAPSHOT_DIR}/server.conf")" = conf ]
}

@test "snapshot: a symlinked root is refused; --keep-root leaves an existing root as it is" {
    _teardown_env
    mkdir -p "${TMP}/elsewhere"
    ln -s "${TMP}/elsewhere" "${TMP}/linkroot"
    run snapshot_create "${TMP}/linkroot" home
    [ "$status" -eq 1 ]
    [[ "$output" == *"is a symlink; refusing"* ]]
    [ -z "$(ls -A "${TMP}/elsewhere")" ]

    mkdir -p "$ROOT"; chmod 0750 "$ROOT"
    snapshot_create --keep-root "$ROOT" home
    [ "$(stat -c %a "$ROOT")" = 750 ]
    [ "$(stat -c %a "$SNAPSHOT_DIR")" = 700 ]
    # Without it the root is reset to 0700.
    date() { echo 20990101-000000; }
    snapshot_create "$ROOT" home
    [ "$(stat -c %a "$ROOT")" = 700 ]
}

@test "snapshot: a second snapshot in the same second fails instead of sharing the directory" {
    _teardown_env
    date() { echo 20260101-120000; }
    snapshot_create "$ROOT" home
    run snapshot_create "$ROOT" home
    [ "$status" -eq 1 ]
    [[ "$output" == *"Could not create ${ROOT}/home-20260101-120000"* ]]
}

@test "snapshot_register: refuses /, //, a relative path, an empty one and . or .. components" {
    _teardown_env
    local p
    for p in / "" relative/path // /// /.. /etc/../ /etc/./x /.; do
        run snapshot_register "$p" /x/copy
        [ "$status" -eq 1 ]
        [[ "$output" == *"refusing to register"* ]]
    done
    run snapshot_register /etc/x relative
    [ "$status" -eq 1 ]
}

@test "snapshot_register: a path the caller copied itself is removed like the rest" {
    _teardown_env
    snapshot_create "$ROOT" home
    mkdir "${SNAPSHOT_DIR}/jail"
    cp -a "${SRC}/work/sub" "${SNAPSHOT_DIR}/jail/"
    snapshot_register "${SRC}/work" "${SNAPSHOT_DIR}/jail"
    snapshot_remove_all
    [ ! -e "${SRC}/work" ]
    [ "${SNAPSHOT_REMOVED_COPY[0]}" = "${SNAPSHOT_DIR}/jail" ]
}

# systemctl stub: state comes from ${TMP}/unit.state, calls go to systemctl.calls.
_systemctl_stub() {
    # shellcheck disable=SC2317
    systemctl() {
        local state; state="$(cat "${TMP}/unit.state" 2>/dev/null || echo inactive)"
        case "$1" in
            is-active) [[ "$state" == active ]] ;;
            is-failed) [[ "$state" == failed ]] ;;
            stop)
                printf '%s\n' "$*" >> "${TMP}/systemctl.calls"
                [[ ! -e "${TMP}/stop.fails" ]] || return 1
                [[ "$state" == failed ]] || echo inactive > "${TMP}/unit.state" ;;
            reset-failed)
                printf '%s\n' "$*" >> "${TMP}/systemctl.calls"
                echo inactive > "${TMP}/unit.state" ;;
            *) printf '%s\n' "$*" >> "${TMP}/systemctl.calls" ;;
        esac
    }
}

@test "unit_stop_disable: an inactive unit is left alone" {
    _teardown_env; _systemctl_stub
    unit_stop_disable "vpn@x.service" "--force-rebuild"
    [ "$UNIT_STOPPED" -eq 0 ]
    [ ! -e "${TMP}/systemctl.calls" ]
    ! grep -q '"action":"service"' "$JOURNAL_FILE"
}

@test "unit_stop_disable: an active unit is stopped and disabled, both journalled" {
    _teardown_env; _systemctl_stub
    echo active > "${TMP}/unit.state"
    unit_stop_disable "vpn@x.service" "--force-rebuild"
    [ "$UNIT_STOPPED" -eq 1 ]
    [ "$(cat "${TMP}/systemctl.calls")" = "stop vpn@x.service
disable vpn@x.service" ]
    grep -qF '"detail":"stopped for --force-rebuild"' "$JOURNAL_FILE"
    grep -qF '"detail":"disabled for --force-rebuild"' "$JOURNAL_FILE"
}

@test "unit_stop_disable: a failed unit is stopped, reset and disabled" {
    _teardown_env; _systemctl_stub
    echo failed > "${TMP}/unit.state"
    unit_stop_disable "vpn@x.service" "--force-rebuild"
    [ "$UNIT_STOPPED" -eq 1 ]
    [ "$(cat "${TMP}/systemctl.calls")" = "stop vpn@x.service
reset-failed vpn@x.service
disable vpn@x.service" ]
    grep -qF '"detail":"failed state reset for --force-rebuild"' "$JOURNAL_FILE"
}

@test "unit_stop_disable: a failed stop returns 1 with nothing journalled or disabled" {
    _teardown_env; _systemctl_stub
    echo active > "${TMP}/unit.state"; : > "${TMP}/stop.fails"
    run unit_stop_disable "vpn@x.service" "--force-rebuild"
    [ "$status" -eq 1 ]
    [ "$(cat "${TMP}/systemctl.calls")" = "stop vpn@x.service" ]
    ! grep -q '"action":"service"' "$JOURNAL_FILE"
}

@test "snapshot (real root): root and snapshot are root 0700, and a root 0600 file keeps owner and mode" {
    _real_root
    local base="/var/tmp/${REAL_TOOL}"
    # shellcheck disable=SC2033  # the real binary, not the stub function of that name above
    command sudo install -d -m 0700 -o root -g root "$base" "${base}/etc"
    # shellcheck disable=SC2033  # the real binary, not the stub function of that name above
    command sudo install -m 0600 -o root -g root /dev/null "${base}/etc/server.key"
    run bash -c 'set -euo pipefail; . "$1/log.sh"; . "$1/journal.sh"; . "$1/teardown.sh"
        JOURNAL_DIR="$2/journal"; journal_init t v1 >/dev/null 2>&1
        snapshot_create "$2/backups" vpn 2>/dev/null
        snapshot_add "$2/etc/server.key" 2>/dev/null
        snapshot_remove_all 2>/dev/null
        printf "%s|%s|%s|" "$(sudo stat -c "%U:%G %a" "$2/backups")" "$(sudo stat -c "%U:%G %a" "$SNAPSHOT_DIR")" \
            "$(sudo stat -c "%U:%G %a" "$SNAPSHOT_DIR/server.key")"
        sudo test -e "$2/etc/server.key" && echo present || echo gone' _ "$LIB" "$base"
    command sudo rm -rf -- "$base"
    _real_root_cleanup
    [ "$status" -eq 0 ]
    [ "${lines[-1]}" = "root:root 700|root:root 700|root:root 600|gone" ]
}

# ── mac.sh ────────────────────────────────────────────────────────────────────
# A fake sysfs and an `ip` that writes the address into it, unless told to
# misbehave through ${TMP}/ip.mode.
_mac_env() {
    export _MAC_SYSFS="${TMP}/sys/class/net"
    mkdir -p "${_MAC_SYSFS}/wlan9"
    echo "AA:bb:cc:00:11:22" > "${_MAC_SYSFS}/wlan9/address"
    # shellcheck disable=SC2317
    ip() {
        printf '%s\n' "$*" >> "${TMP}/ip.calls"
        local mode; mode="$(cat "${TMP}/ip.mode" 2>/dev/null || true)"
        case "$*" in
            *" down")    [[ "$mode" != nodown ]] ;;
            *" address "*)
                [[ "$mode" != reject ]] || return 1
                [[ "$mode" == ignore ]] || echo "${*: -1}" > "${_MAC_SYSFS}/wlan9/address" ;;
            # `ip -n <ns> -br link show dev <if>`: the namespace form's read-back,
            # answered from the same fake sysfs in iproute2's brief layout.
            "-n "*" -br link show dev "*)
                [[ "$mode" != noshow ]] || return 1
                printf '%-16s DOWN           %s <BROADCAST,MULTICAST>\n' "${*: -1}" "$(cat "${_MAC_SYSFS}/wlan9/address")" ;;
        esac
    }
    # shellcheck source=/dev/null
    . "${LIB}/mac.sh"
}

@test "mac_get: prints the address in lower case, and fails for an interface that is not there" {
    _mac_env
    [ "$(mac_get wlan9)" = "aa:bb:cc:00:11:22" ]
    run mac_get nosuch0
    [ "$status" -eq 1 ]
    [ -z "$output" ]
    run mac_get ../wlan9
    [ "$status" -eq 1 ]
}

@test "mac_set: takes the link down, sets the address, reads it back, and leaves the link down" {
    _mac_env
    mac_set wlan9 02:AA:bb:cc:dd:ee
    [ "$(mac_get wlan9)" = "02:aa:bb:cc:dd:ee" ]
    [ "$(cat "${TMP}/ip.calls")" = "link set dev wlan9 down
link set dev wlan9 address 02:AA:bb:cc:dd:ee" ]
}

@test "mac_set: each way of failing has its own status" {
    _mac_env
    run mac_set wlan9 "02:aa:bb:cc:dd"
    [ "$status" -eq 1 ]
    [ ! -e "${TMP}/ip.calls" ]
    run mac_set wlan9 "02:aa:bb:cc:dd:ee; reboot"
    [ "$status" -eq 1 ]
    echo nodown > "${TMP}/ip.mode"; run mac_set wlan9 02:aa:bb:cc:dd:ee
    [ "$status" -eq 2 ]
    echo reject > "${TMP}/ip.mode"; run mac_set wlan9 02:aa:bb:cc:dd:ee
    [ "$status" -eq 3 ]
    # Accepted by the kernel, but the interface still reports the old address.
    echo ignore > "${TMP}/ip.mode"; run mac_set wlan9 02:aa:bb:cc:dd:ee
    [ "$status" -eq 4 ]
    [ -z "$output" ]
}

@test "mac_set_ns: runs every step through ip -n <netns> and reads back with ip -br, not sysfs" {
    _mac_env
    # Log what sudo is asked to run, then run it (the ip stub above). The
    # seam is pinned to a non-root EUID so this holds when bats runs as root.
    _MAC_EUID=1000
    sudo() { printf '%s\n' "$*" >> "${TMP}/sudo.log"; "$@"; }
    mac_set_ns lab-1 wlan9 02:AA:bb:cc:dd:ee
    [ "$(cat "${TMP}/ip.calls")" = "-n lab-1 link set dev wlan9 down
-n lab-1 link set dev wlan9 address 02:AA:bb:cc:dd:ee
-n lab-1 -br link show dev wlan9" ]
    # Every call went through sudo (the stub logs what it was asked to run).
    [ "$(grep -c '^ip -n lab-1 ' "${TMP}/sudo.log")" -eq 3 ]
}

@test "mac_set_ns: each way of failing has its own status, and a bad namespace name runs nothing" {
    _mac_env
    run mac_set_ns lab-1 wlan9 "02:aa:bb:cc:dd"
    [ "$status" -eq 1 ]
    run mac_set_ns "lab 1" wlan9 02:aa:bb:cc:dd:ee
    [ "$status" -eq 5 ]
    run mac_set_ns "../lab" wlan9 02:aa:bb:cc:dd:ee
    [ "$status" -eq 5 ]
    run mac_set_ns "." wlan9 02:aa:bb:cc:dd:ee
    [ "$status" -eq 5 ]
    run mac_set_ns ".." wlan9 02:aa:bb:cc:dd:ee
    [ "$status" -eq 5 ]
    run mac_set_ns "-n" wlan9 02:aa:bb:cc:dd:ee
    [ "$status" -eq 5 ]
    [ ! -e "${TMP}/ip.calls" ]
    echo nodown > "${TMP}/ip.mode"; run mac_set_ns lab-1 wlan9 02:aa:bb:cc:dd:ee
    [ "$status" -eq 2 ]
    echo reject > "${TMP}/ip.mode"; run mac_set_ns lab-1 wlan9 02:aa:bb:cc:dd:ee
    [ "$status" -eq 3 ]
    echo ignore > "${TMP}/ip.mode"; run mac_set_ns lab-1 wlan9 02:aa:bb:cc:dd:ee
    [ "$status" -eq 4 ]
    echo noshow > "${TMP}/ip.mode"; run mac_set_ns lab-1 wlan9 02:aa:bb:cc:dd:ee
    [ "$status" -eq 4 ]
    [ -z "$output" ]
}

@test "mac_set and mac_set_ns: run ip directly when already root, through sudo otherwise" {
    _mac_env
    # The seam defaults to the real EUID. From here on any sudo call is loud
    # and fatal, so the root path must never reach it.
    [ "$_MAC_EUID" = "$EUID" ]
    sudo() { printf 'SUDO-CALLED\n' >&2; return 99; }
    _MAC_EUID=0
    run mac_set wlan9 02:aa:bb:cc:dd:ee
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    run mac_set_ns lab-1 wlan9 02:aa:bb:cc:dd:ef
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(grep -c . "${TMP}/ip.calls")" -eq 5 ]
    # Any other EUID: the first ip call goes through sudo, and its failure is
    # reported as the link not coming down.
    _MAC_EUID=1000
    run mac_set wlan9 02:aa:bb:cc:dd:ee
    [ "$status" -eq 2 ]
    [ "$output" = SUDO-CALLED ]
    run mac_set_ns lab-1 wlan9 02:aa:bb:cc:dd:ee
    [ "$status" -eq 2 ]
    [ "$output" = SUDO-CALLED ]
    [ "$(grep -c . "${TMP}/ip.calls")" -eq 5 ]
}

@test "mac_valid: six colon-separated hex pairs in either case, nothing else" {
    . "${LIB}/mac.sh"
    mac_valid 02:aa:bb:cc:dd:ee
    mac_valid 02:AA:BB:CC:DD:EE
    mac_valid 00:00:00:00:00:00
    local bad
    for bad in "" "02:aa:bb:cc:dd" "02:aa:bb:cc:dd:ee:ff" "02-aa-bb-cc-dd-ee" "02aabbccddee" "0g:aa:bb:cc:dd:ee" "02:aa:bb:cc:dd:ee " " 02:aa:bb:cc:dd:ee" "02:aa:bb:cc:dd:ee; reboot" $'02:aa:bb:cc:dd:ee\n'; do
        run mac_valid "$bad"
        [ "$status" -eq 1 ] || { echo "accepted: '${bad}'" >&2; return 1; }
        [ -z "$output" ]
    done
}

@test "mac_is_unicast: a valid address with the group bit clear; group addresses and malformed ones are 1" {
    . "${LIB}/mac.sh"
    mac_is_unicast 02:aa:bb:cc:dd:ee
    mac_is_unicast 00:11:22:33:44:55
    mac_is_unicast fe:ff:ff:ff:ff:ff
    mac_is_unicast 00:00:00:00:00:00
    local bad
    for bad in 01:00:5e:00:00:01 ff:ff:ff:ff:ff:ff 33:33:00:00:00:01 03:aa:bb:cc:dd:ee "02:aa:bb:cc:dd" ""; do
        run mac_is_unicast "$bad"
        [ "$status" -eq 1 ] || { echo "accepted: '${bad}'" >&2; return 1; }
    done
}

@test "mac_random: local (default) sets the U/L bit and clears I/G; global clears both; 200 draws differ" {
    . "${LIB}/mac.sh"
    local i m first n=0
    declare -A seen=()
    for i in $(seq 200); do
        m="$(mac_random)"
        mac_valid "$m" || { echo "not a MAC: ${m}" >&2; return 1; }
        [[ "$m" == "${m,,}" ]]
        first=$(( 16#${m:0:2} ))
        (( first & 0x02 )) || { echo "not local: ${m}" >&2; return 1; }
        (( (first & 0x01) == 0 )) || { echo "group: ${m}" >&2; return 1; }
        seen["$m"]=1
    done
    [ "${#seen[@]}" -gt 190 ]
    for i in $(seq 100); do
        m="$(mac_random global)"
        first=$(( 16#${m:0:2} ))
        (( (first & 0x03) == 0 )) || { echo "not global unicast: ${m}" >&2; return 1; }
        n=$(( n + 1 ))
    done
    [ "$n" -eq 100 ]
    [ "$(mac_random local | wc -l)" -eq 1 ]
}

@test "mac_random <oui>: keeps the prefix in any separator style, randomises the rest, clears a set group bit, refuses a bad prefix" {
    . "${LIB}/mac.sh"
    local m how
    for how in 00:11:22 00-11-22 0011.22 001122 "00 11 22" 00:11:2A; do
        m="$(mac_random "$how")"
        [[ "$m" == 00:11:2[2a]:??:??:?? ]] || { echo "prefix lost for '${how}': ${m}" >&2; return 1; }
        mac_is_unicast "$m"
    done
    [ "$(mac_random 00:11:22)" != "$(mac_random 00:11:22)" ]
    # A prefix with the group bit set is made unicast; the rest of its bits stay.
    m="$(mac_random 01:00:5e)"
    [[ "$m" == 00:00:5e:* ]]
    m="$(mac_random ff:ff:ff)"
    [[ "$m" == fe:ff:ff:* ]]
    local bad
    for bad in 00:11 00:11:22:33 "00:11:2g" "" "local global" "02:aa:bb:cc:dd:ee"; do
        run mac_random "$bad"
        [ "$status" -eq 1 ] || { echo "accepted prefix: '${bad}'" >&2; return 1; }
        [ -z "$output" ]
    done
}

@test "mac_set and mac_set_ns: refuse a group (multicast) address with status 1 before touching the link" {
    _mac_env
    run mac_set wlan9 01:00:5e:00:00:01
    [ "$status" -eq 1 ]
    [ ! -e "${TMP}/ip.calls" ]
    run mac_set_ns ns1 wlan9 ff:ff:ff:ff:ff:ff
    [ "$status" -eq 1 ]
    [ ! -e "${TMP}/ip.calls" ]
    # The unicast neighbour of each is still set.
    mac_set wlan9 00:00:5e:00:00:01
    [ "$(mac_get wlan9)" = "00:00:5e:00:00:01" ]
}

# ── log.sh: the umask pin ─────────────────────────────────────────────────────
# A fresh bash, so the module's source guard does not skip the pin. The 077
# shell stands for an interactive shell the fleet may move to; a consumer
# must still create 0644 files from it.
@test "log.sh pins umask 022 for every consumer, whatever the caller's shell had" {
    run bash --noprofile --norc -c 'umask 077; . "$1/log.sh"; umask; : > "$2/made-under-the-pin"' bash "$LIB" "$TMP"
    [ "$status" -eq 0 ]
    [ "$output" = 0022 ]
    [ "$(stat -c '%a' "${TMP}/made-under-the-pin")" = 644 ]
}

# ── gpsd.sh ──────────────────────────────────────────────────────────────────
# The defaults file is a fixture under $TMP; dpkg, systemctl and pgrep are
# functions in the child shell.

_gpsd_defaults() { printf '%s\n' "$@" > "${TMP}/gpsd.defaults"; }
_gpsd() { bash --noprofile --norc -c ". '$LIB/gpsd.sh'; GPSD_DEFAULTS='${TMP}/gpsd.defaults'; $1"; }

@test "gpsd_default_get: last assignment wins, quotes and a trailing comment stripped, nothing expanded; absent key or file is 1" {
    _gpsd_defaults '# comment' 'START_DAEMON="true"' "DEVICES='/dev/ttyUSB0 /dev/pps0'" 'DEVICES="/dev/ttyACM0" # the real one' \
                   'GPSD_OPTIONS=-n   # bare' 'export USBAUTO="true"' 'WEIRD="a $HOME b"'
    run _gpsd 'gpsd_default_get DEVICES; gpsd_default_get GPSD_OPTIONS; gpsd_default_get USBAUTO; gpsd_default_get WEIRD; gpsd_default_get START_DAEMON'
    [ "$status" -eq 0 ]
    [ "$output" = $'/dev/ttyACM0\n-n\ntrue\na $HOME b\ntrue' ]
    run _gpsd 'gpsd_default_get NOPE'
    [ "$status" -eq 1 ]; [ -z "$output" ]
    run _gpsd 'gpsd_default_get'
    [ "$status" -eq 1 ]
    run bash --noprofile --norc -c ". '$LIB/gpsd.sh'; GPSD_DEFAULTS='${TMP}/absent'; gpsd_default_get DEVICES"
    [ "$status" -eq 1 ]; [ -z "$output" ]
}

@test "gpsd_device and gpsd_device_name: the first device and its basename; empty or missing DEVICES is 1" {
    _gpsd_defaults 'DEVICES="/dev/serial/by-id/usb-Prolific_PL2303-if00-port0 /dev/pps0"'
    run _gpsd 'gpsd_device; gpsd_device_name'
    [ "$status" -eq 0 ]
    [ "$output" = $'/dev/serial/by-id/usb-Prolific_PL2303-if00-port0\nusb-Prolific_PL2303-if00-port0' ]
    _gpsd_defaults 'DEVICES=""'
    run _gpsd 'gpsd_device'
    [ "$status" -eq 1 ]; [ -z "$output" ]
    _gpsd_defaults 'GPSD_OPTIONS="-n"'
    run _gpsd 'gpsd_device_name'
    [ "$status" -eq 1 ]
}

@test "gpsd_option_present: either spelling, inside a bundle, never an option's argument; absent GPSD_OPTIONS is 1" {
    _gpsd_defaults 'GPSD_OPTIONS="-nG -s 4800 --framing 8N1 --passive -D 2"'
    local yes no o
    for o in -n --nowait -G --listenany -s --speed -f --framing -p --passive -D --debug; do
        run _gpsd "gpsd_option_present $o"
        [ "$status" -eq 0 ] || { echo "expected present: $o"; false; }
    done
    for o in -b --readonly -r --badtime -N -4 --nope; do
        run _gpsd "gpsd_option_present $o"
        [ "$status" -eq 1 ] || { echo "expected absent: $o"; false; }
    done
    # The argument words 4800, 8N1 and 2 are not options even when they look
    # like one would: -s -b would mean speed "-b", not readonly.
    _gpsd_defaults 'GPSD_OPTIONS="-s -b -n"'
    run _gpsd 'gpsd_option_present -b'
    [ "$status" -eq 1 ]
    run _gpsd 'gpsd_option_present -n'
    [ "$status" -eq 0 ]
    _gpsd_defaults 'DEVICES="/dev/ttyUSB0"'
    run _gpsd 'gpsd_option_present -n'
    [ "$status" -eq 1 ]
    run _gpsd 'gpsd_option_present'
    [ "$status" -eq 1 ]
}

@test "gpsd_installed and gpsd_active: dpkg ii; the socket, the service or a process counts as active" {
    run _gpsd 'dpkg() { echo "ii  gpsd  3.27.5"; }; gpsd_installed && echo in; dpkg() { echo "rc  gpsd"; }; gpsd_installed || echo out'
    [ "$output" = $'in\nout' ]
    run _gpsd 'systemctl() { [[ "$3" == gpsd.socket ]]; }; pgrep() { return 1; }; gpsd_active && echo a1;
               systemctl() { [[ "$3" == gpsd.service ]]; }; gpsd_active && echo a2;
               systemctl() { return 3; }; pgrep() { return 0; }; gpsd_active && echo a3;
               pgrep() { return 1; }; gpsd_active || echo down'
    [ "$output" = $'a1\na2\na3\ndown' ]
}
