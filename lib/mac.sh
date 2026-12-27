#!/usr/bin/env bash
# mac.sh — validate, generate, read and set an interface's MAC address.
# Part of the bash-includes library. Source this file; do not execute it.
#
# Only the mechanism. Where the original address is kept so it can be put back
# is the caller's: a tool that changes it for one run holds it in a variable, a
# tool that changes it until told otherwise writes it to a state file. Which
# flavour of random address a tool wants (locally administered, a random
# vendor prefix, a named vendor's prefix) is the caller's choice too; the
# drawing is here so that every tool draws the same way.
#
# Depends on: nothing (uses ip directly; through sudo unless already root).

[[ -n "${_LIB_MAC_SOURCED:-}" ]] && return 0
_LIB_MAC_SOURCED=1

# Where the kernel publishes interfaces. A variable so tests can point it at a
# temp tree.
_MAC_SYSFS="${_MAC_SYSFS:-/sys/class/net}"

# Whose privileges the ip calls run with. A variable so tests can take the
# root path without being root (EUID itself is read-only). Anything but
# digits falls back to EUID: the value meets `-eq`, which evaluates
# arithmetic, so an environment string like `a[$(cmd)]` would run.
[[ "${_MAC_EUID:-}" =~ ^[0-9]+$ ]] || _MAC_EUID="$EUID"

# _mac_root <command...> — run as root: directly when the script already is,
# through sudo otherwise. A script that runs whole as root (wifi-trainer) would
# otherwise log three sudo invocations per radio, and a root login on a
# minimal image has no sudo at all — there `sudo ip` fails as "command not
# found" and mac_set reports the link as not coming down, which is untrue.
# Plain sudo, not `sudo -n`: nothing here assumes the caller has primed it.
_mac_root() {
    if [[ "$_MAC_EUID" -eq 0 ]]; then
        "$@"
    else
        sudo "$@"
    fi
}

# ── mac_valid <mac> ───────────────────────────────────────────────────────────
# 0 when <mac> is six colon-separated hex pairs in either case, 1 otherwise.
# Syntax only: nothing is said about the address being usable (see
# mac_is_unicast). No output, no logging, so a caller words its own refusal.
mac_valid() {
    local LC_ALL=C
    [[ "${1:-}" =~ ^[0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5}$ ]]
}

