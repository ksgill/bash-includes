#!/usr/bin/env bats
# bin/manifest: the TOML manifest converter and checker. Each test builds a
# throwaway git repository with a spec file, a bats file and a manifest, so
# the commit and test lookups run against the real thing.

setup() {
    TMP="$(mktemp -d)"
    MF="${BATS_TEST_DIRNAME}/../bin/manifest"
    cd "$TMP" || return 1
    git init -q .
    git -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -q --allow-empty -m one
    SHA="$(git rev-parse --short HEAD)"
    mkdir -p tests docs/specs
    # printf, not a heredoc: bats rewrites every line that starts with @test,
    # inside a heredoc too, so a fixture written that way holds functions.
    local t
    for t in "--help prints usage on stdout and exits 0" "a change is journalled" \
             "the service is restarted after a change" "an orphan nobody names"; do
        printf '@test "%s" {\n    true\n}\n' "$t" >> tests/t.bats
    done
    echo '# spec' > docs/specs/example.md
    "$MF" schema | sed "s/0123abc/${SHA}/" > manifest.toml
}

teardown() {
    cd / && rm -rf "$TMP"
}

@test "schema: the template is valid TOML that passes its own check once the commit is real" {
    run "$MF" check manifest.toml
    [ "$status" -eq 0 ]
    [[ "${lines[0]}" == "manifest.toml: ok (9 entries, 3 tests referenced, 1 tests not referenced)" ]]
    [[ "$output" == *"unreferenced test: an orphan nobody names"* ]]
}

@test "json: the TOML as JSON, readable by jq" {
    run bash -c "'$MF' json manifest.toml | jq -r '.schema, .repo.command, .flags[0].name, (.writes|length)'"
    [ "$status" -eq 0 ]
    [ "$output" = $'1\nexample\n--help\n1' ]
}

@test "check: a missing test, a missing commit, a bad date and a repeated id are each named, and the check fails" {
    cat >> manifest.toml <<EOF2
[[flags]]
name = "--bogus"
help = "x"
since = "${SHA}"
test = "no such test"

[[writes]]
path = "/etc/x"
mode = "0644"
owner = "root"
backup = "no"
since = "deadbeef"
test = "a change is journalled"

[[decisions]]
id = "D-001"
date = "2026/01/01"
by = "ksgill"
text = "dup"
EOF2
    run "$MF" check manifest.toml
    [ "$status" -eq 1 ]
    [[ "$output" == *"[[flags]] --bogus: test 'no such test' not found under tests/"* ]]
    [[ "$output" == *"[[writes]] /etc/x: since = 'deadbeef' is not a commit in this repository"* ]]
    [[ "$output" == *"[[decisions]] D-001: date is not YYYY-MM-DD: '2026/01/01'"* ]]
    [[ "$output" == *"[[decisions]] D-001: id repeats [[decisions]] D-001"* ]]
    [[ "$output" == *"manifest.toml: 4 problem(s)"* ]]
}

@test "check: --no-git skips the commit lookup and nothing else" {
    sed -i "s/since = \"${SHA}\"/since = \"deadbeef\"/" manifest.toml
    run "$MF" check manifest.toml
    [ "$status" -eq 1 ]
    [[ "$output" == *"is not a commit in this repository"* ]]
    run "$MF" check --no-git manifest.toml
    [ "$status" -eq 0 ]
}

@test "check: an unknown table, an unknown key, a missing since, a missing spec file and a wrong schema are refused" {
    sed -i 's/^schema = 1$/schema = 2/; s#docs/specs/example.md#docs/specs/missing.md#' manifest.toml
    cat >> manifest.toml <<'EOF2'
[[flagz]]
name = "typo"

[[units]]
name = "x.service"
action = "mask"
colour = "blue"
test = "a change is journalled"
EOF2
    run "$MF" check manifest.toml
    [ "$status" -eq 1 ]
    [[ "$output" == *"schema = 2; this checker knows schema = 1"* ]]
    [[ "$output" == *"unknown table or key [flagz]"* ]]
    [[ "$output" == *"[repo].spec names docs/specs/missing.md, which does not exist"* ]]
    [[ "$output" == *"[[units]] x.service: unknown key colour"* ]]
    [[ "$output" == *"[[units]] x.service: since (introducing commit) is missing"* ]]
}

@test "check: a file that is not TOML is reported, not a traceback" {
    echo 'this = [is not' > manifest.toml
    run "$MF" check manifest.toml
    [ "$status" -eq 1 ]
    [[ "${lines[0]}" == "manifest.toml: does not parse: "* ]]
    [[ "$output" != *Traceback* ]]
}

@test "pytest names count as tests too" {
    printf 'def test_alpha():\n    pass\nasync def test_beta():\n    pass\n' > tests/test_x.py
    sed -i 's/^test = "a change is journalled"$/test = "test_alpha"/' manifest.toml
    run "$MF" check manifest.toml
    [ "$status" -eq 0 ]
    [[ "$output" == *"unreferenced test: test_beta"* ]]
    [[ "$output" == *"unreferenced test: a change is journalled"* ]]
}

@test "usage: no command and --help print the usage; an unknown command or a missing path exits 2" {
    run "$MF"
    [ "$status" -eq 1 ]
    [[ "$output" == "manifest — read, convert and check"* ]]
    run "$MF" --help
    [ "$status" -eq 0 ]
    run "$MF" frobnicate
    [ "$status" -eq 2 ]
    [[ "$output" == *"unknown command: frobnicate"* ]]
    run "$MF" check
    [ "$status" -eq 2 ]
    run "$MF" json /nonexistent.toml
    [ "$status" -eq 2 ]
    [[ "$output" == *"no such file"* ]]
}
