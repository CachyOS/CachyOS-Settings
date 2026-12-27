#!/usr/bin/env bash
# CachyOS bug reporting shell script.  This shell
# script will generate a log file named "cachyos-bug-report.log".

set -euo pipefail

LOG_FILENAME="${LOG_FILENAME:-"cachyos-bugreport.log"}"
OLD_LOG_FILENAME=cachyos-bugreport.log.old

ask_yes_no(){
    local question="${1}"
    local answer=""
    while ! printf '%s' "${answer}" | grep -q '^\([Yy]\(es\)\?\|[Nn]\(o\)\?\)$'; do
        printf '%s' "${question} [Y]es/[N]o: "
        read -r answer
    done

    if printf '%s' "${answer}" | grep -q '^[Nn]\(o\)\?$'; then
        return 1
    fi
}

check_root(){
    # Check that we are root, required for dmesg
    if [ "$(id -u)" -ne 0 ]; then
        echo "ERROR: Please run $(basename "$0") as root." >&2
        exit 1
    fi
}


# move any old log file
check_oldlog() {
    if [ -f "$LOG_FILENAME" ]; then
        mv "$LOG_FILENAME" "$OLD_LOG_FILENAME"
    fi
}


check_wpermission() {
    if ! touch "$LOG_FILENAME" 2>/dev/null; then
        cat << EOF >&2

ERROR: Working directory is not writable; please cd to a directory
       where you have write permission so that the $LOG_FILENAME
       file can be written.

EOF
        exit 1
    fi
}

get_installed_packages() {
    if [ -e /var/lib/pacman/sync/cachyos-v4.db ]; then
        pacman -Ss | grep --color=never "^cachyos-v4/.*\[installed\]" || true
    elif [ -e /var/lib/pacman/sync/cachyos-v3.db ]; then
        pacman -Ss | grep --color=never "^cachyos-v3/.*\[installed\]" || true
    elif [ -e /var/lib/pacman/sync/cachyos-znver4.db ]; then
        pacman -Ss | grep --color=never "^cachyos-znver4/.*\[installed\]" || true
    else
        echo "znver4, v4 or v3 repositories are not used"
    fi
}

bugreport() {
    echo "Starting with bugreport"

    cat << EOF >"$LOG_FILENAME"
____________________________________________
Start of CachyOS bug report log file. Please send this report,
along with a description of your bug, to CachyOS.

Date: $(date)
uname: $(uname -a)
cmdline: $(cat /proc/cmdline)
____________________________________________
Getting hardware information

$(inxi -Farz)
____________________________________________
Getting scheduler information

sched-ext:
$(grep -R "" /sys/kernel/sched_ext/ 2>/dev/null || echo "sched_ext not available")

$(journalctl --output cat -k | grep -i scheduler || true)
____________________________________________
dmesg

$(dmesg)
____________________________________________
journalctl of current boot

$(journalctl -b -p 4..1)
____________________________________________
journalctl of previous boot

$(journalctl -b -1 -p 4..1 2>/dev/null || echo "No previous boot log available")
____________________________________________
Installed packages

$(get_installed_packages)
____________________________________________
EOF
}

redact() {
    echo "Redacting personal information..."

    local sed_args=()

    # Escape a literal string for use in a sed pattern (] must be first in class)
    sed_escape() { printf '%s\n' "$1" | sed 's/[][\\.^$*|]/\\&/g'; }

    # Redact hostname (appears in uname, dmesg, journalctl)
    local hn
    hn="$(hostname)"
    if [[ "$hn" != "cachyos" ]]; then
        sed_args+=(-e "s|\b$(sed_escape "$hn")\b|<hostname-redacted>|g")
    fi

    # Redact real username and home directory (SUDO_USER is set when run via sudo)
    local real_user="${SUDO_USER:-}"
    if [ -n "$real_user" ] && [ "$real_user" != "root" ]; then
        local escaped_user
        escaped_user=$(sed_escape "$real_user")
        sed_args+=(-e "s|/home/${escaped_user}\b|<home-dir-redacted>|g")
        sed_args+=(-e "s|\b${escaped_user}\b|<username-redacted>|g")
    fi

    # Redact SSIDs, also from the saved connections because nmcli needs a running NetworkManager
    local ssid
    while IFS= read -r ssid; do
        # \b never matches next to a symbol
        ssid="$(sed_escape "$ssid" | sed -E 's/^\w/\\b&/; s/\w$/&\\b/')"
        sed_args+=(-e "s|$ssid|<ssid-redacted>|g")
    done < <(nmcli -t -f name,type c 2>/dev/null | sed -nE 's/(.*)\:.*wireless/\1/p' || true
        grep -ls '^\[wifi\]' /{etc,run}/NetworkManager/system-connections/* | xargs -rd '\n' sed -nE 's/^(id|ssid)=(.+)/\2/p')

    # Redact IPv4 addresses (inxi -z handles its own output; this covers dmesg/journal)
    sed_args+=(-e 's/\b\([0-9]\{1,3\}\.\)\{3\}[0-9]\{1,3\}\b/<ipv4-redacted>/g')

    # Redact IPv6 addresses, the shortened ones only if they are global, private or link-local
    sed_args+=(-e 's/\b\([0-9a-fA-F]\{1,4\}\:\)\{7\}[0-9a-fA-F]\{1,4\}\b/<ipv6-redacted>/g')
    sed_args+=(-e 's/\b[23f][0-9a-f]\{3\}\(:[0-9a-f]\{1,4\}\)*::[0-9a-f:]*/<ipv6-redacted>/gI')

    # Redact MAC addresses (fallback for anything inxi -z may have missed)
    sed_args+=(-e 's/\b\([0-9a-fA-F]\{2\}:\)\{5\}[0-9a-fA-F]\{2\}\b/<mac-address-redacted>/g')

    # Redact email addresses
    sed_args+=(-e 's/[a-zA-Z0-9._%+-]\+@[a-zA-Z0-9.-]\+\.[a-zA-Z]\{2,\}/<email-address-redacted>/g')

    # Redact UUIDs
    sed_args+=(-e 's/[0-9a-fA-F]\{8\}-\([0-9a-fA-F]\{4\}-\)\{3\}[0-9a-fA-F]\{12\}/<uuid-redacted>/g')

    # Redact some irrelevant files quoted and prefixed with file://, such as those output by xdg-desktop-portal-kde
    sed_args+=(-e 's/\"file:\/\/[^"]\+\"/\"file:\/\/<file-redacted>\"/g')

    # Single sed pass for all substitutions
    sed -i "${sed_args[@]}" "$LOG_FILENAME"
}

upload() {
    if ask_yes_no 'Do you want to upload this log to https://paste.cachyos.org?'; then
        echo "Uploading Log"
        paste-cachyos "$LOG_FILENAME"
    else
        echo "Not uploading Log"
    fi

}

check_root
check_oldlog
check_wpermission
bugreport
redact
upload
