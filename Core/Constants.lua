local addonName, ns = ...

-- Version from the TOC (works on every client). The packager fills @project-version@ in
-- from the git tag; an unpackaged checkout still holds the raw token, so it shows "dev".
local GetMetadata = (C_AddOns and C_AddOns.GetAddOnMetadata) or GetAddOnMetadata
local tocVersion = GetMetadata and GetMetadata(addonName, "Version")
ns.version = (tocVersion and not tocVersion:find("@", 1, true)) and tocVersion or "dev"

-- Optional developer companion (GudaChat_Dev, listed in OptionalDeps so it loads first).
-- Players never have it: ns.Dev stays nil and DevWrap returns the function unchanged.
if type(GudaChat_Dev) == "table" and type(GudaChat_Dev.Attach) == "function" then
    GudaChat_Dev.Attach(ns)
end
function ns.DevWrap(name, fn)
    if ns.Dev and ns.Dev.Wrap then return ns.Dev.Wrap(name, fn) end
    return fn
end

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

-- Permanently-hidden container. Reparenting a Blizzard frame onto this keeps it from ever
-- rendering WITHOUT overriding its `:Show` method. Overriding `frame.Show = frame.Hide` from
-- addon (insecure) code TAINTS the Show field; Blizzard later reads that tainted field when it
-- tries to show the frame during chat message handling (e.g. the scroll-to-bottom button on a
-- new message), which taints the whole MessageEventHandler execution and crashes
-- ChatHistory_GetToken on secret senders (MONSTER_SAY/YELL/EMOTE). Reparenting avoids that.
local hiddenParent = CreateFrame("Frame")
hiddenParent:Hide()
ns.hiddenParent = hiddenParent

local function KillFrame(frame)
    if not frame then return end
    frame:Hide()
    frame:SetAlpha(0)
    frame:SetSize(0.001, 0.001)
    if frame.SetParent then
        -- pcall: a few Blizzard frames disallow reparenting; fall back to just staying hidden.
        pcall(frame.SetParent, frame, hiddenParent)
    end
end
ns.KillFrame = KillFrame

-- Calls `callback` after a ScrollingMessageFrame scrolls or redraws.
-- Never hooksecurefunc the scroll methods (SetScrollOffset, ScrollUp, ...) on Mainline-chat
-- clients (Retail, Forever): there the frame's public methods are secure delegates generated
-- from ScrollingMessageFrameSecureMixin, and once an addon hook replaces the frame's own
-- `SetScrollOffset` field, Blizzard's secure path (`self:SetScrollOffset` in ScrollByAmount,
-- and ScrollUtil's scroll-bar sync on every redraw) sees nil and throws "attempt to call a
-- nil value" — mouse-wheel scrolling and every ChatFrame2 redraw error. AddOnDisplayRefreshed
-- is the public hook Blizzard's own scroll bar uses, and every offset change refreshes the
-- display. Older clients (Era, Anniversary) lack it and keep the method hooks, which are safe there.
local SCROLL_HOOK_METHODS = { "SetScrollOffset", "ScrollUp", "ScrollDown", "ScrollToTop", "ScrollToBottom", "PageUp", "PageDown" }

function ns.OnMessageFrameScroll(frame, callback)
    if frame.AddOnDisplayRefreshedCallback then
        frame:AddOnDisplayRefreshedCallback(function() callback() end)
        return
    end
    for _, method in ipairs(SCROLL_HOOK_METHODS) do
        if type(frame[method]) == "function" then
            hooksecurefunc(frame, method, callback)
        end
    end
end

-- True for a Retail 12 / WoW: Forever "secret" value, which addon code must not read,
-- compare or concatenate. Clients without secret values have no issecretvalue.
local HAS_SECRET_CHECK = issecretvalue ~= nil

local function IsSecret(value)
    return HAS_SECRET_CHECK and issecretvalue(value) == true
end
ns.IsSecret = IsSecret

