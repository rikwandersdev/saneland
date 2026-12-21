#!/usr/bin/env bash
#
# saneland — lid guard. Installed to /etc/greetd/saneland-lid-guard and run as
# root by saneland-lid-guard.service (both by greeter/install.sh).
#
# Holds logind's handle-lid-switch inhibitor, so a shut lid doesn't suspend the
# laptop, EXCEPT once the lid has been shut with no external display attached
# for GRACE seconds. Then it lets go and logind suspends, at once: logind keeps
# re-judging a lid that stays shut (see below).
#
# The grace period is for carrying the laptop: shut it and dock it within the
# grace period and it never sleeps; undock with the lid shut and open it in
# another room within the grace period and it is still awake. Left shut and
# alone longer than that — in a bag — it sleeps. Opening the lid, or an external
# display turning up, starts it over.
#
# Shut and alone for LOCK_AFTER seconds also locks every session (hypridle's
# lock_cmd answers logind's Lock signal with hyprlock): without that, opening
# the lid during the grace period would land on an unlocked desktop. The few
# seconds' wait is so a dock re-training its link, or a monitor switching
# inputs — both read as unplugged for a moment — doesn't lock a docked laptop.
#
# Hyprland's idle suspend (hypridle) is not an inhibited path and still applies.
#
# WHY LOGIND NEEDS THE HELP. Its own rule sounds the same — HandleLidSwitchDocked
# defaults to `ignore` — but "docked" there means an external connector that is
# connected AND enabled, i.e. one a compositor is driving right now. And logind
# doesn't judge the lid once, when it closes: for as long as it stays shut it
# asks again on every pass of its event loop. So the answer has to hold at every
# instant, and it doesn't:
#
#   - log out with the lid shut: Hyprland switches its outputs off on the way
#     down, a second or two before the greeter's Hyprland switches them on
#     again. In between there is no enabled external display, logind sees
#     "lid shut, not docked", and the laptop is asleep before the login screen
#     ever draws.
#   - log in: the same gap from the other side, greeter out, session in.
#
# The compositors can't cover a gap in which neither of them is running, and an
# inhibitor taken by a session is ignored once that session stops being the
# active one. A system service has no session, which logind counts as always
# active — hence this, and holding throughout rather than only while docked.
#
# "Attached" is the connector's hotplug status, which survives the display
# being switched off or put to sleep; "enabled" is the part that doesn't.

set -u

external_attached() {
    local c name
    for c in /sys/class/drm/card*-*; do
        name=${c##*/}
        name=${name#card*-}
        case $name in
            eDP-*|LVDS-*|DSI-*|Writeback-*|Virtual-*) continue ;;
        esac
        [[ $(cat "$c/status" 2>/dev/null) == connected ]] && return 0
    done
    return 1
}

holder=""

hold() {
    [[ -n $holder ]] && kill -0 "$holder" 2>/dev/null && return
    systemd-inhibit --what=handle-lid-switch --mode=block \
        --who=saneland --why="External display attached" \
        sleep infinity &
    holder=$!
}

# systemd-inhibit ignores SIGTERM and waits for its command, so the lock goes
# when the `sleep` does.
release() {
    [[ -z $holder ]] && return
    pkill -P "$holder" 2>/dev/null
    wait "$holder" 2>/dev/null
    holder=""
}

lid_shut() {
    local f
    for f in /proc/acpi/button/lid/*/state; do
        [[ -r $f ]] || continue
        [[ $(<"$f") == *closed* ]]
        return
    done
    return 1 # no ACPI lid: a desktop, never shut
}

GRACE=300      # seconds shut and alone before the laptop may sleep
LOCK_AFTER=5   # seconds shut and alone before the sessions are locked

alone_since="" # when the lid was last found shut with nothing attached
locked=""

sync() {
    if ! lid_shut || external_attached; then
        alone_since=""
        locked=""
        hold
        return
    fi
    local now=$SECONDS
    [[ -z $alone_since ]] && alone_since=$now
    if [[ -z $locked ]] && (( now - alone_since >= LOCK_AFTER )); then
        loginctl lock-sessions
        locked=1
    fi
    (( now - alone_since >= GRACE )) && release
}

# No TERM trap: bash would sit on it until the `read` below returns. Untrapped,
# `systemctl stop` kills the whole control group, the `sleep` with it.

sync
# One line per drm uevent (a hotplug is one), and otherwise a look every
# second: the lid sends no uevent, so it is only ever seen by asking. `read`
# fails with >128 on timeout and with 1 on EOF — udevadm gone — and then
# systemd restarts the lot.
while true; do
    read -r -t 1 _ <&3
    rc=$?
    (( rc == 0 || rc > 128 )) || { release; exit 1; }
    sync
done 3< <(udevadm monitor --udev --subsystem-match=drm)
