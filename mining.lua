--==============================================================--
-- PIXEL EMPIRE | AUTO MINE V1.0
-- Mines ore rocks in Tidegrave Caverns (zone CV1).
--
-- Travel: Town -> fountain (wsReturn to the cave, or rpGo to the Roman Port)
--         -> Nerio on the east pier -> "caveEnter" -> CV1.
-- On the first visit it touches the cave Waystone, so a death or the next
-- trip comes straight back to the cave.
--
-- Mining follows the game's own client (Client.Mining):
--   Store.request("mineStart", { id = rock })      start on a rock (range 40)
--   Mine:FireServer("h", rock)  every 0.55 s       swing (stay within 48)
--   server {t="p", r=rock, id=prompt}               rhythm prompt
--   Mine:FireServer("p", prompt, elapsed)          answer it
--   server {t="r", g="perf"/"good"}, {t="g", i=ore, n=count}, {t="e"} rock done
--   Mine:FireServer("q")                            stop
--
-- The server flags a player after 300 prompts when more than 98% are perfect,
-- or when the answer times barely differ. So the answers are spread over the
-- perfect window and some are "good" on purpose, to hold PERFECT_TARGET.
--
-- What happened is saved in mine_log.txt (the executor's workspace folder).
-- Do not run it together with the raid, tower or AFK script: all press WASD.
--==============================================================--

local Players = game:GetService("Players")
local CoreGui = game:GetService("CoreGui")
local VIM = game:GetService("VirtualInputManager")
local UIS = game:GetService("UserInputService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local HttpService = game:GetService("HttpService")

local Player = Players.LocalPlayer
local Client = Player:WaitForChild("PlayerScripts"):WaitForChild("Client")
local Shared = ReplicatedStorage:WaitForChild("Shared")

local Me = require(Client:WaitForChild("Me"))
local Store = require(Client:WaitForChild("Store"))
local World = require(Client:WaitForChild("World"))
local Entities = require(Client:WaitForChild("Entities"))
local Net = require(Shared.Net)
local Defs = require(Shared.Config.MiningDefs)
local Status
pcall(function() Status = require(Client:WaitForChild("Status", 5)) end)

local RULES = Defs.RULES
local MineEvent = Net.event("Mine")

--==============================================================--
-- CONFIG
--==============================================================--

local CONFIG = {
    PERFECT_TARGET = 0.90,     -- share of perfect answers (window: - / +)
    PERFECT_MIN = 0.70,
    PERFECT_MAX = 0.95,        -- the server flags above 0.98
    PICK = "best",             -- "best": value of the ore, "nearest": closest rock

    CAVE = "CV1",
    MIN_LEVEL = 800,           -- Nerio refuses below this
    NERIO = { id = "CaveGuide", x = 1170, y = 660, reach = 50 },   -- Roman Port
    FOUNTAIN = { x = 640, y = 630, reach = 80 },                   -- Town

    STAND = 24,                -- walk this close to a rock
    START_RANGE = 36,          -- start mining within this (the game allows 40)
    KEEP_RANGE = 42,           -- walk back in above this (the game stops at 48)
    WALK_LIMIT = 40,           -- seconds to reach a rock, else skip it
    SKIP_FOR = 600,            -- seconds an unreachable rock is skipped
    IDLE_LIMIT = 20,           -- mining without any answer for this long: next rock
    SWING_JITTER = 0.08,       -- added to RULES.SWING at random
    SPOT_VISIT = 300,          -- seconds before an empty rock spot is checked again

    -- Answer times (seconds after the prompt appears).
    -- Game windows: good 0.45-0.60, perfect 0.60-0.76, good 0.76-0.85.
    PERFECT_FROM = 0.62, PERFECT_TO = 0.745,
    GOOD_EARLY_FROM = 0.48, GOOD_EARLY_TO = 0.575,
    GOOD_LATE_FROM = 0.78, GOOD_LATE_TO = 0.815,

    MOVE_INTERVAL = 0.05,
    LOOP_TIMEOUT = 15,         -- loop silent for this long: restart it
    AXIS_DEADZONE = 2.5,
    CELL = 16,                 -- size of a path finding square
    BODY = 6,                  -- our radius for path finding
    STUCK_TIME = 1.5,
}

local MAP_NAMES = { CV1 = "Tidegrave Caverns", UW1 = "Aurelian Reef", RPT = "Roman Port", Town = "Town" }

--==============================================================--
-- SETTINGS, STATE AND LOG
--==============================================================--

local Settings = { file = "pe_mining_" .. Player.UserId .. ".json" }

function Settings.load()
    pcall(function()
        if not isfile(Settings.file) then return end
        local saved = HttpService:JSONDecode(readfile(Settings.file))
        if tonumber(saved.perfect) then
            CONFIG.PERFECT_TARGET = math.clamp(tonumber(saved.perfect), CONFIG.PERFECT_MIN, CONFIG.PERFECT_MAX)
        end
        if saved.pick == "best" or saved.pick == "nearest" then CONFIG.PICK = saved.pick end
    end)
end

function Settings.save()
    pcall(function()
        writefile(Settings.file, HttpService:JSONEncode({ perfect = CONFIG.PERFECT_TARGET, pick = CONFIG.PICK }))
    end)
end

Settings.load()

local running = false
local session = 0
local stage, status = "Stopped", "Press Start. It walks to the cave by itself."
local heldKeys = {}
local keyCodes = { W = Enum.KeyCode.W, A = Enum.KeyCode.A, S = Enum.KeyCode.S, D = Enum.KeyCode.D }
local UI = { connections = {}, minimized = false }

local Log = { lines = {}, changed = false, savedAt = 0, startedAt = os.clock() }

function Log.describe(value, depth)
    depth = depth or 0
    if type(value) == "string" then return string.format("%q", value) end
    if type(value) ~= "table" then return tostring(value) end
    if depth >= 5 then return "{...}" end
    local parts = {}
    for key, item in pairs(value) do
        if key ~= "th" then table.insert(parts, tostring(key) .. "=" .. Log.describe(item, depth + 1)) end
    end
    table.sort(parts)
    return "{ " .. table.concat(parts, ", ") .. " }"
end

function Log.add(text)
    if #Log.lines >= 4000 then table.remove(Log.lines, 1) end
    table.insert(Log.lines, string.format("[%8.1f] %s", os.clock() - Log.startedAt, text))
    Log.changed = true
end

function Log.save(now)
    if not Log.changed or (not now and os.clock() - Log.savedAt < 10) then return end
    Log.changed, Log.savedAt = false, os.clock()
    pcall(writefile, "mine_log.txt", table.concat(Log.lines, "\n"))
end

local function setStatus(newStage, text)
    if newStage ~= stage then Log.add("stage: " .. newStage .. " | " .. tostring(text or "")) end
    stage, status = newStage, text or ""
end

--==============================================================--
-- PLAYER DATA
--==============================================================--

local function baseZone(zone)
    return string.match(tostring(zone or ""), "^[^#]+") or "UNKNOWN"
end

local function getZone()
    return baseZone(Me.zone or Store.zone)
end

local function getPosition()
    return tonumber(Me.x), tonumber(Me.y)
end

local function distanceTo(x, y)
    local px, py = getPosition()
    if not px or not py then return math.huge end
    return math.sqrt((x - px)^2 + (y - py)^2)
end

local function place()
    return string.format("%s (%.0f, %.0f)", tostring(Me.zone or Store.zone),
        tonumber(Me.x) or 0, tonumber(Me.y) or 0)
end

local function level()
    return tonumber(type(Store.data) == "table" and Store.data.level) or 0
end

--==============================================================--
-- VIRTUAL WASD
--==============================================================--

local function holdKey(name, state)
    if heldKeys[name] == state then return end
    heldKeys[name] = state
    pcall(function() VIM:SendKeyEvent(state, keyCodes[name], false, game) end)
end

local function releaseKeys()
    for name in pairs(keyCodes) do holdKey(name, false) end
end

local function forceReleaseKeys()
    heldKeys = {}
    releaseKeys()
end

local function moveToward(dx, dy)
    local horizontal = math.abs(dx) > CONFIG.AXIS_DEADZONE
    local vertical = math.abs(dy) > CONFIG.AXIS_DEADZONE
    holdKey("A", horizontal and dx < 0)
    holdKey("D", horizontal and dx > 0)
    holdKey("W", vertical and dy < 0)
    holdKey("S", vertical and dy > 0)
end

--==============================================================--
-- PATH FINDING (same as the AFK script)
-- A* over the game's own collision map, in the eight WASD directions.
--==============================================================--

local Nav = { path = nil, index = 1, cells = {}, cellsOf = nil }

function Nav.reset()
    Nav.path, Nav.goalX, Nav.goalY = nil, nil, nil
    Nav.lastX, Nav.lastY, Nav.movedAt = nil, nil, os.clock()
    Nav.endPath = nil
end

function Nav.blocked(cx, cy)
    local map, col = World.map, World.col
    if Nav.cellsOf ~= col then Nav.cells, Nav.cellsOf = {}, col end
    local key = cx * 4096 + cy
    local known = Nav.cells[key]
    if known ~= nil then return known end
    local x, y = (cx + 0.5) * CONFIG.CELL, (cy + 0.5) * CONFIG.CELL
    local blocked = cx < 0 or cy < 0 or x > (map.w or 1536) or y > (map.h or 1536)
    local bounds = map.bounds
    if not blocked and type(bounds) == "table" and tonumber(bounds[4]) then
        blocked = x < bounds[1] or y < bounds[2] or x > bounds[3] or y > bounds[4]
    end
    if not blocked then
        local ok, rx, ry = pcall(col.resolve, col, x, y, CONFIG.BODY)
        blocked = ok and math.abs(rx - x) + math.abs(ry - y) > 1
    end
    Nav.cells[key] = blocked
    return blocked
end

function Nav.freeCell(x, y)
    local cx, cy = math.floor(x / CONFIG.CELL), math.floor(y / CONFIG.CELL)
    for ring = 0, 8 do
        local bestX, bestY, bestDistance
        for ox = -ring, ring do
            for oy = -ring, ring do
                if math.max(math.abs(ox), math.abs(oy)) == ring and not Nav.blocked(cx + ox, cy + oy) then
                    local distance = ((cx + ox + 0.5) * CONFIG.CELL - x)^2
                        + ((cy + oy + 0.5) * CONFIG.CELL - y)^2
                    if not bestDistance or distance < bestDistance then
                        bestX, bestY, bestDistance = cx + ox, cy + oy, distance
                    end
                end
            end
        end
        if bestX then return bestX, bestY end
    end
    return nil
end

function Nav.find(fromX, fromY, toX, toY)
    if not World.map or not World.col then return nil end
    local sx, sy = Nav.freeCell(fromX, fromY)
    local gx, gy = Nav.freeCell(toX, toY)
    if not sx or not gx then return nil end

    local heap, size = {}, 0
    local function push(entry)
        size = size + 1
        local at = size
        while at > 1 do
            local above = at // 2
            if heap[above][1] <= entry[1] then break end
            heap[at] = heap[above]
            at = above
        end
        heap[at] = entry
    end
    local function pop()
        local top, last = heap[1], heap[size]
        heap[size] = nil
        size = size - 1
        if size > 0 then
            local at = 1
            while at * 2 <= size do
                local child = at * 2
                if child < size and heap[child + 1][1] < heap[child][1] then child = child + 1 end
                if heap[child][1] >= last[1] then break end
                heap[at] = heap[child]
                at = child
            end
            heap[at] = last
        end
        return top
    end
    local function estimate(cx, cy)
        local dx, dy = math.abs(cx - gx), math.abs(cy - gy)
        return math.max(dx, dy) + 0.4142 * math.min(dx, dy)
    end

    local startKey, goalKey = sx * 4096 + sy, gx * 4096 + gy
    local costs, parents, closed = { [startKey] = 0 }, {}, {}
    push({ estimate(sx, sy), sx, sy, 0 })
    local visited = 0
    while size > 0 do
        local node = pop()
        local cx, cy = node[2], node[3]
        local key = cx * 4096 + cy
        if key == goalKey then break end
        if not closed[key] then
            closed[key] = true
            visited = visited + 1
            if visited > 40000 then return nil end
            if visited % 1500 == 0 then task.wait() end
            for ox = -1, 1 do
                for oy = -1, 1 do
                    local nx, ny = cx + ox, cy + oy
                    if (ox ~= 0 or oy ~= 0) and not Nav.blocked(nx, ny)
                        and (ox == 0 or oy == 0 or not (Nav.blocked(nx, cy) or Nav.blocked(cx, ny))) then
                        local nextKey = nx * 4096 + ny
                        local nextCost = node[4] + ((ox ~= 0 and oy ~= 0) and 1.4142 or 1)
                        if not closed[nextKey] and nextCost < (costs[nextKey] or math.huge) then
                            costs[nextKey], parents[nextKey] = nextCost, key
                            push({ nextCost + estimate(nx, ny), nx, ny, nextCost })
                        end
                    end
                end
            end
        end
    end
    if goalKey ~= startKey and not parents[goalKey] then return nil end

    local cells, key = {}, goalKey
    while key do
        table.insert(cells, { key // 4096, key % 4096 })
        key = parents[key]
    end
    local corners = {}
    for index = #cells, 1, -1 do
        local before, cell, after = cells[index + 1], cells[index], cells[index - 1]
        if not before or not after or before[1] + after[1] ~= 2 * cell[1]
            or before[2] + after[2] ~= 2 * cell[2] then
            table.insert(corners, { (cell[1] + 0.5) * CONFIG.CELL, (cell[2] + 0.5) * CONFIG.CELL })
        end
    end
    return corners
end

-- One step towards a point. Returns true once we are `arrive` away from it, or
-- as close as the walls allow.
function Nav.go(x, y, arrive)
    local now = os.clock()
    local px, py = getPosition()
    if not px or not py or World.loading then
        releaseKeys()
        return false
    end
    if now - (Nav.calledAt or 0) > 0.5 then Nav.lastX = nil end
    Nav.calledAt = now
    if distanceTo(x, y) <= arrive then
        Nav.lastX = nil
        releaseKeys()
        return true
    end

    local zone = getZone()
    local moved = Nav.goalX ~= nil and (x - Nav.goalX)^2 + (y - Nav.goalY)^2 > 32^2
    if Nav.goalX == nil or Nav.zone ~= zone or Nav.again or (moved and now - Nav.foundAt > 0.6) then
        Nav.zone, Nav.goalX, Nav.goalY, Nav.foundAt, Nav.again = zone, x, y, now, nil
        Nav.path, Nav.index, Nav.endPath = Nav.find(px, py, x, y), 1, nil
        if not Nav.path then
            Log.add(string.format("no path from %s to (%.0f, %.0f), walking straight", place(), x, y))
        end
        px, py = getPosition()
    end

    if not Nav.lastX or (px - Nav.lastX)^2 + (py - Nav.lastY)^2 >= 9 then
        Nav.lastX, Nav.lastY, Nav.movedAt = px, py, now
    elseif now - Nav.movedAt >= CONFIG.STUCK_TIME then
        Nav.side = (Nav.side or 0) + 1
        Nav.sideUntil = now + 0.5
        Nav.lastX, Nav.again = nil, true
    end
    if now < (Nav.sideUntil or 0) then
        local angle = (Nav.side or 0) * 2.4
        moveToward(math.cos(angle) * 100, math.sin(angle) * 100)
        return false
    end

    local path = Nav.path
    if not path then
        moveToward(x - px, y - py)
        return false
    end
    while path[Nav.index] and (path[Nav.index][1] - px)^2 + (path[Nav.index][2] - py)^2 <= 81 do
        Nav.index = Nav.index + 1
    end
    local point = path[Nav.index]
    if point then
        Nav.endPath = nil
        moveToward(point[1] - px, point[2] - py)
        return false
    end
    local last = path[#path]
    if (last[1] - px)^2 + (last[2] - py)^2 > 50^2 then
        Nav.again = true
        return false
    end
    if Nav.endPath ~= path then Nav.endPath, Nav.endAt = path, now end
    if now - Nav.endAt > 1 then
        Nav.lastX = nil
        releaseKeys()
        return true
    end
    moveToward(x - px, y - py)
    return false
end

--==============================================================--
-- TRAVEL TO THE CAVE
--==============================================================--

local Travel = { requestAt = 0, refused = 0 }

function Travel.request(name)
    if os.clock() - Travel.requestAt < 2.5 then return end
    Travel.requestAt = os.clock()
    local from = place()
    local ok, accepted, answer = pcall(Store.request, name)
    Log.add(string.format("%s at %s: %s %s", name, from, tostring(ok and accepted),
        Log.describe(ok and answer or accepted)))
    if not (ok and accepted) then
        Travel.refused = Travel.refused + 1
        setStatus(stage, "Refused (" .. tostring(ok and answer or accepted) .. "). Trying again.")
    end
end

function Travel.gate(to)
    local map = World.map
    for _, list in ipairs({ map.warps or {}, map.gateMarks or {} }) do
        for _, gate in pairs(list) do
            if type(gate) == "table" and gate.to == to and tonumber(gate.x) and tonumber(gate.y) then
                local x, y, bounds = gate.ax or gate.x, gate.ay or gate.y, map.bounds
                if type(bounds) == "table" and tonumber(bounds[4]) then
                    x = math.clamp(x, bounds[1] + 5, bounds[3] - 5)
                    y = math.clamp(y, bounds[2] + 5, bounds[4] - 5)
                end
                return x, y
            end
        end
    end
    return nil
end

function Travel.waystone()
    local stone = World.map.waystone
    if type(stone) ~= "table" then
        releaseKeys()
        setStatus("Cannot travel from here", "Go to Town, the Roman Port or the cave first.")
        return
    end
    setStatus("Going to the cave", "Walking to the Waystone, back to Town.")
    if Nav.go(stone[1], stone[2], 32) then Travel.request("waystoneTown") end
end

function Travel.nerio()
    local x, y = CONFIG.NERIO.x, CONFIG.NERIO.y
    for _, npc in pairs(World.map.npcs or {}) do
        if type(npc) == "table" and npc.id == CONFIG.NERIO.id and tonumber(npc.x) then
            x, y = npc.x, npc.y
        end
    end
    setStatus("Going to the cave", string.format("Walking to Nerio, %.0f away.", distanceTo(x, y)))
    if Nav.go(x, y, CONFIG.NERIO.reach) then
        setStatus("Going to the cave", "Asking Nerio to dive.")
        Travel.request("caveEnter")
    end
end

-- One step towards the cave. Returns true when we are there.
function Travel.toCave()
    local zone = getZone()
    if zone == CONFIG.CAVE then return true end

    if zone == "Town" then
        local back = Player:GetAttribute("WsReturn")
        local direct = type(back) == "string" and baseZone(back) == CONFIG.CAVE and Travel.refused < 3
        if not direct and Player:GetAttribute("RpOpen") ~= true then
            releaseKeys()
            setStatus("Cannot travel", "Make an offering at the Roman Port fountain first. It opens the free warp.")
            return false
        end
        setStatus("Going to the cave", direct and "Fountain: back to the cave Waystone."
            or "Fountain: to the Roman Port.")
        if Nav.go(CONFIG.FOUNTAIN.x, CONFIG.FOUNTAIN.y, CONFIG.FOUNTAIN.reach) then
            Travel.request(direct and "wsReturn" or "rpGo")
        end
        return false
    end

    if zone == "RPT" then
        Travel.nerio()
        return false
    end

    if zone == "UW1" then -- the reef: walk back through the gate
        local x, y = Travel.gate(CONFIG.CAVE)
        if x then
            setStatus("Going to the cave", "Walking to the gate back to the cave.")
            Nav.go(x, y, 5)
            return false
        end
    end

    Travel.waystone()
    return false
end

--==============================================================--
-- TIMING: how long after a prompt we answer
--==============================================================--

local Timing = { perf = 0, good = 0, miss = 0, answered = 0, wantPerf = 0, chance = CONFIG.PERFECT_TARGET }

local function between(from, to)
    -- Two dice: most answers near the middle, some near the edges.
    return from + (to - from) * (math.random() + math.random()) / 2
end

-- The chance to aim for perfect follows the real result, so lag that turns a
-- perfect into a good is made up for.
function Timing.update()
    local graded = Timing.perf + Timing.good + Timing.miss
    local target = CONFIG.PERFECT_TARGET
    if graded < 15 then
        Timing.chance = target
        return
    end
    local rate = Timing.perf / graded
    Timing.chance = math.clamp(target + (target - rate) * 1.5, 0.5, math.min(0.96, target + 0.06))
end

function Timing.pick()
    if math.random() < Timing.chance then
        Timing.wantPerf = Timing.wantPerf + 1
        return between(CONFIG.PERFECT_FROM, CONFIG.PERFECT_TO), "perf"
    end
    if math.random() < 0.6 then
        return between(CONFIG.GOOD_EARLY_FROM, CONFIG.GOOD_EARLY_TO), "good"
    end
    return between(CONFIG.GOOD_LATE_FROM, CONFIG.GOOD_LATE_TO), "good"
end

function Timing.rate()
    local graded = Timing.perf + Timing.good + Timing.miss
    if graded == 0 then return nil end
    return Timing.perf / graded
end

--==============================================================--
-- MINING
--==============================================================--

local Mine = {
    current = nil,     -- { id, x, y, startedAt, nextSwing, activeAt }
    target = nil,      -- rock we walk to: { id, since }
    skip = {},         -- [rock id] = skipped until
    spotSeen = {},     -- [spot id] = last visited
    rocks = 0, ores = 0, byRarity = {}, lastOre = nil, combo = 0,
    startedAt = nil,
}

local function oreInfo(item)
    local ore = Defs.ORES[item]
    if ore then return ore.value or 6, ore.rarity or ore.band or "Common" end
    local bond = Defs.BONDS and Defs.BONDS[item]
    if bond then return 150, bond.rarity or "Rare" end
    return 6, "Common"
end

local function oreName(item)
    local ok, name = pcall(Defs.name, "en", item)
    return ok and type(name) == "string" and name or tostring(item)
end

-- Every rock the client knows about: id -> view.
local function rocks()
    local list = {}
    for id, view in pairs(Entities.views) do
        if type(view) == "table" and view.kind == "vein" and view.vein and tonumber(view.x) then
            list[id] = view
        end
    end
    return list
end

local function playersNear(x, y, radius)
    local count = 0
    for id, view in pairs(Entities.views) do
        if type(view) == "table" and view.kind == "player" and id ~= Entities.localId
            and tonumber(view.x) and (view.x - x)^2 + (view.y - y)^2 <= radius * radius then
            count = count + 1
        end
    end
    return count
end

local function crowdFactor(others)
    local share = 1
    for _, row in ipairs(Defs.CROWD or {}) do
        if others + 1 >= row[1] then share = row[2] end
    end
    return share
end

function Mine.pickRock()
    local now, best, bestScore = os.clock(), nil, -math.huge
    for id, view in pairs(rocks()) do
        if (Mine.skip[id] or 0) <= now then
            local distance = distanceTo(view.x, view.y)
            local score
            if CONFIG.PICK == "nearest" then
                score = -distance
            else
                local value = oreInfo(view.item)
                local size = Defs.SIZES[view.size] or Defs.SIZES.s
                local hitsLeft = (tonumber(view.mhp) or size.hits) * math.clamp(tonumber(view.hpFrac) or 1, 0, 1)
                score = value * crowdFactor(playersNear(view.x, view.y, RULES.RING))
                    / (1 + distance / 250 + hitsLeft / 20)
            end
            if score > bestScore then best, bestScore = id, score end
        end
    end
    return best
end

-- A rock spot nobody has looked at lately, for when no rock is known.
function Mine.pickSpot()
    local now, best, bestDistance = os.clock(), nil, math.huge
    for _, spot in ipairs(Defs.SPOTS or {}) do
        if not spot.wall and now - (Mine.spotSeen[spot.id] or -math.huge) > CONFIG.SPOT_VISIT then
            local distance = distanceTo(spot.x, spot.y)
            if distance < bestDistance then best, bestDistance = spot, distance end
        end
    end
    return best
end

function Mine.stop(tell)
    if Mine.current and tell then pcall(function() MineEvent:FireServer("q") end) end
    Mine.current = nil
end

function Mine.reset()
    Mine.stop(true)
    Mine.target = nil
end

function Mine.skipRock(id, why)
    Mine.skip[id] = os.clock() + CONFIG.SKIP_FOR
    Log.add("skip rock " .. tostring(id) .. ": " .. why)
    if Mine.target and Mine.target.id == id then Mine.target = nil end
    if Mine.current and Mine.current.id == id then Mine.stop(true) end
end

function Mine.start(id, view)
    local ok, accepted, answer = pcall(Store.request, "mineStart", { id = id })
    if ok and accepted then
        local now = os.clock()
        Mine.current = { id = id, startedAt = now, nextSwing = now, activeAt = now }
        Mine.combo = type(answer) == "table" and tonumber(answer.k) or 0
        Log.add(string.format("mining %s %s (%s) at %s", tostring(id), oreName(view.item),
            tostring(view.size), place()))
        return true
    end
    local why = ok and answer or accepted
    Log.add("mineStart " .. tostring(id) .. " refused: " .. Log.describe(why))
    if why == "far" then
        Nav.again = true
        Mine.target.tries = (Mine.target.tries or 0) + 1
        if Mine.target.tries >= 3 then Mine.skipRock(id, "too far 3 times") end
    else
        Mine.skipRock(id, "refused: " .. tostring(why))
    end
    return false
end

-- Answers to the server.
function Mine.onMessage(message)
    if type(message) ~= "table" then return end
    local current = Mine.current
    local kind = message.t

    if kind == "p" then
        if not current or message.r ~= current.id then return end
        current.activeAt = os.clock()
        local promptId, receivedAt = message.id, os.clock()
        local delay, aim = Timing.pick()
        task.delay(delay, function()
            if not running or Mine.current ~= current then return end
            local elapsed = os.clock() - receivedAt
            pcall(function() MineEvent:FireServer("p", promptId, elapsed) end)
            Timing.answered = Timing.answered + 1
            if Log.verbose then Log.add(string.format("prompt %s aim %s at %.3f", tostring(promptId), aim, elapsed)) end
        end)

    elseif kind == "r" then
        if current then current.activeAt = os.clock() end
        Mine.combo = tonumber(message.k) or 0
        if message.g == "perf" then
            Timing.perf = Timing.perf + 1
        elseif message.g == "good" then
            Timing.good = Timing.good + 1
        else
            Timing.miss = Timing.miss + 1
        end
        Timing.update()

    elseif kind == "g" then
        local item, count = message.i, tonumber(message.n) or 1
        if type(item) == "string" then
            local _, rarity = oreInfo(item)
            Mine.ores = Mine.ores + count
            Mine.byRarity[rarity] = (Mine.byRarity[rarity] or 0) + count
            Mine.lastOre = count .. "x " .. oreName(item)
            Log.add("got " .. Mine.lastOre .. " (" .. rarity .. ")")
        end

    elseif kind == "e" then
        if current and (message.r == nil or message.r == current.id) then
            Mine.rocks = Mine.rocks + 1
            Log.add("rock " .. tostring(current.id) .. " done " .. Log.describe(message))
            Mine.current, Mine.target = nil, nil
        end
    end
end

table.insert(UI.connections, MineEvent.OnClientEvent:Connect(function(message)
    if running then pcall(Mine.onMessage, message) end
end))

local function canSwing()
    if not Status then return true end
    local ok, cast = pcall(Status.canCast, nil)
    local okDodge, dodge = pcall(Status.canDodge)
    return not (ok and okDodge and not cast and not dodge)
end

-- One step of mining inside the cave.
function Mine.step()
    local now = os.clock()
    local current = Mine.current

    if current then
        local view = Entities.views[current.id]
        if not view then
            Log.add("rock " .. tostring(current.id) .. " is gone")
            Mine.current, Mine.target = nil, nil
            return
        end
        if now - current.activeAt > CONFIG.IDLE_LIMIT then
            Mine.skipRock(current.id, "no answer for " .. CONFIG.IDLE_LIMIT .. " s")
            return
        end
        local distance = distanceTo(view.x, view.y)
        if distance > CONFIG.KEEP_RANGE then
            Nav.go(view.x, view.y, CONFIG.STAND)
        else
            releaseKeys()
        end
        if distance <= RULES.RING and now >= current.nextSwing and canSwing() then
            current.nextSwing = now + RULES.SWING + math.random() * CONFIG.SWING_JITTER
            pcall(function() MineEvent:FireServer("h", current.id) end)
            pcall(function()
                Me.attackUntil = now + 0.3
                Me.face = view.x < Me.x and -1 or 1
            end)
        end
        local hp = math.clamp(tonumber(view.hpFrac) or 1, 0, 1)
        setStatus("Mining", string.format("%s (%s), %d%% left. Combo %d.",
            oreName(view.item), view.size == "b" and "big" or "small", math.floor(hp * 100 + 0.5), Mine.combo))
        return
    end

    -- Pick a rock, or keep walking to the one we picked.
    local target = Mine.target
    if target and (not Entities.views[target.id] or (Mine.skip[target.id] or 0) > now) then
        target, Mine.target = nil, nil
    end
    if not target then
        local id = Mine.pickRock()
        if id then
            target = { id = id, since = now }
            Mine.target = target
            Nav.reset()
        end
    end

    if not target then
        local spot = Mine.pickSpot()
        if not spot then
            releaseKeys()
            setStatus("Waiting for rocks", "Every rock is broken. They come back after 5 to 12 minutes.")
            return
        end
        setStatus("Looking for rocks", string.format("Walking to rock spot %s, %.0f away.",
            spot.id, distanceTo(spot.x, spot.y)))
        if Nav.go(spot.x, spot.y, 30) then Mine.spotSeen[spot.id] = now end
        return
    end

    local view = Entities.views[target.id]
    local distance = distanceTo(view.x, view.y)
    if distance <= CONFIG.START_RANGE then
        releaseKeys()
        Mine.start(target.id, view)
        return
    end
    if now - target.since > CONFIG.WALK_LIMIT then
        Mine.skipRock(target.id, "not reached in " .. CONFIG.WALK_LIMIT .. " s")
        return
    end
    setStatus("Walking to a rock", string.format("%s (%s), %.0f away.", oreName(view.item),
        view.size == "b" and "big" or "small", distance))
    if Nav.go(view.x, view.y, CONFIG.STAND) and distanceTo(view.x, view.y) > CONFIG.START_RANGE then
        Mine.skipRock(target.id, string.format("the walls stop us %.0f away", distanceTo(view.x, view.y)))
    end
end

--==============================================================--
-- MAIN LOOP
--==============================================================--

local State = { zone = nil, wasDead = false, waystoneDone = false }

local function step()
    if Me.dead then
        releaseKeys()
        if not State.wasDead then
            State.wasDead = true
            Mine.current, Mine.target = nil, nil
            Log.add("died at " .. place())
        end
        setStatus("You died", "Waiting to wake up at the Waystone.")
        task.wait(0.5)
        return
    end
    if State.wasDead then
        State.wasDead = false
        Nav.reset()
    end
    if World.loading or not World.map then
        releaseKeys()
        task.wait(0.2)
        return
    end

    local zone = getZone()
    if zone ~= State.zone then
        Log.add("now at " .. place() .. " WsReturn=" .. tostring(Player:GetAttribute("WsReturn")))
        State.zone = zone
        Mine.current, Mine.target = nil, nil
        Nav.reset()
        Travel.refused = 0
    end

    if level() > 0 and level() < CONFIG.MIN_LEVEL then
        releaseKeys()
        setStatus("Level too low", "The cave needs Lv " .. CONFIG.MIN_LEVEL .. ".")
        task.wait(1)
        return
    end

    if not Travel.toCave() then return end

    -- First visit: touch the cave Waystone, so we wake up and return here.
    if not State.waystoneDone then
        local back = Player:GetAttribute("WsReturn")
        local stone = World.map.waystone
        if (type(back) == "string" and baseZone(back) == CONFIG.CAVE) or type(stone) ~= "table" then
            State.waystoneDone = true
        else
            setStatus("Touching the Waystone", "So a death or the next trip comes back to the cave.")
            if Nav.go(stone[1], stone[2], 16) then
                State.stoneAt = State.stoneAt or os.clock()
                if os.clock() - State.stoneAt > 3 then
                    State.waystoneDone = true
                    Log.add("Waystone touched, WsReturn=" .. tostring(Player:GetAttribute("WsReturn")))
                end
            end
            return
        end
    end

    Mine.step()
end

local function stopMining()
    if running then Log.add("stop at " .. place()) end
    running = false
    session = session + 1
    Mine.stop(true)
    Mine.target = nil
    forceReleaseKeys()
    setStatus("Stopped", "Press Start. It walks to the cave by itself.")
end

local function startMining()
    if running then return end
    session = session + 1
    local mySession = session
    running = true
    State.zone, State.wasDead, State.waystoneDone, State.stoneAt = nil, false, false, nil
    Mine.current, Mine.target, Mine.skip = nil, nil, {}
    Mine.startedAt = Mine.startedAt or os.clock()
    Nav.reset()
    Log.add("start at " .. place() .. " level " .. level() .. " target perfect "
        .. math.floor(CONFIG.PERFECT_TARGET * 100) .. "% pick " .. CONFIG.PICK)

    task.spawn(function()
        while running and session == mySession do
            local beat, problem, ended = os.clock(), nil, false
            local worker = task.spawn(function()
                while running and session == mySession and not ended do
                    beat = os.clock()
                    local ok, message = pcall(step)
                    if not ok then
                        problem = tostring(message)
                        break
                    end
                    task.wait(CONFIG.MOVE_INTERVAL)
                end
                ended = true
            end)
            while not ended and running and session == mySession
                and os.clock() - beat < CONFIG.LOOP_TIMEOUT do
                task.wait(0.1)
            end
            if running and session == mySession then
                ended = true
                pcall(task.cancel, worker)
                forceReleaseKeys()
                Nav.reset()
                Mine.stop(true)
                Log.add("ERROR, loop restarted: " .. (problem or "no response"))
                warn("[PE MINE] loop restarted: " .. (problem or "no response"))
                task.wait(0.5)
            end
        end
        if session == mySession or not running then forceReleaseKeys() end
    end)
end

--==============================================================--
-- WINDOW
--==============================================================--

pcall(function()
    local old = CoreGui:FindFirstChild("PE_Mining")
    if old then old:Destroy() end
end)

local WINDOW_WIDTH = 330
local HEADER_HEIGHT = 40
local WINDOW_HEIGHT = HEADER_HEIGHT + 62 + 8 + 82 + 8 + 34 + 8 + 34 + 8 + 42 + 10

local THEME = {
    window = Color3.fromRGB(20, 17, 26),
    card = Color3.fromRGB(31, 27, 40),
    line = Color3.fromRGB(62, 53, 78),
    text = Color3.fromRGB(238, 233, 244),
    muted = Color3.fromRGB(160, 151, 175),
    gold = Color3.fromRGB(232, 184, 92),
    goldText = Color3.fromRGB(34, 25, 10),
    green = Color3.fromRGB(118, 204, 152),
    red = Color3.fromRGB(222, 84, 88),
}

local function make(class, parent, props)
    local obj = Instance.new(class)
    for key, value in pairs(props) do obj[key] = value end
    obj.Parent = parent
    return obj
end

local function round(obj, radius)
    make("UICorner", obj, { CornerRadius = UDim.new(0, radius) })
end

local function makeText(parent, text, x, y, width, height, size, color, bold)
    return make("TextLabel", parent, {
        BackgroundTransparency = 1,
        Position = UDim2.fromOffset(x, y),
        Size = UDim2.fromOffset(width, height),
        Font = bold and Enum.Font.GothamBold or Enum.Font.Gotham,
        Text = text,
        TextSize = size,
        TextColor3 = color,
        TextXAlignment = Enum.TextXAlignment.Left,
        TextYAlignment = Enum.TextYAlignment.Center,
        TextTruncate = Enum.TextTruncate.AtEnd,
    })
end

local function makeCard(parent, x, y, width, height)
    local card = make("Frame", parent, {
        Position = UDim2.fromOffset(x, y),
        Size = UDim2.fromOffset(width, height),
        BackgroundColor3 = THEME.card,
        BorderSizePixel = 0,
    })
    round(card, 8)
    return card
end

local function makeButton(parent, text, x, y, width, height, background, textColor)
    local obj = make("TextButton", parent, {
        Position = UDim2.fromOffset(x, y),
        Size = UDim2.fromOffset(width, height),
        BackgroundColor3 = background,
        BorderSizePixel = 0,
        Font = Enum.Font.GothamBold,
        Text = text,
        TextSize = 13,
        TextColor3 = textColor,
    })
    round(obj, 8)
    return obj
end

local Gui = make("ScreenGui", CoreGui, { Name = "PE_Mining", ResetOnSpawn = false, DisplayOrder = 998 })

local Main = make("Frame", Gui, {
    AnchorPoint = Vector2.new(0, 0.5),
    Position = UDim2.new(0, 16, 0.5, 0),
    Size = UDim2.fromOffset(WINDOW_WIDTH, WINDOW_HEIGHT),
    BackgroundColor3 = THEME.window,
    BorderSizePixel = 0,
    ClipsDescendants = true,
    Active = true,
})
round(Main, 12)
make("UIStroke", Main, { Color = THEME.line, Thickness = 1 })

do
    local camera = workspace.CurrentCamera
    local height = camera and camera.ViewportSize.Y or 0
    if height > 0 then
        make("UIScale", Main, { Scale = math.clamp((height - 32) / WINDOW_HEIGHT, 0.5, 1) })
    end
end

local Header = make("Frame", Main, {
    Size = UDim2.fromOffset(WINDOW_WIDTH, HEADER_HEIGHT),
    BackgroundTransparency = 1,
    Active = true,
})
UI.light = make("Frame", Header, {
    Position = UDim2.fromOffset(14, 16),
    Size = UDim2.fromOffset(8, 8),
    BackgroundColor3 = THEME.muted,
    BorderSizePixel = 0,
})
round(UI.light, 4)
makeText(Header, "Auto Mine", 30, 0, 180, HEADER_HEIGHT, 15, THEME.text, true)
UI.minimize = makeButton(Header, "-", WINDOW_WIDTH - 72, 7, 28, 26, THEME.card, THEME.muted)
UI.close = makeButton(Header, "X", WINDOW_WIDTH - 38, 7, 28, 26, THEME.card, THEME.muted)

local Body = make("Frame", Main, {
    Position = UDim2.fromOffset(0, HEADER_HEIGHT),
    Size = UDim2.fromOffset(WINDOW_WIDTH, WINDOW_HEIGHT - HEADER_HEIGHT),
    BackgroundTransparency = 1,
})

-- What the script is doing right now.
do
    local card = makeCard(Body, 10, 0, WINDOW_WIDTH - 20, 62)
    UI.stage = makeText(card, "", 12, 7, WINDOW_WIDTH - 110, 18, 14, THEME.gold, true)
    UI.clock = makeText(card, "", WINDOW_WIDTH - 100, 7, 68, 18, 12, THEME.muted)
    UI.clock.TextXAlignment = Enum.TextXAlignment.Right
    UI.status = makeText(card, "", 12, 26, WINDOW_WIDTH - 44, 30, 12, THEME.text)
    UI.status.TextWrapped = true
    UI.status.TextYAlignment = Enum.TextYAlignment.Top
end

-- Totals of this session.
do
    local card = makeCard(Body, 10, 70, WINDOW_WIDTH - 20, 82)
    UI.totals = makeText(card, "", 12, 6, WINDOW_WIDTH - 44, 18, 13, THEME.text, true)
    UI.rarity = makeText(card, "", 12, 25, WINDOW_WIDTH - 44, 18, 12, THEME.muted)
    UI.perfect = makeText(card, "", 12, 43, WINDOW_WIDTH - 44, 18, 12, THEME.text)
    UI.last = makeText(card, "", 12, 61, WINDOW_WIDTH - 44, 16, 11, THEME.muted)
end

-- Share of perfect answers.
do
    local card = makeCard(Body, 10, 160, WINDOW_WIDTH - 20, 34)
    makeText(card, "Perfect target", 12, 0, 186, 34, 12, THEME.text)
    local less = makeButton(card, "-", 196, 5, 28, 24, THEME.line, THEME.text)
    local value = makeText(card, "", 226, 0, 42, 34, 14, THEME.gold, true)
    value.TextXAlignment = Enum.TextXAlignment.Center
    local more = makeButton(card, "+", 270, 5, 28, 24, THEME.line, THEME.text)
    local function show() value.Text = math.floor(CONFIG.PERFECT_TARGET * 100 + 0.5) .. "%" end
    local function change(by)
        CONFIG.PERFECT_TARGET = math.clamp(math.floor(CONFIG.PERFECT_TARGET * 100 + 0.5) / 100 + by,
            CONFIG.PERFECT_MIN, CONFIG.PERFECT_MAX)
        Timing.update()
        show()
        Settings.save()
        Log.add("perfect target " .. math.floor(CONFIG.PERFECT_TARGET * 100 + 0.5) .. "%")
    end
    show()
    less.MouseButton1Click:Connect(function() change(-0.01) end)
    more.MouseButton1Click:Connect(function() change(0.01) end)
end

-- Which rock to take next.
do
    local card = makeCard(Body, 10, 202, WINDOW_WIDTH - 20, 34)
    makeText(card, "Pick rocks", 12, 0, 186, 34, 12, THEME.text)
    local switch = makeButton(card, "", 196, 5, 102, 24, THEME.gold, THEME.goldText)
    local function show()
        switch.Text = CONFIG.PICK == "best" and "BEST ORE" or "NEAREST"
        switch.BackgroundColor3 = CONFIG.PICK == "best" and THEME.gold or THEME.green
    end
    show()
    switch.MouseButton1Click:Connect(function()
        CONFIG.PICK = CONFIG.PICK == "best" and "nearest" or "best"
        Mine.target = nil
        show()
        Settings.save()
        Log.add("pick " .. CONFIG.PICK)
    end)
end

UI.start = makeButton(Body, "Start", 10, 244, WINDOW_WIDTH - 20, 42, THEME.gold, THEME.goldText)
UI.start.MouseButton1Click:Connect(function()
    if running then stopMining() else startMining() end
end)

UI.minimize.MouseButton1Click:Connect(function()
    UI.minimized = not UI.minimized
    local scale = Main:FindFirstChildOfClass("UIScale")
    local shift = (WINDOW_HEIGHT - HEADER_HEIGHT) / 2 * (scale and scale.Scale or 1)
    if UI.minimized then shift = -shift end
    local position = Main.Position
    Body.Visible = not UI.minimized
    Main.Size = UDim2.fromOffset(WINDOW_WIDTH, UI.minimized and HEADER_HEIGHT or WINDOW_HEIGHT)
    Main.Position = UDim2.new(position.X.Scale, position.X.Offset, position.Y.Scale, position.Y.Offset + shift)
    UI.minimize.Text = UI.minimized and "+" or "-"
end)

UI.close.MouseButton1Click:Connect(function()
    Gui:Destroy()
end)

do
    local dragInput, dragStart, startPosition
    Header.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1
            or input.UserInputType == Enum.UserInputType.Touch then
            dragInput = input
            dragStart = input.Position
            startPosition = Main.Position
        end
    end)
    table.insert(UI.connections, UIS.InputChanged:Connect(function(input)
        if not dragInput then return end
        if input ~= dragInput and not (input.UserInputType == Enum.UserInputType.MouseMovement
            and dragInput.UserInputType == Enum.UserInputType.MouseButton1) then
            return
        end
        local delta = input.Position - dragStart
        Main.Position = UDim2.new(startPosition.X.Scale, startPosition.X.Offset + delta.X,
            startPosition.Y.Scale, startPosition.Y.Offset + delta.Y)
    end))
    table.insert(UI.connections, UIS.InputEnded:Connect(function(input)
        if input == dragInput or input.UserInputType == Enum.UserInputType.MouseButton1 then
            dragInput = nil
        end
    end))
end

local function updateDisplay()
    UI.light.BackgroundColor3 = running and THEME.green or THEME.muted
    UI.stage.Text = stage
    UI.status.Text = status
    UI.start.Text = running and "Stop" or "Start"
    UI.start.BackgroundColor3 = running and THEME.red or THEME.gold
    UI.start.TextColor3 = running and THEME.text or THEME.goldText

    local minutes = Mine.startedAt and (os.clock() - Mine.startedAt) / 60 or 0
    UI.clock.Text = string.format("%d:%02d", minutes // 60, math.floor(minutes % 60))
    local perHour = minutes >= 1 and Mine.ores / minutes * 60 or 0
    UI.totals.Text = string.format("%d rocks  |  %d ores  |  %.0f / hour", Mine.rocks, Mine.ores, perHour)

    local parts = {}
    for _, rarity in ipairs({ "Legendary", "Epic", "Rare", "Magic", "Common" }) do
        if (Mine.byRarity[rarity] or 0) > 0 then
            table.insert(parts, Mine.byRarity[rarity] .. " " .. rarity)
        end
    end
    UI.rarity.Text = #parts > 0 and table.concat(parts, ", ") or "No ore yet"

    local graded = Timing.perf + Timing.good + Timing.miss
    local rate = Timing.rate()
    UI.perfect.Text = rate and string.format("Perfect %.0f%%  (%d perfect, %d good, %d miss)",
        rate * 100, Timing.perf, Timing.good, Timing.miss) or "Perfect: no prompt yet"
    UI.perfect.TextColor3 = (rate and graded >= 30 and rate > 0.96) and THEME.red or THEME.text
    UI.last.Text = Mine.lastOre and ("Last: " .. Mine.lastOre) or ""
end

--==============================================================--
-- START
--==============================================================--

Gui.Destroying:Connect(function()
    stopMining()
    for _, connection in ipairs(UI.connections) do connection:Disconnect() end
    Log.save(true)
end)

Log.add("loaded at " .. place() .. " level " .. level() .. " RpOpen=" .. tostring(Player:GetAttribute("RpOpen"))
    .. " WsReturn=" .. tostring(Player:GetAttribute("WsReturn")) .. " collision=" .. tostring(World.col ~= nil))

task.spawn(function()
    while Gui.Parent do
        local ok, problem = pcall(updateDisplay)
        if not ok and not UI.warned then
            UI.warned = true
            warn("[PE MINE] " .. tostring(problem))
            Log.add("display error: " .. tostring(problem))
        end
        Log.save()
        task.wait(0.2)
    end
end)

print("[Pixel Empire] Auto Mine V1.0 loaded")
