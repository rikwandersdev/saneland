#!/usr/bin/env bash
#
# A press on a taskbar button: act on it as a click, or as a drag that moves
# the button to where it is dropped — along its row, or onto another screen's
# bar, which moves the window to that screen, or to a screen's edge or corner,
# which snaps the window there as dragging it by its title bar does.
#
#   taskbar-press.sh ADDR focus|minimize|restore
#
# ADDR is the button's window, and the second argument what a click does. eww
# runs onclick on the PRESS, so this waits to hear how the press ends:
# hypr/lua/taskbar-drag.lua writes that to taskbar-press in the runtime dir.
#
# While a drag lasts the row rearranges itself under the pointer: the dragged
# button takes the place of each button it is moved onto, and a drag let go away
# from the bar puts it back. Which button the pointer is on comes from their
# :onhover, which keeps its window's address in taskbar-hover.
#
# GTK normally holds the pointer on the pressed button until the release, so no
# other button would report a hover. Setting taskbar-dragging rebuilds the row
# (see the `for` in taskbar.yuck), and with the pressed button gone so is the
# hold. A flick can be over before that; the button it ended on then reports
# itself just after the release.
#
# Another screen's bar is another surface, and Hyprland keeps the pointer on the
# pressed SURFACE until the release, with no way around it. So over there the
# button is only shown at the end of the row (HYPR_TASKBAR_GUEST_FILE; the
# window itself stays put), and it takes the place of the button under the
# pointer once it is dropped.
#
# Run it in the background from yuck: eww kills a command after 200ms.

set -uo pipefail
# shellcheck source=/dev/null
source "$HOME/.local/bin/hypr-lib.sh"

addr=${1:?missing window address}
click=${2:?missing click action}

run=${XDG_RUNTIME_DIR:-/tmp}
state_file=$run/taskbar-press
hover_file=$run/taskbar-hover

POLL_S=0.02
GIVE_UP_S=65      # a little past taskbar-drag.lua's own limit
HOVER_TRIES=15    # x POLL_S: how long a drop's target gets to report itself

: > "$hover_file"
: > "$run/taskbar-held"             # tells taskbar-drag.lua this is a window's button
rm -f "$HYPR_TASKBAR_GUEST_FILE"    # in case an earlier drag was killed

reorder="$HOME/.local/bin/hypr-reorder-window"

# The dragged window's line in the order file, to go back to on a cancel.
order_line()  { awk -F'\t' -v a="$addr" '$2 == a { print NR; exit }' "$HYPR_ORDER_FILE"; }
order_count() { wc -l < "$HYPR_ORDER_FILE"; }
from=$(order_line)
count=$(order_count)

dragging=false
end_drag() {
    if [[ -e $HYPR_TASKBAR_GUEST_FILE ]]; then
        rm -f "$HYPR_TASKBAR_GUEST_FILE"
        hypr_taskbar_redraw
    fi
    [[ $dragging == true ]] && eww update taskbar-dragging=""
    dragging=false
}
trap end_drag EXIT

# Take the place of the button under the pointer, if that is a new one. After
# such a move the pointer can still be over the same button, when that is the
# wider of the two; it counts again only once the pointer has been elsewhere,
# or the two would keep swapping.
last=$addr
live=false    # has a button reported a hover during this drag?
follow() {
    local target=""
    { read -r target < "$hover_file"; } 2>/dev/null
    [[ -n $target ]] || return 0
    live=true
    [[ $target != "$last" ]] || return 0
    last=$target
    [[ $target == "$addr" ]] || "$reorder" onto "$addr" "$target"
}

# show_on MON HOME — list the button in the bar of screen MON.
shown=""
show_on() {
    [[ $1 != "${shown:-$2}" ]] || return 0
    shown=$1
    last=""
    if [[ $1 == "$2" ]]; then
        rm -f "$HYPR_TASKBAR_GUEST_FILE"
        hypr_taskbar_redraw
    else
        : > "$hover_file"
        printf '%s\t%s\n' "$addr" "$1" > "$HYPR_TASKBAR_GUEST_FILE"
        "$reorder" last "$addr"
    fi
}

