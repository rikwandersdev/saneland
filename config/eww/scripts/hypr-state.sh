#!/usr/bin/env bash
#
# Emit Hyprland state as JSON-per-line for eww's deflisten.
#
# Shape — one entry PER MONITOR (keyed by connector name) so each bar shows only
# its OWN screen. Each monitor owns a 12-workspace block: monitors sorted by id,
# rank r -> offset = r*12, so local tags 1..12 map to global workspaces
# off+1..off+12 (laptop 1-12, external 13-24; see hypr-workspace / local.lua).
#
#   {
#     "monitors": {
#       "eDP-1": {
#         "offset": 0,
#         "active": 1,                       // global active ws on this monitor
#         "focused": true,                   // this screen has keyboard focus
#         "tag_focused": [true,false,...],   // 12 elems: local tag k -> off+k == active
#         "tag_visible": [true,false,...],   // 12 elems: off+k populated, or == active
#         "windows": [ {"id","title","app_id","icon","icon_path","focused","on_tag"} ]
#       }, ...
#     }
#   }
#
# An Icon= line holds either a theme icon's name or a full path to a file, and eww
# takes those through different properties: `icon` is the name, `icon_path` the
# path, and the one that does not apply is "".
#
# Windows are those on the monitor's active workspace, in the creation order
# recorded in ~/.cache/hypr-window-order (append-on-open daemon). The one
# exception is a window whose button is being dragged over another screen's bar:
# it is listed there instead (HYPR_TASKBAR_GUEST_FILE).

set -uo pipefail
# shellcheck source=/dev/null
source "$HOME/.local/bin/hypr-lib.sh"

state_file=$HYPR_ORDER_FILE

