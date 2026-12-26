#!/usr/bin/env bash
#
# Toggle (or set) an eww UI-preference variable. Persists the choice to a
# state file under XDG_STATE_HOME and pushes it to the running eww
# instance so the bar updates instantly. The state file is read back at
# startup by eww-pref-state.sh.
#
# Usage: eww-pref-toggle.sh <name> [true|false]
#   <name>        preference key — also the eww var name and state filename
#   [true|false]  set explicitly (used by the checkbox); omit to flip

set -uo pipefail

name=${1:?usage: eww-pref-toggle.sh <name> [true|false]}
state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/eww"
state_file="$state_dir/$name"
mkdir -p "$state_dir"

if [[ ${2:-} == true || ${2:-} == false ]]; then
    next=$2
else
    current=true
    [[ -r $state_file ]] && current=$(<"$state_file")
    [[ $current == true ]] && next=false || next=true
fi

printf '%s\n' "$next" > "$state_file"
eww update "$name=$next"

# Some prefs show or hide a line in the popup they're clicked in. The popup
# hangs from the bottom of the screen, so it resizes at the top: the row stays
# under the mouse, but GTK remembers the mouse by its distance from the
# popup's top and thinks it's on another row until it moves. The next click
# would toggle that one. So make the compositor send the position again.
#
# wlrctl (optional) does it with a real 1px nudge and back. Without it, have
# Hyprland move the cursor to where it already is: clicks then land right, but
# that motion comes without the wl_pointer.frame GTK waits for, so the hover
# highlight stays on the wrong row until the mouse moves.
#
# Twice, in case eww is slow to resize; in the background, as eww waits for
# this script.
refresh_pointer() {
    if command -v wlrctl >/dev/null; then
        wlrctl pointer move 1 0 && wlrctl pointer move -1 0
    elif command -v hyprctl >/dev/null; then
        hyprctl dispatch 'hl.dsp.cursor.move(hl.get_cursor_pos())'
    fi
}
(
    for delay in 0.1 0.25; do
        sleep "$delay"
        refresh_pointer
    done
) >/dev/null 2>&1 &