-- On modern clients (11.0+), name-returning APIs and CHAT_MSG `sender`/`name` args can be "secret"
-- strings while our execution is tainted. Indexing them (:match/:lower) or comparing with `==`
-- throws ("a secret string value"). These helpers return nil / "no match" for a secret value
-- instead of erroring the caller. They ask issecretvalue first, which is far cheaper than a
-- pcall with a fresh closure on every chat message, and keep the pcall path for clients
-- without it. See chat handlers in Filters.lua and Header.lua.
local function SafeShortName(name)
    if not name then return nil end
    if HAS_SECRET_CHECK and type(name) == "string" then
        if IsSecret(name) then return nil end
        return name:match("^([^%-]+)") or name
    end
    local ok, short = pcall(function() return name:match("^([^%-]+)") or name end)
    return ok and short or nil
end
ns.SafeShortName = SafeShortName

local function NamesMatch(a, b)
    if HAS_SECRET_CHECK then
        if IsSecret(a) or IsSecret(b) then return false end
        return a == b
    end
    local ok, equal = pcall(function() return a == b end)
    return ok and equal
end
ns.NamesMatch = NamesMatch

-- Returns the full name as a plain string, or nil if it's a secret value (concatenation forces a
-- read that throws on secret strings). Use before storing a CHAT_MSG sender into SavedVariables —
-- a secret string must never be persisted.
local function SafeName(name)
    if not name then return nil end
    if HAS_SECRET_CHECK and type(name) == "string" then
        if IsSecret(name) then return nil end
        return name
    end
    local ok, s = pcall(function() return name .. "" end)
    return ok and s or nil
end
ns.SafeName = SafeName

-- Chat message filters run once for every chat frame that shows a message, each time with
-- the same input. A LineMemo keeps a filter's last result keyed by the message's lineID
-- (event arg11) and input text, so the second and later frames reuse it instead of redoing
-- the split, gsub and highlight work. output false means "the filter left the message as is".
local LineMemo = {}
LineMemo.__index = LineMemo

function ns.NewLineMemo()
    return setmetatable({}, LineMemo)
end

function LineMemo:Get(lineID, input)
    if lineID ~= nil and self.lineID == lineID and self.input == input then
        return true, self.output
    end
    return false
end

function LineMemo:Set(lineID, input, output)
    self.lineID, self.input, self.output = lineID, input, output
end

-- The lineID argument as a plain number, or nil when it is missing or secret
function ns.PlainLineID(lineID)
    if type(lineID) ~= "number" or IsSecret(lineID) then return nil end
    return lineID
end

-- A reusable alpha fade of frame towards toAlpha, created once per frame and direction
-- (a new AnimationGroup per hover used to pile up for the whole session).
-- group:PlayFromCurrent() starts it from the frame's current alpha.
function ns.CreateFade(frame, toAlpha, duration)
    local group = frame:CreateAnimationGroup()
    local anim = group:CreateAnimation("Alpha")
    anim:SetToAlpha(toAlpha)
    anim:SetDuration(duration)
    group:SetScript("OnFinished", function() frame:SetAlpha(toAlpha) end)
    function group:PlayFromCurrent()
        anim:SetFromAlpha(frame:GetAlpha())
        self:Play()
    end
    return group
end

-- Seconds a new chat message keeps the text shown while "Hide text when chat is not in
-- use" is on and the mouse is away from the chat
ns.IDLE_TEXT_SHOW_SECONDS = 10

-- Whether chat message text should be visible under the "Hide text when chat is not in
-- use" option. state: enabled (the option), hovered (mouse over the chat UI or one of
-- its menus), inputFocused, overlayOpen (emoji picker or settings window), now, and
-- lastMessageAt (GetTime of the newest message, or nil).
function ns.ShouldShowChatText(state)
    if not state.enabled then return true end
    if state.hovered or state.inputFocused or state.overlayOpen then return true end
    local last = state.lastMessageAt
    return last ~= nil and state.now - last < ns.IDLE_TEXT_SHOW_SECONDS
