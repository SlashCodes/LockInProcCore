--[[
    LockIn Proc Core v1.1.0
    Author: Dan (hosted by Toxic Army)

    Warrior proc-glow overlay for Midnight Season 1.
    Watches SPELL_ACTIVATION_OVERLAY events and shows pulsing icons
    for Heroic Strike, Execute, Mortal Strike, and Overpower.

    Changes from v1.0:
      - Interface bumped to 120005 (Midnight Season 1)
      - Spell IDs instead of English names (works on any client locale)
      - Class gate: only loads for Warriors
      - Spec-aware: only shows procs relevant to current spec
      - SavedVariables: position persists between sessions
      - Drag-to-reposition with /lockinproc unlock
      - Per-spell border colors (no more all-red soup)
      - Clean fade-out instead of hard cut
      - Early return if proc isn't a tracked Warrior spell (perf)
      - Test mode now sticky until /lockinproc hide
]]

local ADDON_NAME = "LockInProcCore"
local addon = CreateFrame("Frame", ADDON_NAME .. "Frame", UIParent)

------------------------------------------------------------
-- Spell IDs (lookup once on PLAYER_LOGIN)
-- Verify these in WoWHead before each season
------------------------------------------------------------
local SPELL_IDS = {
    HEROIC_STRIKE  = 78,
    EXECUTE        = 163201,
    MORTAL_STRIKE  = 12294,
    OVERPOWER      = 7384,
}

-- Fallback icon IDs if C_Spell.GetSpellInfo fails for any reason
local FALLBACK_ICONS = {
    HEROIC_STRIKE = 132282,
    EXECUTE       = 236277,
    MORTAL_STRIKE = 132355,
    OVERPOWER     = 132223,
}

-- Per-spell border colors (RGB, 0-1)
local BORDER_COLORS = {
    HEROIC_STRIKE = { 1.00, 0.55, 0.00, 1 }, -- orange
    EXECUTE       = { 1.00, 0.10, 0.10, 1 }, -- red
    MORTAL_STRIKE = { 1.00, 0.85, 0.10, 1 }, -- yellow (Arms)
    OVERPOWER     = { 0.85, 0.85, 0.95, 1 }, -- silver (snap proc)
}

-- Which procs matter per spec
-- Spec IDs: Arms = 71, Fury = 72, Protection = 73
local SPEC_PROCS = {
    [71] = { "MORTAL_STRIKE", "OVERPOWER", "EXECUTE" },          -- Arms
    [72] = { "HEROIC_STRIKE", "EXECUTE" },                       -- Fury
    [73] = { "HEROIC_STRIKE" },                                  -- Protection
}

------------------------------------------------------------
-- Defaults / SavedVariables
------------------------------------------------------------
local DEFAULTS = {
    posX = -260,
    posY = -20,
    gap = -84,
    bigSize = 96,
    smallSize = 72,
    locked = true,
    enabled = true,
    fadeOnHide = true,
}

local DB

local function InitDB()
    LockInProcCoreDB = LockInProcCoreDB or {}
    for k, v in pairs(DEFAULTS) do
        if LockInProcCoreDB[k] == nil then
            LockInProcCoreDB[k] = v
        end
    end
    DB = LockInProcCoreDB
end

------------------------------------------------------------
-- Spell info helpers (modern + legacy fallback)
------------------------------------------------------------
local function GetSpellInfoSafe(spellID)
    if C_Spell and C_Spell.GetSpellInfo then
        local ok, info = pcall(C_Spell.GetSpellInfo, spellID)
        if ok and info then return info end
    end
    return nil
end

local function GetSpellNameByID(spellID)
    local info = GetSpellInfoSafe(spellID)
    if info and info.name then return info.name end
    if C_Spell and C_Spell.GetSpellName then
        local ok, name = pcall(C_Spell.GetSpellName, spellID)
        if ok and name then return name end
    end
    return nil
end

local function GetSpellIconByID(spellID, fallback)
    local info = GetSpellInfoSafe(spellID)
    if info and info.iconID then return info.iconID end
    return fallback
end

