#!/usr/bin/env bash
#
# Emit the battery "tier" class suffix for eww's battery widgets:
# charging / critical / warning / low, or empty for the normal range.
#
# "charging" (green) means current is actually going in. Plugged in but
# held at the charge limit, or full, is the normal colour: with a limit on,
# "plugged in and above 80%" (what green used to mean) may never happen,
# and green while nothing charges would say the wrong thing. A battery at
# <=30 that's charging is "low" (amber) however empty it is: on its way up,
# but not fine yet, and never more alarming than the same level unplugged.
# One that's plugged in and NOT charging (a charger that can't keep up)
# keeps its low/warning/critical colour.
#
# Single source of truth for the charging / <=10 / <=20 / <=30 cascade
# that four widget classes share — the systray cell plus the popup icon,
# percent, and charge bar. That cascade used to be written out inline in
# eww.yuck four times; now the thresholds live only here.
#
# Reads the same /sys files as the battery-capacity and ac-online deflistens.
# Polled a little faster than battery-capacity (which is 30s) so plugging in
# reflects in the "charging" tier promptly. The popup's percent LABEL still comes
# from battery-info (upower); its tier COLOUR now comes from here. Those two
# percent sources are the same battery, so they agree except (at most) for a
# ~1% window right at a threshold crossing — cosmetic only.

set -uo pipefail

while true; do
    cap=$(cat /sys/class/power_supply/BAT*/capacity 2>/dev/null | head -1)
    ac=$(cat /sys/class/power_supply/A*/online 2>/dev/null | head -1)
    status=$(cat /sys/class/power_supply/BAT*/status 2>/dev/null | head -1)

    if   [[ -z $cap ]];                            then tier=""
    elif [[ $ac == 1 && $status == Charging ]]; then
        if (( cap <= 30 ));                         then tier="low"
        else                                             tier="charging"
        fi
    elif (( cap <= 10 ));                           then tier="critical"
    elif (( cap <= 20 ));                           then tier="warning"
    elif (( cap <= 30 ));                           then tier="low"
    else                                                 tier=""
    fi

    echo "$tier"
    sleep 5
done