# ── mac_is_unicast <mac> ──────────────────────────────────────────────────────
# 0 when <mac> is valid (mac_valid) and its individual/group bit (bit 0 of
# the first octet) is clear, 1 otherwise. A group address is never an
# interface's own address: the kernel refuses to assign one ("Cannot assign
# requested address"), and no adapter reports one as its permanent address,
# so a list that keys adapters by MAC can refuse it up front. The all-zero
# address passes here: it is unicast, and whether a caller accepts it depends
# on what the caller does with it.
mac_is_unicast() {
    local mac="${1:-}"
    mac_valid "$mac" || return 1
    (( (16#${mac:0:2} & 1) == 0 ))
}

# ── mac_random [local|global|<oui>] ───────────────────────────────────────────
# Print a random unicast MAC address, lower case, colon separated:
#   local  (default)  locally administered: bit 1 of the first octet set, so
#                     the address claims no vendor's prefix. The usual choice
#                     for privacy.
#   global            universally administered: bits 0 and 1 clear, so the
#                     first three octets look like a vendor prefix, drawn at
#                     random and so almost always one nobody registered.
#   <oui>             that vendor prefix, given as six hex digits with any of
#                     the usual separators or none (as oui.sh's functions
#                     return it), followed by three random octets. The
#                     prefix's own bits are kept, bit 0 excepted: a registry
#                     prefix is unicast already, and one that is not would
#                     yield an address no interface can carry.
# Six octets come from /dev/urandom through od, never from $RANDOM. Returns 1
# and prints nothing when the argument is none of the three or the draw
# fails; nothing is logged.
mac_random() {
    local how="${1-local}" h first oui
    local LC_ALL=C
    # An argument that is given but empty is refused rather than read as the
    # default: it is usually a vendor lookup that returned nothing.
    [[ -n "$how" ]] || return 1
    h="$(od -An -N6 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')"
    [[ "$h" =~ ^[0-9a-f]{12}$ ]] || return 1
    case "$how" in
        local)  first=$(( (16#${h:0:2} | 0x02) & 0xfe )) ;;
        global) first=$((  16#${h:0:2} & 0xfc )) ;;
        *)
            oui="${how//[:.\- ]/}"
            oui="${oui,,}"
            [[ "$oui" =~ ^[0-9a-f]{6}$ ]] || return 1
            first=$(( 16#${oui:0:2} & 0xfe ))
            h="${oui}${h:6}"
            ;;
    esac
    printf '%02x:%s:%s:%s:%s:%s\n' "$first" "${h:2:2}" "${h:4:2}" "${h:6:2}" "${h:8:2}" "${h:10:2}"
}

# ── mac_get <iface> ───────────────────────────────────────────────────────────
# Print the interface's current address, lower case, or fail and print nothing.
mac_get() {
    local iface="${1:-}" mac=""
    [[ -n "$iface" && "$iface" != */* && -r "${_MAC_SYSFS}/${iface}/address" ]] || return 1
    read -r mac < "${_MAC_SYSFS}/${iface}/address" || [[ -n "$mac" ]] || return 1
    [[ -n "$mac" ]] || return 1
    printf '%s\n' "${mac,,}"
}

# ── mac_set <iface> <mac> ─────────────────────────────────────────────────────
# Take the link down, set the address, and read it back. The link is left
# DOWN: bringing it up is the caller's, since what "up" needs differs (rfkill,
# a monitor sibling, a network manager told to keep off).
#
# The read-back is the check that matters. A driver can accept the netlink
# request and keep its old address, and the next frame then goes out with the
# address the caller was trying to hide.
#
# Status, with nothing logged, so the caller words the failure:
#   0  the interface now has <mac>
#   1  <mac> is not six colon-separated hex octets, or is a group (multicast)
#      address, which no interface can be given (mac_is_unicast)
#   2  the link could not be brought down
#   3  the kernel rejected the address
#   4  it was accepted but the interface reports a different address
mac_set() {
    local iface="${1:-}" mac="${2:-}" now
    mac_is_unicast "$mac" || return 1
    _mac_root ip link set dev "$iface" down || return 2
    _mac_root ip link set dev "$iface" address "$mac" || return 3
    now="$(mac_get "$iface")" || return 4
    [[ "$now" == "${mac,,}" ]] || return 4
    return 0
}

# ── mac_set_ns <netns> <iface> <mac> ─────────────────────────────────────────
# mac_set for an interface that lives in another network namespace: the same
# steps and statuses through `ip -n <netns>`. The read-back comes from
# `ip -n <netns> -br link show`, because /sys/class/net shows only the
# caller's own namespace. Entering a namespace needs CAP_SYS_ADMIN, so the
# read-back runs as root too.
#
# Added for wifi-trainer (FA-wifi-trainer-004): its mac80211_hwsim radios are
# moved into per-network namespaces before their addresses are set.
#
# Status: 0-4 as mac_set, and
#   5  <netns> is not a name `ip netns` would have created (letters, digits,
#      '.', '_' and '-'; not '.' or '..', not starting with '-'), refused
#      before anything runs. `ip -n` opens /run/netns/<name> as given, so a
#      '/' would reach another path and '..' the directory above.
mac_set_ns() {
    local netns="${1:-}" iface="${2:-}" mac="${3:-}" now
    mac_is_unicast "$mac" || return 1
    [[ "$netns" =~ ^[A-Za-z0-9._-]+$ && "$netns" != . && "$netns" != .. && "$netns" != -* ]] || return 5
    _mac_root ip -n "$netns" link set dev "$iface" down || return 2
    _mac_root ip -n "$netns" link set dev "$iface" address "$mac" || return 3
    now="$(_mac_root ip -n "$netns" -br link show dev "$iface" 2>/dev/null | awk 'NR == 1 { print tolower($3) }')" || return 4
    [[ -n "$now" && "$now" == "${mac,,}" ]] || return 4
    return 0
}
