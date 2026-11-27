#!/usr/bin/env bats
# Unit tests for sshd.sh — the SSH ports from sshd -T, ssh.socket and ss.
#
# sshd, systemctl and ss are shell functions fed by files in a temp tree, and
# sudo runs the command as the caller, so nothing here needs root or an sshd.
# The fixtures are real output: `sshd -T` from OpenSSH 10.2p1, `systemctl
# show -p Listen` and `ss -Htlnp` (iproute2 6.19.0) from an Ubuntu 26.04.1
# host under socket activation.

bats_require_minimum_version 1.5.0

setup() {
    LIB="${BATS_TEST_DIRNAME}/../lib"
    TMP="$(mktemp -d)"
    export TMP

    # shellcheck disable=SC2317
    sudo() { case "${1:-}" in -v|-n) shift ;; esac; [[ $# -eq 0 ]] && return 0; "$@"; }
    # shellcheck disable=SC2317
    sshd() { [[ "${1:-}" == -T ]] || return 2; [[ -f "${TMP}/sshd-T" ]] || { echo "/etc/ssh/sshd_config line 9: Bad configuration option: Prot" >&2; return 255; }; cat "${TMP}/sshd-T"; }
    # shellcheck disable=SC2317
    systemctl() {
        case "$*" in
            "is-active --quiet ssh.socket") [[ -f "${TMP}/socket-active" ]] ;;
            "show ssh.socket -p Listen --value") cat "${TMP}/socket-listen" ;;
            "show -p MainPID --value ssh.service") cat "${TMP}/mainpid" ;;
            *) echo "unexpected systemctl $*" >&2; return 1 ;;
        esac
    }
    # shellcheck disable=SC2317
    ss() { [[ "$*" == "-Htlnp" ]] || return 2; [[ -f "${TMP}/ss" ]] || return 1; cat "${TMP}/ss"; }
    export -f sudo sshd systemctl ss

    printf 'port 22\nlistenaddress [::]:22\nlistenaddress 0.0.0.0:22\n' > "${TMP}/sshd-T"
    printf '0.0.0.0:22 (Stream)\n' > "${TMP}/socket-listen"
    echo 10950 > "${TMP}/mainpid"
    : > "${TMP}/socket-active"
    cat > "${TMP}/ss" <<'EOF'
LISTEN 0      4096      127.0.0.54:53 0.0.0.0:* users:(("systemd-resolve",pid=602,fd=19))
LISTEN 0      4096         0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=10950,fd=3),("systemd",pid=1,fd=78))
LISTEN 0      4096   127.0.0.53%lo:53 0.0.0.0:* users:(("systemd-resolve",pid=602,fd=17))
EOF

    # shellcheck source=/dev/null
    . "${LIB}/sshd.sh"
}

teardown() {
    rm -rf -- "$TMP"
}

# ── sshd_valid_ports / sshd_valid_endpoints ──────────────────────────────────

@test "sshd_valid_ports keeps 1-65535 as plain decimals, sorted and unique, and drops the rest" {
    run sshd_valid_ports <<< $'22\n0022\n65535\n65536\n0\n-5\n2a\n\n22\n 80\n443 x'
    [ "$status" -eq 0 ]
    [ "$output" = $'22\n80\n443\n65535' ]
}

@test "sshd_valid_endpoints keeps address-port pairs with a valid port, the port decimal, sorted once each" {
    run sshd_valid_endpoints <<< $'10.8.0.1 0022\n* 22\n:: 65536\nfe80::1%eth0 2201\n10.8.0.1 22\nbare\na b c\n0.0.0.0 0'
    [ "$status" -eq 0 ]
    [ "$output" = $'* 22\n10.8.0.1 22\nfe80::1%eth0 2201' ]
}

# ── _sshd_split_endpoint ──────────────────────────────────────────────────────

@test "_sshd_split_endpoint: the three tools' forms, scope kept on the address; unbracketed IPv6 and portless lines dropped" {
    run _sshd_split_endpoint <<< $'0.0.0.0:22\n[::]:22\n*:2224\n2225\n[fe80::1%eth0]:2201\n[fe80::1]:2202%eth0\n[fe80::1]%eth0:2203\n127.0.0.53%lo:53\nfe80::1:2204\n[::1]'
    [ "$status" -eq 0 ]
    [ "$output" = $'0.0.0.0 22\n:: 22\n* 2224\n* 2225\nfe80::1%eth0 2201\nfe80::1%eth0 2202\nfe80::1%eth0 2203\n127.0.0.53%lo 53' ]
}

# ── sshd_endpoint_match ───────────────────────────────────────────────────────

