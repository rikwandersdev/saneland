#!/usr/bin/env bash
#
# A press on a taskbar button: act on it as a click, or as a drag that moves
# the button to where it is dropped.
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
HOVER_TRIES=15    # x POLL_S: how long a flick's drop target gets to report itself

: > "$hover_file"

reorder="$HOME/.local/bin/hypr-reorder-window"

# The dragged window's line in the order file, to go back to on a cancel.
order_line()  { awk -F'\t' -v a="$addr" '$2 == a { print NR; exit }' "$HYPR_ORDER_FILE"; }
order_count() { wc -l < "$HYPR_ORDER_FILE"; }
from=$(order_line)
count=$(order_count)

dragging=false
end_drag() {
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

put_back() {
    local target
    # A window opened or closed meanwhile: line numbers mean something else now.
    [[ -n $from && $(order_count) == "$count" ]] || return 0
    target=$(awk -F'\t' -v n="$from" 'NR == n { print $2 }' "$HYPR_ORDER_FILE")
    [[ -z $target || $target == "$addr" ]] || "$reorder" onto "$addr" "$target"
}

state=""
while (( SECONDS < GIVE_UP_S )); do
    state=""
    [[ -r $state_file ]] && { read -r state < "$state_file"; } 2>/dev/null
    case "$state" in
        drag)
            if [[ $dragging == false ]]; then
                dragging=true
                : > "$hover_file"
                eww update taskbar-dragging="$addr"
            fi
            follow
            ;;
        click|drop|cancel) break ;;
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
        follow
        # No hover yet: a flick. Wait for the first one, and only for that, so
        # moving the pointer on after the drop doesn't drag the button along.
        for (( i = 0; i < HOVER_TRIES; i++ )); do
            [[ $live == true ]] && break
            sleep "$POLL_S"
            follow
        done
        ;;
    cancel|"") put_back ;;
esac