------------------------------------------------------------
-- Frame factory
------------------------------------------------------------
local function CreateProcIcon(size, x, y, borderSize, colorRGBA)
    local f = CreateFrame("Frame", nil, UIParent, "BackdropTemplate")
    f:SetSize(size, size)
    f:SetPoint("CENTER", UIParent, "CENTER", x, y)
    f:SetFrameStrata("HIGH")
    f:SetFrameLevel(20)
    f:Hide()

    f:SetBackdrop({
        edgeFile = "Interface\\Buttons\\WHITE8X8",
        edgeSize = borderSize,
    })
    f:SetBackdropBorderColor(unpack(colorRGBA))

    f.tex = f:CreateTexture(nil, "ARTWORK")
    f.tex:SetAllPoints()
    f.tex:SetTexCoord(0.08, 0.92, 0.08, 0.92)

    -- Pulse (looping while shown)
    f.pulse = f:CreateAnimationGroup()
    f.pulse:SetLooping("REPEAT")

    local fadeOut = f.pulse:CreateAnimation("Alpha")
    fadeOut:SetFromAlpha(1)
    fadeOut:SetToAlpha(0.45)
    fadeOut:SetDuration(0.35)
    fadeOut:SetOrder(1)

    local fadeIn = f.pulse:CreateAnimation("Alpha")
    fadeIn:SetFromAlpha(0.45)
    fadeIn:SetToAlpha(1)
    fadeIn:SetDuration(0.35)
    fadeIn:SetOrder(2)

    -- One-shot fade-out on hide
    f.fadeOut = f:CreateAnimationGroup()
    local fade = f.fadeOut:CreateAnimation("Alpha")
    fade:SetFromAlpha(1)
    fade:SetToAlpha(0)
    fade:SetDuration(0.20)
    f.fadeOut:SetScript("OnFinished", function() f:Hide() end)

    -- Drag (gated by DB.locked)
    f:SetMovable(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", function(self)
        if not DB.locked then self:StartMoving() end
    end)
    f:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        local _, _, _, xOff, yOff = self:GetPoint()
        self.savedOffset = { x = xOff, y = yOff }
    end)

    return f
end

------------------------------------------------------------
-- State
------------------------------------------------------------
local frames = {}        -- key -> frame
local active = {}        -- key -> boolean
local spellNameToKey = {} -- localized name -> "HEROIC_STRIKE" etc
local activeSpec = nil
local activeKeys = {}    -- keys relevant to current spec

local function HasValidCombatContext()
    return UnitAffectingCombat("player")
        and UnitExists("target")
        and UnitCanAttack("player", "target")
        and not UnitIsDead("target")
end

local function ShowFrame(frame)
    frame.fadeOut:Stop()
    frame:SetAlpha(1)
    frame:Show()
    if not frame.pulse:IsPlaying() then
        frame.pulse:Play()
    end
end

local function HideFrame(frame)
    if frame.pulse:IsPlaying() then
        frame.pulse:Stop()
    end
    frame:SetAlpha(1)
    if DB and DB.fadeOnHide then
        frame.fadeOut:Play()
    else
        frame:Hide()
    end
end

local function RefreshOne(key)
    local frame = frames[key]
    if not frame then return end
    if active[key] and HasValidCombatContext() then
        ShowFrame(frame)
    else
        HideFrame(frame)
    end
end

local function RefreshAll()
    for _, key in ipairs(activeKeys) do
        RefreshOne(key)
    end
end

------------------------------------------------------------
-- Spec management
------------------------------------------------------------
local function RebuildForSpec()
    local specIndex = GetSpecialization and GetSpecialization() or nil
    local specID = specIndex and GetSpecializationInfo and select(1, GetSpecializationInfo(specIndex)) or nil
    activeSpec = specID
    activeKeys = SPEC_PROCS[specID] or { "HEROIC_STRIKE", "EXECUTE", "MORTAL_STRIKE", "OVERPOWER" }

    -- Hide every frame, then position only the active ones
    for key, frame in pairs(frames) do
        HideFrame(frame)
        active[key] = false
    end

    -- Re-anchor active frames in order
    local x = DB.posX
    local y = DB.posY
    for i, key in ipairs(activeKeys) do
        local frame = frames[key]
        if frame then
            frame:ClearAllPoints()
            frame:SetPoint("CENTER", UIParent, "CENTER", x, y + DB.gap * (i - 1))
        end
    end
end

------------------------------------------------------------
-- Initialization (PLAYER_LOGIN)
------------------------------------------------------------
local function Initialize()
    InitDB()

    local _, class = UnitClass("player")
    if class ~= "WARRIOR" then
        addon:UnregisterAllEvents()
        return
    end

    -- Build all 4 frames upfront, position later per-spec
    local size = DB.bigSize
    local heroSize = DB.bigSize
    local smallSize = DB.smallSize

    local order = { "HEROIC_STRIKE", "EXECUTE", "MORTAL_STRIKE", "OVERPOWER" }
    for _, key in ipairs(order) do
        local s = (key == "HEROIC_STRIKE") and heroSize or smallSize
        local border = (key == "HEROIC_STRIKE") and 4 or 3
        local frame = CreateProcIcon(s, DB.posX, DB.posY, border, BORDER_COLORS[key])
        local icon = GetSpellIconByID(SPELL_IDS[key], FALLBACK_ICONS[key])
        frame.tex:SetTexture(icon)
        frames[key] = frame

        local name = GetSpellNameByID(SPELL_IDS[key])
        if name then spellNameToKey[name] = key end
    end

    RebuildForSpec()