@test "sshd_endpoint_match: nothing for *, a family wildcard is port-wide in its own family and nfproto in inet; daddr for an address, iifname for a scope" {
    for fam in inet ip ip6; do
        run sshd_endpoint_match "$fam" '*'
        [ "$status" -eq 0 ]
        [ -z "$output" ]
    done
    [ -z "$(sshd_endpoint_match ip 0.0.0.0)" ]
    [ "$(sshd_endpoint_match inet 0.0.0.0)" = "meta nfproto ipv4 " ]
    [ -z "$(sshd_endpoint_match ip6 ::)" ]
    [ "$(sshd_endpoint_match inet ::)" = "meta nfproto ipv6 " ]
    [ "$(sshd_endpoint_match inet 10.8.0.1)" = "ip daddr 10.8.0.1 " ]
    [ "$(sshd_endpoint_match ip 10.8.0.1)" = "ip daddr 10.8.0.1 " ]
    [ "$(sshd_endpoint_match inet 2001:db8::1)" = "ip6 daddr 2001:db8::1 " ]
    [ "$(sshd_endpoint_match ip6 2001:db8::1)" = "ip6 daddr 2001:db8::1 " ]
    [ "$(sshd_endpoint_match inet fe80::1%eth0)" = 'iifname "eth0" ip6 daddr fe80::1 ' ]
    [ "$(sshd_endpoint_match ip 127.0.0.53%lo)" = 'iifname "lo" ip daddr 127.0.0.53 ' ]
    # An IPv4-mapped address names an IPv4 listener.
    [ "$(sshd_endpoint_match inet ::ffff:10.8.0.1)" = "ip daddr 10.8.0.1 " ]
    [ "$(sshd_endpoint_match ip ::FFFF:10.8.0.1)" = "ip daddr 10.8.0.1 " ]
    # Every spelling of the any-address is a wildcard; with a scope (a
    # socket bound to a device) the interface alone is the match.
    [ "$(sshd_endpoint_match inet 0:0:0:0:0:0:0:0)" = "meta nfproto ipv6 " ]
    [ "$(sshd_endpoint_match inet '0000::')" = "meta nfproto ipv6 " ]
    [ "$(sshd_endpoint_match inet ::ffff:0.0.0.0)" = "meta nfproto ipv4 " ]
    [ -z "$(sshd_endpoint_match ip ::ffff:0.0.0.0)" ]
    [ "$(sshd_endpoint_match inet '0.0.0.0%eth0')" = 'iifname "eth0" meta nfproto ipv4 ' ]
    [ "$(sshd_endpoint_match ip '0.0.0.0%eth0')" = 'iifname "eth0" ' ]
    [ "$(sshd_endpoint_match inet '::%eth0')" = 'iifname "eth0" meta nfproto ipv6 ' ]
    [ "$(sshd_endpoint_match ip6 '*%eth0')" = 'iifname "eth0" ' ]
    # Full and uppercase forms pass as given; the output is one line.
    [ "$(sshd_endpoint_match inet 1:2:3:4:5:6:7:8)" = "ip6 daddr 1:2:3:4:5:6:7:8 " ]
    [ "$(sshd_endpoint_match inet 2001:DB8::ABCD)" = "ip6 daddr 2001:DB8::ABCD " ]
    [ "$(sshd_endpoint_match inet 1:2:3:4:5:6:7::)" = "ip6 daddr 1:2:3:4:5:6:7:: " ]
    [ "$(sshd_endpoint_match inet 10.8.0.1 | wc -l)" -eq 1 ]
}

@test "sshd_endpoint_match: 2 for an address the family cannot reach, 1 for what is not an address, nothing printed either way" {
    run sshd_endpoint_match ip 2001:db8::1
    [ "$status" -eq 2 ]
    [ -z "$output" ]
    run sshd_endpoint_match ip6 10.8.0.1
    [ "$status" -eq 2 ]
    [ -z "$output" ]
    run sshd_endpoint_match ip6 ::ffff:10.8.0.1
    [ "$status" -eq 2 ]
    # A family wildcard is unreachable through the other family's table too.
    for a in 0.0.0.0 '0.0.0.0%eth0' ::ffff:0.0.0.0; do
        run sshd_endpoint_match ip6 "$a"
        [ "$status" -eq 2 ]
        [ -z "$output" ]
    done
    for a in :: 0:0:0:0:0:0:0:0 '::%eth0'; do
        run sshd_endpoint_match ip "$a"
        [ "$status" -eq 2 ]
        [ -z "$output" ]
    done
    for bad in host.example 10.8.0.256 10.8.0 010.8.0.1 1.2.3.04 '10.8.0.1 ' 2001:db8:::1 '2001::db8::1' ':' ':1' '1:' '12345::1' 1:2:3:4:5:6:7:8:9 1:2:3:4:5:6:7::8 1:2:3:4:5:6:7 'fe80::1%' 'fe80::1%.' 'fe80::1%..' 'fe80::1%2' 'fe80::1%eth0;x' 'fe80::1%0123456789abcdef' 'fe80::1%eth0%x' '2001:db8::1 accept' ''; do
        run sshd_endpoint_match inet "$bad"
        [ "$status" -eq 1 ]
        [ -z "$output" ]
    done
    run sshd_endpoint_match bridge 10.8.0.1
    [ "$status" -eq 1 ]
    # Checked under the C locale whatever the caller's: a bracket range in a
    # UTF-8 locale would let a superscript digit through.
    local loc
    loc="$(locale -a 2>/dev/null | grep -ix 'en_US.utf8\|C.utf8' | head -1)" || loc=""
    if [[ -n "$loc" ]]; then
        run env LC_ALL="$loc" bash -c ". '${LIB}/sshd.sh'; sshd_endpoint_match inet 'fe80::²'; echo \"rc=\$?\"; sshd_endpoint_match inet '1.2.3.4%eth²'; echo \"rc=\$?\""
        [ "$output" = $'rc=1\nrc=1' ]
    fi
}

# ── _sshd_addr_key / sshd_session_covered ─────────────────────────────────────
# The session-coverage cases the VPN builders carried (wireguard-bld's
# tests/wireguard-bld.bats session-coverage block, each a mutation of
# session_covered that the case catches), on the library function; plus the
# wildcard server address openvpn-bld's address-level agreement check needs.

@test "_sshd_addr_key: the scope removed, the mapped form unmapped, hex lower-cased; a plain address unchanged" {
    [ "$(_sshd_addr_key 'fe80::1%eth0')" = 'fe80:0:0:0:0:0:0:1' ]
    [ "$(_sshd_addr_key '::ffff:10.8.0.1')" = '10.8.0.1' ]
    [ "$(_sshd_addr_key '::FFFF:10.8.0.1')" = '10.8.0.1' ]
    [ "$(_sshd_addr_key '2001:DB8::ABCD')" = '2001:db8:0:0:0:0:0:abcd' ]
    [ "$(_sshd_addr_key '2001:DB8::ABCD%ETH0')" = '2001:db8:0:0:0:0:0:abcd' ]
    [ "$(_sshd_addr_key '10.8.0.1')" = '10.8.0.1' ]
    [ "$(_sshd_addr_key '*')" = '*' ]
    [ "$(_sshd_addr_key '*%eth0')" = '*' ]
    [ "$(_sshd_addr_key 'Host.Example')" = 'host.example' ]
    [ -z "$(_sshd_addr_key '')" ]
}

