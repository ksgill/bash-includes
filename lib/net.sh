#!/usr/bin/env bash
# net.sh — IPv4 address and subnet arithmetic.
# Part of the bash-includes library. Source this file; do not execute it.
#
# Pure integer arithmetic in bash — no ipcalc, no python, nothing to install.
# Every function returns its result on stdout for $(...) capture.
#
# Depends on: log.sh (check_internet only; the arithmetic needs nothing).

# include: log.sh
# include: log.sh
[[ -n "${_LIB_NET_SOURCED:-}" ]] && return 0
_LIB_NET_SOURCED=1

# ── _net_ipv4_ok <address> ────────────────────────────────────────────────────
# Whether <address> is a dotted quad of four plain decimal octets, 0-255, no
# leading zeros (010 is 8 to inet_aton and 10 to a reader that strips it; an
# address that two readers take differently is refused). Every function below
# asks this before an octet reaches shell arithmetic: arithmetic evaluates
# what it is given, so an unchecked "a[$(cmd)]" would run cmd, and a missing
# octet would count as 0. Private.
_net_ipv4_ok() {
    local addr="${1:-}" o='0|[1-9][0-9]{0,2}' i
    [[ "${addr}" =~ ^(${o})\.(${o})\.(${o})\.(${o})$ ]] || return 1
    for i in 1 2 3 4; do
        (( 10#${BASH_REMATCH[i]} <= 255 )) || return 1
    done
    return 0
}

# ── _net_prefix_ok <prefix length> ────────────────────────────────────────────
# Whether <prefix length> is a plain decimal 0-32. Private.
_net_prefix_ok() {
    [[ "${1:-}" =~ ^(0|[1-9]|[12][0-9]|3[0-2])$ ]]
}

# ── mask_to_cidr <dotted-quad mask> ───────────────────────────────────────────
# 255.255.0.0 -> 16. Counts set bits, so a non-contiguous mask yields a bit
# count rather than an error; validate upstream if that matters. Returns 1,
# printing nothing, for a mask that is not a dotted quad (_net_ipv4_ok).
mask_to_cidr() {
    local mask="$1" cidr=0 octet
    local -a octets
    _net_ipv4_ok "${mask}" || return 1
    IFS='.' read -r -a octets <<< "$mask"
    for octet in "${octets[@]}"; do
        while [[ $octet -gt 0 ]]; do
            cidr=$((cidr + (octet & 1)))
            octet=$((octet >> 1))
        done
    done
    printf '%s\n' "$cidr"
}

# ── derive_network_addr <ip> <cidr> ───────────────────────────────────────────
# Mask an address down to its network address. 10.1.2.3/16 -> 10.1.0.0
# Returns 1, printing nothing, for an address that is not a dotted quad
# (_net_ipv4_ok) or a prefix that is not a plain decimal 0-32.
#
# The read targets are plain `local`; only computed results use `local -i`.
# Combining `local -i` with `read` trips unbound-variable errors under `set -u`
# in some bash versions.
derive_network_addr() {
    local ip="$1" cidr="$2"
    # A prefix the arithmetic below cannot read — a leading zero (09, 08: "value
    # too great for base"), empty, or past 32 — must fail here, not print
    # nothing and let ip_in_range read "" == "" as a match (FA-bash-includes-021).
    _net_prefix_ok "${cidr}" || return 1
    # The address the same way: an octet goes into arithmetic below.
    _net_ipv4_ok "${ip}" || return 1
    local o1 o2 o3 o4
    IFS='.' read -r o1 o2 o3 o4 <<< "${ip}"
    local -i ipint=$(( (o1 << 24) | (o2 << 16) | (o3 << 8) | o4 ))
    local -i mask=$(( cidr == 0 ? 0 : (0xFFFFFFFF << (32 - cidr)) & 0xFFFFFFFF ))
    local -i netint=$(( ipint & mask ))
    printf '%d.%d.%d.%d\n' \
        $(( (netint >> 24) & 0xFF )) \
        $(( (netint >> 16) & 0xFF )) \
        $(( (netint >>  8) & 0xFF )) \
        $((  netint        & 0xFF ))
}

# ── ranges_overlap <net_a> <cidr_a> <net_b> <cidr_b> ──────────────────────────
# True (0) when the two CIDR ranges intersect at all, 1 when they do not, 2
# when it cannot decide (an address or prefix derive_network_addr rejects).
# A caller that refuses on an overlap refuses on 2 as well: `if
# ranges_overlap …` alone reads 2 as "no overlap".
#
# Masking both networks by the SHORTER of the two prefixes and comparing
# catches every case in one test:
#   identical      10.0.0.0/16 vs 10.0.0.0/16
#   containment    10.0.0.0/16 contains 10.0.0.42/24
#   partial        10.0.0.0/15 and 10.1.0.0/16
ranges_overlap() {
    local net_a="$1" cidr_a="$2" net_b="$3" cidr_b="$4"
    local shorter masked_a masked_b
    _net_prefix_ok "${cidr_a}" && _net_prefix_ok "${cidr_b}" || return 2
    shorter=$(( cidr_a < cidr_b ? cidr_a : cidr_b ))
    masked_a="$(derive_network_addr "${net_a}" "${shorter}")" || return 2
    masked_b="$(derive_network_addr "${net_b}" "${shorter}")" || return 2
    [[ "${masked_a}" == "${masked_b}" ]]
}

# ── ip_in_range <ip> <net> <cidr> ─────────────────────────────────────────────
# True (0) when <ip> falls inside <net>/<cidr>.
# Returns 0 in range, 1 out of range, 2 when it cannot decide — an address or
# the prefix is one derive_network_addr rejects. 2 is kept distinct from 1 so a caller that
# must not guess can tell "outside" from "unanswerable"; both are false to an
# `if` or `||`, so an existing `ip_in_range … || die` still fails safe.
ip_in_range() {
    local ip="$1" net="$2" cidr="$3" a b
    a="$(derive_network_addr "$ip" "$cidr")"  || return 2
    b="$(derive_network_addr "$net" "$cidr")" || return 2
    [[ -n "$a" && "$a" == "$b" ]]
}


# ── check_internet ────────────────────────────────────────────────────────────
# Verify generic HTTPS internet connectivity. We don't probe the actual repos
# because (a) they're different per distro, (b) repo mirrors have very high
# uptime — if the wider internet is reachable, the mirrors almost certainly
# are too. A failure here cleanly distinguishes "no internet" from "repo
# doesn't support this codename" — both would otherwise show up as apt errors.
check_internet() {
    local test_hosts=(
        "https://www.google.com"
        "https://www.cloudflare.com"
    )

    log_info "Verifying internet connectivity..."

    local host
    for host in "${test_hosts[@]}"; do
        if curl --silent --head --fail --max-time 5 \
                --connect-timeout 3 "$host" >/dev/null 2>&1; then
            log_info "  ✓ Internet reachable (via ${host})"
            return 0
        fi
    done

    log_error "No internet connectivity detected"
    log_error "Tested hosts: ${test_hosts[*]}"
    log_error "Check network connectivity, DNS resolution, and proxy/firewall settings"
    return 1
}
