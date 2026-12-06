local addonName, ns = ...

---------------------------------------------------------------------------
-- Loot log and addon message log
--
-- Both are stored as top-level GudaChatCharDB arrays (per character), deliberately NOT inside
-- GudaChatCharDB.history: InitHistorySeq deletes any history entry without string
-- sender/message fields, and #HISTORY_FILTER_KEYS is the per-channel prune
-- divisor, so adding buckets there would shrink every chat channel's cap.
---------------------------------------------------------------------------

ns.LOOT_LOG_DEFAULT = 500
ns.ADDON_LOG_DEFAULT = 300

---------------------------------------------------------------------------
-- Ring buffer storage
--
-- Each log is an array of entries plus a `head` field: the index of the oldest entry.
-- While the log is below its cap new entries are appended (head stays 1); once full,
-- the oldest slot is overwritten and head moves on, so a push never shifts the array
-- (tremove(list, 1) moved every entry on every line before). Arrays saved by older
-- versions have no head and read as head 1, so they need no migration.
---------------------------------------------------------------------------

-- Rewrites the log in oldest-first order keeping only the newest `cap` entries, head 1.
-- Needed only when the cap changes or an unrolled array must grow again.
local function Normalize(list, cap)
    local size = #list
    local head = list.head or 1
    local ordered = {}
    for offset = 0, size - 1 do
        ordered[#ordered + 1] = list[(head - 1 + offset) % size + 1]
    end
    local first = math.max(1, #ordered - cap + 1)
    wipe(list)
    for i = first, #ordered do
        list[#list + 1] = ordered[i]
    end
    list.head = 1
end

local function Push(list, cap, entry)
    if type(list) ~= "table" then return end
    local size = #list
    local head = list.head or 1
    if size > cap or (size < cap and head ~= 1) then
        Normalize(list, cap)
        size, head = #list, 1
    end
    if size < cap then
        list[size + 1] = entry
        list.head = 1
        return
    end
    list[head] = entry
    list.head = head % size + 1
end

ns.PushLog = Push

-- Calls fn(entry) for every log entry, oldest first
function ns.ForEachLogEntry(list, fn)
    if type(list) ~= "table" then return end
    local size = #list
    local head = list.head or 1
    for offset = 0, size - 1 do
        fn(list[(head - 1 + offset) % size + 1])
    end
end

-- Drops entries beyond the cap, e.g. after the cap was lowered or on load
function ns.TrimLog(list, cap)
    if type(list) == "table" and #list > cap then
        Normalize(list, cap)
    end
end

function ns.LootLogCap()
    return GudaChatDB and GudaChatDB.lootLogMax or ns.LOOT_LOG_DEFAULT
end

function ns.AddonLogCap()
    return GudaChatDB and GudaChatDB.addonLogMax or ns.ADDON_LOG_DEFAULT
end

---------------------------------------------------------------------------
-- Loot source tracking
--
-- CHAT_MSG_LOOT carries the looter but never the unit that dropped the item,
-- so remember it while the loot window is open and attach it to the loot
-- lines that follow.
---------------------------------------------------------------------------

local lastLootSource
local clearSourceAt

-- Read the loot window title across client versions (the frame differs).
local function LootWindowTitle()
    local fs = _G["LootFrameTitleText"]
    if not fs and LootFrame then
        fs = LootFrame.TitleText or LootFrame.Title
    end
    if fs and fs.GetText then
        local ok, text = pcall(fs.GetText, fs)
        if ok and type(text) == "string" and text ~= "" then
            return text
        end
    end
    return nil
end

local function CaptureLootSource()
    clearSourceAt = nil

    -- A looted corpse is normally the current target. UnitName can return a
    -- secret string on modern clients while we're tainted, so it must go
    -- through SafeName before it can be stored or compared.
    if UnitExists("target") and UnitIsDead("target") then
        local name = ns.SafeName(UnitName("target"))
        if name and name ~= "" then
            lastLootSource = name
            return
        end
    end

    -- Chests, herb nodes, ore veins, mail: no unit, but the window is titled.
    lastLootSource = LootWindowTitle()
end

---------------------------------------------------------------------------
-- Loot line parsing
--
-- CHAT_MSG_LOOT also carries the roll messages ("selected Need for", "Need Roll - 54
-- for", "won:"), which are not loot. A line counts only when it matches one of
-- Blizzard's localized loot sentences, read from the client's own format globals so it
-- works in every language. Self lines are listed first: the loot source (the corpse or
-- chest the player opened) only belongs to the player's own loot.
---------------------------------------------------------------------------

local LOOT_FORMATS = {
    { "LOOT_ITEM_SELF_MULTIPLE", true },
    { "LOOT_ITEM_SELF", true },
    { "LOOT_ITEM_PUSHED_SELF_MULTIPLE", true },
    { "LOOT_ITEM_PUSHED_SELF", true },
    { "LOOT_ITEM_CREATED_SELF_MULTIPLE", true },
    { "LOOT_ITEM_CREATED_SELF", true },
    { "LOOT_ITEM_BONUS_ROLL_SELF_MULTIPLE", true },
    { "LOOT_ITEM_BONUS_ROLL_SELF", true },
    { "LOOT_ITEM_MULTIPLE", false },
    { "LOOT_ITEM", false },
    { "LOOT_ITEM_PUSHED_MULTIPLE", false },
    { "LOOT_ITEM_PUSHED", false },
    { "LOOT_ITEM_BONUS_ROLL_MULTIPLE", false },
    { "LOOT_ITEM_BONUS_ROLL", false },
}

-- "%s receives loot: %sx%d." -> "^(.+) receives loot: (.+)x(%d+)%.$", including the
-- positional "%1$s" form some locales use.
local function FormatToPattern(format)
    local pattern = format:gsub("([%^%$%(%)%.%[%]%*%+%-%?])", "%%%1")
    pattern = pattern:gsub("%%%d%%%$s", "(.+)")
    pattern = pattern:gsub("%%%d%%%$d", "(%%d+)")
    pattern = pattern:gsub("%%s", "(.+)")
    pattern = pattern:gsub("%%d", "(%%d+)")
    return "^" .. pattern .. "$"
end

local lootPatterns

local function BuildLootPatterns()
    lootPatterns = {}
    for _, def in ipairs(LOOT_FORMATS) do
        local format = _G[def[1]]
        if type(format) == "string" and format ~= "" then
            tinsert(lootPatterns, { pattern = FormatToPattern(format), isSelf = def[2] })
        end
    end
end

-- Returns isSelf and the item count for a loot line, or nil for anything else
local function ParseLootLine(text)
    if not lootPatterns then BuildLootPatterns() end
    for _, def in ipairs(lootPatterns) do
        local captures = { text:match(def.pattern) }
        if captures[1] then
            local count = 1
            for _, capture in ipairs(captures) do
                if capture:find("^%d+$") then
                    count = tonumber(capture)
                end
            end
            return def.isSelf, count
        end
    end
    return nil
end
ns.ParseLootLine = ParseLootLine

local lootFrame = CreateFrame("Frame")
lootFrame:SetScript("OnEvent", function(self, event, msg, sender, ...)
    if not GudaChatDB then return end

    if event == "LOOT_READY" or event == "LOOT_OPENED" then
        CaptureLootSource()
        return
    end

    if event == "LOOT_CLOSED" then
        -- Not cleared immediately: with autoloot, CHAT_MSG_LOOT can arrive
        -- after the window has already closed.
        clearSourceAt = GetTime() + 2
        C_Timer.After(2, function()
            if clearSourceAt and GetTime() >= clearSourceAt then
                lastLootSource = nil
                clearSourceAt = nil
            end
        end)
        return
    end

    -- CHAT_MSG_LOOT
    if not GudaChatDB.logLoot then return end
    local text = ns.SafeName(msg)
    if not text then return end

    local isSelf, count = ParseLootLine(text)
    if isSelf == nil then return end
    local link = text:match("(|c%x+|Hitem:.-|h.-|h|r)") or text:match("(|Hitem:.-|h.-|h)")
    if not link then return end

    if not GudaChatCharDB then return end
    Push(GudaChatCharDB.lootLog, ns.LootLogCap(), {
        time = time(),
        -- The event's message is already the finished, localized chat line
        -- ("You receive loot: [Item]x2.", "Vieta receives loot: [Item]."), so
        -- storing it verbatim makes the Loot tab read exactly like chat.
        message = text,
        item = link,
        count = count,
        looter = ns.SafeName(sender) or "",
        source = isSelf and lastLootSource or nil,
    })
end)

---------------------------------------------------------------------------
-- Addon message capture
--
-- Addons print through frame:AddMessage, which never reaches a chat message
-- event filter. Hook AddMessage (via hooksecurefunc — assigning our own
-- closure to a Blizzard frame method taints the field) and treat everything
-- that did not arrive as a chat event as addon output.
---------------------------------------------------------------------------

local pendingChat = 0
local resetQueued = false

-- The counter alone is not enough: it assumes every filtered message reaches a
-- hooked AddMessage exactly once, which breaks whenever a message is suppressed,
-- shown in a frame we skip, or routed through a path of its own. So also keep the
-- raw body of recent chat messages and reject any line that contains one. This is
-- what catches NPC speech (MONSTER_YELL and friends), whose sender is not wrapped
-- in a player link and so slips past the hyperlink test below.
local RECENT_MAX = 16
local MIN_BODY = 12          -- shorter bodies would match far too eagerly
local recentChat = {}
local recentIdx = 0

local function RememberChatBody(msg)
    -- Always via SafeName: this runs inside a filter callback, where a secret
    -- string still reports type "string" but throws on any read such as #msg.
    local text = ns.SafeName(msg)
    if not text or #text < MIN_BODY then return end
    recentIdx = recentIdx % RECENT_MAX + 1
    recentChat[recentIdx] = text
end

local function MatchesRecentChat(text)
    for i = 1, RECENT_MAX do
        local body = recentChat[i]
        if body and text:find(body, 1, true) then return true end
    end
    return false
end

local function MarkChatEvent(self, event, msg)
    RememberChatBody(msg)
    pendingChat = pendingChat + 1
    if not resetQueued then
        resetQueued = true
        -- A filter that suppresses a message never reaches AddMessage, so the
        -- count must not survive the frame it was raised in.
        C_Timer.After(0, function()
            pendingChat = 0
            resetQueued = false
        end)
    end
    return false
end

local function StripColors(text)
    local ok, plain = pcall(function()
        return (text:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""))
    end)
    return ok and plain or nil
end

-- Second line of defence behind the marker filter. Blizzard wraps the sender of
-- every chat line in a player link, and numbered channels add a channel link;
-- addon output never contains either. Needed because the marker misses any chat
-- path that reaches AddMessage without running the message event filters, which
-- is how joined channels (LookingForGroup and friends) were leaking into the log.
local CHAT_LINK_MARKERS = { "|Hplayer:", "|HBNplayer:", "|Hchannel:" }

local function LooksLikeChatLine(text)
    for _, marker in ipairs(CHAT_LINK_MARKERS) do
        if text:find(marker, 1, true) then return true end
    end
    -- Bare channel prefix, e.g. "[4. LookingForGroup]", when links are stripped.
    -- Matches any non-alphanumeric after the number so the ASCII period, the
    -- full-width ．and a plain space all count. Addon tags like [GudaBags] never
    -- start with a digit, so nothing legitimate is caught here.
    local plain = StripColors(text) or text
    if plain:match("^%s*%[%d+[^%w]") then return true end
    return false
end

local function OnAddMessage(frame, msg)
    if not GudaChatDB or not GudaChatDB.logAddon then return end
    -- ReplayHistory writes last session's chat back into ChatFrame1; those are
    -- not chat events and would otherwise all be logged as addon output.
    if ns._replayingHistory then return end
    if type(msg) ~= "string" then return end

    if pendingChat > 0 then
        pendingChat = pendingChat - 1
        return
    end

    local text = ns.SafeName(msg)
    if not text or text == "" then return end
    if LooksLikeChatLine(text) then return end
    if MatchesRecentChat(text) then return end

    local plain = StripColors(text) or text
    local tag = plain:match("^%s*%[(.-)%]")

    if not GudaChatCharDB then return end
    Push(GudaChatCharDB.addonLog, ns.AddonLogCap(), {
        time = time(),
        tag = tag,
        message = text,
    })
end

---------------------------------------------------------------------------
-- Registration
---------------------------------------------------------------------------

function ns.RegisterLogCapture()
    lootFrame:RegisterEvent("CHAT_MSG_LOOT")
    lootFrame:RegisterEvent("LOOT_READY")
    lootFrame:RegisterEvent("LOOT_OPENED")
    lootFrame:RegisterEvent("LOOT_CLOSED")

    -- Mark every chat event this client knows about. Deriving the list from
    -- ChatTypeInfo self-adapts per version and covers the events
    -- ns.CHAT_MSG_CHANNELS omits (LOOT, SYSTEM, MONSTER_*, ACHIEVEMENT, ...).
    local marked = {}
    local function Mark(event)
        if marked[event] then return end
        marked[event] = true
        ChatFrame_AddMessageEventFilter(event, ns.DevWrap("MarkChatEvent", MarkChatEvent))
    end

    if ChatTypeInfo then
        for chatType in pairs(ChatTypeInfo) do
            Mark("CHAT_MSG_" .. chatType)
        end
    end
    -- Explicit floor: ChatTypeInfo's contents vary by client, and joined
    -- channels must be marked or they end up in the addon log.
    Mark("CHAT_MSG_CHANNEL")
    Mark("CHAT_MSG_CHANNEL_JOIN")
    Mark("CHAT_MSG_CHANNEL_LEAVE")
    Mark("CHAT_MSG_CHANNEL_NOTICE")
    Mark("CHAT_MSG_CHANNEL_NOTICE_USER")
    Mark("CHAT_MSG_CHANNEL_LIST")
    Mark("CHAT_MSG_SYSTEM")
    -- Loot has its own tab; it must never also count as addon output
    Mark("CHAT_MSG_LOOT")
    Mark("CHAT_MSG_CURRENCY")
    Mark("CHAT_MSG_MONEY")
    -- NPC speech: no player link on the sender, so the hyperlink test can't see it
    Mark("CHAT_MSG_MONSTER_SAY")
    Mark("CHAT_MSG_MONSTER_YELL")
    Mark("CHAT_MSG_MONSTER_WHISPER")
    Mark("CHAT_MSG_MONSTER_EMOTE")
    Mark("CHAT_MSG_MONSTER_PARTY")
    Mark("CHAT_MSG_RAID_BOSS_EMOTE")
    Mark("CHAT_MSG_RAID_BOSS_WHISPER")
    Mark("CHAT_MSG_EMOTE")
    Mark("CHAT_MSG_TEXT_EMOTE")
    for _, event in ipairs(ns.CHAT_MSG_CHANNELS) do
        Mark(event)
    end

    ns.ForEachChatWindow(function(cf)
        -- Skip the combat log: Blizzard_CombatLog formats its lines itself and
        -- calls AddMessage directly, bypassing the message event filters, so
        -- every combat line would be counted as addon output.
        if cf == ChatFrame2 or cf.isCombatLog then return end
        if cf.AddMessage and not cf.gudaLogHooked then
            cf.gudaLogHooked = true
            hooksecurefunc(cf, "AddMessage", OnAddMessage)
        end
    end)
end