end

-- Concatenates the text of SplitProtected parts in one pass
function ns.JoinParts(parts)
    local texts = {}
    for i, part in ipairs(parts) do
        texts[i] = part.text
    end
    return table.concat(texts)
end

-- Comparison form of a character name: no realm, no spaces, lower case. Chat senders,
-- unit names and guild roster names reach us in different shapes ("Name-Realm" on
-- Classic and Retail; "Given Family", "GivenFamily" or "Given Family-Realm" on Forever),
-- so identity checks compare this instead of raw strings. nil for secret or empty names.
local function CompactName(name)
    name = SafeName(name)
    if not name then return nil end
    local base = (name:match("^([^%-]+)") or name):gsub("%s", "")
    if base == "" then return nil end
    return ns.UTF8Lower(base)
end
ns.CompactName = CompactName

local function SameCharacter(a, b)
    local compactA = CompactName(a)
    return compactA ~= nil and compactA == CompactName(b)
end
ns.SameCharacter = SameCharacter

-- A unit's character name as chat shows it. On Forever UnitName returns the given name
-- and the family name as two values (HeadHunter probe, 2026-09-23), so join them unless
-- the second value is the realm.
local function UnitFullName(unit)
    local name, second = UnitName(unit)
    name = SafeName(name)
    if not name then return nil end
    second = SafeName(second)
    if ns.IS_FOREVER and second and second ~= "" and second ~= GetRealmName() then
        return name .. " " .. second
    end
    return name
end
ns.UnitFullName = UnitFullName

-- Blizzard chat helpers that moved in modern clients. The old globals still exist on every
-- supported client today, but only through deprecation fallbacks (the loadDeprecationFallbacks
-- CVar) on Retail and Forever, so prefer them and fall back to their new homes.
ns.OpenChat = ChatFrame_OpenChat or (ChatFrameUtil and ChatFrameUtil.OpenChat)
ns.SendTell = ChatFrame_SendTell or (ChatFrameUtil and ChatFrameUtil.SendTell)
ns.PerformEmote = DoEmote or (C_ChatInfo and C_ChatInfo.PerformEmote)

---------------------------------------------------------------------------
-- Shared constants
---------------------------------------------------------------------------

local ASSET_PATH = "Interface\\AddOns\\GudaChat\\Assets\\"
ns.ASSET_PATH = ASSET_PATH

-- UI colours live in the theme palette (Core/Theme.lua, loaded first)
local C = ns.Theme.C

local BACKDROP_DARK = {
    bgFile = "Interface\\Buttons\\WHITE8x8",
    edgeFile = "Interface\\Buttons\\WHITE8x8",
    edgeSize = 1,
    insets = { left = 1, right = 1, top = 1, bottom = 1 },
}
ns.BACKDROP_DARK = BACKDROP_DARK

local BACKDROP_FLAT = {
    bgFile = "Interface\\Buttons\\WHITE8x8",
    insets = { left = 0, right = 0, top = 0, bottom = 0 },
}
ns.BACKDROP_FLAT = BACKDROP_FLAT

---------------------------------------------------------------------------
-- Shared helpers
---------------------------------------------------------------------------

local function ForEachChatWindow(fn)
    for i = 1, NUM_CHAT_WINDOWS do
        local cf = _G["ChatFrame" .. i]
        if cf then fn(cf, i) end
    end
end
ns.ForEachChatWindow = ForEachChatWindow

-- Every chat frame that exists: the NUM_CHAT_WINDOWS permanent windows and the temporary
-- whisper windows (ChatFrame11 and up), which Blizzard lists together in CHAT_FRAMES.
local function ForEachChatFrame(fn)
    if not CHAT_FRAMES then return ForEachChatWindow(fn) end
    for _, name in ipairs(CHAT_FRAMES) do
        local cf = _G[name]
        if cf then fn(cf, cf:GetID()) end
    end
