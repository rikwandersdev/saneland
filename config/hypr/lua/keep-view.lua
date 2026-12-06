-- ~/.config/hypr/lua/keep-view.lua
--
-- A screen that comes on does not change what the other screens show.
--
-- Hyprland remembers, for every workspace it moved off a screen that went
-- away, which screen it came from, and hands them all back when that screen
-- returns — along with whichever one the screen was last showing. Here a
-- screen leaving merges its windows into the SAME workspaces the remaining
-- screen uses (hypr-adopt-orphans), so one of the workspaces being handed back
-- is quite likely the one you are looking at on the other screen. That screen
-- is then given some other workspace to show, and the focus goes to a window
-- on it. Nothing configures this away: the memory is only dropped when the
-- workspace is destroyed.
--
-- So it is undone, right here in monitor.added, which runs inside the
-- compositor before the next frame: no frame of the wrong workspace is drawn.
-- (From outside, over the socket, the same correction lands about a second
-- late — enabling an output blocks the compositor for that long.)
--
-- By monitor.added the damage is done and what the screens showed before can
-- no longer be read back, so it is kept: a note of each screen's workspace and
-- of the focused window, taken whenever the desktop has been QUIET for a
-- moment after a focus or workspace change. Never on the change itself — what
-- Hyprland does to the other screens arrives as those very events, immediately
-- ahead of monitor.added, and the note has to be from before them.
--
-- This only puts back what Hyprland changed. The renumbering that follows
-- (the screen's block of workspaces shifts when another screen appears, see
-- bin/hypr-workspace-blocks) is that script's, and works from what the screens
-- show once this is done.

local QUIET_MS = 300

local note

local function take()
    local n = { shows = {} }
    for _, m in ipairs(hl.get_monitors()) do
        local ws = m.active_workspace
        if ws and ws.id and ws.id > 0 then n.shows[m.name] = ws.id end
        if m.focused then n.monitor = m.name end
    end
    local w = hl.get_active_window()
    n.window = w and w.address
    note = n
end

-- One timer, re-armed by every change and switched off again when it fires.
local timer
timer = hl.timer(function()
    timer:set_enabled(false)
    pcall(take)
end, { timeout = QUIET_MS, type = "repeat" })
timer:set_enabled(false)

local function changed() timer:set_enabled(true) end
hl.on("window.active", changed)
hl.on("workspace.active", changed)
hl.on("monitor.focused", changed)
hl.on("workspace.move_to_monitor", changed)

local function restore()
    if not note then return end

    local live = {}
    for _, m in ipairs(hl.get_monitors()) do live[m.name] = m end

    for name, id in pairs(note.shows) do
        local m = live[name]
        local ws = m and m.active_workspace
        if ws and ws.id ~= id then
            -- focus({ monitor }) is the only way to aim a workspace switch at
            -- a specific screen; on_current_monitor brings the workspace back
            -- from the screen it was handed to.
            hl.dispatch(hl.dsp.focus({ monitor = name }))
            hl.dispatch(hl.dsp.focus({ workspace = tostring(id), on_current_monitor = true }))
        end
    end

    -- The focus: the window that had it, if it is on a workspace a screen is
    -- showing (it is, unless it sat on a special workspace); else its screen.
    local now = hl.get_active_window()
    if note.window then
        if now and now.address == note.window then return end
        local w = hl.get_window("address:" .. note.window)
        if w and w.workspace and w.workspace.visible then
            hl.dispatch(hl.dsp.focus({ window = "address:" .. note.window }))
            return
        end
    end
    if note.monitor and live[note.monitor] then
        hl.dispatch(hl.dsp.focus({ monitor = note.monitor }))
    end
end

hl.on("monitor.added", function() pcall(restore) end)

-- A config reload starts this file over; begin with a note rather than none.
pcall(take)
