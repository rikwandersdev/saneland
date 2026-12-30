-- ~/.config/hypr/lua/taskbar-drag.lua
--
-- Tells the bar whether a press on it became a click or a drag, so taskbar
-- buttons can be dragged into another order or onto another screen's bar. See
-- "Dragging taskbar buttons" in docs/ARCHITECTURE.md.
--
-- eww only reports the press. So for every left press on a bar this writes how
-- it goes on to STATE_FILE, where eww's taskbar-press.sh reads it:
--
--   (no file)      the button is down and has not moved
--   drag MON HOME  it is down and has moved DRAG_PX
--   click          let go without having moved that far
--   drop MON HOME  let go after a drag, on a bar
--   cancel         let go after a drag, anywhere else
--
-- HOME is the screen whose bar was pressed, MON the one whose bar the cursor is
-- on, or was on last.
--
-- The press bind runs before the bar gets the press, so the previous press's
-- answer is always gone by the time taskbar-press.sh looks.

local ctx = ...
local work_area = ctx.work_area

local STATE_FILE = (os.getenv("XDG_RUNTIME_DIR") or "/tmp") .. "/taskbar-press"
local DRAG_PX    = 8      -- as binds:drag_threshold (settings.lua)
local TICK_MS    = 30
local GIVE_UP_MS = 60000  -- a lost release must not leave the timer running

local held = nil   -- { x, y, home, mon, ticks, dragging } while a press on a bar lasts
local timer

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

local function stop()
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
end), { timeout = TICK_MS, type = "repeat" })
timer:set_enabled(false)

hl.bind("mouse:272", guarded(function()
    stop()
    local c = hl.get_cursor_pos()
    local mon = bar_at_cursor(c)
    if not mon then return end
    os.remove(STATE_FILE)
    held = { x = c.x, y = c.y, home = mon, mon = mon, ticks = 0 }
    timer:set_enabled(true)
end), { ignore_mods = true, non_consuming = true })

hl.bind("mouse:272", guarded(function()
    if not held then return end
    check_moved()   -- a flick shorter than one tick
    local h = held
    stop()
    if not h.dragging then return write("click") end
    local mon = bar_at_cursor(hl.get_cursor_pos())
    write(mon and "drop " .. mon .. " " .. h.home or "cancel")
end), { ignore_mods = true, non_consuming = true, release = true })
