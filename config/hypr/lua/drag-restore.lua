-- ~/.config/hypr/lua/drag-restore.lua
--
-- Window drags behave the way GNOME, Windows and macOS have them:
--
--   - Dragging a maximized or snapped window un-maximizes it. As it starts to
--     move it goes back to its size from before, placed so the cursor sits at
--     the same relative spot across it as where you grabbed it.
--   - Dropping any window at a screen's edge snaps it: the top edge maximizes,
--     the left and right edges give that half, the corners a quarter (see
--     zone_at_cursor). While the drag is in such a zone, a ghost shows where
--     the window would land.
--
-- A click with no move does nothing. This applies to an app's own titlebar
-- (Firefox, Nautilus), to mod+drag, and to the hyprbars title bar, which needs
-- a path of its own (at the bottom of this file).
--
-- Hyprland does all of this by itself, but only for its own maximize (a
-- fullscreen mode) and for tiled windows. A maximize here is a GEOMETRY on an
-- ordinary floating window (hypr_set_max, see bin/hypr-window-lib.sh) and a
-- snap is one too, so to Hyprland both are just a floating window being
-- moved. Hyprland 0.57 also gives Lua no event for a drag starting, nor for
-- the mouse at all. So the button press is watched instead:
--
--   press    note every floating window under the cursor, with
--            where it is, and start a fast timer
--   tick     one of them has MOVED (while its size has not): that is a drag,
--            since nothing else moves a window while the button is down. If
--            it was maximized or snapped, restore it and place it under the
--            cursor. From then on, keep the ghost on the zone under the cursor.
--   release  stop; and if a window was dragged and the pointer is in a drop
--            zone, maximize or snap it there (drag it out again to undo)
--
-- Every window under the cursor is noted, not only the top one: Lua can't
-- tell which is on top, and whichever one moves is the one being dragged.
-- A size change means a border resize (resize_on_border), which is left alone.
--
-- What it goes back to, in order:
--   1. the size saved when it was maximized or snapped (hypr_save_unmax's
--      file, shared with mod+m, which this consumes the way mod+m does)
--   2. otherwise 80% of the work area, as mod+shift+c gives
--
-- binds:drag_threshold (settings.lua) keeps a click with a pixel of jitter
-- from counting as a drag: below it, Hyprland doesn't move the window at all.

local ctx = ...
local work_area = ctx.work_area

local SLACK       = 3     -- px; hypr_fills_work_area's slack for scale rounding
local SNAP_BORDER = 3     -- HYPR_SNAP_BORDER
local FALLBACK    = 0.8   -- mod+shift+c
local TICK_MS     = 8
local GIVE_UP_MS  = 60000 -- a lost release must not leave the timer running
local BAR_REACH   = 24 + 3 -- hyprbars bar_height (plugins.lua) + the border
local EDGE        = 2     -- px from an outer screen edge that count as "on" it
local SHARED_EDGE = 12    -- the same where another screen is past the edge
local CORNER      = 64    -- px along an edge, from its ends, that are a corner
local DROP_DELAY  = 30    -- ms; see drop_soon

-- HYPR_PREV_SIZE_FILE. bash's $UID is not in the environment; the runtime
-- dir carries the same number.
local uid = (os.getenv("XDG_RUNTIME_DIR") or ""):match("(%d+)$")
if not uid then
    local p = io.popen("id -u")
    uid = p and p:read("*l")
    if p then p:close() end
end
local prev_file = (os.getenv("XDG_RUNTIME_DIR") or "/tmp") .. "/hypr-window-prev-size." .. (uid or "")

-- Does window W carry tag T? A tag set by a rule reads back with a trailing `*`.
local function has_tag(w, t)
    for _, x in ipairs(w.tags or {}) do
        if x:gsub("%*$", "") == t then return true end
    end
    return false
end

local function near(a, b) return math.abs(a - b) <= SLACK end