# FA-wireguard-bld-028 (2) / FA-openvpn-bld-046 (2): two spellings of one IPv6
# address used to compare unequal, so a session on 2001:db8::5 was "not
# covered" by a ListenAddress written 2001:0db8::5.
@test "_sshd_addr_key: every spelling of one IPv6 address is one key" {
    local want='2001:db8:0:0:0:0:0:1' a
    for a in '2001:db8::1' '2001:0db8::1' '2001:db8:0:0::1' '2001:DB8:0000:0000:0000:0000:0000:0001' \
             '2001:db8::0:1' '2001:db8:0:0:0:0:0:1' '2001:db8::1%eth0'; do
        [ "$(_sshd_addr_key "$a")" = "$want" ] || { echo "spelling: $a -> $(_sshd_addr_key "$a")"; false; }
    done
    # The any-address and loopback, however written.
    for a in '::' '0::0' '0:0:0:0:0:0:0:0' '0000::'; do
        [ "$(_sshd_addr_key "$a")" = '0:0:0:0:0:0:0:0' ]
    done
    [ "$(_sshd_addr_key '::1')" = '0:0:0:0:0:0:0:1' ]
    [ "$(_sshd_addr_key '1:2:3:4:5:6:7::')" = '1:2:3:4:5:6:7:0' ]
    [ "$(_sshd_addr_key '::2:3:4:5:6:7:8')" = '0:2:3:4:5:6:7:8' ]
    # A dotted-quad tail is two groups; the mapped form in hex is still IPv4.
    [ "$(_sshd_addr_key '64:ff9b::192.0.2.1')" = '64:ff9b:0:0:0:0:c000:201' ]
    [ "$(_sshd_addr_key '::ffff:0a08:1')" = '10.8.0.1' ]
    [ "$(_sshd_addr_key '0:0:0:0:0:FFFF:10.8.0.1')" = '10.8.0.1' ]
    [ "$(_sshd_addr_key '::ffff:a08:0001')" = '10.8.0.1' ]
}

# What does not read as an IPv6 address is never "repaired" into one: it comes
# back as given, and equals only itself. Mutation: any of the refusals below
# dropped → a malformed string takes the key of a real address.
@test "_sshd_addr_key: a malformed IPv6 string comes back as given, never as some address's key" {
    local a
    for a in '1:2:3:4:5:6:7:8:9' '1:2:3:4:5:6:7' '1::2::3' ':1:2:3:4:5:6:7' '1:2:3:4:5:6:7:' \
             '1::2:' ':1::2' 'g::1' '12345::1' '::ffff:999.1.1.1' '1:2:3:4:5:6:7::8' ':' ':::' \
             '1.2.3.4:5' '1:2:3:4:5:6:7:1.2.3.4' '::-1' '::0x1' '::1 ' '::1.999.1.1' '::ffff:1.2.3.256' '1::2::' \
             '::ffff:010.8.0.1' '::ffff:10.08.0.1' '::01.2.3.4' $'::1\nzzz' $'1::\nx' $'2001:db8::1\n2001:db8::2' \
             'a[0]::1' '::1/128' '2001:db8::$(id)'; do
        [ "$(_sshd_addr_key "$a")" = "$a" ] || { echo "accepted: '$a' -> $(_sshd_addr_key "$a")"; false; }
    done
}

@test "sshd_session_covered: a session is covered by a listener whose address is the same one in another spelling" {
    sshd_session_covered '2001:db8::5' 22 '2001:0db8::5 22'
    sshd_session_covered '2001:0DB8:0:0:0:0:0:5' 22 '2001:db8::5 22'
    sshd_session_covered '2001:db8::5' 22 '0:0::0 22'
    sshd_session_covered '::ffff:0a08:1' 22 '10.8.0.1 22'
    run ! sshd_session_covered '2001:db8::5' 22 '2001:db8::6 22'
    run ! sshd_session_covered '2001:db8::5' 22 '2001:db8:0:5::0 22'
    # An IPv4 session is still not covered by the IPv6 any-address.
    run ! sshd_session_covered 10.8.0.1 22 '0:0:0:0:0:0:0:0 22'
}

# Mutation: the key-equality line removed → not covered.
@test "sshd_session_covered: a listener bound to exactly the session's server address covers it; a port match alone does not" {
    sshd_session_covered 10.8.0.1 22 '10.8.0.1 22'
    sshd_session_covered 2001:db8::5 22 '2001:db8::5 22'
    # Another address on that port: the only rule is for 10.8.0.1.
    run ! sshd_session_covered 192.168.1.5 22 '10.8.0.1 22'
    # The right address on another port.
    run ! sshd_session_covered 10.8.0.1 22 '10.8.0.1 2222'
    # Any covering endpoint in the list is enough; nothing is printed.
    run sshd_session_covered 10.8.0.1 22 '10.8.0.2 22' '10.8.0.1 2222' '10.8.0.1 22'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    run sshd_session_covered 10.8.0.1 22
    [ "$status" -eq 1 ]
    [ -z "$output" ]
}

