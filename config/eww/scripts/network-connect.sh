#!/usr/bin/env bash
#
# Connect to / disconnect from a wifi network. Decision flow:
#   - already active for this SSID  -> `nmcli connection down` (disconnect)
#   - saved profile for this SSID   -> `nmcli connection up` (use stored creds)
#   - new, open                     -> `nmcli device wifi connect`
#   - new, secured (WPA/WPA2)       -> rofi prompts for password, then connect
#   - new, enterprise (802.1X/EAP)  -> delegate to nm-connection-editor (notify)
#
# Per-SSID transient state file under $XDG_RUNTIME_DIR/network-wifi-state/
# (hashed SSID), read by network-state.sh on each emit and surfaced as
# device.state in the JSON. Same convention as bluetooth-device.sh.
#
# Stale connecting/disconnecting markers on OTHER networks are wiped on
# each click so a click on B drops B's spinner once A's attempt is
# abandoned (mirrors the bluetooth click flow). Error markers persist
# until the next click or a popup re-open.

set -uo pipefail

ssid=${1:?missing SSID}
source "${BASH_SOURCE[0]%/*}/network-lib.sh"

state_dir=$net_wifi_state_dir
mkdir -p "$state_dir"

my_hash=$(ssid_hash "$ssid")
marker=$state_dir/$my_hash

# Clear stale state files on other networks.
clear_other_markers "$state_dir" "$my_hash"

# Look up SSID's current state.
# The name is read last and unescaped (nm_unescape, network-lib.sh), so an SSID
# with a colon in it matches itself. Security is the first listed AP's.
active=false found=false security=""
while IFS=':' read -r in_use sec name; do
    nm_unescape "$name"
    [[ $REPLY == "$ssid" ]] || continue
    [[ $in_use == "*" ]] && active=true
    $found || { security=$sec; found=true; }
done < <(nmcli -t -f IN-USE,SECURITY,SSID device wifi list 2>/dev/null)

saved=false
while IFS=':' read -r type name; do
    nm_unescape "$name"
    [[ $type == 802-11-wireless && $REPLY == "$ssid" ]] && { saved=true; break; }
done < <(nmcli -t -f TYPE,NAME connection show 2>/dev/null)

# Decide what to run.
if $active; then
    cmd=(nmcli connection down "$ssid")
    echo disconnecting > "$marker"
elif $saved; then
    cmd=(nmcli connection up "$ssid")
    echo connecting > "$marker"
elif [[ -z $security || $security == "--" ]]; then
    cmd=(nmcli device wifi connect "$ssid")
    echo connecting > "$marker"
elif [[ $security == *"802.1X"* || $security == *"EAP"* ]]; then
    notify-send -a "Network" "Enterprise wifi" \
        "Use Network Settings to configure 802.1X / EAP networks." 2>/dev/null
    exit 1
else
    # WPA/WPA2 — prompt password via rofi-dmenu (-password masks input).
    # rofi -dmenu reads candidates from stdin; for a password input we
    # have none, so feed /dev/null and rely on user typing. -password
    # masks the input. rofi exits non-zero on Esc.
    pw=$(rofi -dmenu -password -p "Password for $ssid" 2>/dev/null </dev/null)
    # rofi exits non-zero on Esc; rolling that back means no spinner ever
    # appeared, which is what we want.
    [[ -z $pw ]] && exit 0
    cmd=(nmcli device wifi connect "$ssid" password "$pw")
    echo connecting > "$marker"
fi

# Kick the state script so the connecting indicator shows up
# immediately (vs waiting up to 300ms for the next poll tick).
kick_state network

# Run nmcli in the background — connect can take 5-15s. On success the
# active flag flips and network-state.sh's emit clears the marker; on
# failure we leave an "error" marker for the popup.
(
    attempt "$marker" "${cmd[@]}"
    kick_state network
) &
disown
