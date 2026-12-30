-- ~/.config/hypr/lua/taskbar-drag.lua
--
-- Tells the bar whether a press on it became a click or a drag, so taskbar
-- buttons can be dragged into another order. See "Dragging taskbar buttons" in
-- docs/ARCHITECTURE.md.
--
-- eww only reports the press. So for every left press on a bar this writes how
-- it goes on to STATE_FILE, where eww's taskbar-press.sh reads it:
--
--   (no file)  the button is down and has not moved
--   drag       it is down and has moved DRAG_PX
--   click      let go without having moved that far
--   drop       let go after a drag, on the same screen's bar
--   cancel     let go after a drag, anywhere else
--
-- The press bind runs before the bar gets the press, so the previous press's
-- answer is always gone by the time taskbar-press.sh looks.

local ctx = ...
local work_area = ctx.work_area

local STATE_FILE = (os.getenv("XDG_RUNTIME_DIR") or "/tmp") .. "/taskbar-press"
local DRAG_PX    = 8      -- as binds:drag_threshold (settings.lua)
local TICK_MS    = 30
local GIVE_UP_MS = 60000  -- a lost release must not leave the timer running

local held = nil   -- { x, y, mon, ticks, dragging } while a press on a bar lasts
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
    if held.dragging then return end
    local c = hl.get_cursor_pos()
    if math.abs(c.x - held.x) >= DRAG_PX or math.abs(c.y - held.y) >= DRAG_PX then
        held.dragging = true
        write("drag")
    end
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
    held = { x = c.x, y = c.y, mon = mon, ticks = 0 }
    timer:set_enabled(true)
end), { ignore_mods = true, non_consuming = true })

hl.bind("mouse:272", guarded(function()
    if not held then return end
    check_moved()   -- a flick shorter than one tick
    local h = held
    stop()
    if not h.dragging then return write("click") end
    write(bar_at_cursor(hl.get_cursor_pos()) == h.mon and "drop" or "cancel")
end), { ignore_mods = true, non_consuming = true, release = true })