# Mutation: the scope gate removed (a scoped listener read as unscoped) →
# the other-scope and the unscoped sessions count as covered.
@test "sshd_session_covered: a scoped listener covers a session whose server address carries the same scope, and no other" {
    sshd_session_covered 'fe80::1%eth0' 22 'fe80::1%eth0 22'
    run ! sshd_session_covered 'fe80::1%eth1' 22 'fe80::1%eth0 22'
    # An unscoped session address says nothing about the link it came in
    # on, so a device-bound listener never covers it.
    run ! sshd_session_covered 192.168.1.5 22 '0.0.0.0%eth0 22'
    run ! sshd_session_covered 'fe80::1' 22 'fe80::1%eth0 22'
    # A scoped session is covered by the unscoped same address or wildcard.
    sshd_session_covered 'fe80::1%eth0' 22 'fe80::1 22'
    sshd_session_covered 'fe80::1%eth0' 22 ':: 22'
}

# Mutation: the "*" test done on the address before its scope is stripped →
# "*%eth0" never covers.
@test "sshd_session_covered: a device-bound dual-stack listener (*%eth0) covers a session with that scope" {
    sshd_session_covered 'fe80::1%eth0' 22 '*%eth0 22'
    sshd_session_covered '192.168.1.5%eth0' 22 '*%eth0 22'
    run ! sshd_session_covered 'fe80::1%eth1' 22 '*%eth0 22'
    run ! sshd_session_covered 192.168.1.5 22 '*%eth0 22'
}

# Mutation: _sshd_addr_key made the identity (no scope strip, no
# lower-casing, no unmapping) → neither session is covered.
# sshd_session_covered answers from _sshd_addr_key; the rule is written by
# sshd_endpoint_match. The two must read one address one way: the key unmaps
# ::ffff:a08:1 to 10.8.0.1, and a matcher that wrote `ip6 daddr ::ffff:a08:1`
# for it would leave a "covered" IPv4 session with a rule no IPv4 packet
# matches. Mutation: the _sshd_addr_key call out of sshd_endpoint_match →
# the hex spellings print ip6 daddr.
@test "sshd_endpoint_match and _sshd_addr_key agree on a mapped address in every notation" {
    local a
    for a in '::ffff:10.8.0.1' '::FFFF:10.8.0.1' '::ffff:a08:1' '::FFFF:0A08:0001' '0:0:0:0:0:ffff:a08:1' '0::ffff:10.8.0.1'; do
        [ "$(_sshd_addr_key "$a")" = "10.8.0.1" ] || { echo "key '$a' -> $(_sshd_addr_key "$a")"; false; }
        [ "$(sshd_endpoint_match inet "$a")" = "ip daddr 10.8.0.1 " ] || { echo "match '$a' -> $(sshd_endpoint_match inet "$a")"; false; }
        [ "$(sshd_endpoint_match ip "$a")" = "ip daddr 10.8.0.1 " ]
        run sshd_endpoint_match ip6 "$a"
        [ "$status" -eq 2 ]
    done
    [ "$(sshd_endpoint_match inet '::ffff:a08:1%eth0')" = 'iifname "eth0" ip daddr 10.8.0.1 ' ]
    # The mapped any-address is the IPv4 wildcard to both.
    [ "$(_sshd_addr_key '::ffff:0:0')" = "0.0.0.0" ]
    [ "$(sshd_endpoint_match inet '::ffff:0:0')" = "meta nfproto ipv4 " ]
    # Not mapped: one group off, and an octal-looking octet (refused, never
    # read as some other address).
    [ "$(sshd_endpoint_match inet '::fffe:a08:1')" = "ip6 daddr ::fffe:a08:1 " ]
    run sshd_endpoint_match inet '::ffff:010.8.0.1'
    [ "$status" -eq 1 ]
    [ -z "$output" ]
    run sshd_session_covered 10.8.0.1 22 "::ffff:010.8.0.1 2222"
    [ "$status" -eq 1 ]
}

@test "sshd_session_covered: an upper-case, scoped or ::ffff:-mapped session address matches the listener's" {
    sshd_session_covered '2001:DB8::1%eth0' 22 '2001:db8::1 22'
    sshd_session_covered '::ffff:10.8.0.1' 22 '10.8.0.1 22'
    sshd_session_covered '10.8.0.1' 22 '::ffff:10.8.0.1 22'
    sshd_session_covered '::FFFF:10.8.0.1' 22 '0.0.0.0 22'
}

# Mutation: the "*" return removed → not covered.
@test "sshd_session_covered: a dual-stack any-address listener (*) covers every session on its port" {
    sshd_session_covered 192.168.1.5 22 '* 22'
    sshd_session_covered 2001:db8::5 22 '* 22'
    sshd_session_covered 'fe80::1%eth0' 22 '* 22'
    run ! sshd_session_covered 192.168.1.5 22 '* 2222'
}

# Mutation: the status-1 return removed → not covered.
@test "sshd_session_covered: a listener the library does not understand (port-wide rule) covers the session" {
    sshd_session_covered 192.168.1.5 22 'bastion.example 22'
    sshd_session_covered 2001:db8::5 22 'bastion.example 22'
    # A digit scope is one of those too (nft cannot take an index).
    sshd_session_covered 192.168.1.5 22 '0.0.0.0%2 22'
    run ! sshd_session_covered 192.168.1.5 22 'bastion.example 2222'
}

# Mutation: the session check by port alone → covered.
@test "sshd_session_covered: a family wildcard covers only its own family — :: does not cover an IPv4 session, 0.0.0.0 not an IPv6 one" {
    run ! sshd_session_covered 192.168.1.5 22 ':: 22'
    sshd_session_covered 192.168.1.5 22 '0.0.0.0 22'
    run ! sshd_session_covered 2001:db8::5 22 '0.0.0.0 22'
    sshd_session_covered 2001:db8::5 22 ':: 22'
    # An IPv4 session reached through a dual-stack socket is IPv4.
    run ! sshd_session_covered '::ffff:192.168.1.5' 22 ':: 22'
    sshd_session_covered '::ffff:192.168.1.5' 22 '0.0.0.0 22'
}