end
ns.ForEachChatFrame = ForEachChatFrame

function ns.ApplyFading()
    ForEachChatFrame(function(cf)
        cf:SetFading(GudaChatDB.fading)
    end)
end

-- Sync all docked chat frames (permanent + temporary) to ChatFrame1's position/size
local function SyncDockedFrames()
    local point, _, relPoint, x, y = ChatFrame1:GetPoint(1)
    local w, h = ChatFrame1:GetSize()
    if not point then return end
    for i = 2, NUM_CHAT_WINDOWS do
        local cf = _G["ChatFrame" .. i]
        if cf and cf.isDocked then
            cf:ClearAllPoints()
            cf:SetPoint(point, UIParent, relPoint, x, y)
            cf:SetSize(w, h)
        end
    end
    -- Also sync temporary frames
    if CHAT_FRAMES then
        for _, name in ipairs(CHAT_FRAMES) do
            local cf = _G[name]
            if cf and cf.isTemporary and cf.isDocked then
                cf:ClearAllPoints()
                cf:SetPoint(point, UIParent, relPoint, x, y)
                cf:SetSize(w, h)
            end
        end
    end
end
ns.SyncDockedFrames = SyncDockedFrames

-- The permanent chat windows in use (General, plus every docked or shown one), as a set
-- of indexes. FCF_OpenNewWindow takes the first free slot, so comparing this set before
-- and after the call is the only reliable way to find the window it created.
local function InUseChatWindows()
    local inUse = {}
    ForEachChatWindow(function(cf, i)
        if i == 1 or cf.isDocked or cf:IsShown() then
            inUse[i] = true
        end
    end)
    return inUse
end
ns.InUseChatWindows = InUseChatWindows

local function FindNewChatWindow(before)
    local now = InUseChatWindows()
    for i = 1, NUM_CHAT_WINDOWS do
        if now[i] and not before[i] then
            return _G["ChatFrame" .. i], i
        end
    end
    return nil
end
ns.FindNewChatWindow = FindNewChatWindow

-- Single writer for GudaChatDB.position. ReapplyChatFrame1Geometry treats that table as the
-- source of truth, so anything that moves ChatFrame1 must go through here — otherwise the
-- next dock update / UIParent_ManageFramePositions snaps the frame back to stale coords.
local function SaveChatPosition()
    if not GudaChatDB then return end
    local point, _, relPoint, x, y = ChatFrame1:GetPoint(1)
    if not point then return end
    GudaChatDB.position = { point = point, relPoint = relPoint or point, x = x or 0, y = y or 0 }
    SyncDockedFrames()
end
ns.SaveChatPosition = SaveChatPosition

-- Changing SetClampRectInsets does not reposition a frame that already violates the new
-- clamp rect; it sits out of bounds until some later event snaps it. Re-apply the saved
-- anchor to force the engine to re-evaluate clamping now, then persist where it landed.
-- The furthest a clamp correction can legitimately move the frame: the bottom
-- input-bar reserve is 34px, so a larger jump than this is not clamping.
local CLAMP_SETTLE_MAX = 40

local function SettleChatPosition()
    local p = GudaChatDB and GudaChatDB.position
    if not p then return end        -- never moved: leave Blizzard's default layout alone
    ChatFrame1:ClearAllPoints()
    ChatFrame1:SetPoint(p.point, UIParent, p.relPoint, p.x, p.y)
    -- Stays LOCKED on purpose. Blizzard's own chat layout restore can fire inside
    -- the window below, and ReapplyChatFrame1Geometry is what stops it winning.
    ns.cf1PositionLocked = true
    C_Timer.After(0, function()
        local point, _, relPoint, x, y = ChatFrame1:GetPoint(1)
        if not point then return end
        local drift = math.abs((x or 0) - (p.x or 0)) + math.abs((y or 0) - (p.y or 0))
        if point == p.point and relPoint == p.relPoint and drift <= CLAMP_SETTLE_MAX then
            -- A genuine clamp nudge: record where it actually landed
            ns.SaveChatPosition()
        elseif ns.ReapplyChatFrame1Geometry then
            -- Something relocated the frame outright (Blizzard restoring its own
            -- chat layout). Put it back instead of saving over the position the
            -- user chose — saving here is what made the move look permanent.
            ns.ReapplyChatFrame1Geometry()
        end
    end)
