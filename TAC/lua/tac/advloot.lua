---@diagnostic disable: undefined-global, undefined-field, need-check-nil
-- ============================================================================
-- TAC/lua/tac/advloot.lua — Advanced Loot choices
-- ============================================================================
-- MQ2AutoLoot writes a default (Keep, or Quest|10 for a no-drop) the moment a
-- name is missing from Loot.ini, then clicks the Advanced Loot window. This
-- plugin pauses that corpse pulse so the rows stay on the window. A name that
-- already has a rule is applied with /advloot. A name that does not is listed
-- here. Choosing an action writes the same Loot.ini line MQ2AutoLoot reads
-- and sends the click. Changing the action on a row does that immediately.
-- The Loot.ini tab edits the same file: search, change, add, and delete rules.
--
-- /autoloot sell, deposit and barter do not look at UseAutoLoot, so those
-- merchant commands still run while the corpse pulse is paused.
-- Destroy is saved as Destroy and looted. This window does not delete the
-- item afterwards. Group pass-out (giving a stack to someone else because
-- this character is full) is MQ2AutoLoot's job and stays off with the pulse.
-- ============================================================================

local plugin = {
    id                 = 'advloot',
    name               = 'Advanced Loot',
    version            = '1.1.0',
    author             = 'Triune',
    description        = 'Older loot window. TAC Loots handles corpses now, so this stays off.',
    defaultEnabled     = false,
    tickInterval       = 0.25,
    runOutOfCombatOnly = false,
    hasThread          = false,
    window             = {
        label = 'Advanced Loot',
        tooltip = 'Toggles the Advanced Loot choice window (advloot plugin).',
        flag = 'show_advloot',
        key = 'advloot',
        desc = 'Choose Keep, Sell and the other loot rules while the Advanced Loot window is up',
        headerButton = false,
        order = 96,
    },
}

local core = nil  ---@type table
local ctrl, ImGui, mq = nil, nil, nil  ---@type table, table, table

local logic = {}

-- The actions MQ2AutoLoot understands. Anything else is rewritten by that
-- plugin, so the dropdown is exactly this list.
logic.ACTIONS = { 'Keep', 'Sell', 'Deposit', 'Barter', 'Quest', 'Gear', 'Ignore', 'Destroy' }

local TAKE = { Keep = true, Sell = true, Deposit = true, Barter = true, Destroy = true }

