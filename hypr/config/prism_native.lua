-- ═══════════════════════════════════════════════════════════════════════════
-- PRISM, NATIVE: drives the C++ plugin (hypr/plugins/prism) from the swipe
-- ═══════════════════════════════════════════════════════════════════════════
--
-- OFF BY DEFAULT. The Quickshell Prism (quickshell/overview) stays the live path
-- until you opt in by creating the flag file, and it is always the fallback:
--
--     touch ~/.config/hypr/prism-native      # then SUPER + SHIFT + R (reload)
--     rm    ~/.config/hypr/prism-native      # back to Quickshell
--
-- WHY OPT-IN: the plugin runs INSIDE the compositor. A crash in it ends your whole
-- session. It has only been tested in an isolated nested Hyprland (see
-- hypr/plugins/prism/README.md and decisions/0008-*.md). Save your work first.
--
-- Nothing is loaded unless the flag file exists AND the plugin was built for this
-- exact Hyprland (the plugin itself refuses to load on an ABI mismatch). After an
-- update hypr/scripts/overview/prism-build.sh rebuilds it, at login and at the end
-- of the waybar update.
--
-- The callbacks stay tiny: they run inside the compositor.

local M = {}

local home = os.getenv("HOME") or ""
-- The two environment variables exist for the nested test (tests/nested.sh --autoload).
local flag = os.getenv("PRISM_NATIVE_FLAG") or (home .. "/.config/hypr/prism-native")
local builder = os.getenv("PRISM_BUILD_SCRIPT") or (home .. "/.config/hypr/scripts/overview/prism-build.sh")

local function exists(path)
    local f = io.open(path, "r")
    if f then f:close() end
    return f ~= nil
end

local function plugin()
    return hl.plugin and hl.plugin.prism or nil
end

-- HOW IT LOADS, and why not hl.plugin.load: measured in the nested test (tests/nested.sh
-- --autoload), hl.plugin.load(path) called after the config has been read returns nil and
-- loads NOTHING (the plugin list stays empty). That is what happened at login on
-- 2026-11-24: "tried", no error, no plugin. `hyprctl plugin load` is the path that works,
-- so prism-build.sh runs it as a child process, after rebuilding a stale plugin. It
-- retries, sends the notifications, and leaves the answer in $XDG_RUNTIME_DIR/prism/load-result.
local runtime = os.getenv("XDG_RUNTIME_DIR") or "/tmp"

-- Starts a load when opted in and not loaded yet. The plugin appears later (much later
-- if it has to be built), so the return value says only whether it is usable NOW.
function M.load()
    if plugin() then return true end
    if not exists(flag) then return false end
    hl.dispatch(hl.dsp.exec_cmd(string.format('"%s" load', builder)))
    return false
end

-- Called once from the config. Loads 0.8 s after the config has been read.
function M.start()
    if not exists(flag) then return end
    hl.timer(function() M.load() end, { type = "oneshot", timeout = 800 })
end

function M.enabled()
    return plugin() ~= nil
end

-- Power-aware look. "lite" (plain backdrop, small pictures) in Power Saving and in Game
-- Mode, "full" otherwise (Balanced and Performance). Two file checks per open, no process
-- spawned. The files are written by hypr/scripts/power/{hypr-profile,game-mode}.sh. A
-- profile changed by anything else is not seen: that is the price of not spawning
-- `powerprofilesctl` inside the compositor.
local function quality()
    if exists(runtime .. "/game-mode/active") or exists(runtime .. "/prism/power-saver") then
        return "lite"
    end
    return "full"
end

local function apply_quality()
    local p = plugin()
    if p then p.setQuality(quality()) end
end