# Mutation: the IPv6 wildcard test narrowed to the literal "::" → not covered.
@test "sshd_session_covered: the IPv6 any address spelled 0:0:0:0:0:0:0:0 or 0000:: covers an IPv6 session" {
    sshd_session_covered 2001:db8::5 22 '0:0:0:0:0:0:0:0 22'
    sshd_session_covered 2001:db8::5 22 '0000:: 22'
    sshd_session_covered 2001:db8::5 22 '::0 22'
    run ! sshd_session_covered 192.168.1.5 22 '0:0:0:0:0:0:0:0 22'
}

@test "sshd_session_covered: a wildcard server address (one endpoint set held against another) is covered by *, 0.0.0.0 or any spelling of ::, not by an address" {
    sshd_session_covered '*' 22 '* 22'
    sshd_session_covered '*' 22 '0.0.0.0 22'
    sshd_session_covered '*' 22 ':: 22'
    sshd_session_covered '*' 22 '0:0:0:0:0:0:0:0 22'
    run ! sshd_session_covered '*' 22 '10.8.0.1 22'
    run ! sshd_session_covered '*' 22 '2001:db8::1 22'
    run ! sshd_session_covered '*' 22 '0.0.0.0 2222'
    # A scoped wildcard listener still needs the scope on the server side.
    run ! sshd_session_covered '*' 22 '0.0.0.0%eth0 22'
    sshd_session_covered '*%eth0' 22 '0.0.0.0%eth0 22'
    # The family wildcards hold against each other only through "*".
    sshd_session_covered '0.0.0.0' 22 '0.0.0.0 22'
    sshd_session_covered '0.0.0.0' 22 '* 22'
    run ! sshd_session_covered '0.0.0.0' 22 ':: 22'
    run ! sshd_session_covered '::' 22 '0.0.0.0 22'
}

@test "sshd_session_covered: an empty server address or a port that is not a number is not covered, whatever the endpoints" {
    # An empty port would match an endpoint with no port field; an empty
    # address reads as IPv4. Both are the lockout direction, so 1.
    run ! sshd_session_covered '' '' '*'
    run ! sshd_session_covered '' '' 'bastion'
    run ! sshd_session_covered '' 22 '0.0.0.0 22'
    run ! sshd_session_covered '' 22 '* 22'
    run ! sshd_session_covered 10.8.0.1 '' '* '
    run ! sshd_session_covered 10.8.0.1 '' '*'
    run ! sshd_session_covered 10.8.0.1 2x '* 2x'
    run ! sshd_session_covered 10.8.0.1 ' 22' '* 22'
    sshd_session_covered 10.8.0.1 22 '* 22'
}

@test "sshd_session_covered: asks sshd_endpoint_match for the inet family whatever the caller's FILTER_FAMILY says" {
    # With the family read from a variable, an empty or wrong one made every
    # endpoint "not an address" and every session covered (the lockout
    # direction); fixed at inet, nothing in the environment changes the answer.
    export FILTER_FAMILY=""
    run ! sshd_session_covered 192.168.1.5 22 '10.8.0.1 22'
    export FILTER_FAMILY="bogus"
    run ! sshd_session_covered 192.168.1.5 22 '10.8.0.1 22'
    sshd_session_covered 10.8.0.1 22 '10.8.0.1 22'
    # shellcheck disable=SC2317
    sshd_endpoint_match() { echo "fam=$1" >> "${TMP}/fam"; return 0; }
    sshd_session_covered 10.8.0.1 22 '10.8.0.2 22' '10.8.0.1 22'
    [ "$(sort -u "${TMP}/fam")" = "fam=inet" ]
}

# ── sshd_master_pid ───────────────────────────────────────────────────────────

@test "sshd_master_pid prints MainPID, nothing for 0, 1, empty or garbage" {
    [ "$(sshd_master_pid)" = 10950 ]
    echo 0 > "${TMP}/mainpid";   [ -z "$(sshd_master_pid)" ]
    echo 1 > "${TMP}/mainpid";   [ -z "$(sshd_master_pid)" ]
    : > "${TMP}/mainpid";        [ -z "$(sshd_master_pid)" ]
    echo abc > "${TMP}/mainpid"; [ -z "$(sshd_master_pid)" ]
}

# ── sshd_ports_configured ─────────────────────────────────────────────────────

@test "sshd_ports_configured: the listenaddress ports, bracketed IPv6 included, once each" {
    run sshd_ports_configured
    [ "$status" -eq 0 ]
    [ "$output" = 22 ]
}

@test "sshd_ports_configured: listenaddress wins over port when both are present (sshd binds only the former)" {
    printf 'port 2222\nlistenaddress 0.0.0.0:2200\nlistenaddress [::1]:2201 rdomain x\n' > "${TMP}/sshd-T"
    [ "$(sshd_ports_configured | paste -sd ' ')" = "2200 2201" ]
}

@test "sshd_ports_configured: without listenaddress, every port line counts" {
    printf 'port 22\nport 2222\nport 2222\nport 70000\n' > "${TMP}/sshd-T"
    [ "$(sshd_ports_configured | paste -sd ' ')" = "22 2222" ]
}

@test "sshd_ports_configured: a listenaddress without a port, or an unbracketed IPv6, yields nothing rather than a guess" {
    printf 'port 22\nlistenaddress 10.0.0.1\nlistenaddress ::1\nlistenaddress fe80::1:22\n' > "${TMP}/sshd-T"
    [ -z "$(sshd_ports_configured)" ]
}