local function splitLines(text)
    local lines = {}
    local norm = tostring(text or ''):gsub('\r\n', '\n'):gsub('\r', '\n')
    local started = false
    for line in (norm .. '\n'):gmatch('(.-)\n') do
        started = true
        lines[#lines + 1] = line
    end
    if not started then lines[1] = '' end
    return lines
end

local function newlineOf(text)
    if tostring(text or ''):find('\r\n', 1, true) then return '\r\n' end
    return '\n'
end

local function joinLines(lines, nl)
    return table.concat(lines, nl)
end

-- First character, as MQ2AutoLoot uses it for the ini section. Empty when
-- the name cannot be a key (blank, or it contains '=' or a newline).
function logic.sectionFor(name)
    if type(name) ~= 'string' or name == '' then return nil end
    if name:find('=', 1, true) or name:find('\n', 1, true) or name:find('\r', 1, true) then return nil end
    return name:sub(1, 1)
end

function logic.parseIni(text)
    local settings, items = {}, {}
    local section = nil
    for _, line in ipairs(splitLines(text)) do
        local hdr = line:match('^%s*%[([^%]]+)%]%s*$')
        if hdr then
            section = hdr
        else
            local key, value = line:match('^([^=]+)=(.*)$')
            if key and section and key:sub(1, 1) ~= '|' then
                if section:lower() == 'settings' or section:lower() == 'global' then
                    settings[key] = value
                elseif #section == 1 then
                    items[key] = value
                end
            end
        end
    end
    return { settings = settings, items = items }
end

function logic.parseAction(value)
    if type(value) ~= 'string' or value == '' then return nil end
    local parts = {}
    local rest = value
    while rest do
        local bit, tail = rest:match('^([^|]*)|(.*)$')
        if bit == nil then
            parts[#parts + 1] = rest
            break
        end
        parts[#parts + 1] = bit
        rest = tail
    end
    local kind = parts[1]
    if not kind or kind == '' then return nil end
    local rec = { kind = kind, raw = value, count = nil, classes = nil }
    if kind == 'Quest' or kind == 'Barter' then
        rec.count = tonumber(parts[2]) or 1
    elseif kind == 'Gear' then
        rec.classes = {}
        rec.count = 1
        local i = 2
        while parts[i] ~= nil do
            local token = parts[i]
            if token == 'NumberToLoot' then
                rec.count = tonumber(parts[i + 1]) or 1
                break
            elseif token ~= '' and token ~= 'Classes' then
                rec.classes[#rec.classes + 1] = token:upper()
            end
            i = i + 1
        end
    end
    return rec
end

function logic.formatEntry(kind, count, classShort, classes)
    if kind == 'Quest' or kind == 'Barter' then
        local n = tonumber(count) or 1
        if n < 1 then n = 1 end
        return string.format('%s|%d', kind, math.floor(n))
    end
    if kind == 'Gear' then
        local n = tonumber(count) or 1
        if n < 1 then n = 1 end
        if type(classes) == 'table' and #classes > 0 then
            return string.format('Gear|Classes|%s|NumberToLoot|%d|', table.concat(classes, '|'), math.floor(n))
        end
        local cls = tostring(classShort or ''):upper()
        if cls == '' then return string.format('Gear|NumberToLoot|%d|', math.floor(n)) end
        return string.format('Gear|Classes|%s|NumberToLoot|%d|', cls, math.floor(n))
    end
    return kind
end

-- 'loot', 'leave', or 'ask'. Space is a heuristic: a free slot, or already
-- holding one (it may stack). Lore that is not in a bag is not visible here.
function logic.decide(rec, ctx)
    if type(rec) ~= 'table' or type(rec.kind) ~= 'string' then return 'ask' end
    ctx = ctx or {}
    local held = tonumber(ctx.held) or 0
    local freeSlots = tonumber(ctx.freeSlots) or 0
    local saveSlots = tonumber(ctx.saveSlots) or 0
    local haveItem = held > 0
    local function room()
        if haveItem then return true end
        return freeSlots > saveSlots
    end
    local kind = rec.kind
    if kind == 'Ignore' then return 'leave' end
    if TAKE[kind] then
        if kind == 'Destroy' then
            if haveItem or freeSlots > 0 then return 'loot' end
            return 'leave'
        end
        if room() then return 'loot' end
        return 'leave'
    end
    if kind == 'Quest' then
        local cap = tonumber(rec.count) or 1
        if held >= cap then return 'leave' end
        if room() then return 'loot' end
        return 'leave'
    end
    if kind == 'Gear' then
        local classes = rec.classes or {}
        if #classes > 0 then
            local mine = tostring(ctx.class or ''):upper()
            local okClass = false
            for i = 1, #classes do
                if classes[i] == mine then
                    okClass = true
                    break
                end
            end
            if not okClass then return 'leave' end
        end
        local cap = tonumber(rec.count) or 1
        if held >= cap then return 'leave' end
        if room() then return 'loot' end
        return 'leave'
    end
    return 'ask'
end

-- Display index, 1-based, the same number /advloot uses. who.master is this
-- character giving the shared stack to themselves. A group member who is not
-- the master looter answers Greed or No.
function logic.commandFor(where, index, action, who)
    index = tonumber(index)
    if not index or index < 1 then return nil end
    index = math.floor(index)
    who = who or {}
    if action ~= 'loot' and action ~= 'leave' then return nil end
    if where == 'personal' then
        if action == 'loot' then return string.format('/advloot personal %d loot', index) end
        return string.format('/advloot personal %d leave', index)
    end
    if where == 'shared' then
        if who.master then
            if action == 'leave' then return string.format('/advloot shared %d leave', index) end
            local name = tostring(who.name or '')
            if name == '' or name:find('%s') then return nil end
            return string.format('/advloot shared %d giveto %s', index, name)
        end
        if action == 'loot' then return string.format('/advloot shared %d gd', index) end
        return string.format('/advloot shared %d no', index)
    end
    return nil
end

function logic.lootFilePath(iniText, charName, configDir)
    local fallback = tostring(configDir or ''):gsub('[\\/]+$', '') .. '\\Loot.ini'
    if type(charName) ~= 'string' or charName == '' then return fallback end
    local want = charName:lower()
    local section = nil
    for _, line in ipairs(splitLines(iniText)) do
        local hdr = line:match('^%s*%[([^%]]+)%]%s*$')
        if hdr then
            section = hdr
        elseif section and section:lower() == want then
            local key, value = line:match('^([^=]+)=(.*)$')
            if key and key:lower() == 'lootini' and value and value ~= '' then
                return value
            end
        end
    end
    return fallback
end

-- Missing UseAutoLoot means on, matching MQ2AutoLoot's default of 1.
function logic.useAutoLoot(iniText, charName)
    if type(charName) ~= 'string' or charName == '' then return true end
    local want = charName:lower()
    local section = nil
    for _, line in ipairs(splitLines(iniText)) do
        local hdr = line:match('^%s*%[([^%]]+)%]%s*$')
        if hdr then
            section = hdr
        elseif section and section:lower() == want then
            local key, value = line:match('^([^=]+)=(.*)$')
            if key and key:lower() == 'useautoloot' then
                return tostring(value) ~= '0'
            end
        end
    end
    return true
end

local function finishLines(text, lines, nl)
    local out = joinLines(lines, nl)
    if out ~= '' and text and text ~= '' and (text:sub(-1) == '\n') and out:sub(-#nl) ~= nl then
        out = out .. nl
    end
    if (text == nil or text == '') and out:sub(-#nl) ~= nl then
        out = out .. nl
    end
    return out
end

local function blankToEmpty(text, lines)
    if #lines == 1 and lines[1] == '' and (text == nil or text == '') then return {} end
    return lines
end

-- Write or replace one item line. Other sections, comments and keys stay.
function logic.setItem(text, name, value)
    local section = logic.sectionFor(name)
    if not section then return text or '' end
    value = tostring(value or '')
    local nl = newlineOf(text)
    local lines = blankToEmpty(text, splitLines(text))
    local inSection = false
    local sectionAt = nil
    local replaced = false
    local insertAt = nil
    for i, line in ipairs(lines) do
        local hdr = line:match('^%s*%[([^%]]+)%]%s*$')
        if hdr then
            if inSection and not replaced then
                insertAt = i
                break
            end
            inSection = (hdr == section)
            if inSection then sectionAt = i end
        elseif inSection and not replaced then
            local key = line:match('^([^=]+)=(.*)$')
            if key == name then
                lines[i] = name .. '=' .. value
                replaced = true
            end
        end
    end
    if not replaced then
        if sectionAt then
            local at = insertAt
            if not at then
                at = #lines + 1
                if lines[#lines] == '' then at = #lines end
            end
            table.insert(lines, at, name .. '=' .. value)
        else
            if #lines > 0 and lines[#lines] ~= '' then lines[#lines + 1] = '' end
            lines[#lines + 1] = '[' .. section .. ']'
            lines[#lines + 1] = name .. '=' .. value
        end
    end
    return finishLines(text, lines, nl)
end

-- Remove one item line. The letter section and its banner stay.
function logic.removeItem(text, name)
    local section = logic.sectionFor(name)
    if not section then return text or '' end
    local nl = newlineOf(text)
    local lines = blankToEmpty(text, splitLines(text))
    local out = {}
    local inSection = false
    for _, line in ipairs(lines) do
        local hdr = line:match('^%s*%[([^%]]+)%]%s*$')
        if hdr then
            inSection = (hdr == section)
            out[#out + 1] = line
        elseif inSection then
            local key = line:match('^([^=]+)=(.*)$')
            if key ~= name then out[#out + 1] = line end
        else
            out[#out + 1] = line
        end
    end
    return finishLines(text, out, nl)
end

-- Replace one key in [Settings]. Item sections are left alone.
function logic.setSetting(text, key, value)
    if type(key) ~= 'string' or key == '' or key:find('=', 1, true) then return text or '' end
    value = tostring(value or '')
    local nl = newlineOf(text)
    local lines = blankToEmpty(text, splitLines(text))
    local inSection = false
    local sectionAt = nil
    local replaced = false
    local insertAt = nil
    for i, line in ipairs(lines) do
        local hdr = line:match('^%s*%[([^%]]+)%]%s*$')
        if hdr then
            if inSection and not replaced then
                insertAt = i
                break
            end
            inSection = hdr:lower() == 'settings'
            if inSection then sectionAt = i end
        elseif inSection and not replaced then
            local found = line:match('^([^=]+)=(.*)$')
            if found == key then
                lines[i] = key .. '=' .. value
                replaced = true
            end
        end
    end
    if not replaced then
        if sectionAt then
            local at = insertAt
            if not at then
                at = #lines + 1
                if lines[#lines] == '' then at = #lines end
            end
            table.insert(lines, at, key .. '=' .. value)
        else
            if #lines > 0 and lines[#lines] ~= '' then lines[#lines + 1] = '' end
            lines[#lines + 1] = '[Settings]'
            lines[#lines + 1] = key .. '=' .. value
        end
    end
    return finishLines(text, lines, nl)
end

plugin.logic = logic

local settings = {
    pauseAutoLoot = true,
    autoApply     = true,
    autoOpen      = true,
}

local state = {
    rows          = {},
    rules         = { settings = {}, items = {} },
    lootPath      = '',
    charName      = '',
    classShort    = '',
    freeSlots     = 0,
    master        = true,
    pauseSent     = false,
    pausedByUs    = false,
    expectConfirm = false,
    recent        = {},
    tries         = {},
    stuck         = {},
    pick          = {},
    count         = {},
    seenUnknown   = {},
    status        = '',
    iniFilter     = '',
    iniAdd        = '',
    iniAddKind    = 1,
    iniAddCount   = 10,
    iniPick       = {},
    iniCount      = {},
}

local RETRY_SEC = 2
local MAX_TRIES = 3

local function refresh()
    ctrl = core and core.ctrl
    ImGui = core and core.ImGui
    mq = core and core.mq
end

local function say(fmt, ...)
    print(string.format('\ag[Triune]\ax ' .. fmt, ...))
end

local function readText(path)
    if not path or path == '' then return nil end
    local f = io.open(path, 'rb')
    if not f then return nil end
    local text = f:read('*a')
    f:close()
    return text or ''
end

local function writeText(path, text)
    if not path or path == '' then return false end
    local f = io.open(path, 'wb')
    if not f then return false end
    f:write(text or '')
    f:close()
    return true
end

local function configDir()
    local dir = ''
    pcall(function() dir = tostring(mq.configDir or '') end)
    return dir
end

local function myName()
    local name = ''
    pcall(function() name = tostring(mq.TLO.Me.Name() or '') end)
    if name == '' or name == 'NULL' then
        pcall(function() name = tostring(mq.TLO.Me.CleanName() or '') end)
    end
    if name == '' or name == 'NULL' then return '' end
    return name
end

local function autoLootIniPath()
    local dir = configDir():gsub('[\\/]+$', '')
    if dir == '' then return '' end
    return dir .. '\\MQ2AutoLoot.ini'
end

local function reloadRules()
    state.charName = myName()
    local autoPath = autoLootIniPath()
    local autoText = readText(autoPath) or ''
    state.lootPath = logic.lootFilePath(autoText, state.charName, configDir())
    local lootText = readText(state.lootPath)
    state.rules = logic.parseIni(lootText or '')
end

local function ruleFor(name)
    local raw = state.rules.items and state.rules.items[name]
    if raw == nil then return nil end
    return logic.parseAction(raw)
end

local function heldCount(name)
    local n = 0
    pcall(function()
        n = tonumber(mq.TLO.FindItemCount('=' .. name)()) or 0
    end)
    return n
end

local function contextFor(name)
    return {
        held = heldCount(name),
        class = state.classShort,
        freeSlots = state.freeSlots,
        saveSlots = tonumber(state.rules.settings.SaveBagSlots) or 0,
    }
end

-- The list widget's item count, which is the 1-based index /advloot uses.
-- AdvLoot.PCount and SCount read the loot list pointer with no null check in
-- this MacroQuest build, so a tick before that pointer exists would crash.
local function listCount(childName)
    local count = 0
    pcall(function()
        local w = mq.TLO.Window('AdvancedLootWnd')
        if not w or not w() then return end
        local child = w.Child(childName)
        if not child or not child() then return end
        count = tonumber(child.Items()) or 0
    end)
    return count
end

local function readList(where, childName, memberList)
    local rows = {}
    local count = listCount(childName)
    for i = 1, count do
        local row = { where = where, index = i, name = '', id = '0', stack = 1, nodrop = false, greed = false, passed = false }
        pcall(function()
            local item = mq.TLO.AdvLoot[memberList](i)
            if item and item() then
                row.name = tostring(item.Name() or '')
                row.id = tostring(item.ID() or '0')
                row.stack = tonumber(item.StackSize()) or 1
                row.nodrop = item.NoDrop() and true or false
                if where == 'shared' then
                    row.greed = (item.Greed() or item.Need() or item.AlwaysGreed() or item.AlwaysNeed() or item.AutoRoll()) and true or false
                    row.passed = (item.No() or item.Never()) and true or false
                end
            end
        end)
        if row.name ~= '' then rows[#rows + 1] = row end
    end
    return rows
end

local function iAmMaster(name)
    local raidN = 0
    pcall(function() raidN = tonumber(mq.TLO.Raid.Members()) or 0 end)
    if raidN > 0 then
        local ml = ''
        pcall(function() ml = tostring(mq.TLO.Raid.MasterLooter.Name() or '') end)
        if ml == '' or ml == 'NULL' then
            pcall(function() ml = tostring(mq.TLO.Raid.Leader.Name() or '') end)
        end
        return ml ~= '' and ml:lower() == name:lower()
    end
    local groupN = 0
    pcall(function() groupN = tonumber(mq.TLO.Group.Members()) or 0 end)
    if groupN <= 0 then return true end
    local ml = ''
    pcall(function() ml = tostring(mq.TLO.Group.MasterLooter.Name() or '') end)
    if ml == '' or ml == 'NULL' then
        pcall(function() ml = tostring(mq.TLO.Group.Leader.Name() or '') end)
    end
    return ml ~= '' and ml:lower() == name:lower()
end

local function rowKey(row)
    return row.where .. ':' .. tostring(row.index) .. ':' .. row.name .. ':' .. tostring(row.id)
end

local function sendCommand(row, action)
    local cmd = logic.commandFor(row.where, row.index, action, { master = state.master, name = state.charName })
    if not cmd then
        state.status = 'No loot command for ' .. row.name
        return false
    end
    mq.cmd(cmd)
    state.recent[rowKey(row)] = os.clock()
    state.tries[rowKey(row)] = (state.tries[rowKey(row)] or 0) + 1
    if action == 'loot' and row.nodrop then state.expectConfirm = true end
    state.status = cmd
    return true
end

local function confirmNoDrop()
    if not state.expectConfirm then return false end
    local open = false
    local text = ''
    pcall(function()
        local w = mq.TLO.Window('ConfirmationDialogBox')
        if w and w() and w.Open() then
            open = true
            local child = w.Child('CD_TextOutput')
            if child and child() then text = tostring(child.Text() or '') end
        end
    end)
    if not open then return false end
    if text ~= '' and not text:lower():find('loot it', 1, true) then return false end
    mq.cmd('/notify ConfirmationDialogBox CD_Yes_Button leftmouseup')
    state.expectConfirm = false
    state.status = 'Accepted a no-drop loot confirmation.'
    return true
end

local function lootBusy()
    local busy = false
    pcall(function() busy = mq.TLO.AdvLoot.LootInProgress() == true end)
    return busy
end

local function pauseAutoLoot()
    if settings.pauseAutoLoot == false then return end
    if state.pauseSent then return end
    local name = myName()
    if name == '' then return end
    local loaded = false
    pcall(function()
        local p = mq.TLO.Plugin('mq2autoloot')
        loaded = p and p() and p.IsLoaded() and true or false
    end)
    if not loaded then
        state.pauseSent = true
        return
    end
    local text = readText(autoLootIniPath()) or ''
    if not logic.useAutoLoot(text, name) then
        state.pauseSent = true
        return
    end
    mq.cmd('/autoloot turn off')
    state.pauseSent = true
    state.pausedByUs = true
    say('Advanced Loot is choosing new drops. MQ2AutoLoot corpse looting is paused for this character. /autoloot sell, deposit and barter still work.')
end

local function resumeAutoLoot()
    if not state.pausedByUs then return end
    state.pausedByUs = false
    state.pauseSent = false
    local loaded = false
    pcall(function()
        local p = mq.TLO.Plugin('mq2autoloot')
        loaded = p and p() and p.IsLoaded() and true or false
    end)
    if loaded then mq.cmd('/autoloot turn on') end
end

local function applyChoice(row, kind, count)
    if logic.sectionFor(row.name) == nil then
        state.status = 'That item name cannot be written to Loot.ini.'
        return
    end
    reloadRules()
    local value = logic.formatEntry(kind, count, state.classShort)
    local text = readText(state.lootPath) or ''
    local updated = logic.setItem(text, row.name, value)
    if not writeText(state.lootPath, updated) then
        state.status = 'Could not write ' .. state.lootPath
        return
    end
    state.rules = logic.parseIni(updated)
    local action = (kind == 'Ignore') and 'leave' or 'loot'
    sendCommand(row, action)
    say('%s set to %s.', row.name, value)
end

local function queueApply(row, kind, count)
    if core and core.defer then
        core.defer('advloot apply', function() applyChoice(row, kind, count) end)
    else
        applyChoice(row, kind, count)
    end
end

local function writeLootText(updated, okStatus)
    if not writeText(state.lootPath, updated) then
        state.status = 'Could not write ' .. state.lootPath
        return false
    end
    state.rules = logic.parseIni(updated)
    state.status = okStatus
    return true
end

-- File edits wait until after the ImGui frame. Each one re-reads so two
-- edits in the same frame do not overwrite each other.
local function commitItem(name, kind, count, classes)
    local function go()
        if logic.sectionFor(name) == nil then
            state.status = 'That item name cannot be written to Loot.ini.'
            return
        end
        reloadRules()
        local value = logic.formatEntry(kind, count, state.classShort, classes)
        local text = readText(state.lootPath) or ''
        writeLootText(logic.setItem(text, name, value), string.format('%s set to %s.', name, value))
    end
    if core and core.defer then core.defer('advloot ini', go) else go() end
end

local function commitRemove(name)
    local function go()
        reloadRules()
        local text = readText(state.lootPath) or ''
        if writeLootText(logic.removeItem(text, name), 'Removed ' .. name .. '.') then
            state.iniPick[name] = nil
            state.iniCount[name] = nil
        end
    end
    if core and core.defer then core.defer('advloot ini', go) else go() end
end

local function commitSetting(key, value)
    local function go()
        reloadRules()
        local text = readText(state.lootPath) or ''
        writeLootText(logic.setSetting(text, key, value), key .. ' set to ' .. tostring(value) .. '.')
    end
    if core and core.defer then core.defer('advloot ini', go) else go() end
end

local function scan()
    state.charName = myName()
    pcall(function() state.classShort = tostring(mq.TLO.Me.Class.ShortName() or '') end)
    pcall(function() state.freeSlots = tonumber(mq.TLO.Me.FreeInventory()) or 0 end)
    state.master = iAmMaster(state.charName)
    reloadRules()
    local rows = {}
    local personal = readList('personal', 'ADLW_PLLList', 'PList')
    local shared = readList('shared', 'ADLW_CLLList', 'SList')
    for i = 1, #personal do rows[#rows + 1] = personal[i] end
    for i = 1, #shared do rows[#rows + 1] = shared[i] end
    state.rows = rows
    local live = {}
    local unknown = {}
    for i = 1, #rows do
        local key = rowKey(rows[i])
        live[key] = true
        local rec = ruleFor(rows[i].name)
        rows[i].action = logic.decide(rec, contextFor(rows[i].name))
        rows[i].rule = rec
        if rows[i].action == 'ask' then unknown[#unknown + 1] = rows[i].name end
    end
    for key in pairs(state.recent) do
        if not live[key] then
            state.recent[key] = nil
            state.tries[key] = nil
            state.stuck[key] = nil
        end
    end
    for name in pairs(state.seenUnknown) do
        local still = false
        for i = 1, #unknown do
            if unknown[i] == name then
                still = true
                break
            end
        end
        if not still then state.seenUnknown[name] = nil end
    end
    if settings.autoOpen and ctrl then
        for i = 1, #unknown do
            local name = unknown[i]
            if not state.seenUnknown[name] then
                state.seenUnknown[name] = true
                ctrl.show_advloot = true
            end
        end
    end
    return unknown
end

local function autoApply()
    if settings.autoApply == false then return end
    if lootBusy() then return end
    local now = os.clock()
    for i = 1, #state.rows do
        local row = state.rows[i]
        if row.action == 'loot' or row.action == 'leave' then
            -- A shared row that already shows Greed or No is waiting on the
            -- master looter. Clicking it again does not move it.
            local waiting = row.where == 'shared' and ((row.action == 'loot' and row.greed) or (row.action == 'leave' and row.passed))
            if not waiting then
                local key = rowKey(row)
                local tries = state.tries[key] or 0
                local last = state.recent[key] or 0
                if tries >= MAX_TRIES then
                    state.stuck[key] = true
                elseif (now - last) >= RETRY_SEC then
                    sendCommand(row, row.action)
                    return
                end
            end
        end
    end
end

function plugin.onInit(coreApi)
    core = coreApi
    refresh()
    if ctrl and ctrl.show_advloot == nil then ctrl.show_advloot = false end
    pauseAutoLoot()
end

function plugin.onDestroy()
    resumeAutoLoot()
end

function plugin.onTick()
    if not core then return end
    refresh()
    if not mq or not mq.TLO then return end
    pauseAutoLoot()
    if not mq.TLO.AdvLoot then return end
    if confirmNoDrop() then return end
    scan()
    autoApply()
end

local function actionIndex(kind)
    for i = 1, #logic.ACTIONS do
        if logic.ACTIONS[i] == kind then return i end
    end
    return 1
end

local function countDefault(kind, rec)
    local def = 1
    if kind == 'Quest' then def = tonumber(state.rules.settings.QuestKeep) or 10 end
    if rec and rec.kind == kind and rec.count then def = rec.count end
    return def
end

local function sortedItemNames()
    local names = {}
    local items = state.rules.items or {}
    for name in pairs(items) do names[#names + 1] = name end
    table.sort(names, function(a, b) return a:lower() < b:lower() end)
    return names
end

local function widgetId(prefix, name)
    return prefix .. tostring(name):gsub('#', '_')
end

-- Count fields save when the edit finishes. A spinner click is not a finished edit.
local function countField(id, kind, stored, rec)
    if kind ~= 'Quest' and kind ~= 'Gear' and kind ~= 'Barter' then return stored, false end
    local cur = stored or countDefault(kind, rec)
    ImGui.SetNextItemWidth(core.px(90))
    local nextCount = ImGui.InputInt(id, cur)
    local done = ImGui.IsItemDeactivatedAfterEdit()
    if nextCount < 1 then nextCount = 1 end
    return nextCount, done == true
end

local function drawIniTab(flags, MUTED)
    ImGui.TextWrapped('Changes here are written to Loot.ini. Picking an action saves it. A count saves when you leave the number.')
    local saveSlots = tonumber(state.rules.settings.SaveBagSlots) or 0
    local shownSlots = state.iniSlots
    if shownSlots == nil then shownSlots = saveSlots end
    ImGui.SetNextItemWidth(core.px(90))
    local newSlots = ImGui.InputInt('Free slots to leave##iniSlots', shownSlots)
    local slotsDone = ImGui.IsItemDeactivatedAfterEdit() == true
    if newSlots < 0 then newSlots = 0 end
    state.iniSlots = newSlots
    if newSlots == saveSlots then state.iniSlots = nil end
    if slotsDone and newSlots ~= saveSlots then commitSetting('SaveBagSlots', newSlots) end
    ImGui.SameLine()
    local questKeep = tonumber(state.rules.settings.QuestKeep) or 10
    local shownQuest = state.iniQuest
    if shownQuest == nil then shownQuest = questKeep end
    ImGui.SetNextItemWidth(core.px(90))
    local newQuest = ImGui.InputInt('Quest keep##iniQuest', shownQuest)
    local questDone = ImGui.IsItemDeactivatedAfterEdit() == true
    if newQuest < 1 then newQuest = 1 end
    state.iniQuest = newQuest
    if newQuest == questKeep then state.iniQuest = nil end
    if questDone and newQuest ~= questKeep then commitSetting('QuestKeep', newQuest) end

    ImGui.SetNextItemWidth(core.px(240))
    local filter = ImGui.InputTextWithHint('##iniFilter', 'Find an item', state.iniFilter or '')
    state.iniFilter = filter or ''
    ImGui.SetNextItemWidth(core.px(240))
    local addName = ImGui.InputTextWithHint('##iniAdd', 'Add an item name', state.iniAdd or '')
    state.iniAdd = addName or ''
    ImGui.SameLine()
    ImGui.SetNextItemWidth(core.px(110))
    local addKind = ImGui.Combo('##iniAddKind', state.iniAddKind or 1, logic.ACTIONS)
    state.iniAddKind = addKind
    local addKindName = logic.ACTIONS[addKind] or 'Keep'
    if addKindName == 'Quest' or addKindName == 'Gear' or addKindName == 'Barter' then
        ImGui.SameLine()
        local addCount, _ = countField('##iniAddN', addKindName, state.iniAddCount, nil)
        state.iniAddCount = addCount or state.iniAddCount
    end
    ImGui.SameLine()
    if ImGui.Button('Add##iniAddBtn') then
        local name = state.iniAdd or ''
        if logic.sectionFor(name) == nil then
            state.status = 'That item name cannot be written to Loot.ini.'
        else
            commitItem(name, addKindName, state.iniAddCount, nil)
            state.iniAdd = ''
            state.iniPick[name] = addKind
            state.iniCount[name] = state.iniAddCount
        end
    end

    local names = sortedItemNames()
    local query = (state.iniFilter or ''):lower()
    local shown = 0
    local _, availY = ImGui.GetContentRegionAvail()
    if type(availY) ~= 'number' or availY < core.px(60) then availY = core.px(140) end
    availY = availY - core.px(22)
    if availY < core.px(40) then availY = core.px(40) end
    local childOpen = ImGui.BeginChild('##iniScroll', 0, availY)
    if childOpen and ImGui.BeginTable('##iniRules', 4, flags) then
        ImGui.TableSetupColumn('Item')
        ImGui.TableSetupColumn('Saved')
        ImGui.TableSetupColumn('Choice')
        if ImGuiTableColumnFlags then
            ImGui.TableSetupColumn('Remove', ImGuiTableColumnFlags.WidthFixed, core.px(64))
        else
            ImGui.TableSetupColumn('Remove')
        end
        ImGui.TableHeadersRow()
        for _, name in ipairs(names) do
            if query == '' or name:lower():find(query, 1, true) then
                shown = shown + 1
                local raw = state.rules.items[name]
                local rec = logic.parseAction(raw)
                local id = widgetId('ini', name)
                ImGui.TableNextRow()
                ImGui.TableNextColumn()
                ImGui.Text(name)
                if rec and rec.kind == 'Gear' and rec.classes and #rec.classes > 0 then
                    ImGui.TextColored(MUTED[1], MUTED[2], MUTED[3], MUTED[4], table.concat(rec.classes, ', '))
                end
                ImGui.TableNextColumn()
                ImGui.Text(raw or '')
                ImGui.TableNextColumn()
                local picked = state.iniPick[name] or actionIndex(rec and rec.kind)
                ImGui.SetNextItemWidth(core.px(110))
                local newPick, chose = ImGui.Combo('##' .. id, picked, logic.ACTIONS)
                state.iniPick[name] = newPick
                local kind = logic.ACTIONS[newPick] or 'Keep'
                local classes = (kind == 'Gear' and rec and rec.kind == 'Gear') and rec.classes or nil
                local nextCount, countDone = countField('##n' .. id, kind, state.iniCount[name], rec)
                if nextCount then state.iniCount[name] = nextCount end
                if chose and newPick >= 1 then
                    commitItem(name, kind, nextCount, classes)
                elseif countDone then
                    commitItem(name, kind, nextCount, classes)
                end
                ImGui.TableNextColumn()
                if ImGui.SmallButton('Delete##' .. id) then commitRemove(name) end
            end
        end
        if shown == 0 then
            ImGui.TableNextRow()
            ImGui.TableNextColumn()
            ImGui.TextDisabled(query == '' and 'Loot.ini has no item rules.' or 'No item matches.')
        end
        ImGui.EndTable()
    end
    ImGui.EndChild()
    ImGui.TextColored(MUTED[1], MUTED[2], MUTED[3], MUTED[4], string.format('%d shown, %d in the file.', shown, #names))
end

local function drawWindow()
    if not ctrl or not ctrl.show_advloot then return end
    local c = core.colors or {}
    local GOOD = c.GOOD or { 0.40, 0.85, 0.50, 1 }
    local WARN = c.WARN or { 0.95, 0.75, 0.30, 1 }
    local MUTED = c.MUTED or { 0.55, 0.60, 0.65, 1 }
    local GOLD = c.GOLD or { 1.0, 0.70, 0.54, 1 }

    core.pushTheme()
    ImGui.SetNextWindowSize(core.px(640), core.px(360), ImGuiCond and ImGuiCond.FirstUseEver or 0)
    local windowFlags = 0
    if ImGuiWindowFlags and bit then
        windowFlags = bit.bor(ImGuiWindowFlags.AlwaysUseWindowPadding) ---@diagnostic disable-line: deprecated
    end
    core.preBeginWindow('advloot')
    local open, draw = ImGui.Begin('Advanced Loot###TriuneAdvLoot', ctrl.show_advloot, core.windowFlags and core.windowFlags('advloot', windowFlags) or windowFlags)
    if not open then
        ctrl.show_advloot = false
        if core.preEndWindow then core.preEndWindow('advloot', false) end
        ImGui.End()
        core.popTheme()
        if core.saveLoadout then core.saveLoadout(true) end
        return
    end
    if not draw then
        if core.preEndWindow then core.preEndWindow('advloot', false) end
        ImGui.End()
        core.popTheme()
        return
    end
    core.postBeginWindow('advloot')

    ImGui.TextColored(GOLD[1], GOLD[2], GOLD[3], GOLD[4], 'Advanced Loot')
    ImGui.SameLine()
    ImGui.TextDisabled(state.master and 'master looter' or 'group member')
    if state.lootPath ~= '' then
        ImGui.TextDisabled(state.lootPath)
    end
    if state.status ~= '' then
        ImGui.TextColored(WARN[1], WARN[2], WARN[3], WARN[4], state.status)
    end

    local flags = 0
    if ImGuiTableFlags and bit then
        flags = bit.bor(ImGuiTableFlags.RowBg or 0, ImGuiTableFlags.Borders or 0, ImGuiTableFlags.SizingStretchProp or 0)
    end
    if not ImGui.BeginTabBar('##advlootTabs') then
        if core.preEndWindow then core.preEndWindow('advloot', true) end
        ImGui.End()
        core.popTheme()
        return
    end
    if ImGui.BeginTabItem('Drops##advlootDrops') then
    ImGui.TextWrapped('A saved name is looted or left on its own. Choosing an action writes Loot.ini and loots or leaves that row.')
    if settings.pauseAutoLoot then
        ImGui.TextColored(MUTED[1], MUTED[2], MUTED[3], MUTED[4], 'MQ2AutoLoot corpse looting is paused. /autoloot sell, deposit and barter still work.')
    end
    if ImGui.BeginTable('##advlootRows', 6, flags) then
        ImGui.TableSetupColumn('List')
        ImGui.TableSetupColumn('Item')
        ImGui.TableSetupColumn('Qty')
        ImGui.TableSetupColumn('Saved')
        ImGui.TableSetupColumn('Choice')
        ImGui.TableSetupColumn('Apply')
        ImGui.TableHeadersRow()
        for i = 1, #state.rows do
            local row = state.rows[i]
            local key = rowKey(row)
            ImGui.TableNextRow()
            ImGui.TableNextColumn()
            ImGui.Text(row.where == 'shared' and 'Shared' or 'Personal')
            ImGui.TableNextColumn()
            if row.action == 'ask' then
                ImGui.TextColored(WARN[1], WARN[2], WARN[3], WARN[4], row.name)
            else
                ImGui.TextColored(GOOD[1], GOOD[2], GOOD[3], GOOD[4], row.name)
            end
            if row.nodrop then
                ImGui.SameLine()
                ImGui.TextDisabled('no-drop')
            end
            if state.stuck[key] then
                ImGui.SameLine()
                ImGui.TextDisabled('still there')
            end
            ImGui.TableNextColumn()
            ImGui.Text(tostring(row.stack or 1))
            ImGui.TableNextColumn()
            ImGui.Text(row.rule and row.rule.raw or 'new')
            ImGui.TableNextColumn()
            local picked = state.pick[key]
            if picked == nil then
                -- A new name has no selection yet, so choosing Keep is a change.
                picked = (row.rule and row.rule.kind) and actionIndex(row.rule.kind) or 0
            end
            local newPick, chose = ImGui.Combo('##advKind' .. key, picked, logic.ACTIONS)
            state.pick[key] = newPick
            local kind = logic.ACTIONS[newPick] or 'Keep'
            local nextCount, countDone = countField('##advN' .. key, kind, state.count[key], row.rule)
            if nextCount then state.count[key] = nextCount end
            if chose and newPick >= 1 then
                queueApply(row, kind, nextCount)
            elseif countDone then
                queueApply(row, kind, nextCount)
            end
            ImGui.TableNextColumn()
            if ImGui.SmallButton('Apply##advOk' .. key) then
                queueApply(row, kind, state.count[key])
            end
        end
        if #state.rows == 0 then
            ImGui.TableNextRow()
            ImGui.TableNextColumn()
            ImGui.TextDisabled('Nothing in the Advanced Loot window.')
        end
        ImGui.EndTable()
    end
    ImGui.TextDisabled('Destroy is saved and looted. This window does not delete it. A full bag or the wrong class leaves the row instead of taking it.')
    ImGui.EndTabItem()
    end
    if ImGui.BeginTabItem('Loot.ini##advlootIni') then
        drawIniTab(flags, MUTED)
        ImGui.EndTabItem()
    end
    ImGui.EndTabBar()

    if core.preEndWindow then core.preEndWindow('advloot', true) end
    ImGui.End()
    core.popTheme()
end

function plugin.onDrawUI()
    if not core then return end
    refresh()
    drawWindow()
end

function plugin.onDrawSettings()
    if not core then return end
    refresh()
    local GOLD = (core.colors and core.colors.GOLD) or { 1, 0.7, 0.54, 1 }
    if core.accent then core.accent(GOLD, 'Advanced Loot') end
    local open = ctrl and ctrl.show_advloot == true
    if ImGui.Button((open and 'Window: Visible (Click to Hide)' or 'Window: Hidden (Click to Show)') .. '##advlootToggle', core.px(280), core.px(24)) then
        plugin.openWindow(not open)
    end
    local pause = ImGui.Checkbox('Pause MQ2AutoLoot corpse looting##advlootPause', settings.pauseAutoLoot == true)
    if pause ~= (settings.pauseAutoLoot == true) then
        settings.pauseAutoLoot = pause
        if pause then
            state.pauseSent = false
            pauseAutoLoot()
        else
            resumeAutoLoot()
        end
    end
    if ImGui.IsItemHovered() then ImGui.SetTooltip('%s', 'Turns /autoloot off for this character while this plugin is enabled, so new rows stay on the Advanced Loot window.') end
    local apply = ImGui.Checkbox('Apply saved rules automatically##advlootAuto', settings.autoApply == true)
    if apply ~= (settings.autoApply == true) then settings.autoApply = apply end
    local pop = ImGui.Checkbox('Open this window for a new item name##advlootPop', settings.autoOpen == true)
    if pop ~= (settings.autoOpen == true) then settings.autoOpen = pop end
    ImGui.TextDisabled(state.lootPath ~= '' and state.lootPath or 'Loot.ini path appears once you are in game.')
end

function plugin.onSaveSettings()
    return {
        pauseAutoLoot = settings.pauseAutoLoot == true,
        autoApply = settings.autoApply == true,
        autoOpen = settings.autoOpen == true,
    }
end

function plugin.onLoadSettings(saved)
    if type(saved) ~= 'table' then return end
    if saved.pauseAutoLoot ~= nil then settings.pauseAutoLoot = saved.pauseAutoLoot == true end
    if saved.autoApply ~= nil then settings.autoApply = saved.autoApply == true end
    if saved.autoOpen ~= nil then settings.autoOpen = saved.autoOpen == true end
end

function plugin.openWindow(val)
    refresh()
    if not ctrl then return end
    if val == nil then val = not ctrl.show_advloot end
    ctrl.show_advloot = (val == true)
    if core.saveLoadout then core.saveLoadout(true) end
end

function plugin.onCommand(cmd, args)
    if cmd ~= 'advloot' and cmd ~= 'lootui' then return false end
    refresh()
    local sub = (args and args[2]) and string.lower(tostring(args[2])) or ''
    if sub == 'on' then
        plugin.openWindow(true)
    elseif sub == 'off' then
        plugin.openWindow(false)
    else
        plugin.openWindow()
    end
    say('Advanced Loot window %s.', (ctrl and ctrl.show_advloot) and 'open' or 'closed')
    return true
end

plugin.help = {
    '  \ag/ac advloot\ax - Toggle the Advanced Loot choice window',
    '  \ag/ac advloot on|off\ax - Show or hide it',
}

plugin.settings = settings
plugin.state = state

return plugin