end
ns.SettleChatPosition = SettleChatPosition

-- Edit Mode (clients that have it) places ChatFrame1 from its own layout: on entering and
-- leaving Edit Mode, whenever it applies the chat system's anchor, and when its layouts
-- reload. It also replaces the chat's clamp insets with ones sized to its selection box
-- (EditModeSystemMixin:UpdateClampOffsets), which stay after Edit Mode closes and can pin
-- the chat into a screen corner. GudaChat's saved position and clamp insets win: entering
-- Edit Mode, closing it and every layout reload re-apply the margins and the position (a few
-- times, while Blizzard finishes restoring its layout). Dragging the chat inside Edit Mode is
-- the player choosing a new spot, so only that drag unlocks the re-apply and its end is saved
-- as the GudaChat position. Only events, callbacks and script hooks are used: no Blizzard
-- method is replaced or post-hooked.
local EDIT_MODE_EXIT_REAPPLY_DELAYS = { 0, 0.2, 1 }

local editModeDragging = false

local function IsEditModeActive()
    return EditModeManagerFrame ~= nil and EditModeManagerFrame.IsEditModeActive ~= nil
        and EditModeManagerFrame:IsEditModeActive() == true
end

local function ReapplyChatGeometry()
    if ns.ReapplyChatFrame1Geometry then ns.ReapplyChatFrame1Geometry() end
end

local function ReapplyNextFrame()
    C_Timer.After(0, ReapplyChatGeometry)
end

local function RestoreAfterEditMode()
    for _, delay in ipairs(EDIT_MODE_EXIT_REAPPLY_DELAYS) do
        C_Timer.After(delay, function()
            if IsEditModeActive() then return end
            if ns.ApplyChatMargins then ns.ApplyChatMargins() end
            ReapplyChatGeometry()
        end)
    end
end

local function OnEditModeDragStart()
    if not IsEditModeActive() then return end
    if ChatFrame1.CanBeMoved and not ChatFrame1:CanBeMoved() then return end
    editModeDragging = true
    ns.cf1PositionLocked = false
end

local function OnEditModeDragStop()
    if not editModeDragging then return end
    editModeDragging = false
    ns.SaveChatPosition()
    ns.cf1PositionLocked = true
end