end

------------------------------------------------------------
-- Event handler
------------------------------------------------------------
addon:RegisterEvent("PLAYER_LOGIN")
addon:RegisterEvent("PLAYER_TARGET_CHANGED")
addon:RegisterEvent("PLAYER_REGEN_DISABLED")
addon:RegisterEvent("PLAYER_REGEN_ENABLED")
addon:RegisterEvent("PLAYER_SPECIALIZATION_CHANGED")
addon:RegisterEvent("SPELL_ACTIVATION_OVERLAY_GLOW_SHOW")
addon:RegisterEvent("SPELL_ACTIVATION_OVERLAY_GLOW_HIDE")

addon:SetScript("OnEvent", function(_, event, arg1)
    if event == "PLAYER_LOGIN" then
        Initialize()
        return
    end

    if event == "PLAYER_SPECIALIZATION_CHANGED" then
        RebuildForSpec()
        return
    end

    if event == "PLAYER_TARGET_CHANGED"
        or event == "PLAYER_REGEN_DISABLED"
        or event == "PLAYER_REGEN_ENABLED" then
        RefreshAll()
        return
    end

    -- Glow show/hide events.
    -- arg1 is normally a spellID (number) but historically has been a name (string).
    local name
    if type(arg1) == "number" then
        name = GetSpellNameByID(arg1)
    elseif type(arg1) == "string" then
        name = arg1
    end
    if not name then return end

    local key = spellNameToKey[name]
    if not key then return end -- not one of our 4, ignore early

    -- Only react if this proc is relevant to current spec
    local relevant = false
    for _, k in ipairs(activeKeys) do
        if k == key then relevant = true; break end
    end
    if not relevant then return end

    if event == "SPELL_ACTIVATION_OVERLAY_GLOW_SHOW" then
        active[key] = true
    elseif event == "SPELL_ACTIVATION_OVERLAY_GLOW_HIDE" then
        active[key] = false
    end
    RefreshOne(key)
end)

------------------------------------------------------------
-- Slash commands
------------------------------------------------------------
SLASH_LOCKINPROC1 = "/lockinproc"
SLASH_LOCKINPROC2 = "/lipc"

local testMode = false

SlashCmdList["LOCKINPROC"] = function(msg)
    msg = string.lower(msg or "")

    if msg == "test" then
        testMode = true
        for _, key in ipairs(activeKeys) do
            active[key] = true
            local frame = frames[key]
            if frame then ShowFrame(frame) end
        end
        print("|cff00ff00LockIn Proc Core:|r test mode ON. /lockinproc hide to stop.")

    elseif msg == "hide" then
        testMode = false
        for key in pairs(frames) do
            active[key] = false
            HideFrame(frames[key])
        end
        print("|cff00ff00LockIn Proc Core:|r hidden.")

    elseif msg == "unlock" then
        DB.locked = false
        print("|cff00ff00LockIn Proc Core:|r unlocked. Drag icons to reposition. /lockinproc lock when done.")
        for _, key in ipairs(activeKeys) do
            active[key] = true
            ShowFrame(frames[key])
        end

    elseif msg == "lock" then
        DB.locked = true
        for _, key in ipairs(activeKeys) do
            local frame = frames[key]
            if frame.savedOffset then
                DB.posX = frame.savedOffset.x
                -- Only first frame's Y is the anchor; others use gap
                if key == activeKeys[1] then
                    DB.posY = frame.savedOffset.y
                end
                frame.savedOffset = nil
            end
            active[key] = false
            HideFrame(frame)
        end
        RebuildForSpec()
        print("|cff00ff00LockIn Proc Core:|r locked. Position saved.")

    elseif msg == "reset" then
        for k, v in pairs(DEFAULTS) do DB[k] = v end
        RebuildForSpec()
        print("|cff00ff00LockIn Proc Core:|r reset to defaults.")

    elseif msg == "status" then
        print("|cff00ff00LockIn Proc Core v1.1.0|r")
        print("  Spec ID: " .. tostring(activeSpec))
        print("  Tracking: " .. table.concat(activeKeys, ", "))
        for _, key in ipairs(activeKeys) do
            print("  " .. key .. " = " .. tostring(active[key]))
        end
        print("  Combat context = " .. tostring(HasValidCombatContext()))
        print("  Locked = " .. tostring(DB.locked))

    else
        print("|cff00ff00LockIn Proc Core|r commands:")
        print("  /lockinproc test    - show all icons")
        print("  /lockinproc hide    - hide all icons")
        print("  /lockinproc unlock  - drag to reposition")
        print("  /lockinproc lock    - save position")
        print("  /lockinproc reset   - restore defaults")
        print("  /lockinproc status  - debug info")
    end
end