-- Is a window W x H at X (work-area relative) maximized or snapped on area A?
-- The same three tests as hypr_fills_work_area, hypr_snap_axes and
-- hypr_is_column.
local function tiled_shape(a, x, w, h)
    if near(w, a.w) and near(h, a.h) then return true end
    local bw = SNAP_BORDER
    local hw, fw = a.w // 2 - 2 * bw, a.w - 2 * bw
    local hh, fh = a.h // 2 - 2 * bw, a.h - 2 * bw
    local okx = near(w, hw) or near(w, fw)
    local oky = near(h, hh) or near(h, fh)
    if okx and oky and not (near(w, fw) and near(h, fh)) then return true end
    -- column: full height, narrower than the area, centred
    return near(h, fh) and w < fw - SLACK and near(x + w // 2, a.w // 2)
end

-- hypr_save_unmax: remember ADDR's `X Y W H`, replacing any earlier entry.
local function save_unmax(addr, x, y, w, h)
    local keep = {}
    local f = io.open(prev_file, "r")
    if f then
        for line in f:lines() do
            if line:match("^(%S+)\t") ~= addr then keep[#keep + 1] = line end
        end
        f:close()
    end
    keep[#keep + 1] = table.concat({ addr, x, y, w, h }, "\t")
    f = io.open(prev_file, "w")
    if f then f:write(table.concat(keep, "\n"), "\n"); f:close() end
end

-- hypr_take_unmax: the saved `X Y W H` of ADDR, removed from the file.
local function take_unmax(addr)
    local f = io.open(prev_file, "r")
    if not f then return nil end
    local keep, found = {}, nil
    for line in f:lines() do
        local a, x, y, w, h = line:match("^(%S+)\t(-?%d+)\t(-?%d+)\t(%d+)\t(%d+)$")
        if a == addr and not found then
            found = { x = tonumber(x), y = tonumber(y), w = tonumber(w), h = tonumber(h) }
        else
            keep[#keep + 1] = line
        end
    end
    f:close()
    if found then
        f = io.open(prev_file, "w")
        if f then
            if #keep > 0 then f:write(table.concat(keep, "\n"), "\n") end
            f:close()
        end
    end
    return found
end

local function restore(c, w)
    local a = work_area(w.monitor)
    local saved = take_unmax(c.addr)
    local nw, nh
    if saved and not (near(saved.w, a.w) and near(saved.h, a.h)) then
        nw, nh = math.min(saved.w, a.w), math.min(saved.h, a.h)
    else
        nw, nh = math.floor(a.w * FALLBACK), math.floor(a.h * FALLBACK)
    end

    -- Same relative spot across. Down, the grab offset is kept as it was when
    -- that is in the top half of the restored window (a titlebar always is),
    -- and scaled otherwise, so a mod+drag from low in the window still lands
    -- inside it.
    local cur = hl.get_cursor_pos()
    local oy = c.dy < nh / 2 and c.dy or c.fy * nh
    local nx = math.floor(cur.x - c.fx * nw + 0.5)
    local ny = math.floor(cur.y - oy + 0.5)

    local win = "address:" .. c.addr
    hl.dispatch(hl.dsp.window.resize({ x = nw, y = nh, window = win }))
    hl.dispatch(hl.dsp.window.move({ x = nx, y = ny, window = win }))
    -- hypr_chrome's `normal` look: border, rounding, title bar.
    hl.dispatch(hl.dsp.window.set_prop({ prop = "border_size", value = "3", window = win }))
    hl.dispatch(hl.dsp.window.set_prop({ prop = "rounding", value = "unset", window = win }))
    hl.dispatch(hl.dsp.window.tag({ tag = "-nobar", window = win }))
end

-- ----------------------------------------------------------------------------
-- Where a drop lands
-- ----------------------------------------------------------------------------
-- The zone under the cursor when a window is let go, or nil:
--
--   top edge             maximize
--   left / right edge    that half
--   a corner             that quarter; "corner" is the last CORNER px along
--                        whichever edge the cursor is on
--   bottom edge          only its corners (a bottom half with no top half to
--                        match would be odd, and the bar is down there)
--
-- An edge zone is a strip just inside the screen the cursor is on. At an
-- outer edge the pointer stops by itself, so EDGE px is plenty. Where two
-- screens meet it passes straight through, so each side gets a wider strip
-- (SHARED_EDGE) to aim for: the left screen's right half, then the right
-- screen's left half. A drop while merely crossing over could snap, but the
-- ghost (preview below) shows that before you let go.
local function zone_at_cursor()
    local m = hl.get_monitor_at_cursor()
    if not m then return nil end
    local c = hl.get_cursor_pos()
    local mw = math.floor(m.width / m.scale + 0.5)
    local mh = math.floor(m.height / m.scale + 0.5)
    local x0, y0, x1, y1 = m.x, m.y, m.x + mw, m.y + mh
    -- Is (px, py) on another screen? (hl.get_monitor_at answers the NEAREST
    -- screen even for a point off every screen, so it can't say.)
    local function shared(px, py)
        for _, o in ipairs(hl.get_monitors()) do
            local ow = math.floor(o.width / o.scale + 0.5)
            local oh = math.floor(o.height / o.scale + 0.5)
            if px >= o.x and px < o.x + ow and py >= o.y and py < o.y + oh then return true end
        end
        return false
    end
    local function strip(px, py) return shared(px, py) and SHARED_EDGE or EDGE end

    local top    = c.y <= y0 + strip(c.x, y0 - 1)
    local bottom = c.y >= y1 - 1 - strip(c.x, y1)
    local left   = c.x <= x0 + strip(x0 - 1, c.y)
    local right  = c.x >= x1 - 1 - strip(x1, c.y)
    if not (top or bottom or left or right) then return nil end

    local near_l, near_r = c.x < x0 + CORNER, c.x >= x1 - CORNER
    local near_t, near_b = c.y < y0 + CORNER, c.y >= y1 - CORNER
    local horiz = (left or ((top or bottom) and near_l)) and "left"
               or (right or ((top or bottom) and near_r)) and "right" or nil
    local vert  = (top or ((left or right) and near_t)) and "top"
               or (bottom or ((left or right) and near_b)) and "bottom" or nil

    -- outer: at a side with no other screen past it (taskbar-drag.lua).
    local outer = (left and not shared(x0 - 1, c.y)) or (right and not shared(x1, c.y))
    if horiz and vert then return { horiz = horiz, vert = vert, mon = m.name, outer = outer } end
    if horiz then return { horiz = horiz, mon = m.name, outer = outer } end
    if top then return { max = true, mon = m.name } end
    return nil  -- the middle of the bottom edge
end

-- hypr_snap_geom: the rectangle of a half (one of horiz/vert nil) or quarter.
local function snap_geom(a, horiz, vert)
    local bw = SNAP_BORDER
    local hw, hh = a.w // 2, a.h // 2
    local x, w, y, h
    if horiz == "left" then x, w = a.x + bw, hw - 2 * bw
    elseif horiz == "right" then x, w = a.x + hw + bw, hw - 2 * bw
    else x, w = a.x + bw, a.w - 2 * bw end
    if vert == "top" then y, h = a.y + bw, hh - 2 * bw
    elseif vert == "bottom" then y, h = a.y + hh + bw, hh - 2 * bw
    else y, h = a.y + bw, a.h - 2 * bw end
    return x, y, w, h
end

-- Put a dropped window into ZONE, on that zone's screen: maximize as mod+m
-- does (hypr_set_max), or snap as mod+ctrl+h/j/k/l does (hypr_set_snap). The
-- size it had while dragged is saved first, so mod+m, a double-click or the
-- next drag out of the zone takes it back to that. A window dropped by its
-- taskbar button (taskbar-drag.lua) can also still be maximized or snapped, on
-- this screen or another, or minimized.
local function drop(addr, zone)
    local w = hl.get_window("address:" .. addr)
    local m
    for _, mm in ipairs(hl.get_monitors()) do
        if mm.name == zone.mon then m = mm end
    end
    if not w or not m then return end
    local win = "address:" .. addr
    local tiled = false
    if w.monitor then
        local a = work_area(w.monitor)
        tiled = tiled_shape(a, w.at.x - a.x, w.size.x, w.size.y)
    end
    local minimized = w.workspace and tostring(w.workspace.name):match("^special:min")
    if (minimized or w.monitor and w.monitor.name ~= m.name) and m.active_workspace then
        hl.dispatch(hl.dsp.window.move({
            workspace = tostring(m.active_workspace.id), follow = false, window = win }))
        w = hl.get_window(win) or w
    end
    local a = work_area(m)
    if not tiled and not tiled_shape(a, w.at.x - a.x, w.size.x, w.size.y) then
        save_unmax(addr, w.at.x, w.at.y, w.size.x, w.size.y)
    end
    local x, y, ww, hh, border, rounding
    if zone.max then
        x, y, ww, hh, border, rounding = a.x, a.y, a.w, a.h, "0", "0"
    else
        x, y, ww, hh = snap_geom(a, zone.horiz, zone.vert)
        border, rounding = "3", "unset"
    end
    hl.dispatch(hl.dsp.window.resize({ x = ww, y = hh, window = win }))
    hl.dispatch(hl.dsp.window.move({ x = x, y = y, window = win }))
    -- hypr_chrome's `max` or `snap` look; neither has a title bar.
    hl.dispatch(hl.dsp.window.set_prop({ prop = "border_size", value = border, window = win }))
    hl.dispatch(hl.dsp.window.set_prop({ prop = "rounding", value = rounding, window = win }))
    hl.dispatch(hl.dsp.window.tag({ tag = "+nobar", window = win }))
end

-- DROP_DELAY ms later, so Hyprland's own end of the drag (which screen and
-- workspace the window now belongs to) has run first.
local function drop_soon(addr, zone)
    hl.timer(function()
        local ok, err = pcall(drop, addr, zone)
        if not ok then print("drag-restore: " .. tostring(err)) end
    end, { timeout = DROP_DELAY, type = "oneshot" })
end

-- The ghost of where a drop would land, while a drag is in a zone: eww's
-- snap-preview window, opened and closed by bin/hypr-snap-preview. Only a
-- CHANGE of zone reaches it; the helper queues calls and applies the latest.
local PREVIEW_WANT = (os.getenv("XDG_RUNTIME_DIR") or "/tmp") .. "/hypr-snap-preview"
local shown = "?"   -- unknown after a reload, so the first preview(nil) hides for sure

local function preview(zone)
    local want = "hide"
    if zone then
        for _, m in ipairs(hl.get_monitors()) do
            if m.name == zone.mon then
                local a = work_area(m)
                local x, y, w, h
                if zone.max then x, y, w, h = a.x, a.y, a.w, a.h
                else x, y, w, h = snap_geom(a, zone.horiz, zone.vert) end
                want = table.concat({ m.name, x - a.x, y - a.y, w, h }, " ")
            end
        end
    end
    if want == shown then return end
    shown = want
    local f = io.open(PREVIEW_WANT, "w")
    if not f then return end
    f:write(want)
    f:close()
    hl.exec_cmd(ctx.bin .. "hypr-snap-preview")
end

-- For taskbar-drag.lua, which drops windows into the same zones.
ctx.drop_zones = { at_cursor = zone_at_cursor, preview = preview, drop = drop }

-- While the button is down: { cands = {...}, ticks = n, dragging = addr|nil }.
-- The timer finds the drag, then keeps the drop-zone ghost up to date; the
-- release decides.
local watch = nil
local timer

local function stop()
    watch = nil
    if timer then timer:set_enabled(false) end
    preview(nil)
end

local function tick()
    if not watch then return stop() end
    watch.ticks = watch.ticks + 1
    if watch.ticks * TICK_MS > GIVE_UP_MS then return stop() end
    if watch.dragging then return preview(zone_at_cursor()) end
    for i = #watch.cands, 1, -1 do
        local c = watch.cands[i]
        local w = hl.get_window("address:" .. c.addr)
        if not w or w.size.x ~= c.w or w.size.y ~= c.h then
            table.remove(watch.cands, i)
        elseif w.at.x ~= c.x or w.at.y ~= c.y then
            watch.dragging = c.addr
            if c.tiled then restore(c, w) end
            return
        end
    end
    if #watch.cands == 0 then stop() end
end

timer = hl.timer(function()
    local ok, err = pcall(tick)
    if not ok then
        stop()
        print("drag-restore: " .. tostring(err))
    end
end, { timeout = TICK_MS, type = "repeat" })
timer:set_enabled(false)

-- Every floating window under the cursor is a candidate: any of them dragged
-- to the top maximizes, and the maximized or snapped ones (`tiled`) are also
-- restored as they start to move.
local function press()
    stop()
    local cur = hl.get_cursor_pos()
    local cands = {}
    for _, w in ipairs(hl.get_windows()) do
        local ws = w.workspace
        if w.floating and w.fullscreen == 0 and ws and ws.visible then
            local x, y, sw, sh = w.at.x, w.at.y, w.size.x, w.size.y
            -- A free window's hyprbars title bar is drawn ABOVE its box, so
            -- grabbing it is a press outside the window as Hyprland reports it.
            local top = has_tag(w, "nobar") and y or y - BAR_REACH
            if cur.x >= x and cur.x < x + sw and cur.y >= top and cur.y < y + sh then
                local a = work_area(w.monitor)
                cands[#cands + 1] = {
                    addr = w.address, x = x, y = y, w = sw, h = sh,
                    tiled = tiled_shape(a, x - a.x, sw, sh),
                    fx = (cur.x - x) / sw, fy = (cur.y - y) / sh, dy = cur.y - y,
                }
            end
        end
    end
    if #cands == 0 then return end
    watch = { cands = cands, ticks = 0 }
    timer:set_enabled(true)
end

local function release()
    if not watch then return end
    if not watch.dragging then tick() end
    local addr = watch.dragging
    stop()
    local zone = addr and zone_at_cursor()
    if zone then drop_soon(addr, zone) end
end

-- ignore_mods: the same press with or without mod (mod+drag), and a release
-- after mod was let go first. non_consuming: the click still reaches the
-- window, and binds.lua's own mouse:272 binds still fire.
hl.bind("mouse:272", function()
    local ok, err = pcall(press)
    if not ok then print("drag-restore: " .. tostring(err)) end
end, { ignore_mods = true, non_consuming = true })
hl.bind("mouse:272", function()
    local ok, err = pcall(release)
    if not ok then stop(); print("drag-restore: " .. tostring(err)) end
end, { ignore_mods = true, non_consuming = true, release = true })

-- ----------------------------------------------------------------------------
-- Drags by the hyprbars title bar
-- ----------------------------------------------------------------------------
-- hyprbars runs its own drag and keeps both the press and the release from
-- every bind, so none of the above sees it. What it does let through: each
-- press on a bar focuses that bar's window, firing window.active even when the
-- window already had the focus. That is the start.
--
-- Nor does Hyprland emit anything when the button comes up (hl.is_key_down
-- reads false all through the drag). The end comes from bin/hypr-wait-release,
-- started on the press: it reads the button straight from the kernel and
-- leaves RELEASE_FLAG the moment it comes up, which the tick below picks up.
--
-- A touchpad tap-and-drag ends with no button event the helper could see, so
-- the end is also inferred: while the drag lasts the window moves with the
-- cursor, the offset between them fixed. Once the cursor moves WITHOUT the
-- window, the button was let go, and the zone the cursor was in while the
-- window last followed it is where it was dropped. (That drop lands only as
-- the pointer moves on.) Only free windows wear a bar, so there is nothing
-- to restore here.
local RELEASE_FLAG = (os.getenv("XDG_RUNTIME_DIR") or "/tmp") .. "/hypr-drag-released"

local function released()
    local f = io.open(RELEASE_FLAG, "r")
    if not f then return false end
    f:close()
    os.remove(RELEASE_FLAG)
    return true
end

local bar = nil   -- { addr, px, py, x, y, off = {x,y}|nil, zone }
local bar_timer

local function bar_stop()
    bar = nil
    if bar_timer then bar_timer:set_enabled(false) end
    preview(nil)
end

local function bar_tick()
    if not bar then return bar_stop() end
    local w = hl.get_window("address:" .. bar.addr)
    if not w then return bar_stop() end
    if released() then
        local addr, zone = bar.addr, bar.off and zone_at_cursor()
        bar_stop()
        if zone then drop_soon(addr, zone) end
        return
    end
    local cur = hl.get_cursor_pos()
    local ox, oy = w.at.x - cur.x, w.at.y - cur.y
    if not bar.off then
        if w.at.x ~= bar.x or w.at.y ~= bar.y then
            bar.off = { ox, oy }
            bar.zone = zone_at_cursor()
            preview(bar.zone)
        elseif math.abs(cur.x - bar.px) + math.abs(cur.y - bar.py) > 3 * BAR_REACH then
            -- The cursor went well away and the window stayed: no drag.
            return bar_stop()
        end
        return
    end
    if math.abs(ox - bar.off[1]) <= 2 and math.abs(oy - bar.off[2]) <= 2 then
        bar.zone = zone_at_cursor()   -- still dragging
        preview(bar.zone)
        return
    end
    local addr, zone = bar.addr, bar.zone
    bar_stop()
    if zone then drop(addr, zone) end
end

bar_timer = hl.timer(function()
    local ok, err = pcall(bar_tick)
    if not ok then
        bar_stop()
        print("drag-restore: " .. tostring(err))
    end
end, { timeout = TICK_MS, type = "repeat" })
bar_timer:set_enabled(false)

hl.on("window.active", function(w)
    local ok, err = pcall(function()
        if not w or not w.floating or w.fullscreen ~= 0 or has_tag(w, "nobar") then return end
        local cur = hl.get_cursor_pos()
        local x, y = w.at.x, w.at.y
        -- Only a press on the bar itself, the strip just above the window.
        if cur.x < x or cur.x >= x + w.size.x or cur.y < y - BAR_REACH or cur.y >= y then return end
        if bar and bar.addr == w.address and bar.off then return end  -- mid-drag
        bar = { addr = w.address, px = cur.x, py = cur.y, x = x, y = y }
        os.remove(RELEASE_FLAG)
        hl.exec_cmd(ctx.bin .. "hypr-wait-release " .. RELEASE_FLAG)
        bar_timer:set_enabled(true)
    end)
    if not ok then bar_stop(); print("drag-restore: " .. tostring(err)) end
end)

-- A reload mid-drag would leave a ghost up with nothing to take it down.
preview(nil)