local function HookEditModeChatPosition()
    if ns.editModeHooked then return end
    ns.editModeHooked = true
    -- Never hooksecurefunc ChatFrame1's Edit Mode methods (ApplySystemAnchor, UpdateSystem,
    -- UpdateClampOffsets, OnDragStart/Stop). On Forever (and other secure-mixin builds) they are
    -- secure delegates: an addon hook replaces the frame's field and Blizzard's own
    -- EditModeSystemMixin:UpdateSystem then finds `self:ApplySystemAnchor` nil ("attempt to
    -- call a nil value", EditModeSystemTemplates.lua). Same trap as ns.OnMessageFrameScroll.
    -- Anchor/clamp changes are caught by the Edit Mode events and layout watcher below; the
    -- drag by script hooks on the selection box, which forwards its drags to the chat frame.
    local selection = ChatFrame1.Selection
    if selection and selection.HookScript and selection:GetScript("OnDragStart") then
        selection:HookScript("OnDragStart", OnEditModeDragStart)
        selection:HookScript("OnDragStop", OnEditModeDragStop)
    end
    if EventRegistry and EventRegistry.RegisterCallback then
        EventRegistry:RegisterCallback("EditMode.Enter", ReapplyNextFrame, ns)
        EventRegistry:RegisterCallback("EditMode.Exit", RestoreAfterEditMode, ns)
    end
    if EditModeManagerFrame then
        local layoutWatcher = CreateFrame("Frame")
        layoutWatcher:RegisterEvent("EDIT_MODE_LAYOUTS_UPDATED")
        layoutWatcher:SetScript("OnEvent", RestoreAfterEditMode)
    end
end
ns.HookEditModeChatPosition = HookEditModeChatPosition

local function CreateCloseButton(parent)
    local btn = CreateFrame("Button", nil, parent)
    btn:SetSize(12, 12)
    btn:SetPoint("TOPRIGHT", parent, "TOPRIGHT", -4, -4)
    btn:SetNormalTexture(ASSET_PATH .. "close.png")
    ns.Paint(btn:GetNormalTexture(), C.iconDim)
    btn:SetScript("OnEnter", function(self)
        ns.Paint(self:GetNormalTexture(), C.iconHover)
    end)
    btn:SetScript("OnLeave", function(self)
        ns.Paint(self:GetNormalTexture(), C.iconDim)
    end)
    btn:SetScript("OnClick", function() parent:Hide() end)
    return btn
end
ns.CreateCloseButton = CreateCloseButton

local function CreateDragRegion(parent)
    local drag = CreateFrame("Frame", nil, parent)
    drag:SetPoint("TOPLEFT", parent, "TOPLEFT", 0, 0)
    drag:SetPoint("TOPRIGHT", parent, "TOPRIGHT", -28, 0)
    drag:SetHeight(24)
    drag:EnableMouse(true)
    drag:RegisterForDrag("LeftButton")
    drag:SetScript("OnDragStart", function()
        parent:StartMoving()
        parent:SetUserPlaced(false)
    end)
    drag:SetScript("OnDragStop", function()
        parent:StopMovingOrSizing()
        parent:SetUserPlaced(false)
    end)
    return drag
end
ns.CreateDragRegion = CreateDragRegion

local function CreateCopyPopupFrame(globalName, width, height, multiLine)
    local f = CreateFrame("Frame", globalName, UIParent, "BackdropTemplate")
    f:SetSize(width, height)
    f:SetPoint("CENTER")
    f:SetFrameStrata("TOOLTIP")
    ns.ApplyDarkBackdrop(f, C.copyBg, C.accentBorder)
    f:EnableMouse(true)
    f:SetMovable(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        self:SetUserPlaced(false)
    end)
    tinsert(UISpecialFrames, globalName)

    CreateCloseButton(f)

    local label = f:CreateFontString(nil, "OVERLAY", "GudaChatFontNormalSmall")
    label:SetPoint("TOPLEFT", f, "TOPLEFT", 8, -6)
    label:SetText(multiLine and ns.L["COPY_HINT"] or ns.L["COPY_HINT_SHORT"])
    ns.Paint(label, C.dimText)

    if multiLine then
        local scrollFrame = CreateFrame("ScrollFrame", globalName .. "Scroll", f, "UIPanelScrollFrameTemplate")
        scrollFrame:SetPoint("TOPLEFT", f, "TOPLEFT", 8, -22)
        scrollFrame:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -28, 8)

        local eb = CreateFrame("EditBox", nil, scrollFrame)
        eb:SetFontObject(GudaChatFontHighlight)
        eb:SetMultiLine(true)
        eb:SetAutoFocus(false)
        ns.Paint(eb, C.editText)
        eb:SetMaxLetters(0)
        eb:SetScript("OnEscapePressed", function() f:Hide() end)
        eb:SetScript("OnEnter", function(self)
            scrollFrame:UpdateScrollChildRect()
            self:SetFocus()
        end)
        eb:SetScript("OnLeave", function(self) self:ClearFocus() end)
        eb:SetScript("OnCursorChanged", function(self, x, y, w, h)
            local scroll = -y
            local maxScroll = max(0, self:GetHeight() - scrollFrame:GetHeight())
            scrollFrame:SetVerticalScroll(min(max(0, scroll), maxScroll))
        end)
        scrollFrame:SetScrollChild(eb)

        f.editBox = eb
        f.scrollFrame = scrollFrame
    else
        local eb = CreateFrame("EditBox", nil, f, "BackdropTemplate")
        eb:SetPoint("TOPLEFT", f, "TOPLEFT", 8, -20)
        eb:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -8, 6)
        eb:SetFontObject(ChatFontNormal)
        eb:SetAutoFocus(true)
        eb:SetScript("OnEscapePressed", function() f:Hide() end)
        eb:SetScript("OnEditFocusLost", function() f:Hide() end)
        f.editBox = eb
    end

    f:Hide()
    return f