@test "sshd_endpoints_configured: the address with the port, brackets off, * for a port line" {
    [ "$(sshd_endpoints_configured | paste -sd '|')" = "0.0.0.0 22|:: 22" ]
    printf 'port 2222\nlistenaddress 10.8.0.1:2200\nlistenaddress [fe80::1%%eth0]:2201 rdomain x\nlistenaddress 0.0.0.0:2200\n' > "${TMP}/sshd-T"
    [ "$(sshd_endpoints_configured | paste -sd '|')" = "0.0.0.0 2200|10.8.0.1 2200|fe80::1%eth0 2201" ]
    [ "$(sshd_ports_configured | paste -sd ' ')" = "2200 2201" ]
    printf 'port 22\nport 2222\n' > "${TMP}/sshd-T"
    [ "$(sshd_endpoints_configured | paste -sd '|')" = "* 22|* 2222" ]
    rm -f "${TMP}/sshd-T"
    run --separate-stderr sshd_endpoints_configured
    [ "$status" -eq 1 ]
    [ -z "$output" ]
}

@test "sshd_ports_configured: a failing sshd -T returns 1 and prints nothing on stdout, its stderr passed through" {
    rm -f "${TMP}/sshd-T"
    run --separate-stderr sshd_ports_configured
    [ "$status" -eq 1 ]
    [ -z "$output" ]
    [[ "$stderr" == *"Bad configuration option"* ]]
}

@test "_sshd_root: through sudo when not root" {
    [ "$_SSHD_EUID" = "$EUID" ]
    local calls="${TMP}/calls"
    # shellcheck disable=SC2317
    sudo() { echo "sudo $*" >> "$calls"; "$@"; }
    export -f sudo
    _SSHD_EUID=1000
    [ "$(sshd_ports_configured)" = 22 ]
    sshd_ports_listening 22 >/dev/null
    [ "$(cat "$calls")" = $'sudo sshd -T\nsudo ss -Htlnp' ]
}

@test "_sshd_root: directly when already root, never touching sudo, with the sbin directories on PATH" {
    # shellcheck disable=SC2317
    sudo() { echo SUDO-CALLED >&2; return 99; }
    export -f sudo
    _SSHD_EUID=0
    run --separate-stderr sshd_ports_configured
    [ "$status" -eq 0 ]
    [ "$output" = 22 ]
    [ -z "$stderr" ]
    [ "$(sshd_ports_listening 22)" = 22 ]
    # The root branch's PATH carries the sbin directories (sshd, ss live there).
    # shellcheck disable=SC2317
    sshd() { printf '%s\n' "$PATH"; }
    export -f sshd
    [[ "$(_sshd_root sshd -T)" == *":/usr/sbin:/sbin" ]]
}

# ── sshd_ports_socket ─────────────────────────────────────────────────────────

@test "sshd_ports_socket: the Stream ports of an active ssh.socket, scope suffix stripped; nothing and 1 when inactive" {
    [ "$(sshd_ports_socket)" = 22 ]
    printf '[::]:2222 (Stream)\n[fe80::1]:2223%%eth0 (Stream)\n2224 (Stream)\n0.0.0.0:514 (Datagram)\n/run/x.sock (Stream)\n/run/odd:5 (Stream)\n@abstract:7 (Stream)\n' > "${TMP}/socket-listen"
    [ "$(sshd_ports_socket | paste -sd ' ')" = "2222 2223 2224" ]
    [ "$(sshd_endpoints_socket | paste -sd '|')" = "* 2224|:: 2222|fe80::1%eth0 2223" ]
    rm -f "${TMP}/socket-active"
    run sshd_ports_socket
    [ "$status" -eq 1 ]
    [ -z "$output" ]
    run sshd_endpoints_socket
    [ "$status" -eq 1 ]
    [ -z "$output" ]
}

@test "_SSHD_EUID: anything but digits from the environment falls back to EUID (it meets -eq, which is arithmetic)" {
    local out
    out="$(_SSHD_EUID='a[$(echo INJECTED >&2)]' bash -c '. "'"${LIB}"'/sshd.sh"; printf %s "$_SSHD_EUID"' 2>&1)"
    [ "$out" = "$EUID" ]
    out="$(_SSHD_EUID='' bash -c '. "'"${LIB}"'/sshd.sh"; printf %s "$_SSHD_EUID"')"
    [ "$out" = "$EUID" ]
    out="$(_SSHD_EUID=0 bash -c '. "'"${LIB}"'/sshd.sh"; printf %s "$_SSHD_EUID"')"
    [ "$out" = 0 ]
}

# ── sshd_session_forwarded ────────────────────────────────────────────────────
# FA-openvpn-bld-046 (1) / FA-wireguard-bld-028 (4): the builders knew a local
# forwarder only by a loopback server address. `ip -o addr show` is real
# output (iproute2 6.19.0), with a point-to-point line that has no prefix.

_fwd_ip_fixture() {
    cat > "${TMP}/ip-addr" <<'EOF'
1: lo    inet 127.0.0.1/8 scope host lo\       valid_lft forever preferred_lft forever
1: lo    inet6 ::1/128 scope host noprefixroute \       valid_lft forever preferred_lft forever
2: ens18    inet 192.0.2.10/24 metric 100 brd 192.0.2.255 scope global dynamic ens18\       valid_lft 3081sec preferred_lft 3081sec
2: ens18    inet6 2001:db8::10/64 scope global dynamic mngtmpaddr noprefixroute \       valid_lft 86396sec preferred_lft 14396sec
2: ens18    inet6 fe80::be24:11ff:fe3d:9a01/64 scope link proto kernel_ll \       valid_lft forever preferred_lft forever
2: ens18    inet 192.0.2.77/24 brd 192.0.2.255 scope global secondary ens18:1\       valid_lft forever preferred_lft forever
5: wg0    inet 10.8.0.1 peer 10.8.0.2/32 scope global wg0\       valid_lft forever preferred_lft forever
EOF
    # shellcheck disable=SC2317
    ip() { [[ "$*" == "-o addr show" ]] || return 2; [[ -f "${TMP}/ip-addr" ]] || return 1; cat "${TMP}/ip-addr"; }
    export -f ip
}