# move_to MON — the drop on another screen's bar: the place in the row first,
# while the button is still only shown there, then the window.
move_to() {
    local ws row target i name
    ws=$(hyprctl -j monitors | jq -r --arg m "$1" '.[] | select(.name == $m) | .activeWorkspace.id')
    [[ $ws =~ ^[0-9]+$ ]] || { put_back; return; }    # the screen is gone

    # Hyprland looks again at what is under the pointer only when that moves, so
    # move it to where it already is.
    hyprctl eval 'local c = hl.get_cursor_pos(); hl.dispatch(hl.dsp.cursor.move({ x = c.x, y = c.y }))' >/dev/null
    # Only a button of that row counts: after a flick the file can still name
    # one of the row the drag came from.
    row=$(hyprctl -j clients | jq -r --argjson ws "$ws" '
        .[] | select(.workspace.id == $ws or .workspace.name == "special:min\($ws)") | .address')
    for (( i = 0; i < HOVER_TRIES; i++ )); do
        target=""
        { read -r target < "$hover_file"; } 2>/dev/null
        [[ $target == "$addr" ]] && break
        if [[ -n $target ]] && grep -qxF -- "$target" <<<"$row"; then
            "$reorder" onto "$addr" "$target"
            break
        fi
        sleep "$POLL_S"
    done

    # A minimized window stays minimized, on the new screen (see hypr-minimize).
    # Any other gets the focus, which also raises it above what is there.
    name=$(hypr_client "$addr" | jq -r '.workspace.name')
    if [[ $name == special:min* ]]; then
        jq -nc --arg a "$addr" --arg w "special:min$ws" '[{addr: $a, ws: $w}]' | hypr_move_silently
    else
        jq -nc --arg a "$addr" --arg w "$ws" '[{addr: $a, ws: $w}]' | hypr_move_silently
        hypr_focus_window "$addr"
    fi
}

put_back() {
    local target
    # A window opened or closed meanwhile: line numbers mean something else now.
    [[ -n $from && $(order_count) == "$count" ]] || return 0
    target=$(awk -F'\t' -v n="$from" 'NR == n { print $2 }' "$HYPR_ORDER_FILE")
    [[ -z $target || $target == "$addr" ]] || "$reorder" onto "$addr" "$target"
}

state="" mon="" home=""
while (( SECONDS < GIVE_UP_S )); do
    state=""
    [[ -r $state_file ]] && { read -r state mon home < "$state_file"; } 2>/dev/null
    case "$state" in
        drag)
            if [[ $dragging == false ]]; then
                dragging=true
                : > "$hover_file"
                eww update taskbar-dragging="$addr"
            fi
            show_on "$mon" "$home"
            [[ $mon == "$home" ]] && follow
            ;;
        click|drop|snap|cancel) break ;;
    esac
    sleep "$POLL_S"
done

case "$state" in
    click)
        case "$click" in
            focus)    hypr_focus_window "$addr" ;;
            minimize) "$HOME/.local/bin/hypr-minimize" "$addr" ;;
            restore)  "$HOME/.local/bin/hypr-minimize" restore "$addr" ;;
            *) echo "taskbar-press: unknown click action '$click'" >&2; exit 1 ;;
        esac
        ;;
    drop)
        show_on "$mon" "$home"
        if [[ $mon != "$home" ]]; then
            move_to "$mon"
            exit 0
        fi
        follow
        # No hover yet: a flick. Wait for the first one, and only for that, so
        # moving the pointer on after the drop doesn't drag the button along.
        for (( i = 0; i < HOVER_TRIES; i++ )); do
            [[ $live == true ]] && break
            sleep "$POLL_S"
            follow
        done
        ;;
    snap)
        put_back
        hyprctl eval "taskbar_drop('$addr')" >/dev/null
        ;;
    cancel|"") put_back ;;
esac