# Build {"launchers": {NAME: Icon}, "classes": {StartupWMClass: Icon}} from the
# installed .desktop files. Resolves cases like Signal, where the Hyprland
# app_id is "signal" but the icon-theme name is "signal-desktop".
#
# The two are kept apart because a launcher named after the window's class is
# the better match: a Chrome app's window has the class
# "chrome-<id>-Default", which is its launcher's name, while its StartupWMClass
# is "crx_<id>". Both raw and lowercase keys are stored so lookup tolerates
# case drift. When a key occurs twice, the last directory wins.
#
# An icon name becomes a path when the user's own hicolor icons hold that icon
# but nothing has it at 16px (Chrome apps often lack it): eww shows a theme icon at the size
# it finds, so a 32px one comes out double size, while it does scale a file.
#
# One awk for all files, so it is cheap enough to repeat whenever a window
# opens — see refresh_icon_map.
build_icon_map() {
    local dir desktop files=()

    for dir in /usr/share/applications "$HOME/.local/share/applications" /usr/local/share/applications; do
        for desktop in "$dir"/*.desktop; do
            [[ -f $desktop && -r $desktop ]] && files+=("$desktop")
        done
    done
    (( ${#files[@]} )) || { echo '{"launchers":{},"classes":{}}'; return; }

    awk -v icons="${XDG_DATA_HOME:-$HOME/.local/share}/icons/hicolor" '
        function readable(file,    line, ok) {
            ok = (getline line < file) > 0
            close(file)
            return ok
        }
        function sized(icon,    n, i, sizes, file) {
            if (icon ~ /\// || readable(icons "/16x16/apps/" icon ".png") ||
                readable("/usr/share/icons/hicolor/16x16/apps/" icon ".png") ||
                readable(icons "/scalable/apps/" icon ".svg")) return icon
            n = split("24 32 48 64 128 256 512", sizes, " ")
            for (i = 1; i <= n; i++) {
                file = icons "/" sizes[i] "x" sizes[i] "/apps/" icon ".png"
                if (readable(file)) return file
            }
            return icon
        }
        function put(kind, key) {
            if (key == "") return
            print kind "\t" key "\t" icon
            print kind "\t" tolower(key) "\t" icon
        }
        function flush_entry() {
            if (icon != "") { icon = sized(icon); put("launchers", name); put("classes", wmclass) }
            icon = wmclass = ""
        }
        FNR == 1 {
            flush_entry()
            name = FILENAME
            sub(/.*\//, "", name)
            sub(/\.desktop$/, "", name)
        }
        { sub(/\r$/, "") }
        icon == ""    && /^Icon=/           { icon = substr($0, 6) }
        wmclass == "" && /^StartupWMClass=/ { wmclass = substr($0, 16) }
        END { flush_entry() }
    ' "${files[@]}" | jq -Rnc '
        reduce (inputs | split("\t")) as [$kind, $key, $icon]
            ({launchers: {}, classes: {}}; .[$kind][$key] = $icon)'
}

# Read the launchers again, so an app installed while the bar runs gets its icon
# too. Keeps the previous map if the new one comes out empty.
icon_map_json='{"launchers":{},"classes":{}}'
refresh_icon_map() {
    local map
    map=$(build_icon_map) && [[ -n $map ]] && icon_map_json=$map
}

refresh_icon_map

if [[ ! -S $HYPR_EVENT_SOCK ]]; then
    echo '{"monitors":{}}'
    exit 0
fi

emit() {
    local active clients monitors order_json guest="" guest_mon=""

    active=$(hypr_active_addr)
    clients=$(hyprctl -j clients 2>/dev/null) || clients='[]'
    monitors=$(hyprctl -j monitors 2>/dev/null) || monitors='[]'

    # Window creation order: the hypr-window-order daemon appends
    # "workspace_id<TAB>addr" per line — read it into a JSON array. Only the
    # address is taken (the workspace comes from hyprctl), and as a string, so
    # a malformed line can't make the JSON invalid — that froze the taskbar.
    order_json=$(awk -F'\t' 'BEGIN{print "["} NR>1{print ","} {printf "{\"addr\":\"%s\"}", $2} END{print "]"}' "$state_file" 2>/dev/null)
    [[ -z $order_json ]] && order_json='[]'

    { IFS=$'\t' read -r guest guest_mon < "$HYPR_TASKBAR_GUEST_FILE"; } 2>/dev/null

    # One state object per monitor (keyed by connector name). offset = rank*12,
    # so a monitor's local tags 1..12 are global workspaces off+1..off+12. The
    # bar opened with --arg mon=<name> reads hypr.monitors[mon]. `windows` is
    # pre-filtered to the monitor's active workspace (so every entry is shown).
    jq -nc \
       --argjson clients "$clients" \
       --argjson monitors "$monitors" \
       --argjson order "$order_json" \
       --argjson icon_map "$icon_map_json" \
       --argjson per "$HYPR_WS_PER_MON" \
       --arg active "$active" \
       --arg guest "$guest" --arg guest_mon "$guest_mon" '
        ($clients | map({(.address): .}) | add // {}) as $by_addr
        # A minimized window sits on `special:min<tag>` (see hypr-minimize);
        # it still belongs to — and keeps visible — the tag it came from.
        | def min_origin: (.workspace.name | capture("^special:min(?<n>[0-9]+)$")? | .n | tonumber) // null;
          ($clients | map(.workspace.id, min_origin) | map(select(. != null)) | unique) as $populated
        | {
            monitors: (
              ($monitors | sort_by(.id) | to_entries) | map(
                (.key * $per) as $off
                | .value as $m
                | ($m.activeWorkspace.id) as $act
                | {
                    key: $m.name,
                    value: {
                      offset: $off,
                      active: $act,
                      focused: $m.focused,
                      tag_focused: ([range(1; $per + 1)] | map(($off + .) == $act)),
                      tag_visible: ([range(1; $per + 1)] | map(
                          ($off + .) as $g | ($g == $act) or ($populated | any(. == $g)))),
                      windows: ($order | map(
                          ($by_addr[.addr] // null) as $c
                          | if $c == null then empty
                            elif $c.address == $guest and $m.name != $guest_mon then empty
                            elif $c.address != $guest and $c.workspace.id != $act and ($c | min_origin) != $act then empty
                            else ($c.class | ascii_downcase) as $lower
                            | ($icon_map.launchers[$c.class] // $icon_map.launchers[$lower]
                               // $icon_map.classes[$c.class] // $icon_map.classes[$lower]
                               // $c.class) as $icon
                            | ($icon | startswith("/")) as $is_path
                            | {
                              id: $c.address,
                              title: $c.title,
                              app_id: $c.class,
                              icon: (if $is_path then "" else $icon end),
                              icon_path: (if $is_path then $icon else "" end),
                              focused: ($c.address == $active),
                              minimized: (($c | min_origin) != null),
                              on_tag: true
                            } end))
                    }
                  }
              ) | from_entries
            )
          }
    ' 2>/dev/null
}

# Initial emit
emit

# Listen for events that change the state.
#
# The killable form (hypr_events_open) matters most here of all the listeners:
# an orphaned copy keeps writing the same eww variables as its replacement, and
# the bars flicker between two writers.
hypr_events_open

while IFS= read -r line <&3; do
    case "$line" in
        openwindow*) refresh_icon_map; emit ;;
        closewindow*|movewindow*|activewindow*|workspace*|moveworkspace*|focusedmon*|renameworkspace*|windowtitle*|"custom>>window-order"*) emit ;;
    esac
done