@test "sshd_session_forwarded: a loopback address on either side is a local forwarder" {
    _fwd_ip_fixture
    sshd_session_forwarded 127.0.0.1 127.0.0.1
    sshd_session_forwarded 127.0.0.1 127.0.0.53
    sshd_session_forwarded ::1 ::1
    sshd_session_forwarded '0:0:0:0:0:0:0:1' '::1'
    sshd_session_forwarded '::ffff:127.0.0.1' '::ffff:127.0.0.1'
    # Loopback is decided without reading the host's addresses at all.
    rm -f "${TMP}/ip-addr"
    sshd_session_forwarded 198.51.100.7 127.0.0.1
    sshd_session_forwarded 127.3.2.1 192.0.2.10
}

# The case the loopback test missed: sslh --ssh 192.0.2.10:22 connects from
# the host's own LAN address. Mutation: the own-address loop removed → 1.
@test "sshd_session_forwarded: a client address that is one of the host's own is a local forwarder" {
    _fwd_ip_fixture
    sshd_session_forwarded 192.0.2.10 192.0.2.10
    sshd_session_forwarded '::ffff:192.0.2.10' '::ffff:192.0.2.10'
    sshd_session_forwarded 2001:db8::10 2001:db8::10
    sshd_session_forwarded 2001:0DB8:0:0::10 2001:db8::10
    sshd_session_forwarded 'fe80::be24:11ff:fe3d:9a01%ens18' 'fe80::be24:11ff:fe3d:9a01%ens18'
    # The local end of a point-to-point address (no /prefix on its line),
    # and a secondary address under a label.
    sshd_session_forwarded 10.8.0.1 192.0.2.10
    sshd_session_forwarded 192.0.2.77 192.0.2.10
}

@test "sshd_session_forwarded: a session from another host is not forwarded (1), a peer address included" {
    _fwd_ip_fixture
    run sshd_session_forwarded 198.51.100.7 192.0.2.10
    [ "$status" -eq 1 ]
    [ -z "$output" ]
    run sshd_session_forwarded 2001:db8::99 2001:db8::10
    [ "$status" -eq 1 ]
    # The far end of the tunnel is another machine; 192.0.2.1 is not 192.0.2.10.
    run sshd_session_forwarded 10.8.0.2 10.8.0.1
    [ "$status" -eq 1 ]
    run sshd_session_forwarded 192.0.2.1 192.0.2.10
    [ "$status" -eq 1 ]
    run sshd_session_forwarded 192.0.2.100 192.0.2.10
    [ "$status" -eq 1 ]
}

# The security review of v1.18.0: under a caller's IFS=$'\n\t' (strict-mode
# scripts set it) each `ip` line landed whole in the first field, nothing
# read as an address and a forwarder on a LAN address was answered 1.
# Mutation: the `local IFS` line out of sshd_session_forwarded → 1 here.
@test "sshd_session_forwarded and sshd_session_covered do not depend on the caller's IFS" {
    _fwd_ip_fixture
    local IFS=$'\n\t'
    sshd_session_forwarded 192.0.2.10 192.0.2.10
    sshd_session_forwarded 2001:db8::10 2001:db8::10
    run sshd_session_forwarded 198.51.100.7 192.0.2.10
    [ "$status" -eq 1 ]
    sshd_session_covered 192.0.2.10 22 "192.0.2.10 22"
    run sshd_session_covered 192.0.2.10 22 "192.0.2.11 22"
    [ "$status" -eq 1 ]
    IFS=,
    sshd_session_forwarded 192.0.2.10 192.0.2.10
    sshd_session_covered 192.0.2.10 22 "192.0.2.10 22"
}

@test "sshd_session_forwarded: 2 when it cannot be decided — no client address, or the host's addresses unreadable" {
    _fwd_ip_fixture
    run sshd_session_forwarded '' 192.0.2.10
    [ "$status" -eq 2 ]
    run sshd_session_forwarded
    [ "$status" -eq 2 ]
    rm -f "${TMP}/ip-addr"
    run sshd_session_forwarded 198.51.100.7 192.0.2.10
    [ "$status" -eq 2 ]
    [ -z "$output" ]
    : > "${TMP}/ip-addr"
    run sshd_session_forwarded 198.51.100.7 192.0.2.10
    [ "$status" -eq 2 ]
}

# A client that is not an address cannot be one of the host's own, and "not
# forwarded" is the answer that lets a drop rule through. Mutation: the
# _sshd_key_is_addr line removed → each of these is 1.
@test "sshd_session_forwarded: 2 for a client that is not an address — a name, a wildcard, an octal-looking octet" {
    _fwd_ip_fixture
    local c
    for c in '*' 'gateway.example' '192.0.2.010' '192.0.2' '192.0.2.256' '2001:db8::10::1' 'fe80::zz' \
             $'198.51.100.7\n192.0.2.10' '192.0.2.10/24' '0x7f.0.0.1'; do
        run sshd_session_forwarded "$c" 192.0.2.10
        [ "$status" -eq 2 ] || { echo "client '$c' -> $status"; false; }
    done
}

@test "sshd_session_forwarded: reads the real ip on this host and knows its own addresses" {
    unset -f ip
    command -v ip >/dev/null || PATH="${PATH}:/usr/sbin:/sbin" command -v ip >/dev/null || skip "no ip here"
    local own
    own="$(PATH="${PATH}:/usr/sbin:/sbin" ip -o -4 addr show scope global | awk '{ sub(/\/.*/, "", $4); print $4; exit }')"
    [ -n "$own" ] || skip "no global IPv4 address here"
    sshd_session_forwarded "$own" "$own"
    # TEST-NET-3 is nobody's address.
    run sshd_session_forwarded 203.0.113.250 "$own"
    [ "$status" -eq 1 ]
}

