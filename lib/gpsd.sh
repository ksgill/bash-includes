#!/usr/bin/env bash
# gpsd.sh — what a host's gpsd is configured to do, and whether it runs.
# Part of the bash-includes library. Source this file; do not execute it.
#
# Mechanism only: how to read /etc/default/gpsd (the file Debian's unit loads
# as EnvironmentFile), which device gpsd opens, which options it was given,
# and whether the daemon is there. Three scripts read that file and each
# parsed it its own way (sys-bld writes it, gps-time-sync and gps-hold's
# deploy read it); this module is the one parser. What to do with an answer —
# refuse to run without -n, warn, write the file — is the caller's.
#
# The file is shell syntax by convention (KEY="value") but is never sourced
# here: a value is read by regex, last assignment wins, surrounding quotes
# removed, a trailing comment outside the quotes dropped. Nothing is
# expanded, so a $ in a value comes back as a $.
#
#   gpsd_default_get <key>     the value of KEY= in the defaults file; 1 when
#                              the file is unreadable or the key is absent
#   gpsd_device                the first word of DEVICES; 1 when none
#   gpsd_device_name           its basename — what gpsd puts in the chrony
#                              socket name /run/chrony.clk.<name>.sock; 1 when none
#   gpsd_options               GPSD_OPTIONS as written (quotes removed); 1 when absent
#   gpsd_option_present <opt>  0 when GPSD_OPTIONS carries <opt> in either
#                              spelling (-n or --nowait): a long option as a
#                              word, a short one as a word or inside a bundle
#                              (-nG has -n); an option's argument word (the
#                              4800 of -s 4800) is never an option
#   gpsd_installed             0 when the gpsd package is installed (dpkg ii)
#   gpsd_active                0 when gpsd.socket or gpsd.service is active or a
#                              gpsd process exists (the packaged unit is
#                              socket-activated: the socket counts as running)
#
# GPSD_DEFAULTS names the file (default /etc/default/gpsd); tests point it
# elsewhere. gpsd(8) is the reference for the options; this module knows which
# short options take an argument (-D -F -f -P -S -s) so that a bundle is read
# correctly, and nothing else about them.

GPSD_DEFAULTS="${GPSD_DEFAULTS:-/etc/default/gpsd}"

gpsd_default_get() {
    local key="${1:-}" line value
    [[ -n "$key" && -r "$GPSD_DEFAULTS" ]] || return 1
    line="$(grep -E "^[[:space:]]*(export[[:space:]]+)?${key}=" -- "$GPSD_DEFAULTS" | tail -1)" || true
    [[ -n "$line" ]] || return 1
    value="${line#*=}"
    case "$value" in
        \"*) value="${value#\"}"; value="${value%%\"*}" ;;
        \'*) value="${value#\'}"; value="${value%%\'*}" ;;
        *)   value="${value%%#*}"; value="${value%"${value##*[![:space:]]}"}" ;;
    esac
    printf '%s\n' "$value"
}

gpsd_device() {
    local devices first
    devices="$(gpsd_default_get DEVICES)" || return 1
    read -r first _ <<< "$devices" || true
    [[ -n "$first" ]] || return 1
    printf '%s\n' "$first"
}

gpsd_device_name() {
    local dev
    dev="$(gpsd_device)" || return 1
    basename -- "$dev"
}

gpsd_options() {
    gpsd_default_get GPSD_OPTIONS
}

# The two spellings of each option this module knows, from gpsd(8).
_gpsd_option_alias() {
    case "$1" in
        -n|--nowait)     printf -- '-n --nowait' ;;
        -b|--readonly)   printf -- '-b --readonly' ;;
        -p|--passive)    printf -- '-p --passive' ;;
        -G|--listenany)  printf -- '-G --listenany' ;;
        -r|--badtime)    printf -- '-r --badtime' ;;
        -s|--speed)      printf -- '-s --speed' ;;
        -f|--framing)    printf -- '-f --framing' ;;
        -N|--foreground) printf -- '-N --foreground' ;;
        -D|--debug)      printf -- '-D --debug' ;;
        -F|--sockfile)   printf -- '-F --sockfile' ;;
        -P|--pidfile)    printf -- '-P --pidfile' ;;
        -S|--port)       printf -- '-S --port' ;;
        *)               printf '%s' "$1" ;;
    esac
}

gpsd_option_present() {
    local want="${1:-}" opts word letter skip=0 short="" long=""
    [[ -n "$want" ]] || return 1
    opts="$(gpsd_options)" || return 1
    read -r short long <<< "$(_gpsd_option_alias "$want")"
    [[ "$short" == --* ]] && { long="$short"; short=""; }
    for word in $opts; do
        if (( skip )); then skip=0; continue; fi
        case "$word" in
            --*)
                [[ -n "$long" && "${word%%=*}" == "$long" ]] && return 0
                case "${word%%=*}" in --speed|--framing|--debug|--sockfile|--pidfile|--port)
                    [[ "$word" == *=* ]] || skip=1 ;;
                esac ;;
            -?*)
                # A bundle of short options; the ones that take an argument
                # end the bundle and consume the next word (or the rest).
                letter="${word#-}"
                while [[ -n "$letter" ]]; do
                    [[ -n "$short" && "$short" == "-${letter:0:1}" ]] && return 0
                    case "${letter:0:1}" in
                        D|F|f|P|S|s)
                            [[ -z "${letter:1}" ]] && skip=1
                            letter="" ;;
                        *) letter="${letter:1}" ;;
                    esac
                done ;;
        esac
    done
    return 1
}

gpsd_installed() {
    dpkg -l gpsd 2>/dev/null | grep -q '^ii'
}

gpsd_active() {
    systemctl is-active --quiet gpsd.socket 2>/dev/null \
        || systemctl is-active --quiet gpsd.service 2>/dev/null \
        || pgrep -x gpsd >/dev/null 2>&1
}