-- Numbered workspaces that exist, in order. Special workspaces have no number.
local function workspace_ids()
    local ids = {}
    for _, w in ipairs(hl.get_workspaces() or {}) do
        if type(w.id) == "number" and w.id > 0 then ids[#ids + 1] = w.id end
    end
    table.sort(ids)
    return ids
end

local function active_id()
    local w = hl.get_active_workspace()
    return w and w.id or nil
end

-- ── Reorder ─────────────────────────────────────────────────────────────────
-- Which number each moved workspace gets when `from` takes the place of `to`. The numbers
-- themselves stay (with 1, 2, 5 they stay 1, 2, 5); the contents move. {{old, new}, ...}.
local function permutation(ids, from, to)
    local i, j
    for k, id in ipairs(ids) do
        if id == from then i = k end
        if id == to then j = k end
    end
    local moves = {}
    if not i or not j or i == j then return moves end
    local order = { table.unpack(ids) }
    table.remove(order, i)
    table.insert(order, j, from)
    for k, old in ipairs(order) do
        if old ~= ids[k] then moves[#moves + 1] = { old, ids[k] } end
    end
    return moves
end
M.permutation = permutation

local function renumber(id, new)
    local ok, r = pcall(function()
        return hl.dispatch(hl.dsp.workspace.change_id({ workspace = id, id = new }))
    end)
    return ok and not (type(r) == "table" and r.ok == false)
end

-- Every moved workspace goes to a spare number first, because a number in use is refused
-- ("ID is taken"). If any step fails, or the numbers do not read back as before, the steps
-- already done are undone.
local function apply_reorder(p, from, to)
    local ids = workspace_ids()
    local moves = permutation(ids, from, to)
    if #moves == 0 then return end
    local spare, steps = ids[#ids] + 100, {}
    for k, m in ipairs(moves) do
        steps[k] = { m[1], spare + k }
        steps[#moves + k] = { spare + k, m[2] }
    end
    local done = 0
    for _, step in ipairs(steps) do
        if not renumber(step[1], step[2]) then break end
        done = done + 1
    end
    if done == #steps and table.concat(workspace_ids(), ",") == table.concat(ids, ",") then
        p.remap(moves, to)
        return
    end
    for k = done, 1, -1 do renumber(steps[k][2], steps[k][1]) end
    hl.notification.create({ text = "Prism could not reorder the workspaces", timeout = 4000 })
end

-- SHIFT+Left/Right: the front workspace moves one place. No wrap at the ends.
local function shift(delta)
    local p = plugin()
    if not p or not p.remap then return end
    local s = p.snapshot()
    if s.phase ~= "open" then return end
    local ids = workspace_ids()
    for k, id in ipairs(ids) do
        if id == s.targetWorkspace and ids[k + delta] then
            apply_reorder(p, id, ids[k + delta])
            return
        end
    end
end
M.shift = shift

-- ── Switching underneath the cube ───────────────────────────────────────────
-- A number that was closed while the cube was open is left alone: focusing it would silently
-- create an empty workspace.
local function go_to(p, id)
    if not id or id == active_id() then return false end
    local exists = false
    for _, other in ipairs(workspace_ids()) do
        if other == id then exists = true break end
    end
    if not exists then return false end
    hl.dispatch(hl.dsp.focus({ workspace = id }))
    -- No fade left running when the cube gets out of the way. (The check: an older plugin.)
    if p.warpWorkspaces then p.warpWorkspaces() end
    return true
end

-- Called as soon as a close starts, so the real screen already shows the chosen workspace
-- when the cube reaches it. Nothing is chosen while fingers are still on a swipe. Without a
-- choice (Escape) there is nothing to do, unless a close that was turned round had already
-- switched: then it goes back to where the cube was opened.
local moved = false

local function switch_now(p)
    local s = p.snapshot()
    if s.phase ~= "closing" or s.held then return end
    local target = s.selection or (moved and s.originWorkspace) or nil
    if go_to(p, target) then moved = true end
end

-- ── Keys while the cube is open ─────────────────────────────────────────────
-- A submap, so arrow keys do not leak into the app underneath. Escape and the
-- watchdog below always leave it: a stuck submap would eat your keyboard.
local in_submap = false

local function enter_keys()
    if in_submap then return end
    in_submap = true
    hl.dispatch(hl.dsp.submap("prism"))
end

local function leave_keys()
    if not in_submap then return end
    in_submap = false
    hl.dispatch(hl.dsp.submap("reset"))
end

hl.define_submap("prism", function()
    hl.bind("SHIFT + Right", function() shift(1) end)
    hl.bind("SHIFT + Left",  function() shift(-1) end)
    hl.bind("Right",    function() local p = plugin(); if p then p.rotate(1) end end)
    hl.bind("Left",     function() local p = plugin(); if p then p.rotate(-1) end end)
    local function close(select) local p = plugin(); if p then p.close(select); switch_now(p) end end
    hl.bind("Return",   function() close(true) end)
    hl.bind("KP_Enter", function() close(true) end)
    hl.bind("Escape",   function() close(false) end)
    -- Any other key leaves the cube open and does nothing, so a stray key is harmless.
    hl.bind("catchall", hl.dsp.no_op())
end)

-- ── Watcher: keys, selection, and a watchdog ────────────────────────────────
-- One timer chain, running only while Prism is not closed. Each tick reads the
-- state; when it has closed, it focuses the workspace that was chosen (once),
-- releases the keys, and stops. A oneshot that re-arms itself needs no cancel call.
--
-- Watchdog: if Prism has been in a non-closed state for WATCHDOG_MS with no change
-- of phase (the "it hung" case), it is reset and the keys are released.
local WATCHDOG_MS = 120000
local watching = false

-- A cube that is open but not on screen still takes every click and key, so the desktop looks
-- dead. Whatever the cause, if not one frame of it has been drawn this long after opening, it
-- is closed again.
local UNSEEN_MS = 1000
local unseen = nil -- { drawn = frames drawn before this opening, ms = time since }

local function opening(p)
    unseen = { drawn = p.renderDiagnostics().drawn, ms = 0 }
end

local function watch()
    if watching then return end
    watching = true
    local since, last_phase = 0, nil

    local function give_up(p, why)
        p.reset()
        watching, unseen = false, nil
        leave_keys()
        hl.notification.create({ text = why, timeout = 4000 })
    end

    local function tick()
        local p = plugin()
        if not p then
            watching = false
            leave_keys()
            return
        end
        local s = p.snapshot()
        if s.phase == "closed" then
            local chosen = p.takeSelection()
            watching = false
            unseen = nil
            leave_keys()
            -- Usually done already, when the close started.
            go_to(p, chosen)
            moved = false
            return
        end
        if s.phase == "open" then enter_keys() end
        -- A close the plugin started itself (a three-finger swipe or a click on a face).
        switch_now(p)
        -- A window dropped on another workspace in the overview. Moved silently (follow = false):
        -- without it Hyprland also switches to the destination, which would land you somewhere
        -- you did not ask to go (the same call the Quickshell version used, measured there).
        local drop = p.takeDrop()
        if drop then
            hl.dispatch(hl.dsp.window.move({ workspace = drop.workspace, follow = false, window = "address:" .. drop.window }))
            -- The faces show pictures from before the move: re-capture once it has happened.
            hl.timer(function()
                local q = plugin()
                if q then
                    q.setWorkspaces(workspace_ids()) -- an emptied workspace is gone
                    q.refresh()
                end
            end, { type = "oneshot", timeout = 250 })
        end
        -- A workspace dropped on another. (The check: a plugin built before this existed.)
        local reorder = p.takeReorder and p.takeReorder()
        if reorder then apply_reorder(p, reorder.from, reorder.to) end
        -- While something is being dragged, keep the plugin's list current: a workspace whose
        -- last window closes is gone, and the drag has to notice. Only while dragging,
        -- because every call also redraws.
        if s.phase == "open" and s.flatness > 0 then p.setWorkspaces(workspace_ids()) end
        if s.phase ~= last_phase then last_phase, since = s.phase, 0 end
        local delay = s.animating and 30 or 100
        since = since + delay
        if since >= WATCHDOG_MS then
            give_up(p, "Prism was stuck and was reset")
            return
        end
        if unseen then
            unseen.ms = unseen.ms + delay
            if unseen.ms >= UNSEEN_MS then
                if p.renderDiagnostics().drawn == unseen.drawn then
                    give_up(p, "Prism could not be drawn and was closed")
                    return
                end
                unseen = nil
            end
        end
        hl.timer(tick, { type = "oneshot", timeout = delay })
    end

    hl.timer(tick, { type = "oneshot", timeout = 30 })
end

-- ── The swipe ───────────────────────────────────────────────────────────────
-- Returns nil when the native path is not active, so the caller falls back.
-- `e.delta` is per event; the plugin's own distance (300 units for a full open)
-- turns it into progress. Velocity is units per second, down positive.
function M.gesture(dir)
    local active, last_t, vy = false, nil, 0

    local function feed(e)
        local p = plugin()
        if not p or not e.delta then return end
        local t = e.time_ms or 0
        local dt = (last_t and t > last_t) and (t - last_t) / 1000 or 0.016
        last_t = t
        vy = 0.6 * vy + 0.4 * (e.delta.y / dt)
        p.update(e.delta.x, e.delta.y, dt)
    end

    return {
        start = function(e)
            local p = plugin()
            if not p then return false end
            local cur = active_id()
            if not cur then return false end
            last_t, vy = nil, 0
            apply_quality()
            if p.snapshot().phase == "closed" then opening(p) end
            if not (p.setWorkspaces(workspace_ids()) and p.begin(dir, cur)) then return false end
            active = true
            feed(e)
            return true
        end,
        update = function(e)
            if active then feed(e) end
        end,
        finish = function(e)
            if not active then return end
            active = false
            local p = plugin()
            if p then
                p.finish(e.cancelled and true or false, vy)
                switch_now(p)
                watch()
            end
        end,
        is_active = function() return active end,
    }
end

-- SUPER + O etc.: open or close without a swipe. Returns false when not native.
function M.toggle()
    local p = plugin()
    if not p then return false end
    local s = p.snapshot()
    if s.phase == "closed" then
        local cur = active_id()
        if not cur then return true end
        apply_quality()
        p.setWorkspaces(workspace_ids())
        opening(p)
        p.open(cur)
    else
        p.close(true)
        switch_now(p)
    end
    watch()
    return true
end

-- Emergency: always safe, always works.
function M.reset()
    local p = plugin()
    if p then p.reset() end
    watching = false
    moved = false
    unseen = nil
    leave_keys()
end

return M