# ── sshd_ports_listening ──────────────────────────────────────────────────────

@test "sshd_ports_listening: a listener counts when the sshd master holds it, or pid 1 on an ssh.socket port" {
    [ "$(sshd_ports_listening 22)" = 22 ]
    # Without the socket port argument, pid 1's hold does not count, but the master's still does.
    [ "$(sshd_ports_listening)" = 22 ]
    cat > "${TMP}/ss" <<'EOF'
LISTEN 0 4096 0.0.0.0:22 0.0.0.0:* users:(("systemd",pid=1,fd=78))
LISTEN 0 4096 0.0.0.0:2222 0.0.0.0:* users:(("sshd",pid=10950,fd=3))
LISTEN 0 4096 [::]:2223 [::]:* users:(("systemd",pid=1,fd=79))
LISTEN 0 4096 *:2224 *:* users:(("systemd",pid=1,fd=80))
EOF
    [ "$(sshd_ports_listening 22 2223 | paste -sd ' ')" = "22 2222 2223" ]
    [ "$(sshd_ports_listening | paste -sd ' ')" = "2222" ]
    [ "$(sshd_endpoints_listening 22 2223 | paste -sd '|')" = "0.0.0.0 22|0.0.0.0 2222|:: 2223" ]
    [ "$(sshd_endpoints_listening 22 2223 2224 | paste -sd '|')" = "* 2224|0.0.0.0 22|0.0.0.0 2222|:: 2223" ]
    [ "$(sshd_endpoints_listening | paste -sd '|')" = "0.0.0.0 2222" ]
    # The socket ports are joined with a space whatever the caller's IFS.
    [ "$(IFS=$'\n'; sshd_ports_listening 22 2223 | paste -sd ' ')" = "22 2222 2223" ]
}

@test "sshd_ports_listening: matched by pid, never by name — a process named sshd, or a forged pid in a name, does not count" {
    cat > "${TMP}/ss" <<'EOF'
LISTEN 0 4096 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=10950,fd=3))
LISTEN 0 4096 0.0.0.0:6010 0.0.0.0:* users:(("sshd",pid=20000,fd=9))
LISTEN 0 4096 0.0.0.0:4444 0.0.0.0:* users:(("evil,pid=10950,fd=3",pid=30000,fd=4))
LISTEN 0 4096 0.0.0.0:4445 0.0.0.0:* users:(("x",pid=1,fd=5))
EOF
    [ "$(sshd_ports_listening 22 | paste -sd ' ')" = "22" ]
    [ "$(sshd_endpoints_listening 22 | paste -sd '|')" = "0.0.0.0 22" ]
    # ss's scoped and device-bound forms come through with the scope on the address.
    printf 'LISTEN 0 4096 [fe80::1]%%eth0:2222 [::]:* users:(("sshd",pid=10950,fd=3))\nLISTEN 0 4096 0.0.0.0%%eth1:2223 0.0.0.0:* users:(("sshd",pid=10950,fd=4))\n' > "${TMP}/ss"
    [ "$(sshd_endpoints_listening | paste -sd '|')" = "0.0.0.0%eth1 2223|fe80::1%eth0 2222" ]
    [ "$(sshd_ports_listening | paste -sd ' ')" = "2222 2223" ]
    printf 'LISTEN 0 4096 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=10950,fd=3))\nLISTEN 0 4096 0.0.0.0:4445 0.0.0.0:* users:(("x",pid=1,fd=5))\n' > "${TMP}/ss"
    # A newline in a process name splits ss's line. The fragment can carry
    # anything the namer wrote except ')' (ss stops reading the name there),
    # so a forged ",pid=<master>,fd=3" in it is never followed by the ')'
    # the match needs, and the real pid on the line is the namer's.
    printf 'LISTEN 0 4096 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=10950,fd=3))\nLISTEN 0 4096 0.0.0.0:4446 0.0.0.0:* users:(("y\nA B C :4447 users:(("sshd",pid=10950,fd=3",pid=40000,fd=6))\n' > "${TMP}/ss"
    [ "$(sshd_ports_listening 22 | paste -sd ' ')" = "22" ]
}

@test "sshd_ports_listening: no master (service inactive) counts only pid 1 on socket ports" {
    echo 0 > "${TMP}/mainpid"
    [ "$(sshd_ports_listening 22)" = 22 ]
    run sshd_ports_listening
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

# FA-bash-includes-019: "ss could not be run" and "nothing is listening" used
# to be the same answer (status 0, no output). A caller that builds a drop
# rule from the set has to be able to tell them apart.
@test "sshd_ports_listening / sshd_endpoints_listening: a failing ss is non-zero with no output; nothing listening is zero" {
    rm -f "${TMP}/ss"
    run sshd_ports_listening 22
    [ "$status" -ne 0 ]
    [ -z "$output" ]
    run sshd_endpoints_listening 22
    [ "$status" -ne 0 ]
    [ -z "$output" ]

    # ss runs and reports no SSH listener: an empty set, and success.
    printf 'LISTEN 0 4096 127.0.0.54:53 0.0.0.0:* users:(("systemd-resolve",pid=602,fd=19))\n' > "${TMP}/ss"
    run sshd_ports_listening 22
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    run sshd_endpoints_listening 22
    [ "$status" -eq 0 ]
    [ -z "$output" ]

    # ss runs and prints nothing at all (no TCP listener on the host).
    : > "${TMP}/ss"
    run sshd_endpoints_listening 22
    [ "$status" -eq 0 ]
    [ -z "$output" ]

    # The failure survives a caller without pipefail and with errexit off.
    rm -f "${TMP}/ss"
    run bash -c 'set +e +o pipefail; . "$1/sshd.sh"; sshd_ports_listening 22; echo "rc=$?"' _ "${LIB}"
    [ "$output" = "rc=1" ]
}