end
ns.CreateCopyPopupFrame = CreateCopyPopupFrame

-- Shared channel event list for message filters
ns.CHAT_MSG_CHANNELS = {
    "CHAT_MSG_SAY", "CHAT_MSG_YELL", "CHAT_MSG_GUILD", "CHAT_MSG_OFFICER",
    "CHAT_MSG_WHISPER", "CHAT_MSG_WHISPER_INFORM",
    "CHAT_MSG_BN_WHISPER", "CHAT_MSG_BN_WHISPER_INFORM",
    "CHAT_MSG_PARTY", "CHAT_MSG_PARTY_LEADER",
    "CHAT_MSG_RAID", "CHAT_MSG_RAID_LEADER", "CHAT_MSG_RAID_WARNING",
    "CHAT_MSG_INSTANCE_CHAT", "CHAT_MSG_INSTANCE_CHAT_LEADER",
    "CHAT_MSG_CHANNEL",
}

ns.DEFAULT_EMOJI_SIZE = 12

local INTERFACE_VERSION = tonumber((select(4, GetBuildInfo()))) or 0

-- Detect Retail client (interface >= 110000)
ns.IS_RETAIL = INTERFACE_VERSION >= 110000

-- WoW: Forever ("Camelot", Interface 16001) has a Vanilla-shaped version number but runs
-- the Mainline (Retail) chat frame code and enforces secret values, so wherever Retail
-- behaviour is needed the check is IS_RETAIL or IS_FOREVER. Same range test as GudaBags.
ns.IS_FOREVER = INTERFACE_VERSION >= 16000 and INTERFACE_VERSION < 20000

-- Clients running the Mainline chat frame code: Retail and Forever.
ns.HAS_MAINLINE_CHAT = ns.IS_RETAIL or ns.IS_FOREVER

-- Right-edge gutter of the chat frame's message area. The Mainline chat frame reserves a
-- column on the right that the Classic chat frames (Era, Anniversary, MoP) do not have, so
-- chrome anchored to the frame must reach further right there to line up with the text.
ns.CHAT_EDGE_PAD = ns.HAS_MAINLINE_CHAT and 13 or 0

-- Highest history size the settings allow. The history viewer holds this many lines, so
-- it never drops entries that are still saved (the history, loot and addon logs).
ns.HISTORY_MAX_LIMIT = 4000

-- Custom scrollbar width (UI/Scrollbar.lua)
ns.SCROLLBAR_W = 6

---------------------------------------------------------------------------
-- Locale helpers
---------------------------------------------------------------------------

-- Clients whose text needs glyphs the bundled Latin fonts do not carry.
ns.NON_LATIN_LOCALE = { zhCN = true, zhTW = true, koKR = true, ruRU = true }

-- Use a Blizzard global string when the client defines one, else the English
-- literal. Blizzard's own globals are already translated for every locale, so
-- labels that have an exact equivalent come out localized for free — and a
-- global that is missing on an older flavor simply degrades to English.
function ns.Blizz(value, fallback)
    if type(value) == "string" and value ~= "" then return value end
    return fallback
end

