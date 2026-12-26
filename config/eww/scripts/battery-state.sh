#!/usr/bin/env python3
"""
Battery + power-profile state stream for the eww battery popup.

Polls `upower` every 5s and emits a single JSON line per tick, suitable
for an eww `deflisten`. The popup is short-lived, so the 5s cadence is
plenty fast (and saves power vs faster polling).

If `powerprofilesctl` isn't installed/running, `profile_available` is
false and the popup hides its profile section.
"""
import glob
import json
import os
import re
import shutil
import subprocess
import sys
import time


def upower_info():
    try:
        paths = subprocess.check_output(["upower", "-e"], text=True)
        bat = next((p.strip() for p in paths.splitlines() if "BAT" in p), None)
        if not bat:
            return {}
        raw = subprocess.check_output(["upower", "-i", bat], text=True)
    except Exception:
        return {}
    out = {}
    for line in raw.splitlines():
        m = re.match(r"\s+([\w\- ]+?):\s+(.+)$", line)
        if m:
            out[m.group(1).strip()] = m.group(2).strip()
    return out


def format_duration(raw):
    """'2.3 hours' / '45.0 minutes' / '' → '2h 18m' / '45m' / ''."""
    if not raw:
        return ""
    m = re.match(r"([\d.]+)\s+(\w+)", raw)
    if not m:
        return raw
    v = float(m.group(1))
    unit = m.group(2)
    if unit.startswith("hour"):
        mins = v * 60
    elif unit.startswith("minute"):
        mins = v
    elif unit.startswith("day"):
        mins = v * 1440
    else:
        return raw
    h, mm = int(mins // 60), int(round(mins % 60))
    return f"{h}h {mm}m" if h else f"{mm}m"


def power_profile():
    if not shutil.which("powerprofilesctl"):
        return ""
    try:
        return subprocess.check_output(
            ["powerprofilesctl", "get"], text=True, stderr=subprocess.DEVNULL
        ).strip()
    except Exception:
        return ""


def sysfs_percent():
    """Read battery percentage straight from sysfs.

    Why not use upower's `percentage`? upower polls sysfs on its own
    schedule and caches; a `upower -i` call right after a step change
    can return stale data — which is exactly why the popup percent
    used to lag the bar (the bar's `battery-capacity` deflisten reads
    sysfs directly). Reading sysfs here keeps both in sync.
    """
    for path in glob.glob("/sys/class/power_supply/BAT*/capacity"):
        try:
            with open(path) as f:
                return int(f.read().strip())
        except (OSError, ValueError):
            continue
    return 0


FRAMEWORK_TOOL = "/usr/bin/framework_tool"
SUDOERS_DIR = os.environ.get("SANELAND_SUDOERS_DIR", "/etc/sudoers.d")
CYCLES_CACHE = os.path.join(
    os.environ.get("XDG_RUNTIME_DIR", "/tmp"), "saneland", "battery-cycles"
)


def ec_cycles():
    """The battery's own cycle count from the Framework EC, or None.

    Needs the passwordless rule in sudoers/saneland-charge-limit; without it
    `sudo -n` fails straight away instead of prompting.
    """
    if not os.access(FRAMEWORK_TOOL, os.X_OK):
        return None
    try:
        out = subprocess.run(
            ["sudo", "-n", FRAMEWORK_TOOL, "--power", "-vv"],
            capture_output=True, text=True, timeout=10,
        ).stdout
    except Exception:
        return None
    m = re.search(r"Cycle Count:\s+(\d+)", out)
    return int(m.group(1)) if m else None


def true_cycles(kernel):
    """Correct the kernel's cycle count, which wraps at 256 on Framework
    laptops (the EC's ACPI interface only has a byte for it): 2131 real
    cycles show up as 83.

    The EC is read once per boot and cached in $XDG_RUNTIME_DIR together
    with the kernel's count at that moment. After that the real count is
    the cached one plus however far the kernel's count has moved on, mod
    256, so sudo isn't run every 5 seconds (each sudo call is logged). A
    failed read is cached too, as -1, so a machine without the rule or
    without framework_tool tries once and then shows the kernel's count,
    until /etc/sudoers.d changes (the rule just got installed).
    """
    try:
        stamp = int(os.stat(SUDOERS_DIR).st_mtime)
    except OSError:
        stamp = 0
    try:
        with open(CYCLES_CACHE) as f:
            k0, t0, s0 = (int(x) for x in f.read().split())
        if t0 < 0 and s0 != stamp:
            raise ValueError("sudoers changed since the failed read: retry")
    except (OSError, ValueError):
        t0 = ec_cycles()
        k0 = kernel
        t0 = -1 if t0 is None else t0
        try:
            os.makedirs(os.path.dirname(CYCLES_CACHE), exist_ok=True)
            with open(CYCLES_CACHE, "w") as f:
                f.write(f"{k0} {t0} {stamp}\n")
        except OSError:
            pass
    if t0 < 0 or t0 % 256 != k0 % 256:
        # No EC count, or it doesn't line up with the kernel's (a battery
        # swapped without a reboot): show what the kernel says.
        return kernel
    return t0 + (kernel - k0) % 256


SYS_CLASS = os.environ.get("SANELAND_SYS_CLASS_DIR", "/sys/class")
CPU_HOT_C = 90      # where the heat guard steps in: HOT_C in hypr-battery-monitor
BATTERY_HOT_C = 45  # the usual upper limit for charging a lithium battery


def read_sys(path):
    """A sysfs file's text, or "" (sensors can vanish or refuse a read)."""
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return ""


def read_number(path):
    text = read_sys(path)
    return int(text) if re.fullmatch(r"-?\d+", text) else None


def hwmon_inputs(kind):
    """Yield (chip name, label, value) for every hwmon <kind>N_input."""
    for path in sorted(glob.glob(f"{SYS_CLASS}/hwmon/hwmon*/{kind}*_input")):
        value = read_number(path)
        if value is not None:
            chip = read_sys(os.path.join(os.path.dirname(path), "name"))
            yield chip, read_sys(path.replace("_input", "_label")), value


def cpu_temp():
    """CPU package temperature in °C, or None."""
    for zone in glob.glob(f"{SYS_CLASS}/thermal/thermal_zone*"):
        if read_sys(f"{zone}/type") == "x86_pkg_temp":
            value = read_number(f"{zone}/temp")
            if value is not None:
                return round(value / 1000)
    for chip, label, value in hwmon_inputs("temp"):
        if chip == "k10temp" and label in ("Tctl", ""):   # AMD
            return round(value / 1000)
    return None


def battery_temp():
    """Battery temperature in °C, or None."""
    for path in glob.glob(f"{SYS_CLASS}/power_supply/BAT*/temp"):
        value = read_number(path)
        if value is not None:
            return round(value / 10)   # tenths of a degree here
    for chip, label, value in hwmon_inputs("temp"):
        if chip == "cros_ec" and label.startswith("Battery"):   # Framework
            return round(value / 1000)
    return None


def fan_rpm():
    """The fastest fan's speed in rpm (0 = standing still), or None."""
    return max((v for _, _, v in hwmon_inputs("fan")), default=None)


def temps():
    """The popup's temperature line, as ready-made segments: text is "" for
    whatever this laptop doesn't report, which hides that segment."""
    cpu, bat, fan = cpu_temp(), battery_temp(), fan_rpm()
    parts = {
        "cpu": "" if cpu is None else f"CPU {cpu} °C",
        "battery": "" if bat is None else f"Battery {bat} °C",
        "fan": "" if fan is None else f"Fan {fan} rpm" if fan else "Fan off",
    }
    shown = [k for k, text in parts.items() if text]
    for k in shown[1:]:
        parts[k] = "· " + parts[k]
    return {
        "temps_available": bool(shown),
        "temp_cpu": parts["cpu"],
        "temp_cpu_hot": cpu is not None and cpu >= CPU_HOT_C,
        "temp_battery": parts["battery"],
        "temp_battery_hot": bat is not None and bat >= BATTERY_HOT_C,
        "fan": parts["fan"],
    }


def emit():
    info = upower_info()
    state = info.get("state", "unknown")
    percent = sysfs_percent()

    rate_raw = info.get("energy-rate", "0 W")
    try:
        rate = f"{float(rate_raw.split()[0]):.1f} W"
    except (ValueError, IndexError):
        rate = rate_raw
    cycles = info.get("charge-cycles", "—")
    if cycles.isdigit():
        cycles = str(true_cycles(int(cycles)))
    try:
        health = round(float(info.get("capacity", "0").rstrip("%")), 1)
    except ValueError:
        health = None

    # Time + label depend on state. upower omits both fields when fully
    # charged or when it can't estimate (very low rate, just unplugged).
    if "time to empty" in info:
        time_str = format_duration(info["time to empty"])
        time_label = "until empty"
    elif "time to full" in info:
        time_str = format_duration(info["time to full"])
        time_label = "until full"
    elif state == "fully-charged":
        time_str, time_label = "", "Fully charged"
    else:
        time_str, time_label = "", state.replace("-", " ").capitalize()

    profile = power_profile()

    print(json.dumps({
        "state": state,
        "percent": percent,
        "rate": rate,
        "cycles": cycles,
        "health": health,
        "time": time_str,
        "time_label": time_label,
        "profile": profile,
        "profile_available": bool(profile),
        **temps(),
    }), flush=True)


if __name__ == "__main__":
    while True:
        emit()
        time.sleep(5)
