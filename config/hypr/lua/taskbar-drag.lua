-- ~/.config/hypr/lua/taskbar-drag.lua
--
-- Tells the bar whether a press on it became a click or a drag, so taskbar
-- buttons can be dragged into another order, onto another screen's bar, or to a
-- screen's edge to snap the window there. See "Dragging taskbar buttons" in
-- docs/ARCHITECTURE.md.
--
-- eww only reports the press. So for every left press on a bar this writes how
-- it goes on to STATE_FILE, where eww's taskbar-press.sh reads it:
--
--   (no file)      the button is down and has not moved
--   drag MON HOME  it is down and has moved DRAG_PX
--   click          let go without having moved that far
--   drop MON HOME  let go after a drag, on a bar
--   snap           let go after a drag, in one of drag-restore.lua's drop zones
--   cancel         let go after a drag, anywhere else
--
-- HOME is the screen whose bar was pressed, MON the one whose bar the cursor is
-- on, or was on last.
--
-- A press on anything else in the bar goes through here too, and must not bring
-- up the drop-zone ghost. taskbar-press.sh therefore leaves HELD_FILE when it
-- starts, and only then is it a window's button.
--
-- The press bind runs before the bar gets the press, so the previous press's
-- answer is always gone by the time taskbar-press.sh looks.

local ctx = ...
local work_area = ctx.work_area
local zones     = ctx.drop_zones

local STATE_FILE = (os.getenv("XDG_RUNTIME_DIR") or "/tmp") .. "/taskbar-press"
local HELD_FILE  = (os.getenv("XDG_RUNTIME_DIR") or "/tmp") .. "/taskbar-held"
local DRAG_PX    = 8      -- as binds:drag_threshold (settings.lua)
local TICK_MS    = 30
local GIVE_UP_MS = 60000  -- a lost release must not leave the timer running

local held = nil   -- { x, y, home, mon, ticks, dragging } while a press on a bar lasts
local timer
local drop_zone    -- where the last drag was let go, for taskbar_drop

local function write(state)
    local f = io.open(STATE_FILE, "w")
    if f then f:write(state, "\n"); f:close() end
end

-- The screen whose bar is under the cursor, or nil. The bar is the strip its
-- exclusive zone keeps free below the work area.
local function bar_at_cursor(c)
    local m = hl.get_monitor_at_cursor()
    if not m then return nil end
    local a = work_area(m)
    return c.y >= a.y + a.h and m.name or nil
end

-- The drop zone under the cursor, or nil. The bar runs through the bottom
-- corners; there it is a zone only right at the desktop's outer side, so that a
-- drag along the bar onto the next screen doesn't pass through any.
local function zone_at_cursor()
    local zone = zones.at_cursor()
    if zone and bar_at_cursor(hl.get_cursor_pos()) and not zone.outer then return nil end
    return zone
end

local function is_window_button()
    if not held.window then
        local f = io.open(HELD_FILE, "r")
        if f then f:close(); held.window = true end
    end
    return held.window
end

local function stop()
    if held and held.dragging then zones.preview(nil) end
    held = nil
    timer:set_enabled(false)
end

local function check_moved()
    local c = hl.get_cursor_pos()
    local mon = bar_at_cursor(c) or held.mon
    if held.dragging then
        if mon == held.mon then return end
    elseif math.abs(c.x - held.x) < DRAG_PX and math.abs(c.y - held.y) < DRAG_PX then
        return
    end
    held.dragging, held.mon = true, mon
    write("drag " .. mon .. " " .. held.home)
end

local function guarded(fn)
    return function()
        local ok, err = pcall(fn)
        if not ok then
            stop()
            print("taskbar-drag: " .. tostring(err))
        end
    end
end

timer = hl.timer(guarded(function()
    if not held then return stop() end
    held.ticks = held.ticks + 1
    if held.ticks * TICK_MS > GIVE_UP_MS then
        write("cancel")
        return stop()
    end
    check_moved()
    if held.dragging and is_window_button() then zones.preview(zone_at_cursor()) end
end), { timeout = TICK_MS, type = "repeat" })
timer:set_enabled(false)

hl.bind("mouse:272", guarded(function()
    stop()
    local c = hl.get_cursor_pos()
    local mon = bar_at_cursor(c)
    if not mon then return end
    os.remove(STATE_FILE)
    os.remove(HELD_FILE)
    held = { x = c.x, y = c.y, home = mon, mon = mon, ticks = 0 }
    timer:set_enabled(true)
end), { ignore_mods = true, non_consuming = true })

hl.bind("mouse:272", guarded(function()
    if not held then return end
    check_moved()   -- a flick shorter than one tick
    local h = held
    stop()
    if not h.dragging then return write("click") end
    drop_zone = zone_at_cursor()
    if drop_zone then return write("snap") end
    local mon = bar_at_cursor(hl.get_cursor_pos())
    write(mon and "drop " .. mon .. " " .. h.home or "cancel")
end), { ignore_mods = true, non_consuming = true, release = true })

-- Snap the window at ADDR where its button was just let go. A global, for
-- taskbar-press.sh to call through `hyprctl eval`: it knows the window, and has
-- to put the button back in the row first.
function taskbar_drop(addr)
    local zone = drop_zone
    drop_zone = nil
    if not zone then return end
    zones.drop(addr, zone)
    hl.dispatch(hl.dsp.focus({ window = "address:" .. addr }))
end