-- Blizzard's slash tokens are localized (SLASH_SAY1 is "/s" on enUS but can
-- differ elsewhere). Index 1 is the primary token; fall back to the English
-- literal if the global is missing on this flavor.
function ns.SlashCmd(prefix, fallback)
    for i = 1, 8 do
        local token = _G[prefix .. i]
        if type(token) == "string" and token ~= "" then
            return token
        end
    end
    return fallback
end

-- UTF-8 aware lowercase. string.lower only folds A-Z, so on a Russian client a
-- typed "оружие" never matches "Оружие". Ported from GudaBags/Core/Utils.lua.
-- Every character needing a fold for the supported locales lives in
-- U+0080..U+07FF (always 2 bytes in UTF-8), so the table is generated from
-- codepoint ranges. CJK and Korean need no entries — those scripts have no case.
local UTF8_LOWER = {}
do
    local function Char2(cp)
        return string.char(192 + math.floor(cp / 64), 128 + (cp % 64))
    end
    local function AddRange(fromCp, toCp, delta, skip)
        for cp = fromCp, toCp do
            if cp ~= skip then
                UTF8_LOWER[Char2(cp)] = Char2(cp + delta)
            end
        end
    end
    -- Latin-1 Supplement À..Þ, skipping × (U+00D7), which is not a letter
    AddRange(0x00C0, 0x00DE, 0x20, 0x00D7)
    -- Cyrillic А..Я and the Ѐ..Џ block (ruRU)
    AddRange(0x0410, 0x042F, 0x20)
    AddRange(0x0400, 0x040F, 0x50)
    -- Ÿ (U+0178) is the one frFR capital outside Latin-1 Supplement
    UTF8_LOWER[Char2(0x0178)] = Char2(0x00FF)
end

-- A-Z folded by explicit byte range: on some builds the C locale's tolower also
-- rewrites bytes >= 0x80 and would corrupt the sequences we just folded.
local ASCII_LOWER = {}
for b = 65, 90 do
    ASCII_LOWER[string.char(b)] = string.char(b + 32)
end

function ns.UTF8Lower(text)
    if not text or text == "" then return text end
    -- Pure ASCII (the common case): nothing multi-byte to protect
    if not text:find("[\128-\255]") then
        return text:lower()
    end
    local folded = text:gsub("[\194-\211][\128-\191]", UTF8_LOWER)
    return (folded:gsub("[A-Z]", ASCII_LOWER))
end

-- True when the string contains bytes outside ASCII, i.e. Lua's %w/%a character
-- classes and frontier patterns cannot be trusted on it.
function ns.IsNonAscii(text)
    return text ~= nil and text:find("[\128-\255]") ~= nil
end

---------------------------------------------------------------------------
-- Slider values (settings window)
---------------------------------------------------------------------------

-- A slider value snapped to the nearest step from minVal and kept inside the range.
-- Accepts numbers and typed text; text that is not a number returns nil.
function ns.ClampSliderValue(value, minVal, maxVal, step)
    value = tonumber(value)
    if not value then return nil end
    step = (step and step > 0) and step or 1
    local snapped = minVal + math.floor((value - minVal) / step + 0.5) * step
    if snapped < minVal then snapped = minVal end
    if snapped > maxVal then snapped = maxVal end
    return snapped
end

-- The text a slider's value box shows: whole numbers without decimals, others with one
function ns.FormatSliderValue(value)
    if value == math.floor(value) then
        return string.format("%d", value)
    end
    return string.format("%.1f", value)
end

-- Where a click at cursorX lands on a track running from left to left + width
function ns.SliderValueAt(cursorX, left, width, minVal, maxVal, step)
    if width <= 0 then return minVal end
    local fraction = (cursorX - left) / width
    if fraction < 0 then fraction = 0 end
    if fraction > 1 then fraction = 1 end
    return ns.ClampSliderValue(minVal + fraction * (maxVal - minVal), minVal, maxVal, step)
end
