-- Forever Heal Bars: a minimalist grid of party/raid frames for healers.
-- Click-casting, your HoTs, dispellable debuffs, incoming heals, range and aggro.

local ADDON = ...
local PREFIX = "|cff33ff99Forever Heal Bars|r: "

local W, H, GAP = 72, 46, 3          -- button size and spacing
-- Text grows and shrinks with the frames: 10 pt at the default size, never
-- below 9 pt (smaller gets hard to read) or above 18 pt.
local FONT_BASE, FONT_MIN, FONT_MAX = 10, 9, 18
local fontSize, nameLift = FONT_BASE, 6   -- current name size; how far the name sits above centre
-- Big raids: past 5 groups the frames shrink by .f (5 / groups) so the whole
-- grid stays the size it is at 5 groups. DB.w/DB.h stay the size you chose.
local Fit = { f = 1 }
function Fit.Size()
    local w, h = DB.w or W, DB.h or H
    return math.floor(w * Fit.f + 0.5), math.floor(h * Fit.f + 0.5)
end
local MAX_BUTTONS = 40
local OOR_DIM = 0.65                  -- darkness of the overlay on out-of-range players
local HOT_SIZE, MAX_HOTS = 11, 3
local DISPEL_EDGE = 3                  -- thick, steady border in the debuff colour (the wash breathes)
local ROLE_SIZE = 11
local NEED_SIZE = 12
local INC_EASE = Enum.StatusBarInterpolation and Enum.StatusBarInterpolation.ExponentialEaseOut
local POWER_H = 3                     -- height of the resource bar
local SHIELD_H = 6                    -- height of the shield (absorb) bar
local BAR = "Interface\\Buttons\\WHITE8X8"

local DB, charKey
local header, anchor, mover, petHeader
local groupHeaders = {}              -- one header per raid group (header = group 1)
local playerButton                   -- you, at the top of your group's column in a raid
local buttons = {}                    -- every unit button the header made
local byUnit = {}                     -- unit token -> { button, ... }
local pending = {}                    -- functions waiting for combat to end
local OnMenuClick                     -- defined with the unit buttons

local SyncFocus                       -- defined with the click handler
local HeaderUsed, LayoutColumns       -- defined with the grid layout
local HotTimeOptions, hotTimeOpts     -- HoT time-left format (built once)
local MODS = { "", "shift-", "ctrl-", "alt-" }
local MOD_LABEL = { [""] = "Click", ["shift-"] = "Shift", ["ctrl-"] = "Ctrl", ["alt-"] = "Alt" }
local CLICKS = { 1, 2, 3, 4, 5, 6, 7 }
local CLICK_LABEL = { "Left", "Right", "Middle", "Mouse 4", "Mouse 5", "Wheel up", "Wheel down" }
-- The mouse wheel isn't a click: while the pointer is over a frame, the wheel
-- is bound to "click" it with these made-up button names instead.
local WHEEL = { [6] = { key = "MOUSEWHEELUP", button = "wheelup" },
                [7] = { key = "MOUSEWHEELDOWN", button = "wheeldown" } }
-- attribute suffix the secure button code uses for each click
local function ClickSuffix(click)
    return WHEEL[click] and ("-" .. WHEEL[click].button) or tostring(click)
end

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------
local function Msg(fmt, ...) print(PREFIX .. string.format(fmt, ...)) end

-- false for nil and for values the game hides from addons ("secret")
local function Readable(v)
    return v ~= nil and not (issecretvalue and issecretvalue(v))
end

-- Run now, or as soon as combat ends (secure frames can't change in combat).
local function OutOfCombat(fn)
    if InCombatLockdown() then
        pending[#pending + 1] = fn
        return false
    end
    fn()
    return true
end

local function AuraAt(unit, i, filter)
    if C_UnitAuras and C_UnitAuras.GetAuraDataByIndex then
        local a = C_UnitAuras.GetAuraDataByIndex(unit, i, filter)
        if a then return a.name, a.icon, a.dispelName, a.duration end
        return nil
    end
    local name, icon, _, dtype, duration = UnitAura(unit, i, filter)
    return name, icon, dtype, duration
end

local SpellInfo = (C_Spell and C_Spell.GetSpellInfo) and function(s)
    local info = C_Spell.GetSpellInfo(s)
    return info and info.name, info and info.iconID
end or function(s)
    local name, _, icon = GetSpellInfo(s)
    return name, icon
end

-- Indicator colours, chosen to stay clearly apart from each other (and from
-- class colours as far as possible).
local DEBUFF_COLOR = {
    Magic = { r = 0.16, g = 0.27, b = 1 },      -- deep royal blue
    Curse = { r = 0.88, g = 0.12, b = 0.82 },   -- magenta
    Disease = { r = 0.92, g = 0.12, b = 0.12 }, -- red
    Poison = { r = 0, g = 0.78, b = 0.59 },     -- teal green
}
local AGGRO_COLOR = { 1, 0.08, 0.08 }   -- red outline: has aggro
local SHIELD_TINT = { 0.59, 0.82, 1 }  -- pale blue under the shield stripes
local INC_COLOR = { 0.67, 1, 0.47 }              -- bright lime

-- Default click-casting per class. Keys: modifier prefix + mouse button
-- (1 left, 2 right, 3 middle). Healers get their main heals on plain clicks,
-- with target / menu moved to Alt. Spells a character hasn't learned yet
-- simply do nothing (they show red in /fhb).
local HEALER_EXTRAS = { ["alt-1"] = "target", ["alt-2"] = "menu" }
-- Dispels are on Ctrl + left / right.
local CLASS_DEFAULTS = {
    PRIEST = {
        ["1"] = "Flash Heal", ["2"] = "Renew",
        ["shift-1"] = "Greater Heal", ["shift-2"] = "Power Word: Shield",
        ["ctrl-1"] = "Dispel Magic", ["ctrl-2"] = "Cure Disease",
    },
    DRUID = {
        ["1"] = "Healing Touch", ["2"] = "Rejuvenation",
        ["shift-1"] = "Regrowth",
        ["ctrl-1"] = "Remove Curse", ["ctrl-2"] = "Cure Poison",
    },
    PALADIN = {
        ["1"] = "Flash of Light", ["2"] = "Holy Light",
        ["shift-2"] = "Blessing of Protection",
        ["ctrl-1"] = "Cleanse",
    },
    SHAMAN = {
        ["1"] = "Healing Wave", ["2"] = "Lesser Healing Wave",
        ["shift-1"] = "Chain Heal",
        ["ctrl-1"] = "Cure Poison", ["ctrl-2"] = "Cure Disease",
    },
    MAGE = { ["ctrl-1"] = "Remove Lesser Curse" },
}
for _, t in pairs(CLASS_DEFAULTS) do
    if t["1"] then for k, v in pairs(HEALER_EXTRAS) do t[k] = v end end
end

-- Earlier default sets, so characters that never changed them get upgraded.
local OLD_DEFAULTS
do
    local V021 = {
        PRIEST = { ["1"] = "Flash Heal", ["2"] = "Renew", ["shift-1"] = "Greater Heal",
            ["shift-2"] = "Power Word: Shield", ["3"] = "Dispel Magic", ["shift-3"] = "Cure Disease" },
        DRUID = { ["1"] = "Healing Touch", ["2"] = "Rejuvenation", ["shift-1"] = "Regrowth",
            ["3"] = "Remove Curse", ["shift-3"] = "Cure Poison" },
        PALADIN = { ["1"] = "Flash of Light", ["2"] = "Holy Light",
            ["shift-2"] = "Blessing of Protection", ["3"] = "Cleanse" },
        SHAMAN = { ["1"] = "Healing Wave", ["2"] = "Lesser Healing Wave", ["shift-1"] = "Chain Heal",
            ["3"] = "Cure Poison", ["shift-3"] = "Cure Disease" },
        MAGE = { ["3"] = "Remove Lesser Curse" },
    }
    for _, t in pairs(V021) do
        if t["1"] then for k, v in pairs(HEALER_EXTRAS) do t[k] = v end end
    end
    local V020 = {
        PRIEST = { ["shift-1"] = "Flash Heal", ["ctrl-1"] = "Greater Heal", ["alt-1"] = "Renew",
            ["shift-2"] = "Power Word: Shield", ["3"] = "Dispel Magic", ["shift-3"] = "Cure Disease" },
        DRUID = { ["shift-1"] = "Healing Touch", ["ctrl-1"] = "Regrowth", ["alt-1"] = "Rejuvenation",
            ["3"] = "Remove Curse", ["shift-3"] = "Cure Poison" },
        PALADIN = { ["shift-1"] = "Flash of Light", ["ctrl-1"] = "Holy Light",
            ["shift-2"] = "Blessing of Protection", ["3"] = "Cleanse" },
        SHAMAN = { ["shift-1"] = "Lesser Healing Wave", ["ctrl-1"] = "Healing Wave", ["alt-1"] = "Chain Heal",
            ["3"] = "Cure Poison", ["shift-3"] = "Cure Disease" },
    }

    OLD_DEFAULTS = { V020, V021 }
end

local function SameBinds(a, b)
    for k, v in pairs(a) do if b[k] ~= v then return false end end
    for k, v in pairs(b) do if a[k] ~= v then return false end end
    return true
end

local function ClassDefaults()
    local _, class = UnitClass("player")
    local t = {}
    for k, v in pairs(CLASS_DEFAULTS[class] or {}) do t[k] = v end
    return t
end

local function Binds()
    if not DB.binds[charKey] then
        DB.binds[charKey] = ClassDefaults()
    end
    return DB.binds[charKey]
end

---------------------------------------------------------------------------
-- Visuals on each unit button
---------------------------------------------------------------------------
local function Border(parent, inset, size, layer)
    local b = {}
    for i = 1, 4 do b[i] = parent:CreateTexture(nil, layer or "OVERLAY") end
    b[1]:SetPoint("TOPLEFT", -inset, inset);      b[1]:SetPoint("TOPRIGHT", inset, inset);       b[1]:SetHeight(size)
    b[2]:SetPoint("BOTTOMLEFT", -inset, -inset);  b[2]:SetPoint("BOTTOMRIGHT", inset, -inset);   b[2]:SetHeight(size)
    b[3]:SetPoint("TOPLEFT", -inset, inset);      b[3]:SetPoint("BOTTOMLEFT", -inset, -inset);   b[3]:SetWidth(size)
    b[4]:SetPoint("TOPRIGHT", inset, inset);      b[4]:SetPoint("BOTTOMRIGHT", inset, -inset);   b[4]:SetWidth(size)
    function b:Set(r, g, bl)
        for i = 1, 4 do
            if r then self[i]:SetColorTexture(r, g, bl, 1); self[i]:Show() else self[i]:Hide() end
        end
    end
    function b:SetAlpha(a)
        for i = 1, 4 do self[i]:SetAlpha(a) end
    end
    b:Set(nil)
    return b
end

local BuildDispelFx                   -- defined with the dispel effect below
local BuildAuraBoxes                  -- the game-drawn dispel glow and HoT icons, below
local MakeDebuffBox

local function Build(btn)
    -- everything visual lives on a plain child frame, so fading it for range
    -- never touches the secure button
    local c = CreateFrame("Frame", nil, btn)
    c:SetAllPoints()
    btn.c = c
    btn.classColor = { 0.3, 0.8, 0.3 }

    local bg = c:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0.12, 0.13, 0.17, 0.9)


    -- resource bar: a thin strip along the bottom
    local pw = CreateFrame("StatusBar", nil, c)
    pw:SetPoint("BOTTOMLEFT")
    pw:SetPoint("BOTTOMRIGHT")
    pw:SetHeight(POWER_H)
    pw:SetStatusBarTexture(BAR)
    pw:SetMinMaxValues(0, 1)
    local pwbg = pw:CreateTexture(nil, "BACKGROUND")
    pwbg:SetAllPoints()
    pwbg:SetColorTexture(0, 0, 0, 0.6)
    c.power = pw

    -- mana an in-progress cast will spend: a lighter section at the end of the
    -- power fill, growing back from the current amount
    local cost = CreateFrame("StatusBar", nil, pw)
    cost:SetStatusBarTexture(BAR)
    cost:SetReverseFill(true)
    cost:SetPoint("TOPRIGHT", pw:GetStatusBarTexture(), "TOPRIGHT")
    cost:SetPoint("BOTTOMRIGHT", pw:GetStatusBarTexture(), "BOTTOMRIGHT")
    cost:SetWidth(W)
    cost:SetMinMaxValues(0, 1)
    cost:SetValue(0)
    cost:Hide()
    c.powerCost = cost

    local hp = CreateFrame("StatusBar", nil, c)
    hp:SetPoint("TOPLEFT")
    hp:SetPoint("BOTTOMRIGHT", 0, POWER_H)
    hp:SetStatusBarTexture(BAR)
    hp:SetMinMaxValues(0, 1)
    c.hp = hp

    -- Damage flash: a bar just under the health bar that briefly keeps the
    -- previous health. The chunk just lost shows past the health fill as a
    -- light, striped segment, then snaps away.
    local dmg = CreateFrame("StatusBar", nil, c)
    dmg:SetAllPoints(hp)
    dmg:SetStatusBarTexture(BAR)
    dmg:SetMinMaxValues(0, 1)
    dmg:SetValue(0)
    dmg:Hide()
    local stripes = dmg:CreateTexture(nil, "ARTWORK", nil, 1)
    stripes:SetTexture(string.format("Interface\\AddOns\\%s\\media\\stripes", ADDON), "REPEAT", "REPEAT")
    stripes:SetHorizTile(true)
    stripes:SetVertTile(true)
    stripes:SetVertexColor(0, 0, 0, 0.35)
    stripes:SetAllPoints(dmg:GetStatusBarTexture())
    hp:SetFrameLevel(dmg:GetFrameLevel() + 1)
    c.dmg = dmg

    -- fade-out used when the damage segment drains away
    local fade = dmg:CreateAnimationGroup()
    local a = fade:CreateAnimation("Alpha")
    a:SetFromAlpha(1)
    a:SetToAlpha(0)
    a:SetDuration(0.6)
    a:SetSmoothing("OUT")
    fade:SetScript("OnFinished", function() dmg:Hide() end)
    c.dmgFade = fade

    -- Incoming heals: a second bar that starts where the health fill ends and
    -- uses the same max, so its fill width equals the incoming amount. The
    -- container clips anything past the frame's edge (overheal).
    c:SetClipsChildren(true)
    local inc = CreateFrame("StatusBar", nil, c)
    inc:SetStatusBarTexture(BAR)
    -- (yellow: everyone's heals; your own are drawn over the start of it in green)
    inc:SetStatusBarColor(1, 0.82, 0.1, 0.85)
    inc:SetPoint("TOPLEFT", hp:GetStatusBarTexture(), "TOPRIGHT")
    inc:SetPoint("BOTTOMLEFT", hp:GetStatusBarTexture(), "BOTTOMRIGHT")
    inc:SetWidth(W)
    inc:SetMinMaxValues(0, 1)
    inc:SetValue(0)
    inc:SetFrameLevel(hp:GetFrameLevel())
    c.inc = inc
    local mine = CreateFrame("StatusBar", nil, inc)
    mine:SetStatusBarTexture(BAR)
    mine:SetStatusBarColor(INC_COLOR[1], INC_COLOR[2], INC_COLOR[3], 1)
    mine:SetAllPoints(inc)
    mine:SetMinMaxValues(0, 1)
    mine:SetValue(0)
    mine:SetFrameLevel(inc:GetFrameLevel() + 1)
    c.incMine = mine

    -- HoT prediction: starts where the incoming-heal fill ends, paler green.
    local hot = CreateFrame("StatusBar", nil, c)
    hot:SetStatusBarTexture(BAR)
    -- same look as the cast-heal segment, softer and steady (no pulse)
    hot:SetStatusBarColor(INC_COLOR[1], INC_COLOR[2], INC_COLOR[3], 0.4)
    -- starts at the end of the health fill; moved after the cast-heal fill
    -- while a heal is being cast (see PlaceHot)
    hot:SetPoint("TOPLEFT", hp:GetStatusBarTexture(), "TOPRIGHT")
    hot:SetPoint("BOTTOMLEFT", hp:GetStatusBarTexture(), "BOTTOMRIGHT")
    hot:SetWidth(W)
    hot:SetMinMaxValues(0, 1)
    hot:SetValue(0)
    hot:SetFrameLevel(inc:GetFrameLevel())
    hot:Hide()                                -- only shown while a HoT is ticking
    c.hot = hot

    -- Shields, part 2: white stripes on a pale blue tint in the missing
    -- health, after incoming heals and HoTs, showing how much of what they're
    -- missing the shield covers. (The strip along the top shows its full
    -- size, which matters at full health where there's no room here.)
    -- Two bars with the same value: a tint and the stripes. A status bar
    -- hides its own fill at zero, so both vanish cleanly with no shield.
    local function AbsorbBar(texture, r, g, b, a)
        local bar = CreateFrame("StatusBar", nil, c)
        bar:SetStatusBarTexture(texture)
        bar:SetStatusBarColor(r, g, b, a)
        bar:SetWidth(W)
        bar:SetMinMaxValues(0, 1)
        bar:SetValue(0)
        bar:SetFrameLevel(hot:GetFrameLevel())
        return bar
    end
    c.absorbTint = AbsorbBar(BAR, SHIELD_TINT[1], SHIELD_TINT[2], SHIELD_TINT[3], 0.35)
    c.absorbStripes = AbsorbBar(string.format("Interface\\AddOns\\%s\\media\\stripes", ADDON), 1, 1, 1, 0.8)
    local fill = c.absorbStripes:GetStatusBarTexture()
    fill:SetTexture(string.format("Interface\\AddOns\\%s\\media\\stripes", ADDON), "REPEAT", "REPEAT")
    fill:SetHorizTile(true)
    fill:SetVertTile(true)

    -- Shields: a thin white bar along the top of the frame, its width the
    -- absorb remaining (the game hands that over as a finished number, so it
    -- works in combat). Along the top so it shows even at full health.
    local shield = CreateFrame("StatusBar", nil, c)
    shield:SetPoint("TOPLEFT")
    shield:SetPoint("TOPRIGHT")
    shield:SetHeight(SHIELD_H)
    -- white with a dark underline built into the texture, so it stands out on
    -- light class colours too
    shield:SetStatusBarTexture(string.format("Interface\\AddOns\\%s\\media\\shield", ADDON))
    shield:SetMinMaxValues(0, 1)
    shield:SetValue(0)
    shield:SetFrameLevel(hp:GetFrameLevel() + 1)
    -- dashed: a fixed dash pattern across the whole strip masks the fill, so
    -- the dashes stay put while the shield shrinks
    if shield.CreateMaskTexture then
        local mask = shield:CreateMaskTexture()
        mask:SetTexture(string.format("Interface\\AddOns\\%s\\media\\shield_mask", ADDON),
            "CLAMPTOBLACKADDITIVE", "CLAMPTOBLACKADDITIVE")
        mask:SetAllPoints(shield)
        shield:GetStatusBarTexture():AddMaskTexture(mask)
    end
    c.shield = shield

    -- Glow: once a heal is on the way the segment softly pulses until it lands.
    local pulse = inc:CreateAnimationGroup()
    pulse:SetLooping("BOUNCE")
    local glow = pulse:CreateAnimation("Alpha")
    glow:SetFromAlpha(1)
    glow:SetToAlpha(0.5)
    glow:SetDuration(0.8)
    glow:SetSmoothing("IN_OUT")
    c.incPulse = pulse

    local text = CreateFrame("Frame", nil, c)
    text:SetAllPoints()
    text:SetFrameLevel(hp:GetFrameLevel() + 2)

    local name = text:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    name:SetPoint("CENTER", 0, 6)
    name:SetWidth(W - 6)
    name:SetWordWrap(false)
    c.name = name

    -- last name (WoW Forever), smaller, under the first name
    local last = text:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    last:SetPoint("TOP", name, "BOTTOM", 0, 0)
    last:SetWidth(W - 6)
    last:SetWordWrap(false)
    last:SetTextColor(0.85, 0.85, 0.85)
    last:Hide()
    c.last = last

    local status = text:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    status:SetPoint("CENTER", 0, -8)
    status:SetTextColor(0.85, 0.85, 0.85)
    c.status = status

    -- role: a small tank / healer / damage icon in the bottom-right corner
    -- (kept off the top edge, where the shield bar runs; clear of the mana bar)
    local role = text:CreateTexture(nil, "OVERLAY")
    role:SetSize(ROLE_SIZE, ROLE_SIZE)
    role:SetPoint("BOTTOMRIGHT", -2, 2 + POWER_H)
    role:Hide()
    c.role = role

    -- buffs this player needs from you: icons flashing beside the role icon
    local need = CreateFrame("Frame", nil, text)
    need:SetPoint("BOTTOMRIGHT", -(ROLE_SIZE + 4), 2 + POWER_H)
    need:SetSize((NEED_SIZE + 1) * 3, NEED_SIZE)
    need:Hide()
    c.need = need
    c.needIcons = {}
    for i = 1, 3 do
        local t = need:CreateTexture(nil, "OVERLAY")
        t:SetSize(NEED_SIZE, NEED_SIZE)
        t:SetPoint("BOTTOMRIGHT", -(i - 1) * (NEED_SIZE + 1), 0)
        t:SetTexCoord(0.08, 0.92, 0.08, 0.92)
        t:Hide()
        c.needIcons[i] = t
    end
    local flash = need:CreateAnimationGroup()
    flash:SetLooping("BOUNCE")
    local fa = flash:CreateAnimation("Alpha")
    fa:SetFromAlpha(1)
    fa:SetToAlpha(0.15)
    fa:SetDuration(0.5)
    fa:SetSmoothing("IN_OUT")
    c.needFlash = flash

    c.hots = {}
    for i = 1, MAX_HOTS do
        local t = text:CreateTexture(nil, "OVERLAY")
        t:SetSize(HOT_SIZE, HOT_SIZE)
        t:SetPoint("TOPRIGHT", -2 - (i - 1) * (HOT_SIZE + 1), -2)
        t:SetTexCoord(0.08, 0.92, 0.08, 0.92)
        t:Hide()
        c.hots[i] = t
    end

    -- out-of-range dimming: a dark layer on top, so nothing underneath shows
    -- through the way it would if the whole frame went translucent
    local dimF = CreateFrame("Frame", nil, c)
    dimF:SetAllPoints()
    dimF:SetFrameLevel(text:GetFrameLevel() + 5)
    local dim = dimF:CreateTexture(nil, "OVERLAY")
    dim:SetAllPoints()
    dim:SetColorTexture(0.06, 0.07, 0.1, 1)
    dim:SetAlpha(0)
    c.dim = dim

    -- current target: a white outline, above the dimming so it always shows
    local selF = CreateFrame("Frame", nil, c)
    selF:SetAllPoints()
    selF:SetFrameLevel(dimF:GetFrameLevel() + 1)
    c.selected = Border(selF, 0, 2)
    c.selected:Set(1, 1, 1)
    c.selected:SetAlpha(0)

    BuildDispelFx(btn)
    BuildAuraBoxes(btn)
    -- threat: an outline just outside the frame. It lives on the unit button,
    -- not inside the frame body, which cuts off anything past its edges.
    local aggroF = CreateFrame("Frame", nil, btn)
    aggroF:SetAllPoints(c)
    aggroF:SetFrameLevel(selF:GetFrameLevel() + 1)
    c.aggro = Border(aggroF, 2, 2)
    c.aggro:Set(AGGRO_COLOR[1], AGGRO_COLOR[2], AGGRO_COLOR[3])
    c.aggro:SetAlpha(0)
end

---------------------------------------------------------------------------
-- Dispellable debuff effect: the whole frame pulses in the debuff type's
-- colour (a wash slowly breathing between strong and medium), with a thin
-- outline in the same colour so it still reads at the faint end.
---------------------------------------------------------------------------
BuildDispelFx = function(btn)
    local c = btn.c
    local fx = CreateFrame("Frame", nil, c)
    fx:SetAllPoints()
    fx:SetFrameLevel(c.hp:GetFrameLevel() + 1)    -- over the bars, under the name
    fx:Hide()

    local wash = fx:CreateTexture(nil, "ARTWORK")
    wash:SetAllPoints()
    wash:SetTexture(BAR)
    local pulse = wash:CreateAnimationGroup()
    pulse:SetLooping("BOUNCE")
    local a = pulse:CreateAnimation("Alpha")
    a:SetFromAlpha(0.6)
    a:SetToAlpha(0.3)            -- never fades out, so it reads as a steady glow
    a:SetDuration(1.25)          -- slow breathing, ~2.5s per cycle
    a:SetSmoothing("IN_OUT")

    local outline = Border(fx, 0, DISPEL_EDGE)

    c.dispel = {}
    function c.dispel:Set(r, g, b)
        if not r then
            pulse:Stop()
            fx:Hide()
            self.shown = false
            return
        end
        wash:SetVertexColor(r, g, b)
        outline:Set(r, g, b)
        fx:Show()
        self.shown = true
        if not pulse:IsPlaying() then pulse:Play() end
    end
end

---------------------------------------------------------------------------
-- Game-drawn auras. In combat WoW Forever refuses addon code every buff and
-- debuff. The game's own aura containers still draw them: given a unit and a
-- filter they fill their buttons themselves, and tint textures we hand them
-- by debuff type. So the dispel glow and the HoT icons are built on those
-- whenever the game has them; the addon's own readers are only the fallback.
---------------------------------------------------------------------------
local Flow = AnchorUtil and AnchorUtil.FlowDirection
local DISPEL_TINT = Enum.CustomAuraButtonDispelTypeTextureStyle
local HOT_MAX_SECONDS = 30            -- only short buffs (HoTs, shields) get an icon
local MAX_DEBUFF_ICONS = 4

local function NewAuraBox(c, point, hDir)
    local ok, box = pcall(CreateFrame, "AuraContainer", nil, c, "CustomAuraContainerTemplate")
    if not ok or not box then return nil end
    local set = pcall(function()
        box:SetPoint(point, c, point, point:find("RIGHT") and -2 or 0, point:find("TOP") and -2 or 0)
        box:SetFlowLayoutAnchorPoint(point)
        box:SetFlowLayoutGrowthDirection(hDir, point:find("TOP") and Flow.Down or Flow.Up)
        box:EnableMouse(false)
        if box.SetEditModePreviewEnabled then box:SetEditModePreviewEnabled(false) end
    end)
    if not set then box:Hide() return nil end
    return box
end

-- each dispel button the game makes gets the frame-wide glow and outline;
-- the game shows it only while there's a debuff you can remove, tinted by type
local function InitDispelButton(btn, c)
    pcall(btn.SetIcon, btn, btn.Icon)
    btn:EnableMouse(false)
    if btn.fhbGlow then return end
    local holder = CreateFrame("Frame", nil, btn)
    holder:SetAllPoints(c)
    holder:SetFrameLevel(c.hp:GetFrameLevel() + 1)        -- over the bars, under the name
    local wash = holder:CreateTexture(nil, "ARTWORK")
    wash:SetAllPoints()
    wash:SetTexture(BAR)
    local edges = {}
    for i = 1, 4 do edges[i] = holder:CreateTexture(nil, "OVERLAY") end
    edges[1]:SetPoint("TOPLEFT"); edges[1]:SetPoint("TOPRIGHT"); edges[1]:SetHeight(DISPEL_EDGE)
    edges[2]:SetPoint("BOTTOMLEFT"); edges[2]:SetPoint("BOTTOMRIGHT"); edges[2]:SetHeight(DISPEL_EDGE)
    edges[3]:SetPoint("TOPLEFT"); edges[3]:SetPoint("BOTTOMLEFT"); edges[3]:SetWidth(DISPEL_EDGE)
    edges[4]:SetPoint("TOPRIGHT"); edges[4]:SetPoint("BOTTOMRIGHT"); edges[4]:SetWidth(DISPEL_EDGE)
    for _, t in ipairs({ wash, unpack(edges) }) do
        if t ~= wash then t:SetTexture(BAR) end
        pcall(btn.AddDispelTypeTexture, btn, t, { style = DISPEL_TINT and DISPEL_TINT.PreserveAsset })
    end
    -- the same slow breathing as before (the wash only; the outline stays put)
    local pulse = wash:CreateAnimationGroup()
    pulse:SetLooping("BOUNCE")
    local a = pulse:CreateAnimation("Alpha")
    a:SetFromAlpha(0.6)
    a:SetToAlpha(0.3)
    a:SetDuration(1.25)
    a:SetSmoothing("IN_OUT")
    pulse:Play()
    btn.fhbGlow = holder
end

-- Debuffs never worth a slot, by name. The game only filters by spell ID,
-- so each one's ID is read off your own debuffs out of combat, saved, and
-- left out from then on (in combat too).
local IGNORED_DEBUFFS = { ["Boosted Rest"] = true }    -- Camp Tent rest bonus
local ApplyIconsRef                                    -- set once icon sizing is defined below
local debuffRowMode = "not built"                      -- for /fhb debug
-- The game accepts a spell ID exclusion for debuffs but doesn't apply it, so
-- long effects are also left out by length: anything over 30 minutes (the
-- hour-long Boosted Rest, lockouts). Fight debuffs are far shorter, and
-- Resurrection Sickness (10 minutes) still shows.
local DEBUFF_MAX_SECONDS = 1800

-- HoT and debuff icons: hovering shows what the aura is (the game's own
-- icons fill in the tooltip themselves, so it works in combat), but clicks
-- pass straight through to the frame underneath for click-casting.
local function HoverOnly(b)
    local ok = pcall(b.EnableMouse, b, true)
    if ok and b.SetMouseClickEnabled then
        pcall(b.SetMouseClickEnabled, b, false)
        pcall(b.SetMouseMotionEnabled, b, true)
    elseif ok then
        pcall(b.EnableMouse, b, false)          -- can't split clicks from hovering: keep clicks working
    end
end

-- every debuff on the player, dispellable or not: small icons, bottom left
MakeDebuffBox = function(c)
    local box = NewAuraBox(c, "BOTTOMLEFT", Flow and Flow.Right)
    local exclude = {}
    for id in pairs(DB and DB.ignoredDebuffIDs or {}) do exclude[id] = true end
    local function group(filters, name)
        return pcall(box.AddAuraGroup, box, name or "debuffs", "HARMFUL", {
            maxFrameCount = MAX_DEBUFF_ICONS,
            templateNames = { "ForeverHealBarsHotTemplate" },
            initializeFrame = function(b)
                pcall(b.SetIcon, b, b.Icon)
                HoverOnly(b)
            end,
            candidateFilters = filters,
            layout = { elementSpacing = 1 },
        })
    end
    -- (if the game ever refuses the exclusion, still show the debuffs)
    debuffRowMode = "no exclusions"
    if box then
        -- A length limit also drops debuffs with no end time (the game counts
        -- those as permanent), like a boss's stacking Power Overwhelming. So
        -- boss debuffs get a group of their own, first, with no length limit.
        local bossOK = group({ isBossAura = true }, "bossDebuffs")
        local filters = { maxDuration = DEBUFF_MAX_SECONDS }
        if bossOK then filters.isBossAura = false end
        if next(exclude) then filters.excludeSpellIDs = exclude end
        local ok, err = group(filters)
        if ok then
            debuffRowMode = "up to 30 min long" .. (next(exclude) and ", excluding learned IDs" or "")
        else
            debuffRowMode = "filters refused: " .. tostring(err)
            box:Hide()
            box = NewAuraBox(c, "BOTTOMLEFT", Flow and Flow.Right)
            if box and not group(nil) then box:Hide(); box = nil end
        end
    end
    if box then
        box:ClearAllPoints()
        box:SetPoint("BOTTOMLEFT", c, "BOTTOMLEFT", 2, 2 + POWER_H)      -- clear of the mana bar
        pcall(box.SetFrameLevel, box, c.hp:GetFrameLevel() + 3)
    end
    return box
end

-- out of combat: look for ignored debuffs on a unit; learning a new ID swaps
-- every frame's debuff row for one that leaves it out
local function LearnIgnoredDebuffs(u)
    if InCombatLockdown() or not (C_UnitAuras and C_UnitAuras.GetAuraDataByIndex) then return end
    local learned = false
    pcall(function()
        for i = 1, 40 do
            local a = C_UnitAuras.GetAuraDataByIndex(u, i, "HARMFUL")
            if not a then break end
            local name, id = a.name, a.spellId
            if Readable(name) and Readable(id) and IGNORED_DEBUFFS[name] then
                DB.ignoredDebuffIDs = DB.ignoredDebuffIDs or {}
                if not DB.ignoredDebuffIDs[id] then
                    DB.ignoredDebuffIDs[id] = true
                    learned = true
                end
            end
        end
    end)
    if not learned then return end
    for _, b in ipairs(buttons) do
        local c = b.c
        if c and c.debuffBox then
            pcall(c.debuffBox.SetUnit, c.debuffBox, "none")
            c.debuffBox:Hide()
            c.debuffBox = MakeDebuffBox(c)
            if c.debuffBox and b.unit then pcall(c.debuffBox.SetUnit, c.debuffBox, b.unit) end
            if ApplyIconsRef then ApplyIconsRef(b) end
        end
    end
end


-- the format for HoT time left: plain seconds ("12"), minutes past a minute
function HotTimeOptions()
    if hotTimeOpts ~= nil then return hotTimeOpts or nil end
    hotTimeOpts = false
    local R = Enum and Enum.NumericRuleFormatRounding
    if not (C_StringUtil and C_StringUtil.CreateNumericRuleFormatter and R) then return nil end
    local ok, f = pcall(C_StringUtil.CreateNumericRuleFormatter)
    if not ok or not f then return nil end
    ok = pcall(f.SetBreakpoints, f, {
        { threshold = 0, format = "%d", step = 1, rounding = R.Up },
        { threshold = 61, format = "%dm", step = 1, rounding = R.Down, components = { { div = 60 } } },
    })
    if ok then hotTimeOpts = { textFormatter = f } end
    return hotTimeOpts or nil
end

BuildAuraBoxes = function(btn)
    local c = btn.c
    if not Flow then return end
    local dispel = NewAuraBox(c, "BOTTOMLEFT", Flow and Flow.Right)
    if dispel and not pcall(dispel.AddAuraGroup, dispel, "dispel", "HARMFUL|RAID", {
        maxFrameCount = 1,
        templateNames = { "ForeverHealBarsDispelTemplate" },
        initializeFrame = function(b) InitDispelButton(b, c) end,
    }) then dispel:Hide(); dispel = nil end
    local hots = NewAuraBox(c, "TOPRIGHT", Flow and Flow.Left)
    if hots and not pcall(hots.AddAuraGroup, hots, "hots", "HELPFUL|PLAYER", {
        maxFrameCount = MAX_HOTS,
        templateNames = { "ForeverHealBarsHotTemplate" },
        initializeFrame = function(b)
            pcall(b.SetIcon, b, b.Icon)
            -- time left on your HoT, counted down by the game itself; just the
            -- number ("12", not "12s") when the game lets us choose the format
            if b.Duration then
                local opts = HotTimeOptions()
                if not (opts and pcall(b.SetDurationText, b, b.Duration, opts)) then
                    pcall(b.SetDurationText, b, b.Duration)
                end
            end
            HoverOnly(b)
        end,
        candidateFilters = { maxDuration = HOT_MAX_SECONDS },
        layout = { elementSpacing = 1 },
    }) then hots:Hide(); hots = nil end
    local debuffs = MakeDebuffBox(c)
    for _, box in ipairs({ dispel, hots, debuffs }) do
        pcall(box.SetFrameLevel, box, c.hp:GetFrameLevel() + 3)
        pcall(box.SetUnit, box, "none")
    end
    c.dispelBox, c.hotBox, c.debuffBox = dispel, hots, debuffs
end

-- point the containers at the frame's player (also called in combat)
local function SetAuraBoxUnit(btn, unit)
    local list = { btn.c.dispelBox, btn.c.hotBox, btn.c.debuffBox }
    for _, box in ipairs(list) do
        if box then
            pcall(function()
                if box:GetUnit() ~= (unit or "none") then box:SetUnit(unit or "none") end
                box:Show()
            end)
        end
    end
end

-- WoW Forever hands addons health, range and threat as "secret" values:
-- they can be shown (bars, text, alpha) but not compared or used in maths.
-- Everything below passes them straight to widgets or to game helpers.
local Missing = UnitHealthMissing or function(u) return UnitHealthMax(u) - UnitHealth(u) end

local function FromBool(b, yes, no)
    if C_CurveUtil and C_CurveUtil.EvaluateColorValueFromBoolean then
        return C_CurveUtil.EvaluateColorValueFromBoolean(b, yes, no)
    end
    return b and yes or no
end

-- An empty status bar keeps its fill texture full width (just hidden), so the
-- HoT segment may only follow the cast-heal fill while a heal is incoming;
-- otherwise it would start past the frame's edge and be clipped away.
-- the shield stripes go after whatever is showing last: HoTs, else incoming
-- heals, else the health itself
local function PlaceAbsorb(btn)
    local c = btn.c
    local last = (c.hot:IsShown() and c.hot) or (btn.incActive and c.inc) or c.hp
    local edge = last:GetStatusBarTexture()
    for _, bar in ipairs({ c.absorbTint, c.absorbStripes }) do
        bar:ClearAllPoints()
        bar:SetPoint("TOPLEFT", edge, "TOPRIGHT")
        bar:SetPoint("BOTTOMLEFT", edge, "BOTTOMRIGHT")
    end
end

local function PlaceHot(btn, afterIncoming)
    local c = btn.c
    local edge = (afterIncoming and c.inc or c.hp):GetStatusBarTexture()
    c.hot:ClearAllPoints()
    c.hot:SetPoint("TOPLEFT", edge, "TOPRIGHT")
    c.hot:SetPoint("BOTTOMLEFT", edge, "BOTTOMRIGHT")
    PlaceAbsorb(btn)
end

-- Where the name sits: centred; or lifted with the last name under it; or
-- lifted above a Dead / Offline line (which then replaces the last name).
local function LayoutName(btn)
    local c = btn.c
    local showLast = btn.roomy and not btn.hasStatus and btn.lastName ~= nil
    c.last:SetShown(showLast and true or false)
    c.name:ClearAllPoints()
    if showLast then
        c.name:SetPoint("CENTER", 0, math.floor((btn.lastSize or 8) / 2 + 0.5))
    else
        c.name:SetPoint("CENTER", 0, (btn.roomy and btn.hasStatus) and nameLift or 0)
    end
end

local OFFLINE_GRAY = 0.35
local function UpdateHealth(btn)
    local u, c = btn.unit, btn.c
    if not u or not UnitExists(u) then return end
    local max = UnitHealthMax(u)
    c.hp:SetMinMaxValues(0, max)
    -- a ghost (released spirit) reports health like the living: show it empty, as dead
    if UnitIsGhost(u) then c.hp:SetValue(0); c.dmg:Hide() else c.hp:SetValue(UnitHealth(u)) end
    c.inc:SetMinMaxValues(0, max)
    c.hot:SetMinMaxValues(0, max)
    c.hot:SetValue(btn.hotAmount or 0)
    c.hot:SetShown((btn.hotAmount or 0) > 0)
    PlaceAbsorb(btn)
    local incoming = UnitGetIncomingHeals and UnitGetIncomingHeals(u)
    -- the game returns nothing when no heals are coming
    if incoming then
        if not btn.incActive then
            -- a heal just started: grow out from the health edge
            btn.incActive = true
            c.inc:SetValue(0)
            c.incMine:SetValue(0)
            c.inc:Show()
            c.incPulse:Play()
            PlaceHot(btn, true)
        end
        if INC_EASE then c.inc:SetValue(incoming, INC_EASE) else c.inc:SetValue(incoming) end
        -- yours, in green over the start of it
        local mine = UnitGetIncomingHeals(u, "player") or 0
        c.incMine:SetMinMaxValues(0, max)
        if INC_EASE then c.incMine:SetValue(mine, INC_EASE) else c.incMine:SetValue(mine) end
    else
        if btn.incActive ~= false then
            btn.incActive = false
            PlaceHot(btn, false)
        end
        c.incPulse:Stop()
        c.inc:SetValue(0)
        c.incMine:SetValue(0)
        c.inc:Hide()
    end

    -- offline: the whole box goes gray
    local offline = not UnitIsConnected(u)
    if offline then
        c.hp:SetValue(max)
        c.hp:SetStatusBarColor(OFFLINE_GRAY, OFFLINE_GRAY, OFFLINE_GRAY)
        c.dmg:Hide()
        c.name:SetTextColor(0.6, 0.6, 0.6)
    elseif btn.offline then
        local cc = btn.classColor
        if cc then
            c.hp:SetStatusBarColor(cc[1], cc[2], cc[3])
            c.dmg:SetStatusBarColor(cc[1], cc[2], cc[3])
        end
        c.name:SetTextColor(1, 1, 1)
    end
    btn.offline = offline

    local status = (offline and "Offline") or (UnitIsGhost(u) and "Ghost")
        or (UnitIsDead(u) and "Dead") or nil
    c.status:SetText(status or "")
    -- centre the name unless there's a status line under it
    local has = status ~= nil
    if has ~= btn.hasStatus then
        btn.hasStatus = has
        LayoutName(btn)
    end
end

-- On each health change, hold the previous value on the damage bar for 1s.
-- Healing leaves it hidden under the health fill; the next change replaces it.
-- Values may be secret, so they're only stored and handed to the bars.
-- Damage flash timing: hold the lost chunk briefly, then drain it down to the
-- current health while fading out (about a second in all).
local DAMAGE_HOLD = 0.35
local EASE = Enum.StatusBarInterpolation and Enum.StatusBarInterpolation.ExponentialEaseOut

local function OnHealthChanged(btn)
    local u, c = btn.unit, btn.c
    if not u or not UnitExists(u) then return end
    local cur = UnitHealth(u)
    c.dmgFade:Stop()
    c.dmg:SetAlpha(1)
    c.dmg:SetMinMaxValues(0, UnitHealthMax(u))
    c.dmg:SetValue(btn.lastHealth or cur)      -- snap to the health before this change
    c.dmg:Show()
    btn.lastHealth = cur
    btn.dmgToken = (btn.dmgToken or 0) + 1
    local token = btn.dmgToken
    C_Timer.After(DAMAGE_HOLD, function()
        if btn.dmgToken ~= token then return end
        -- the bar eases itself toward the new value, so no maths on health
        if EASE then c.dmg:SetValue(cur, EASE) end
        c.dmgFade:Play()
    end)
    UpdateHealth(btn)
end

-- Mana, rage, energy (and friends). The type is readable; the amounts can be
-- secret, so they go straight to the bar.
local POWER_COLOR = {
    MANA = { 0.43, 0.59, 1 }, RAGE = { 0.59, 0.08, 0.08 }, ENERGY = { 0.9, 0.78, 0.16 },
    FOCUS = { 1, 0.5, 0.25 }, RUNIC_POWER = { 0, 0.82, 1 },
}
local function ApplyPowerShown(btn)
    local on = DB.showPower
    btn.c.power:SetShown(on)
    btn.c.hp:SetPoint("BOTTOMRIGHT", 0, on and POWER_H or 0)
end

local function UpdatePower(btn)
    local u, c = btn.unit, btn.c
    if not u or not UnitExists(u) or not DB.showPower then return end
    local _, token = UnitPowerType(u)
    local col = token and POWER_COLOR[token]
    if not col and token and PowerBarColor and PowerBarColor[token] then
        local pc = PowerBarColor[token]
        col = { pc.r, pc.g, pc.b }
    end
    col = col or POWER_COLOR.MANA
    c.power:SetStatusBarColor(col[1], col[2], col[3])
    -- lighter shade of the same colour for the pending cast cost
    c.powerCost:SetStatusBarColor(col[1] + (1 - col[1]) * 0.55, col[2] + (1 - col[2]) * 0.55,
        col[3] + (1 - col[3]) * 0.55)
    local max = UnitPowerMax(u)
    c.power:SetMinMaxValues(0, max)
    c.power:SetValue(UnitPower(u))
    c.powerCost:SetMinMaxValues(0, max)
end

-- Power cost of a spell for this unit's power type (nil if unknown/hidden).
local function CastCost(u, spellID)
    if not Readable(spellID) then return nil end
    local getCost = (C_Spell and C_Spell.GetSpellPowerCost) or GetSpellPowerCost
    if not getCost then return nil end
    local costs = getCost(spellID)
    local ptype = UnitPowerType(u)
    for _, pc in ipairs(costs or {}) do
        if pc.type == ptype and type(pc.cost) == "number" and pc.cost > 0 then return pc.cost end
    end
end

local function ShowCastCost(btn, spellID)
    local c = btn.c
    local ok, amount = pcall(CastCost, btn.unit, spellID)
    if ok and amount and DB.showPower then
        c.powerCost:SetValue(amount)
        c.powerCost:Show()
    else
        c.powerCost:Hide()
    end
end

local function HideCastCost(btn)
    btn.c.powerCost:Hide()
end

-- Role from the group's role assignment, or the raid's main tank mark.
local ROLE_ATLAS = { TANK = "roleicon-tiny-tank", HEALER = "roleicon-tiny-healer", DAMAGER = "roleicon-tiny-dps" }
local function UnitRole(u)
    local role
    if UnitGroupRolesAssigned then
        local ok, r = pcall(UnitGroupRolesAssigned, u)
        if ok and Readable(r) and ROLE_ATLAS[r] then role = r end
    end
    if not role and GetPartyAssignment then
        local ok, mt = pcall(GetPartyAssignment, "MAINTANK", u)
        if ok and mt == true then role = "TANK" end
    end
    return role
end

local function UpdateRole(btn)
    local u, icon = btn.unit, btn.c.role
    local role = (not btn.isPet and u and UnitExists(u)) and UnitRole(u) or nil
    if not role then icon:Hide() return end
    -- the game's small role icons; the older round role art as a fallback
    if not (icon.SetAtlas and pcall(icon.SetAtlas, icon, ROLE_ATLAS[role]) and icon:GetAtlas()) then
        icon:SetTexture("Interface\\LFGFrame\\UI-LFG-ICON-PORTRAITROLES")
        if GetTexCoordsForRoleSmallCircle then
            icon:SetTexCoord(GetTexCoordsForRoleSmallCircle(role))
        end
    end
    icon:Show()
end

local UpdateIdentity
function UpdateIdentity(btn)
    local u, c = btn.unit, btn.c
    if not u or not UnitExists(u) then return end
    -- on WoW Forever UnitName gives the last name where the realm used to be
    local first, last = UnitName(u)
    -- a player the game hasn't sent yet is "Unknown": take the name from the
    -- raid roster instead, and look again shortly until the real one arrives
    local unknown = not first or first == "" or first == UNKNOWNOBJECT or first == "Unknown"
    if unknown then
        local i = tonumber(u:match("^raid(%d+)$"))
        local rn = i and GetRaidRosterInfo and GetRaidRosterInfo(i)
        if type(rn) == "string" and rn ~= "" and rn ~= UNKNOWNOBJECT and rn ~= "Unknown" then
            first, last = rn:match("^([^%-]+)%-(.+)$")
            if not first then first, last = rn, nil end
        end
        if not btn.nameRetry then
            btn.nameRetry = true
            C_Timer.After(2, function()
                btn.nameRetry = nil
                if btn.unit == u and UnitExists(u) then UpdateIdentity(btn) end
            end)
        end
    end
    c.name:SetText(first or "")
    btn.lastName = (last and last ~= "") and last or nil
    c.last:SetText(btn.lastName or "")
    LayoutName(btn)
    local ok, col = pcall(function()
        local _, class = UnitClass(u)
        return class and RAID_CLASS_COLORS and RAID_CLASS_COLORS[class]
    end)
    -- a pet takes its owner's class colour, darker
    local owner = btn.isPet and (u == "pet" and "player" or u:gsub("pet", ""))
    local okOwner, oc = pcall(function()
        if not owner then return nil end
        local _, class = UnitClass(owner)
        return class and RAID_CLASS_COLORS and RAID_CLASS_COLORS[class]
    end)
    if btn.isPet and okOwner and oc then
        btn.classColor = { oc.r * 0.55, oc.g * 0.55, oc.b * 0.55 }
    elseif ok and col then
        btn.classColor = { col.r * 0.8, col.g * 0.8, col.b * 0.8 }
    else
        btn.classColor = { 0.3, 0.8, 0.3 }
    end
    local cc = btn.classColor
    UpdateRole(btn)
    c.hp:SetStatusBarColor(cc[1], cc[2], cc[3])
    c.dmg:SetStatusBarColor(cc[1], cc[2], cc[3])
end

-- Color for a debuff the player can dispel. Readable dispel type first; if
-- that's hidden, ask the game to map it to a color for us.
-- Debuff types this character can remove, from the cure spells they know.
local CURES = {
    SHAMAN = { ["Cure Poison"] = { "Poison" }, ["Cure Disease"] = { "Disease" } },
    PRIEST = { ["Dispel Magic"] = { "Magic" }, ["Cure Disease"] = { "Disease" }, ["Abolish Disease"] = { "Disease" } },
    DRUID = { ["Remove Curse"] = { "Curse" }, ["Cure Poison"] = { "Poison" }, ["Abolish Poison"] = { "Poison" } },
    PALADIN = { ["Purify"] = { "Poison", "Disease" }, ["Cleanse"] = { "Magic", "Poison", "Disease" } },
    MAGE = { ["Remove Lesser Curse"] = { "Curse" } },
}
local canDispel = {}
local function RefreshCures()
    wipe(canDispel)
    local _, class = UnitClass("player")
    for spell, types in pairs(CURES[class] or {}) do
        if SpellInfo(spell) then
            for _, t in ipairs(types) do canDispel[t] = true end
        end
    end
end


local dispelCurve
local function DispelColor(u, a)
    local dtype = a.dispelName
    if type(dtype) == "string" and not (issecretvalue and issecretvalue(dtype)) and DEBUFF_COLOR[dtype] then
        local col = DEBUFF_COLOR[dtype]
        return col.r, col.g, col.b
    end
    if C_UnitAuras.GetAuraDispelTypeColor and C_CurveUtil and C_CurveUtil.CreateColorCurve and CreateColor then
        if not dispelCurve then
            dispelCurve = C_CurveUtil.CreateColorCurve()
            dispelCurve:SetType(Enum.LuaCurveType.Step)
            -- dispel type IDs: 1 Magic, 2 Curse, 3 Disease, 4 Poison
            dispelCurve:AddPoint(0, CreateColor(0.8, 0.8, 0.8, 1))
            for id, t in ipairs({ "Magic", "Curse", "Disease", "Poison" }) do
                local col = DEBUFF_COLOR[t]
                dispelCurve:AddPoint(id, CreateColor(col.r, col.g, col.b, 1))
            end
        end
        return C_UnitAuras.GetAuraDispelTypeColor(u, a.auraInstanceID, dispelCurve):GetRGB()
    end
    return 0.8, 0.8, 0.8
end

-- Buffs worth an icon: known HoTs and shields by name, or, if the game hides
-- names, any of your buffs lasting 30 seconds or less.
local HOT_ICONS = { ["Renew"] = true, ["Rejuvenation"] = true, ["Regrowth"] = true,
    ["Power Word: Shield"] = true, ["First Aid"] = true }
local function IsHotAura(a)
    local name = a.name
    if Readable(name) then return HOT_ICONS[name] == true end
    local dur = a.duration
    return Readable(dur) and dur > 0 and dur <= 30
end

local function UpdateHotIcons(btn)
    local u, c = btn.unit, btn.c
    local n = 0
    local namesHidden = false
    for i = 1, 40 do
        if n >= MAX_HOTS then break end
        local a = C_UnitAuras.GetAuraDataByIndex(u, i, "HELPFUL|PLAYER")
        if not a then break end
        if not Readable(a.name) then namesHidden = true; break end
        local ok, hot = pcall(IsHotAura, a)
        if ok and hot then
            n = n + 1
            c.hots[n]:SetTexture(a.icon)
            c.hots[n]:Show()
        end
    end
    -- In combat the game hides buff names from addons, so let it pick the
    -- buffs worth showing; the icon itself can still be displayed.
    if namesHidden then
        n = 0
        for _, filter in ipairs({ "HELPFUL|PLAYER|RAID_IN_COMBAT", "HELPFUL|PLAYER|RAID" }) do
            for i = 1, MAX_HOTS do
                local ok, a = pcall(C_UnitAuras.GetAuraDataByIndex, u, i, filter)
                if not ok or not a then break end
                n = n + 1
                c.hots[n]:SetTexture(a.icon)
                c.hots[n]:Show()
            end
            if n > 0 then break end
        end
    end
    for k = n + 1, MAX_HOTS do c.hots[k]:Hide() end
end

-- Route 1: read each debuff's type and check it against the cures you know.
-- Returns r, g, b, type for the first debuff you can cure, or, when the
-- game hides debuff types (in combat), nil plus `true` for "hidden".
local function FindDispelByType(u)
    local hidden = false
    for i = 1, 40 do
        local a = C_UnitAuras.GetAuraDataByIndex(u, i, "HARMFUL")
        if not a then break end
        local t = a.dispelName
        if t ~= nil and not Readable(t) then
            hidden = true
        elseif Readable(t) and canDispel[t] and DEBUFF_COLOR[t] then
            local col = DEBUFF_COLOR[t]
            return col.r, col.g, col.b, t
        end
    end
    return nil, nil, nil, nil, hidden
end

-- Route 2: let the game pick debuffs you can dispel ("HARMFUL|RAID").
local NEUTRAL_DISPEL = { 0.85, 0.85, 0.85 }    -- type unknown (hidden in combat)
local function FindDispelByFilter(u)
    for _, filter in ipairs({ "HARMFUL|RAID_PLAYER_DISPELLABLE", "HARMFUL|RAID" }) do
        local ok, a = pcall(C_UnitAuras.GetAuraDataByIndex, u, 1, filter)
        if ok and a then
            local okc, r, g, b = pcall(DispelColor, u, a)
            if okc and r then return r, g, b end
            return NEUTRAL_DISPEL[1], NEUTRAL_DISPEL[2], NEUTRAL_DISPEL[3]
        end
    end
end

---------------------------------------------------------------------------
-- Tracked auras. In combat WoW Forever refuses addons the list of a unit's
-- buffs and debuffs (every index reader errors with "Auras cannot be
-- accessed when secret"). It still announces each aura as it comes and goes
-- (UNIT_AURA, by instance ID), so keep our own list of IDs per unit and ask
-- the game about each one directly.
---------------------------------------------------------------------------
local auraBook = {}       -- unit -> { [instanceID] = { harmful = bool|nil, dtype = "Magic"|nil } }
local DISPEL_FILTERS = { "HARMFUL|RAID_PLAYER_DISPELLABLE", "HARMFUL|RAID" }

local function SeedAuras(u)                -- the full list (out of combat)
    local list = {}
    for _, filter in ipairs({ "HARMFUL", "HELPFUL" }) do
        for i = 1, 40 do
            local a = C_UnitAuras.GetAuraDataByIndex(u, i, filter)
            if not a then break end
            local id = a.auraInstanceID
            if Readable(id) then
                local exp = a.expirationTime
                list[id] = { harmful = filter == "HARMFUL",
                    dtype = Readable(a.dispelName) and a.dispelName or nil,
                    expires = (Readable(exp) and type(exp) == "number" and exp > 0) and exp or nil }
            end
        end
    end
    auraBook[u] = list
end

local function SeedAuraIDs(u)              -- newer ID-only reader, if the game has it
    local f = C_UnitAuras.GetUnitAuraInstanceIDs
    if not f then return false end
    local list = {}
    for _, filter in ipairs({ "HARMFUL", "HELPFUL" }) do
        local ids = f(u, filter)
        if type(ids) ~= "table" then return false end
        for _, id in ipairs(ids) do
            if Readable(id) then
                local old = auraBook[u] and auraBook[u][id]
                list[id] = { harmful = filter == "HARMFUL", dtype = old and old.dtype }
            end
        end
    end
    auraBook[u] = list
    return true
end

local function IsHarmful(u, a, id)
    local h = a.isHarmful
    if Readable(h) then return h and true or false end
    local isOut = C_UnitAuras.IsAuraFilteredOutByInstanceID
    if isOut then
        local ok, out = pcall(isOut, u, id, "HARMFUL")
        if ok and Readable(out) then return not out end
    end
    return nil                              -- unknown: checked both ways later
end

local auraLog = {}         -- unit -> last few aura announcements, for /fhb debug
local function Show(v)
    if v == nil then return "nil" end
    if issecretvalue and issecretvalue(v) then return "<hidden>" end
    return tostring(v)
end
local function LogAura(u, text)
    local l = auraLog[u] or {}
    auraLog[u] = l
    l[#l + 1] = string.format("%.1f %s", GetTime(), text)
    if #l > 6 then table.remove(l, 1) end
end

local function NoteAuras(u, info)
    local full = type(info) == "table" and info.isFullUpdate
    if type(info) == "table" then
        local okA, added = pcall(function() return info.addedAuras and #info.addedAuras or 0 end)
        local okR, removed = pcall(function()
            return info.removedAuraInstanceIDs and #info.removedAuraInstanceIDs or 0 end)
        local first = ""
        pcall(function()
            local a = info.addedAuras and info.addedAuras[1]
            if a then
                first = string.format("  first: id=%s harmful=%s type=%s name=%s", Show(a.auraInstanceID),
                    Show(a.isHarmful), Show(a.dispelName), Show(a.name))
            end
        end)
        LogAura(u, string.format("full=%s added=%s removed=%s%s", Show(full),
            okA and Show(added) or "error", okR and Show(removed) or "error", first))
    end
    if not Readable(full) then full = false end
    if type(info) ~= "table" or full or not auraBook[u] then
        if not pcall(SeedAuras, u) and not pcall(SeedAuraIDs, u) then
            auraBook[u] = auraBook[u] or {}
        end
        return
    end
    local list = auraBook[u]
    local ok, err = pcall(function()
        for _, a in ipairs(info.addedAuras or {}) do
            local id = a.auraInstanceID
            if Readable(id) then
                local okh, h = pcall(IsHarmful, u, a, id)
                local okt, t = pcall(function() return Readable(a.dispelName) and a.dispelName or nil end)
                local oke, exp = pcall(function()
                    local e = a.expirationTime
                    return (Readable(e) and type(e) == "number" and e > 0) and e or nil
                end)
                list[id] = { harmful = okh and h or nil, dtype = okt and t or nil, expires = oke and exp or nil }
                if okh and h == false then list[id].harmful = false end
            end
        end
    end)
    -- In combat the whole announcement is hidden: we only learn that
    -- something changed. A debuff seen before combat may just have been
    -- dispelled, so forget tracked debuffs rather than let one glow on.
    local hidden = not ok
    if not ok then LogAura(u, "added: " .. tostring(err)) end
    ok, err = pcall(function()
        for _, id in ipairs(info.removedAuraInstanceIDs or {}) do
            if Readable(id) then list[id] = nil end
        end
    end)
    if not ok then LogAura(u, "removed: " .. tostring(err)) hidden = true end
    if hidden then
        for id, e in pairs(list) do
            if e.harmful ~= false then list[id] = nil end
        end
    end
end

local function SortedIDs(list)
    local ids = {}
    for id in pairs(list) do ids[#ids + 1] = id end
    table.sort(ids)
    return ids
end

-- The game's "removed" notice doesn't always get through in combat (a dispel
-- would then glow until combat ends), so before trusting the list, ask about
-- each aura by ID and drop any the game says is gone or that has run out.
local function PruneAuras(u)
    local list = auraBook[u]
    if not list then return end
    local now = GetTime()
    local byID = C_UnitAuras.GetAuraDataByAuraInstanceID
    for id, e in pairs(list) do
        local gone = e.expires and now > e.expires + 0.5
        if not gone and byID then
            local ok, a = pcall(byID, u, id)
            if ok and a == nil then gone = true end
        end
        if gone then list[id] = nil end
    end
end

-- Route 3: go through the tracked debuffs and ask about each one.
local function FindDispelByID(u)
    pcall(PruneAuras, u)
    local list = auraBook[u]
    if not list then return end
    local ids = SortedIDs(list)
    for _, id in ipairs(ids) do                 -- types we already know
        local e = list[id]
        if e.harmful ~= false and e.dtype and canDispel[e.dtype] and DEBUFF_COLOR[e.dtype] then
            local col = DEBUFF_COLOR[e.dtype]
            return col.r, col.g, col.b, e.dtype
        end
    end
    local isOut = C_UnitAuras.IsAuraFilteredOutByInstanceID
    if not isOut then return end
    for _, id in ipairs(ids) do                 -- the rest: ask the game's filter
        local e = list[id]
        if e.harmful ~= false and not e.dtype then
            for _, filter in ipairs(DISPEL_FILTERS) do
                local ok, out = pcall(isOut, u, id, filter)
                if ok and Readable(out) then
                    if not out then
                        local okc, r, g, b = pcall(DispelColor, u, { auraInstanceID = id })
                        if okc and r then return r, g, b end
                        return NEUTRAL_DISPEL[1], NEUTRAL_DISPEL[2], NEUTRAL_DISPEL[3]
                    end
                    break
                end
            end
        end
    end
end

-- HoT icons from the tracked buffs, for when the list itself is refused.
local function HotIconsByID(btn)
    local u, c = btn.unit, btn.c
    local list = auraBook[u]
    local isOut = C_UnitAuras.IsAuraFilteredOutByInstanceID
    local n = 0
    if list and isOut then
        for _, id in ipairs(SortedIDs(list)) do
            if n >= MAX_HOTS then break end
            if list[id].harmful ~= true then
                local mine
                for _, filter in ipairs({ "HELPFUL|PLAYER|RAID_IN_COMBAT", "HELPFUL|PLAYER" }) do
                    local ok, out = pcall(isOut, u, id, filter)
                    if ok and Readable(out) then mine = not out; break end
                end
                if mine then
                    local oka, a = pcall(C_UnitAuras.GetAuraDataByAuraInstanceID, u, id)
                    if oka and a and pcall(c.hots[n + 1].SetTexture, c.hots[n + 1], a.icon) then
                        n = n + 1
                        c.hots[n]:Show()
                    end
                end
            end
        end
    end
    for k = n + 1, MAX_HOTS do c.hots[k]:Hide() end
end

local lastDispel = {}                  -- unit -> what UpdateDispel decided (for /fhb debug)
local function UpdateDispel(btn)
    local u = btn.unit
    local ok, r, g, b, kind, hidden = pcall(FindDispelByType, u)
    -- only ask the game's own filter when debuff details are hidden (combat):
    -- otherwise the exact type check above is authoritative
    if not (ok and r) and (not ok or hidden or InCombatLockdown()) then
        local ok2, r2, g2, b2 = pcall(FindDispelByFilter, u)
        if ok2 and r2 then
            r, g, b, kind = r2, g2, b2, nil
        else                                    -- list refused: use the tracked IDs
            local ok3, r3, g3, b3, k3 = pcall(FindDispelByID, u)
            if ok3 and r3 then r, g, b, kind = r3, g3, b3, k3 else r = nil end
        end
    end
    lastDispel[btn.unit] = r and (Readable(r) and string.format("%s (%.2f %.2f %.2f)", kind or "type hidden", r, g, b)
        or "found one, colour from game")
        or (ok and (hidden and "nothing (types hidden, game filter found none)" or "nothing")
        or "error reading debuffs")
    btn.c.dispel:Set(r, g, b, kind)
end

local function UpdateAurasModern(btn)
    if btn.c.hotBox then
        for k = 1, MAX_HOTS do btn.c.hots[k]:Hide() end      -- the game draws them
    elseif not pcall(UpdateHotIcons, btn) and not pcall(HotIconsByID, btn) then
        for k = 1, MAX_HOTS do btn.c.hots[k]:Hide() end
    end
    if btn.c.dispelBox then
        btn.c.dispel:Set(nil)                               -- the game draws it
        lastDispel[btn.unit] = "drawn by the game's aura container"
    else
        UpdateDispel(btn)
    end
end

local function UpdateAurasLegacy(btn)
    local u, c = btn.unit, btn.c
    local n, i = 0, 1
    while n < MAX_HOTS do
        local name, icon, _, duration = AuraAt(u, i, "HELPFUL|PLAYER")
        if not name then break end
        if duration and duration > 0 then
            n = n + 1
            c.hots[n]:SetTexture(icon)
            c.hots[n]:Show()
        end
        i = i + 1
    end
    for k = n + 1, MAX_HOTS do c.hots[k]:Hide() end
    local found
    i = 1
    while true do
        local name, _, dtype = AuraAt(u, i, "HARMFUL|RAID")
        if not name then break end
        if dtype and DEBUFF_COLOR[dtype] then found = dtype; break end
        i = i + 1
    end
    if found then
        local col = DEBUFF_COLOR[found]
        c.dispel:Set(col.r, col.g, col.b, found)
    else
        c.dispel:Set(nil)
    end
end

-- HoTs the game's incoming-heal number leaves out. Each active Renew,
-- Rejuvenation or Regrowth (from anyone) adds what it has left to heal: the
-- per-tick amount the aura reports, or, when the game doesn't report it
-- (common for other players' HoTs), the spell rank's base healing.
-- name -> { ticks, seconds between ticks }
local HOT_NAMES = {
    ["Renew"] = { 5, 3 }, ["Rejuvenation"] = { 4, 3 }, ["Regrowth"] = { 7, 3 },
    ["First Aid"] = { 8, 1 },                             -- bandages
}
-- spell ID -> { total base healing, ticks, interval } (Classic ranks)
local HOT_RANKS = {}
for _, spell in ipairs({
    { 5, 3, { 139, 45 }, { 6074, 100 }, { 6075, 175 }, { 6076, 245 }, { 6077, 315 },       -- Renew
            { 6078, 400 }, { 10927, 510 }, { 10928, 650 }, { 10929, 810 }, { 25315, 970 } },
    { 4, 3, { 774, 32 }, { 1058, 56 }, { 1430, 116 }, { 2090, 180 }, { 2091, 244 },         -- Rejuvenation
            { 3627, 304 }, { 8910, 388 }, { 9839, 488 }, { 9840, 608 }, { 9841, 756 }, { 25299, 888 } },
    { 7, 3, { 8936, 98 }, { 8938, 175 }, { 8939, 259 }, { 8940, 343 }, { 8941, 427 },       -- Regrowth (HoT part)
            { 9750, 546 }, { 9856, 686 }, { 9857, 861 }, { 9858, 1064 } },
    { 8, 1, { 746, 66 }, { 1159, 114 }, { 3267, 161 }, { 3268, 301 }, { 7926, 400 },        -- bandages
            { 7927, 640 }, { 10838, 800 }, { 10839, 1104 }, { 18608, 1360 }, { 18610, 2000 } },
}) do
    for k = 3, #spell do
        HOT_RANKS[spell[k][1]] = { total = spell[k][2], ticks = spell[1], every = spell[2] }
    end
end

local function HotFromAura(a, now)
    local id, name = a.spellId, a.name
    local rank = Readable(id) and HOT_RANKS[id] or nil
    local byName = Readable(name) and HOT_NAMES[name] or nil
    local ticks = rank and rank.ticks or (byName and byName[1]) or nil
    local every = rank and rank.every or (byName and byName[2]) or 3
    if not ticks then return nil end

    local okp, pv = pcall(function() return a.points and a.points[1] end)
    local perTick
    if okp and Readable(pv) and type(pv) == "number" and pv > 0 then
        perTick = pv
    elseif rank then
        perTick = rank.total / rank.ticks
    else
        return nil
    end

    local left = ticks
    local exp = a.expirationTime
    if Readable(exp) and type(exp) == "number" and exp > 0 then
        left = math.max(0, math.min(ticks, math.ceil((exp - now) / every - 0.01)))
    end
    return left * perTick
end

local function HotAmount(u)
    if not (C_UnitAuras and C_UnitAuras.GetAuraDataByIndex) then return 0 end
    local sum, now = 0, GetTime()
    for i = 1, 40 do
        local a = C_UnitAuras.GetAuraDataByIndex(u, i, "HELPFUL")
        if not a then break end
        local ok, amount = pcall(HotFromAura, a, now)   -- one unreadable aura doesn't stop the rest
        if ok and amount then sum = sum + amount end
    end
    return sum
end

local function UpdateHots(btn)
    local ok, amount = pcall(HotAmount, btn.unit)
    -- if the game hides aura details, show no HoT segment rather than erroring
    btn.hotAmount = ok and amount or 0
    btn.c.hot:SetValue(btn.hotAmount)
    btn.c.hot:SetShown(btn.hotAmount > 0)
    PlaceAbsorb(btn)
end

---------------------------------------------------------------------------
-- Buff reminders. Out of combat, each frame flashes the icon of any of your
-- buffs the player is missing or that runs out within 5 minutes. In combat
-- the game hides buffs from addons, so the icons go away then.
-- Each entry: the spells that count (single and group versions), who needs
-- it ("all", "mana" users, or "tank" role).
---------------------------------------------------------------------------
local RefreshMyBuffs, UpdateBuffNeeds   -- Buffwatch, below
do
    local BUFF_SOON = 300
    local CLASS_BUFFS = {
        PRIEST = {
            { "Power Word: Fortitude", "Prayer of Fortitude", who = "all" },
            { "Divine Spirit", "Prayer of Spirit", who = "mana" },
            { "Shadow Protection", "Prayer of Shadow Protection", who = "all" },
        },
        MAGE = { { "Arcane Intellect", "Arcane Brilliance", who = "mana" } },
        DRUID = {
            { "Mark of the Wild", "Gift of the Wild", who = "all" },
            { "Thorns", who = "tank" },
        },
    }
    local myBuffs = {}            -- the entries you know, each with its icon

    RefreshMyBuffs = function()
        wipe(myBuffs)
        local _, class = UnitClass("player")
        for _, entry in ipairs(CLASS_BUFFS[class] or {}) do
            local name, icon = SpellInfo(entry[1])
            if not name and entry[2] then name, icon = SpellInfo(entry[2]) end
            if name then
                local names = {}
                for _, n in ipairs(entry) do names[n] = true end
                myBuffs[#myBuffs + 1] = { names = names, icon = icon or 134400, who = entry.who }
            end
        end
    end

    local function NeedsBuff(u, entry)
        if entry.who == "mana" then
            local ok, pt = pcall(UnitPowerType, u)
            if not (ok and Readable(pt) and pt == 0) then return false end
        elseif entry.who == "tank" then
            if UnitRole(u) ~= "TANK" then return false end
        end
        return true
    end

    UpdateBuffNeeds = function(btn)
        local c, u = btn.c, btn.unit
        local shown = 0
        if DB.buffwatch and #myBuffs > 0 and u and UnitExists(u) and not InCombatLockdown()
            and UnitIsConnected(u) and not UnitIsDeadOrGhost(u) then
            local ok = pcall(function()
                -- what this player has, and how long it has left
                local left = {}
                local now = GetTime()
                for i = 1, 40 do
                    local a = C_UnitAuras.GetAuraDataByIndex(u, i, "HELPFUL")
                    if not a then break end
                    local name, exp = a.name, a.expirationTime
                    if Readable(name) then
                        local rem = (Readable(exp) and exp > 0) and (exp - now) or math.huge
                        if not left[name] or rem > left[name] then left[name] = rem end
                    end
                end
                for _, entry in ipairs(myBuffs) do
                    if shown >= 3 then break end
                    if NeedsBuff(u, entry) then
                        local best = -1
                        for n in pairs(entry.names) do
                            if left[n] and left[n] > best then best = left[n] end
                        end
                        if best < BUFF_SOON then
                            shown = shown + 1
                            c.needIcons[shown]:SetTexture(entry.icon)
                            c.needIcons[shown]:Show()
                        end
                    end
                end
            end)
            if not ok then shown = 0 end
        end
        for i = shown + 1, 3 do c.needIcons[i]:Hide() end
        if shown > 0 then
            c.need:Show()
            if not c.needFlash:IsPlaying() then c.needFlash:Play() end
        else
            c.needFlash:Stop()
            c.need:Hide()
        end
    end
end

local function UpdateAuras(btn)
    local u = btn.unit
    if not u or not UnitExists(u) then return end
    if not InCombatLockdown() and C_UnitAuras and C_UnitAuras.GetAuraDataByIndex then
        pcall(SeedAuras, u)                     -- keep the tracked list exact while we can
        LearnIgnoredDebuffs(u)
    end
    UpdateHots(btn)
    local fn = (C_UnitAuras and C_UnitAuras.GetAuraDataByIndex) and UpdateAurasModern or UpdateAurasLegacy
    -- if the game hides aura details right now, show nothing rather than erroring
    if not pcall(fn, btn) then
        for k = 1, MAX_HOTS do btn.c.hots[k]:Hide() end
        btn.c.dispel:Set(nil)
    end
    UpdateBuffNeeds(btn)
end

-- Threat: 0 none, 1 high threat, 2-3 has aggro. Used directly as the outline's
-- alpha (anything above 1 is fully visible), so it works when it's secret.
local function UpdateThreat(btn)
    local u = btn.unit
    if not u or not UnitExists(u) or not UnitThreatSituation then return end
    local ok, s = pcall(UnitThreatSituation, u)
    if not ok then return end
    if s == nil then
        btn.c.aggro:SetAlpha(0)
    elseif Readable(s) then
        -- 3 tanking, 2 has aggro but not tanking, 1 about to pull aggro
        btn.c.aggro:SetAlpha(s >= 2 and 1 or s == 1 and 0.35 or 0)
    else
        pcall(btn.c.aggro.SetAlpha, btn.c.aggro, s)          -- hidden: any threat shows fully
    end
end

local function UpdateRange(btn)
    local u = btn.unit
    if not u or not UnitExists(u) then return end
    local dim = btn.c.dim
    if not UnitIsConnected(u) then
        dim:SetAlpha(OOR_DIM)
    elseif u == "player" then
        dim:SetAlpha(0)
    else
        local inRange = UnitInRange(u)
        dim:SetAlpha(FromBool(inRange, 0, OOR_DIM))
    end
end

-- "Is this my target" can be a hidden yes/no, so it goes straight to alpha.
local function UpdateSelected(btn)
    local u = btn.unit
    if not u or not UnitExists(u) or not UnitExists("target") then
        btn.c.selected:SetAlpha(0)
        return
    end
    pcall(function() btn.c.selected:SetAlpha(FromBool(UnitIsUnit(u, "target"), 1, 0)) end)
end

local function UpdateShield(btn)
    local u = btn.unit
    if not u or not UnitExists(u) or not UnitGetTotalAbsorbs then return end
    pcall(function()
        local max, absorb = UnitHealthMax(u), UnitGetTotalAbsorbs(u)
        for _, bar in ipairs({ btn.c.shield, btn.c.absorbTint, btn.c.absorbStripes }) do
            bar:SetMinMaxValues(0, max)
            bar:SetValue(absorb)
        end
    end)
end

local function UpdateAll(btn)
    SetAuraBoxUnit(btn, btn.unit)
    UpdateIdentity(btn)
    UpdateHealth(btn)
    UpdatePower(btn)
    UpdateShield(btn)
    UpdateAuras(btn)
    UpdateThreat(btn)
    UpdateRange(btn)
    UpdateSelected(btn)
end

local function Remap()
    wipe(byUnit)
    for _, b in ipairs(buttons) do
        if b.unit and b:IsShown() then
            byUnit[b.unit] = byUnit[b.unit] or {}
            table.insert(byUnit[b.unit], b)
        end
    end
end

---------------------------------------------------------------------------
-- Click-casting
---------------------------------------------------------------------------
-- WoW only lets "target" and "menu" through on clicks that Blizzard's Click
-- Casting has an interaction for (by default plain left / plain right). Other
-- clicks target through a secure macro filled in at click time, and open the
-- menu directly (menus aren't protected).
local menuClicks = {}                -- "alt-2" = true etc., opened by OnMenuClick

-- Click to rez: a plain left click on a dead player casts your resurrection
-- spell; on anyone alive it does whatever plain left click is bound to. The
-- game decides at cast time with a [dead] macro condition, so it works in
-- combat too.
local REZ_SPELLS = { PRIEST = "Resurrection", PALADIN = "Redemption", SHAMAN = "Ancestral Spirit", DRUID = "Rebirth" }
local function RezSpell()
    local _, class = UnitClass("player")
    local spell = REZ_SPELLS[class]
    return spell and SpellInfo(spell) and spell or nil
end

local function ApplyBindings(btn)
    local binds = Binds()
    wipe(menuClicks)
    local wheelKeys = {}
    for _, mod in ipairs(MODS) do
        for _, click in ipairs(CLICKS) do
            local val = binds[mod .. click]
            local typ, spell
            if val and val ~= "" then
                local low = val:lower()
                if low == "target" then
                    typ = "target"
                elseif low == "menu" then
                    typ = "togglemenu"
                elseif low == "focus" then
                    typ = "macro"                   -- /focus on the frame under the pointer
                else
                    typ, spell = "spell", val
                end
            elseif mod == "" and click == 1 then
                typ = "target"
            elseif mod == "" and click == 2 then
                typ = "togglemenu"
            end
            if typ == "target" and not (mod == "" and click == 1) then
                typ = "macro"                       -- "*macrotext*" set on click
            elseif typ == "togglemenu" and not (mod == "" and click == 2) then
                typ = nil
                menuClicks[mod .. click] = true
            end
            local sfx = ClickSuffix(click)
            -- a spell goes out as "/cast [@unit,help,nodead] Spell", written
            -- at click time: cast straight at a unit that's too far away to
            -- see, the game would heal you instead
            btn:SetAttribute(mod .. "fhbspell" .. sfx, spell)
            if typ == "spell" then typ, spell = "macro", nil end
            btn:SetAttribute(mod .. "type" .. sfx, typ)
            btn:SetAttribute(mod .. "spell" .. sfx, spell)
            -- Focus: the secure click handler writes "/focus <unit>" here at click time
            local isFocus = val and val:lower() == "focus" or nil
            btn:SetAttribute(mod .. "fhbfocus" .. sfx, isFocus)
            if not (mod == "" and click == 1) then
                btn:SetAttribute(mod .. "macrotext" .. sfx, nil)
            end
            -- only bind the wheel where something is set, so it still zooms
            -- the camera everywhere else
            if WHEEL[click] and (typ or menuClicks[mod .. click]) then
                wheelKeys[#wheelKeys + 1] = { mod:upper() .. WHEEL[click].key, WHEEL[click].button }
            end
        end
    end
    for i = 1, 8 do
        local w = wheelKeys[i]
        btn:SetAttribute("fhbwheelkey" .. i, w and w[1] or nil)
        btn:SetAttribute("fhbwheelbtn" .. i, w and w[2] or nil)
    end
    -- plain left click: a macro filled in at click time (see InitButton)
    local rez = RezSpell()
    local leftType, leftSpell = btn:GetAttribute("type1"), btn:GetAttribute("fhbspell1")
    if rez and (leftSpell or leftType == "target" or leftType == nil) then
        btn:SetAttribute("fhbrez", rez)
        btn:SetAttribute("fhbleft", leftSpell or "")
        btn:SetAttribute("type1", "macro")
        btn:SetAttribute("spell1", nil)
    else
        btn:SetAttribute("fhbrez", nil)
    end
end

local function ApplyBindingsAll()
    return OutOfCombat(function()
        for _, b in ipairs(buttons) do ApplyBindings(b) end
    end)
end

---------------------------------------------------------------------------
-- The group header
---------------------------------------------------------------------------
local secureHandler = CreateFrame("Frame", nil, UIParent, "SecureHandlerBaseTemplate")

-- Tell the click handler which frame's player is your focus (so a Focus
-- click on them clears it). Out of combat; in combat the handler keeps
-- track of the focus changes made by its own clicks.
function SyncFocus()
    if InCombatLockdown() then return end
    local found
    if UnitExists("focus") then
        for _, b in ipairs(buttons) do
            if b.unit and UnitIsUnit(b.unit, "focus") then found = b.unit; break end
        end
    end
    secureHandler:SetAttribute("fhbfocused", found)
end

local CLICK_NUM = { LeftButton = 1, RightButton = 2, MiddleButton = 3, Button4 = 4, Button5 = 5,
    wheelup = 6, wheeldown = 7 }
local function OpenMenu(unit)
    if not unit or not UnitExists(unit) or not UnitPopup_OpenMenu then return end
    local which
    if unit == "player" then
        which = "SELF"
    elseif unit:match("^party%d") then
        which = "PARTY"
    elseif unit:match("^raid%d") then
        which = "RAID_PLAYER"
    else
        which = "PLAYER"
    end
    UnitPopup_OpenMenu(which, { unit = unit })
end

OnMenuClick = function(btn, button)
    if btn.fhbHandOff then return end            -- the click handed something over instead
    local n = CLICK_NUM[button]
    if not n then return end
    local mod = IsAltKeyDown() and "alt-" or IsControlKeyDown() and "ctrl-" or IsShiftKeyDown() and "shift-" or ""
    if menuClicks[mod .. n] then OpenMenu(btn.unit) end
end

-- Pets: their own block of narrower frames to the right of the raid grid
-- (a second header that lists everyone's pets), so the grid itself stays
-- tight in big raids.
local function PetsOn() return not DB or DB.pets ~= false end
local function PetWidth(w) return math.max(30, math.floor(w * 0.6 + 0.5)) end
local PET_GAP = 8                      -- space between the raid grid and the pets

local SetupUnitButton

-- show or hide the pets block (out of combat)
local function ApplyPets()
    return OutOfCombat(function()
        if petHeader then
            if PetsOn() then petHeader:Show() else petHeader:Hide() end
            LayoutColumns()
        end
    end)
end

-- Called by the header (through CallMethod) for each button it creates.
local function InitButton(self, name)
    local btn = _G[name]
    if not btn or btn.fhb then return end
    btn.isPet = (self == petHeader) or nil
    SetupUnitButton(btn)
end

SetupUnitButton = function(btn)
    btn.fhb = true
    buttons[#buttons + 1] = btn
    Build(btn)
    ApplyPowerShown(btn)
    btn:RegisterForClicks("AnyUp")
    -- secure pre-click snippet: point the target macro at this frame's unit
    SecureHandlerWrapScript(btn, "OnClick", secureHandler, [[
        -- a mouse wheel binding left behind (the pointer left without the
        -- frame noticing): let go of the wheel and don't cast
        if button == "wheelup" or button == "wheeldown" then
            if not self:IsUnderMouse(true) then
                self:ClearBindings()
                return false
            end
        end
        local u = self:GetAttribute("unit")
        if u then self:SetAttribute("*macrotext*", "/target " .. u) end
        -- a click bound to Focus
        if u then
            local mod = IsAltKeyDown() and "alt-" or IsControlKeyDown() and "ctrl-"
                or IsShiftKeyDown() and "shift-" or ""
            local sfx = (button == "LeftButton" and "1") or (button == "RightButton" and "2")
                or (button == "MiddleButton" and "3") or (button == "Button4" and "4")
                or (button == "Button5" and "5") or ("-" .. button)
            local sp = self:GetAttribute(mod .. "fhbspell" .. sfx)
            if sp then
                -- (a spell left waiting for a target, the glowing-hand cursor,
                -- would otherwise swallow every frame click: drop it first)
                self:SetAttribute(mod .. "macrotext" .. sfx,
                    "/stopspelltarget\n/cast [@" .. u .. ",help,nodead] " .. sp)
            end
            if self:GetAttribute(mod .. "fhbfocus" .. sfx) then
                -- clicking your current focus clears it
                if owner:GetAttribute("fhbfocused") == u then
                    self:SetAttribute(mod .. "macrotext" .. sfx, "/clearfocus")
                    owner:SetAttribute("fhbfocused", nil)
                else
                    self:SetAttribute(mod .. "macrotext" .. sfx, "/focus " .. u)
                    owner:SetAttribute("fhbfocused", u)
                end
            end
        end
        local rez = self:GetAttribute("fhbrez")
        if u and rez and button == "LeftButton" then
            local left = self:GetAttribute("fhbleft")
            local text = "/stopspelltarget\n/cast [@" .. u .. ",dead] " .. rez
            if left and left ~= "" then
                text = text .. "; [@" .. u .. ",help,nodead] " .. left
            else
                text = text .. "\n/stopmacro [@" .. u .. ",dead]\n/target " .. u
            end
            self:SetAttribute("macrotext1", text)
        end
    ]])
    -- mouse wheel: bound to this frame only while the pointer is over it
    SecureHandlerWrapScript(btn, "OnEnter", secureHandler, [[
        self:ClearBindings()
        for i = 1, 8 do
            local key = self:GetAttribute("fhbwheelkey" .. i)
            if key then self:SetBindingClick(true, key, self, self:GetAttribute("fhbwheelbtn" .. i)) end
        end
    ]])
    SecureHandlerWrapScript(btn, "OnLeave", secureHandler, [[ self:ClearBindings() ]])
    SecureHandlerWrapScript(btn, "OnHide", secureHandler, [[ self:ClearBindings() ]])
    btn:HookScript("OnClick", OnMenuClick)

    -- Something on the cursor (an item to trade or give, or a spell or item
    -- waiting for a target): this one click hands it to the player instead
    -- of casting the bound spell. Out of combat only: in combat the game
    -- doesn't let an addon change what a click does.
    btn:HookScript("PreClick", function(self, button)
        -- before the click casts: the game can report the cast starting
        -- before PostClick runs
        if NoteRezClick then NoteRezClick(self.unit) end
        local hasItem = CursorHasItem() or GetCursorInfo() == "item"
        local targeting = SpellIsTargeting and SpellIsTargeting()
        if InCombatLockdown() or not self.unit then return end
        if not (hasItem or targeting) then return end
        local key = SecureButton_GetModifierPrefix(self) .. "type" .. SecureButton_GetButtonSuffix(button)
        self.fhbHandOff = { key = key, value = self:GetAttribute(key) }
        self:SetAttribute(key, "target")      -- the game's target action drops the item or the spell
    end)
    btn:HookScript("PostClick", function(self)
        if NoteRezClick then NoteRezClick(self.unit) end
        local h = self.fhbHandOff
        if not h then return end
        self.fhbHandOff = nil
        if not InCombatLockdown() then self:SetAttribute(h.key, h.value) end
    end)
    -- Dragging an item and letting go over a frame also ends in a click, which
    -- the hand-off above turns into the game's own "give to player" action.
    -- (Dropping it from here as well put the item back in the bags first, so
    -- the click then cast the heal.)
    ApplyBindings(btn)
    btn:HookScript("OnAttributeChanged", function(b, key, value)
        if key == "unit" then
            b.lastHealth = nil
            b.dmgToken = (b.dmgToken or 0) + 1
            b.c.dmgFade:Stop()
            b.c.dmg:Hide()
            b.incActive = nil            -- next update re-places the HoT segment
            b.c.incPulse:Stop()
            b.c.powerCost:Hide()
            b.unit = value
            SetAuraBoxUnit(b, value)
            Remap()
            if value then UpdateAll(b) end
        end
    end)
    btn:HookScript("OnShow", function(b) Remap(); UpdateAll(b) end)
    btn:HookScript("OnHide", Remap)
    btn:HookScript("OnEnter", function(b)
        if b.unit and UnitExists(b.unit) then
            GameTooltip_SetDefaultAnchor(GameTooltip, b)
            GameTooltip:SetUnit(b.unit)
            GameTooltip:Show()
        end
    end)
    btn:HookScript("OnLeave", GameTooltip_Hide)
end

local function SavePosition()
    local point, _, rel, x, y = anchor:GetPoint()
    DB.pos = { point, rel, x, y }
end

local function PlaceAnchor()
    anchor:ClearAllPoints()
    local p = DB.pos
    if p then
        anchor:SetPoint(p[1], UIParent, p[2], p[3], p[4])
    else
        anchor:SetPoint("TOPLEFT", UIParent, "TOPLEFT", 260, -240)
    end
end

local function ConfigSnippet(w, h)
    return string.format([[
        self:SetWidth(%d)
        self:SetHeight(%d)
        self:GetParent():CallMethod("initButton", self:GetName())
    ]], w, h)
end

local function CreateHeader()
    anchor = CreateFrame("Frame", "ForeverHealBarsAnchor", UIParent)
    anchor:SetSize(W, H)
    anchor:SetMovable(true)
    anchor:SetClampedToScreen(true)
    PlaceAnchor()

    -- One header per raid group, each its own column, so a column is always
    -- one raid group (group 1 also shows you solo and your party).
    for g = 1, 8 do
        local h = CreateFrame("Frame", g == 1 and "ForeverHealBarsHeader" or ("ForeverHealBarsHeader" .. g),
            UIParent, "SecureGroupHeaderTemplate")
        h.initButton = InitButton
        h.group = g
        h:SetPoint("TOPLEFT", anchor, "TOPLEFT", (g - 1) * ((DB.w or W) + GAP), 0)
        h:SetAttribute("template", "SecureUnitButtonTemplate")
        h:SetAttribute("templateType", "Button")
        h:SetAttribute("initialConfigFunction", ConfigSnippet(DB.w or W, DB.h or H))
        h:SetAttribute("showRaid", true)
        h:SetAttribute("showPlayer", g == 1)
        h:SetAttribute("showSolo", g == 1)
        h:SetAttribute("showParty", g == 1)
        h:SetAttribute("groupFilter", tostring(g))
        -- in a party: you, then party 1-4, the same order as F1-F5
        h:SetAttribute("sortMethod", "INDEX")
        h:SetAttribute("sortDir", "ASC")
        h:SetAttribute("point", "TOP")
        h:SetAttribute("yOffset", -GAP)
        h:SetAttribute("unitsPerColumn", 5)
        h:SetAttribute("maxColumns", 1)
        -- make its 5 buttons now, out of combat, so people joining mid-fight
        -- get a fully set-up button
        h:SetAttribute("startingIndex", -4)
        h:Show()
        h:SetAttribute("startingIndex", 1)
        groupHeaders[g] = h
    end
    header = groupHeaders[1]

    -- In a raid the game lists your group by raid order, which can put you
    -- 4th. F1-F5 go you, then the others: so in a raid you get your own frame
    -- at the top of your group's column and that group's header leaves you out.
    playerButton = CreateFrame("Button", "ForeverHealBarsPlayer", UIParent, "SecureUnitButtonTemplate")
    playerButton:SetSize(DB.w or W, DB.h or H)
    SetupUnitButton(playerButton)
    playerButton:SetAttribute("unit", "player")
    playerButton:Hide()

    -- everyone's pets, in their own block to the right of the grid
    petHeader = CreateFrame("Frame", "ForeverHealBarsPetHeader", UIParent, "SecureGroupPetHeaderTemplate")
    petHeader.initButton = InitButton
    petHeader:SetPoint("TOPLEFT", anchor, "TOPLEFT", (DB.w or W) + PET_GAP, 0)
    petHeader:SetAttribute("template", "SecureUnitButtonTemplate")
    petHeader:SetAttribute("templateType", "Button")
    petHeader:SetAttribute("initialConfigFunction", ConfigSnippet(PetWidth(DB.w or W), DB.h or H))
    for k, v in pairs({ showPlayer = true, showSolo = true, showParty = true, showRaid = true,
        point = "TOP", yOffset = -GAP, unitsPerColumn = 5, maxColumns = 8,
        columnSpacing = GAP, columnAnchorPoint = "LEFT" }) do
        petHeader:SetAttribute(k, v)
    end
    petHeader:SetAttribute("startingIndex", -MAX_BUTTONS + 1)
    petHeader:Show()
    petHeader:SetAttribute("startingIndex", 1)
    if not PetsOn() then petHeader:Hide() end
end

---------------------------------------------------------------------------
-- Moving the frames
---------------------------------------------------------------------------
local lockBtn, gearBtn
local ToggleConfig                    -- defined with the settings window below
local function LockIcon(locked)
    return string.format("Interface\\AddOns\\%s\\media\\%s", ADDON, locked and "locked" or "unlocked")
end

local ACCENT = { 0.2, 1, 0.6 }

-- does this header show anyone right now?
function HeaderUsed(h)
    local child = h and h:GetAttribute("child1")
    return child and child:IsShown() and true or false
end

-- Columns side by side: each raid group that has anyone, left to right with
-- no gaps; the pets block after them. Out of combat only (it's redone when
-- combat ends).
function LayoutColumns()
    if InCombatLockdown() or not anchor then return end
    local w, hgt = Fit.Size()
    -- which raid group you're in (nil outside a raid)
    local mine
    local others = {}                  -- the rest of your group, in raid order
    if IsInRaid() then
        for i = 1, GetNumGroupMembers() do
            local _, _, sub = GetRaidRosterInfo(i)
            if UnitIsUnit("raid" .. i, "player") then mine = sub; break end
        end
        for i = 1, GetNumGroupMembers() do
            local name, _, sub = GetRaidRosterInfo(i)
            if mine and sub == mine and name and not UnitIsUnit("raid" .. i, "player") then
                others[#others + 1] = name
            end
        end
    end
    for g, h in ipairs(groupHeaders) do
        -- In a raid you're drawn by your own frame at the top: your group's
        -- header lists just the others, by name (in a raid the game ignores
        -- "leave me out"). Every other group lists its group number.
        if g == mine then
            local list = #others > 0 and table.concat(others, ",") or "-"
            if h:GetAttribute("groupFilter") ~= nil then h:SetAttribute("groupFilter", nil) end
            if h:GetAttribute("sortMethod") ~= "NAMELIST" then h:SetAttribute("sortMethod", "NAMELIST") end
            if h:GetAttribute("nameList") ~= list then h:SetAttribute("nameList", list) end
        else
            if h:GetAttribute("nameList") ~= nil then h:SetAttribute("nameList", nil) end
            if h:GetAttribute("sortMethod") ~= "INDEX" then h:SetAttribute("sortMethod", "INDEX") end
            if h:GetAttribute("groupFilter") ~= tostring(g) then h:SetAttribute("groupFilter", tostring(g)) end
        end
        local wantPlayer = not mine and g == 1
        if h:GetAttribute("showPlayer") ~= wantPlayer then h:SetAttribute("showPlayer", wantPlayer) end
    end
    if playerButton then
        if mine then playerButton:Show() else playerButton:Hide() end
    end
    -- Groups as columns (each group top to bottom, groups left to right), or
    -- as rows (each group left to right, groups top to bottom).
    local rows = DB.groupRows and true or false
    local function Set(f, k, v) if f:GetAttribute(k) ~= v then f:SetAttribute(k, v) end end
    -- The game's group header never clears a button's old anchor, so after a
    -- switch each button would hang off the one before it both below and to
    -- the right (diagonal). Clear them first; the header places them again.
    local function Reset(h)
        if h.fhbRows == rows then return end
        h.fhbRows = rows
        local i = 1
        local c = h:GetAttribute("child1")
        while c do
            c:ClearAllPoints()
            i = i + 1
            c = h:GetAttribute("child" .. i)
        end
        -- any attribute change makes the header place its buttons again
        h.fhbN = (h.fhbN or 0) + 1
        h:SetAttribute("fhbLayout", h.fhbN)
    end
    for _, h in ipairs(groupHeaders) do
        Set(h, "point", rows and "LEFT" or "TOP")
        Set(h, "xOffset", rows and GAP or 0)
        Set(h, "yOffset", rows and 0 or -GAP)
    end
    local x, y, used = 0, 0, 0
    for g, h in ipairs(groupHeaders) do
        h:ClearAllPoints()
        local dx, dy = 0, 0
        if g == mine and playerButton then
            playerButton:ClearAllPoints()
            playerButton:SetPoint("TOPLEFT", anchor, "TOPLEFT", x, y)
            if rows then dx = w + GAP else dy = -(hgt + GAP) end
        end
        h:SetPoint("TOPLEFT", anchor, "TOPLEFT", x + dx, y + dy)
        if HeaderUsed(h) or g == mine then
            used = used + 1
            if rows then y = y - (hgt + GAP) else x = x + w + GAP end
        end
    end
    if petHeader then
        -- pets: a block to the right of the columns, or rows of 5 under the rows
        Set(petHeader, "point", rows and "LEFT" or "TOP")
        Set(petHeader, "xOffset", rows and GAP or 0)
        Set(petHeader, "yOffset", rows and 0 or -GAP)
        Set(petHeader, "columnAnchorPoint", rows and "TOP" or "LEFT")
    end
    -- (after the direction is set, so the header places them the new way)
    for _, h in ipairs(groupHeaders) do Reset(h) end
    if petHeader then
        Reset(petHeader)
        petHeader:ClearAllPoints()
        if rows then
            petHeader:SetPoint("TOPLEFT", anchor, "TOPLEFT", 0, math.min(-hgt, y + GAP) - PET_GAP)
        else
            petHeader:SetPoint("TOPLEFT", anchor, "TOPLEFT", math.max(w, x - GAP) + PET_GAP, 0)
        end
    end
    -- more than 5 groups: shrink the frames so the grid stays its 5-group size
    local want = (DB.shrinkBig ~= false and used > 5) and 5 / used or 1
    if math.abs(want - Fit.f) > 0.001 then
        Fit.f = want
        C_Timer.After(0, function()
            if not InCombatLockdown() and Fit.Apply then Fit.Apply(DB.w or W, DB.h or H) end
        end)
    end
end

-- Size of the whole grid on screen, never smaller than one frame.
local function GridSize()
    local sc = header:GetScale()
    local left, top = anchor:GetLeft() or 0, anchor:GetTop() or 0
    local right, bottom = left + W, top - H
    local function Add(f)
        right = math.max(right, f:GetRight() or right)
        bottom = math.min(bottom, f:GetBottom() or bottom)
    end
    for _, h in ipairs(groupHeaders) do
        if HeaderUsed(h) then Add(h) end
    end
    if playerButton and playerButton:IsShown() then Add(playerButton) end
    if petHeader and petHeader:IsShown() and HeaderUsed(petHeader) then Add(petHeader) end
    return (right - left) * sc, (top - bottom) * sc
end

local function UpdateMover()
    if not mover or not mover:IsShown() then return end
    local w, h = GridSize()
    mover:SetSize(w + 8, h + 8)
end

local function SetHint(text)
    if not mover then return end
    mover.hint:SetText(text)
    mover.pill:SetWidth(mover.hint:GetStringWidth() + 16)
end
local DEFAULT_HINT = "Drag to move  |cff666a75·|r  drag the corner to resize"

-- Frame (cell) size: width and height independently.
local MIN_W, MAX_W, MIN_H, MAX_H = 40, 200, 22, 120


local layoutTick = 0
local function FontFor(w, h)
    local f = math.min(w / W, h / H)
    return math.max(FONT_MIN, math.min(FONT_MAX, math.floor(FONT_BASE * f + 0.5)))
end

local function ApplyFonts(b)
    local file, _, flags = GameFontHighlightSmall:GetFont()
    -- pets are narrower: their text follows their own width
    local size = b.isPet and math.max(FONT_MIN, math.min(fontSize, FontFor(b:GetWidth(), b:GetHeight()))) or fontSize
    b.c.name:SetFont(file, size, flags)
    b.lastSize = math.max(7, size - 2)
    b.c.last:SetFont(file, b.lastSize, flags)
    b.c.status:SetFont(file, math.max(FONT_MIN - 1, size - 1), flags)
    b.c.status:ClearAllPoints()
    b.c.status:SetPoint("CENTER", 0, -math.floor(size * 0.8 + 0.5))
end

-- Corner icons (HoTs, debuffs, role, Buffwatch) grow with the frames too:
-- 11 px at the default size and never smaller, up to 22 px.
local ICON_BASE, ICON_MIN, ICON_MAX = 11, 11, 22
local iconSize = ICON_BASE
local function IconFor(w, h)
    local f = math.min(w / W, h / H)
    return math.max(ICON_MIN, math.min(ICON_MAX, math.floor(ICON_BASE * f + 0.5)))
end

local function ApplyIcons(b)
    local c = b.c
    local s = b.isPet and math.min(iconSize, IconFor(b:GetWidth(), b:GetHeight())) or iconSize
    c.role:SetSize(s, s)
    local ns = s + 1                                -- Buffwatch icons, a touch bigger
    c.need:ClearAllPoints()
    c.need:SetPoint("BOTTOMRIGHT", -(s + 4), 2 + POWER_H)
    c.need:SetSize((ns + 1) * 3, ns)
    for i, t in ipairs(c.needIcons) do
        t:SetSize(ns, ns)
        t:ClearAllPoints()
        t:SetPoint("BOTTOMRIGHT", -(i - 1) * (ns + 1), 0)
    end
    for i, t in ipairs(c.hots) do
        t:SetSize(s, s)
        t:ClearAllPoints()
        t:SetPoint("TOPRIGHT", -2 - (i - 1) * (s + 1), -2)
    end
    -- the game-drawn rows are scaled as a whole (offsets kept in screen pixels)
    local sc = s / ICON_BASE
    for _, spec in ipairs({ { c.hotBox, "TOPRIGHT", -2, -2 }, { c.debuffBox, "BOTTOMLEFT", 2, 2 + POWER_H } }) do
        local box = spec[1]
        if box then
            box:SetScale(sc)
            box:ClearAllPoints()
            box:SetPoint(spec[2], c, spec[2], spec[3] / sc, spec[4] / sc)
        end
    end
end

ApplyIconsRef = ApplyIcons

local function ApplySize(w, h)
    w = math.max(MIN_W, math.min(MAX_W, math.floor(w + 0.5)))
    h = math.max(MIN_H, math.min(MAX_H, math.floor(h + 0.5)))
    DB.w, DB.h = w, h
    local chosenW, chosenH = w, h
    w, h = Fit.Size()                     -- (smaller in a big raid)
    fontSize = FontFor(w, h)
    iconSize = IconFor(w, h)
    nameLift = math.floor(fontSize * 0.6 + 0.5)
    for _, b in ipairs(buttons) do
        local bw = b.isPet and PetWidth(w) or w
        b:SetSize(bw, h)
        b.c.name:SetWidth(bw - 6)
        b.c.inc:SetWidth(bw)
        b.c.hot:SetWidth(bw)
        b.c.absorbTint:SetWidth(bw)
        b.c.absorbStripes:SetWidth(bw)
        b.c.powerCost:SetWidth(bw)
        ApplyFonts(b)
        ApplyIcons(b)
        -- short frames: name only, centred; tall enough: name above missing health
        b.roomy = h >= math.max(34, fontSize * 2 + 14)
        b.c.status:SetShown(b.roomy)
        b.c.last:SetWidth(bw - 6)
        LayoutName(b)
    end
    anchor:SetSize(w, h)
    -- any attribute change makes a header lay its buttons out again
    layoutTick = layoutTick + 1
    for _, gh in ipairs(groupHeaders) do
        gh:SetAttribute("initialConfigFunction", ConfigSnippet(w, h))
        gh:SetAttribute("fhbLayout", layoutTick)
    end
    C_Timer.After(0, LayoutColumns)
    if petHeader then
        petHeader:SetAttribute("initialConfigFunction", ConfigSnippet(PetWidth(w), h))
        petHeader:SetAttribute("fhbLayout", layoutTick)
    end
    C_Timer.After(0, UpdateMover)
    return chosenW, chosenH
end
Fit.Apply = ApplySize

-- How many columns and rows of frames are showing right now.
local function GridShape()
    local cols, rows = 0, 1
    for _, h in ipairs(groupHeaders) do
        if HeaderUsed(h) then
            cols = cols + 1
            local n = 0
            for i = 1, 5 do
                local c = h:GetAttribute("child" .. i)
                if c and c:IsShown() then n = n + 1 end
            end
            rows = math.max(rows, n)
        end
    end
    -- (with groups in rows, a group runs across instead of down)
    if DB.groupRows then return rows, math.max(cols, 1) end
    return math.max(cols, 1), rows
end

local function CreateMover()
    -- same layer as the frames, just above them, so bags and windows still
    -- open on top of it
    mover = CreateFrame("Frame", nil, UIParent)
    mover:SetFrameStrata(header:GetFrameStrata())
    mover:SetFrameLevel(header:GetFrameLevel() + 40)
    mover:SetPoint("TOPLEFT", anchor, "TOPLEFT", -4, 4)
    mover:EnableMouse(true)
    mover:RegisterForDrag("LeftButton")

    -- dim fill and a 1px accent outline hugging the grid
    local fill = mover:CreateTexture(nil, "BACKGROUND")
    fill:SetAllPoints()
    fill:SetColorTexture(0.04, 0.05, 0.08, 0.55)
    local edge = Border(mover, 0, 1, "BORDER")
    edge:Set(ACCENT[1], ACCENT[2], ACCENT[3])
    edge:SetAlpha(0.9)

    -- hint pill to the right of the padlock
    local pill = CreateFrame("Frame", nil, mover)
    pill:SetHeight(16)
    pill:SetPoint("BOTTOMLEFT", mover, "TOPLEFT", 40, 3)
    local pbg = pill:CreateTexture(nil, "BACKGROUND")
    pbg:SetAllPoints()
    pbg:SetColorTexture(0.04, 0.05, 0.08, 0.85)
    local pedge = Border(pill, 0, 1, "BORDER")
    pedge:Set(ACCENT[1], ACCENT[2], ACCENT[3])
    pedge:SetAlpha(0.5)
    local hint = pill:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    hint:SetPoint("CENTER")
    mover.pill, mover.hint = pill, hint

    mover:SetScript("OnDragStart", function()
        if not InCombatLockdown() then anchor:StartMoving() end
    end)
    mover:SetScript("OnDragStop", function()
        anchor:StopMovingOrSizing()
        SavePosition()
    end)

    -- resize grip in the bottom-right corner: drag to scale the whole grid
    local grip = CreateFrame("Button", nil, mover)
    grip:SetSize(16, 16)
    grip:SetPoint("BOTTOMRIGHT", -1, 1)
    grip:SetNormalTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Up")
    grip:SetHighlightTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Highlight")
    grip:SetPushedTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Down")
    grip:SetScript("OnMouseDown", function(self)
        if InCombatLockdown() then return end
        local ui = UIParent:GetEffectiveScale()
        local x, y = GetCursorPosition()
        self.startX, self.startY = x / ui, y / ui
        self.startW, self.startH = DB.w or W, DB.h or H
        self.cols, self.rows = GridShape()
        self:SetScript("OnUpdate", function(g)
            if InCombatLockdown() then g:SetScript("OnUpdate", nil) return end
            local cx, cy = GetCursorPosition()
            local sc = header:GetScale()
            -- spread the cursor movement across the columns / rows
            local w = g.startW + (cx / ui - g.startX) / sc / g.cols / Fit.f
            local h = g.startH + (g.startY - cy / ui) / sc / g.rows / Fit.f
            if math.floor(w + 0.5) ~= DB.w or math.floor(h + 0.5) ~= DB.h then
                w, h = ApplySize(w, h)
            end
            SetHint(string.format("Size  |cff33ff99%d × %d|r", DB.w, DB.h))
        end)
    end)
    grip:SetScript("OnMouseUp", function(self)
        self:SetScript("OnUpdate", nil)
        SetHint(DEFAULT_HINT)
    end)
    grip:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:SetText("Drag to resize", 1, 1, 1)
        GameTooltip:AddLine(string.format("Each frame is %d × %d. Drag right for wider, down for taller.",
            DB.w or W, DB.h or H), nil, nil, nil, true)
        GameTooltip:Show()
    end)
    grip:SetScript("OnLeave", GameTooltip_Hide)

    SetHint(DEFAULT_HINT)
end

local function SetLocked(locked)
    if InCombatLockdown() then
        pending[#pending + 1] = function() SetLocked(locked) end
        local text = locked and "Can't lock the frames in combat. They'll lock when combat ends."
            or "Can't unlock or move the frames in combat. They'll unlock when combat ends."
        if UIErrorsFrame then UIErrorsFrame:AddMessage(text, 1, 0.2, 0.2) end
        Msg(text)
        return
    end
    DB.locked = locked
    if not mover then CreateMover() end
    mover:SetShown(not locked)
    UpdateMover()
    if lockBtn then
        lockBtn.icon:SetTexture(LockIcon(locked))
        lockBtn.icon:SetVertexColor(locked and 0.75 or ACCENT[1], locked and 0.75 or ACCENT[2], locked and 0.75 or ACCENT[3])
    end
end

-- Small padlock just above the top-left corner of the frames.
local function CreateLockButton()
    lockBtn = CreateFrame("Button", nil, UIParent)
    lockBtn:SetSize(14, 14)
    lockBtn:SetPoint("BOTTOMLEFT", anchor, "TOPLEFT", 0, 3)
    lockBtn:SetFrameStrata(header:GetFrameStrata())
    lockBtn:SetFrameLevel(header:GetFrameLevel() + 50)
    lockBtn.icon = lockBtn:CreateTexture(nil, "ARTWORK")
    lockBtn.icon:SetAllPoints()
    lockBtn:SetScript("OnClick", function() SetLocked(not DB.locked) end)
    lockBtn:SetScript("OnEnter", function(self)
        self:SetAlpha(1)
        GameTooltip:SetOwner(self, "ANCHOR_TOPLEFT")
        GameTooltip:SetText(DB.locked and "Frames locked" or "Frames unlocked", 1, 1, 1)
        GameTooltip:AddLine(DB.locked and "Click to unlock and drag them." or "Click to lock them in place.", nil, nil, nil, true)
        if InCombatLockdown() then
            GameTooltip:AddLine("You can't unlock, move or resize the frames in combat.", 1, 0.3, 0.3, true)
        else
            GameTooltip:AddLine("Can't be unlocked, moved or resized in combat.", 0.6, 0.6, 0.6, true)
        end
        GameTooltip:Show()
    end)
    lockBtn:SetScript("OnLeave", function(self)
        self:SetAlpha(0.6)
        GameTooltip:Hide()
    end)
    lockBtn:SetAlpha(0.6)
    lockBtn.icon:SetTexture(LockIcon(DB.locked))
    lockBtn.icon:SetVertexColor(0.75, 0.75, 0.75)

    -- settings gear, just right of the padlock
    gearBtn = CreateFrame("Button", nil, UIParent)
    gearBtn:SetSize(14, 14)
    gearBtn:SetPoint("LEFT", lockBtn, "RIGHT", 4, 0)
    gearBtn:SetFrameStrata(lockBtn:GetFrameStrata())
    gearBtn:SetFrameLevel(lockBtn:GetFrameLevel())
    local gi = gearBtn:CreateTexture(nil, "ARTWORK")
    gi:SetAllPoints()
    gi:SetTexture(string.format("Interface\\AddOns\\%s\\media\\settings", ADDON))
    gi:SetVertexColor(0.75, 0.75, 0.75)
    gearBtn:SetAlpha(0.6)
    gearBtn:SetScript("OnClick", function() ToggleConfig() end)
    gearBtn:SetScript("OnEnter", function(self)
        self:SetAlpha(1)
        GameTooltip:SetOwner(self, "ANCHOR_TOPLEFT")
        GameTooltip:SetText("Settings", 1, 1, 1)
        GameTooltip:AddLine("Click-casting and options (/fhb).", nil, nil, nil, true)
        GameTooltip:Show()
    end)
    gearBtn:SetScript("OnLeave", function(self)
        self:SetAlpha(0.6)
        GameTooltip:Hide()
    end)

    -- "RAID" next to the gear while you're in a raid
    local raidTag = CreateFrame("Frame", nil, UIParent)
    raidTag:SetSize(1, 14)
    raidTag:SetPoint("LEFT", gearBtn, "RIGHT", 6, 0)
    raidTag:SetFrameStrata(gearBtn:GetFrameStrata())
    raidTag:SetFrameLevel(gearBtn:GetFrameLevel())
    local rt = raidTag:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    rt:SetPoint("LEFT")
    rt:SetText("RAID")
    rt:SetTextColor(1, 0.5, 0.15)
    local function ShowRaidTag() raidTag:SetShown(IsInRaid()) end
    raidTag:RegisterEvent("GROUP_ROSTER_UPDATE")
    raidTag:RegisterEvent("PLAYER_ENTERING_WORLD")
    raidTag:SetScript("OnEvent", ShowRaidTag)
    ShowRaidTag()
end

---------------------------------------------------------------------------
-- Hiding Blizzard's party and raid frames
---------------------------------------------------------------------------
-- Hiding or re-parenting them from addon code runs their hide and layout code
-- as this addon's work. That marks the game's shared screen-layout data, and
-- the action bar refresh (page, stance and form changes) later trips over it,
-- which can leave the action bars hidden until a /reload. So the addon only
-- stops them listening for events (no game code runs) and hands hiding to a
-- secure state driver, which hides them as the game's own code.
-- The raid tools tab on the left edge of the screen is left alone. Bringing
-- them back needs a /reload, since the game rebuilds them on load.
local blizzHidden = false

local function BlizzardFrames()
    local list = { CompactRaidFrameContainer, CompactPartyFrame, PartyFrame, PartyMemberBackground }
    for i = 1, 4 do list[#list + 1] = _G["PartyMemberFrame" .. i] end
    return list
end

local function HideBlizzard()
    if blizzHidden or not DB.hideBlizzard then return end
    OutOfCombat(function()
        if blizzHidden then return end
        blizzHidden = true
        for _, f in ipairs(BlizzardFrames()) do
            if f then
                pcall(f.UnregisterAllEvents, f)
                pcall(RegisterStateDriver, f, "visibility", "hide")
            end
        end
    end)
end

local function SetHideBlizzard(on)
    DB.hideBlizzard = on
    if on then
        HideBlizzard()
        Msg("Blizzard party and raid frames hidden.")
    elseif blizzHidden then
        Msg("Blizzard party and raid frames will come back after a /reload.")
    end
end

---------------------------------------------------------------------------
-- Click-casting setup window
---------------------------------------------------------------------------
local config

local function CreateConfig()
    local f = CreateFrame("Frame", "ForeverHealBarsConfig", UIParent, "BasicFrameTemplateWithInset")
    local colW, rowH, SLOT = 84, 46, 36
    f:SetSize(math.max(560, 90 + colW * #CLICKS + 20), 178 + rowH * #MODS)
    f:SetPoint("CENTER")
    f:SetFrameStrata("DIALOG")
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", f.StopMovingOrSizing)
    f:SetClampedToScreen(true)
    -- Escape closes it. (Not through the game's Escape list: opening the
    -- spellbook closes every window on that list, and this one has to stay
    -- open while you drag spells across.) Other keys pass through as usual.
    if not InCombatLockdown() then
        f:EnableKeyboard(true)
        f:SetPropagateKeyboardInput(true)
        f:SetScript("OnKeyDown", function(self, key)
            if key ~= "ESCAPE" then return end
            if not InCombatLockdown() then self:SetPropagateKeyboardInput(false) end
            self:Hide()
            if not InCombatLockdown() then
                C_Timer.After(0, function() if not InCombatLockdown() then self:SetPropagateKeyboardInput(true) end end)
            end
        end)
    end
    -- the template's close button goes through HideUIPanel, which the game
    -- blocks in combat; just hide the window instead
    local close = f.CloseButton or _G[f:GetName() .. "CloseButton"]
    if close then close:SetScript("OnClick", function() f:Hide() end) end

    local title = f.TitleText or f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    if not f.TitleText then title:SetPoint("TOP", 0, -5) end
    local GetMeta = (C_AddOns and C_AddOns.GetAddOnMetadata) or GetAddOnMetadata
    local version = GetMeta and GetMeta(ADDON, "Version")
    title:SetText("Forever Heal Bars settings" .. (version and ("  |cff808080v" .. version .. "|r") or ""))

    local help = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    help:SetPoint("TOPLEFT", 16, -32)
    help:SetPoint("TOPRIGHT", -16, -32)
    help:SetJustifyH("LEFT")
    help:SetText("Drag a spell from your spellbook onto a square. Right-click a square to clear it; "
        .. "right-click an empty one to set Target, Menu or Focus. Drag a square onto another to move it. "
        .. "After dropping from the spellbook, right-click "
        .. "anywhere or press Escape to let go of the spell.")

    local top, x0 = -64, 90
    for c, label in ipairs(CLICK_LABEL) do
        local h = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        h:SetPoint("TOP", f, "TOPLEFT", x0 + (c - 1) * colW + colW / 2, top)
        h:SetText(label)
    end

    local ACCENT_DROP = { 0.2, 1, 0.6 }
    f.boxes = {}

    -- Spell ranks. A binding is a spell name ("Healing Wave", always the
    -- highest rank you know) or a set rank ("Healing Wave(Rank 3)").
    local function SplitRank(v)
        local name, r = v:match("^(.-)%s*%(Rank (%d+)%)$")
        if name then return name, tonumber(r) end
        return v, nil
    end
    local function RankOf(spellID)
        local sub = spellID and C_Spell and C_Spell.GetSpellSubtext and C_Spell.GetSpellSubtext(spellID)
        if not sub and spellID and GetSpellSubtext then sub = GetSpellSubtext(spellID) end
        return sub and tonumber(sub:match("Rank (%d+)"))
    end
    -- the ranks of a spell you know, lowest first
    local function KnownRanks(name)
        local seen, list = {}, {}
        local function add(r) if r and not seen[r] then seen[r] = true; list[#list + 1] = r end end
        -- every rank listed in the spellbook
        if C_SpellBook and C_SpellBook.GetNumSpellBookSkillLines and Enum.SpellBookSpellBank then
            for t = 1, C_SpellBook.GetNumSpellBookSkillLines() do
                local line = C_SpellBook.GetSpellBookSkillLineInfo(t)
                if line then
                    for i = line.itemIndexOffset + 1, line.itemIndexOffset + line.numSpellBookItems do
                        local info = C_SpellBook.GetSpellBookItemInfo(i, Enum.SpellBookSpellBank.Player)
                        if info and info.name == name then
                            add(info.subName and tonumber(info.subName:match("Rank (%d+)")) or RankOf(info.spellID))
                        end
                    end
                end
            end
        end
        -- and any the game knows by "Name(Rank N)" (the book may show only the top one)
        -- (checked by the rank of the spell it finds, in case the name lookup
        -- ignores the rank part)
        if C_Spell and C_Spell.GetSpellInfo then
            for r = 1, 20 do
                local info = not seen[r] and C_Spell.GetSpellInfo(name .. "(Rank " .. r .. ")")
                if info and RankOf(info.spellID) == r then add(r) end
            end
        end
        table.sort(list)
        return list
    end
    for r, mod in ipairs(MODS) do
        local y = top - 20 - (r - 1) * rowH
        local l = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        l:SetPoint("LEFT", f, "TOPLEFT", 18, y - SLOT / 2)
        l:SetText(MOD_LABEL[mod])
        for c, click in ipairs(CLICKS) do
            local key = mod .. click
            -- a square slot the size of a spell icon
            local sq = CreateFrame("Button", nil, f)
            sq:SetSize(SLOT, SLOT)
            sq:SetPoint("TOPLEFT", x0 + (c - 1) * colW + (colW - SLOT) / 2, y)
            sq:RegisterForClicks("LeftButtonUp", "RightButtonUp")
            sq.key = key
            local bg = sq:CreateTexture(nil, "BACKGROUND")
            bg:SetAllPoints()
            bg:SetColorTexture(0.06, 0.07, 0.1, 0.95)
            sq.edge = Border(sq, 0, 1, "BORDER")
            sq.icon = sq:CreateTexture(nil, "ARTWORK")
            sq.icon:SetPoint("TOPLEFT", 2, -2)
            sq.icon:SetPoint("BOTTOMRIGHT", -2, 2)
            sq.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
            sq.label = sq:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            sq.label:SetPoint("CENTER")
            sq.rank = sq:CreateFontString(nil, "OVERLAY", "NumberFontNormal")   -- set rank, if any
            sq.rank:SetPoint("BOTTOMRIGHT", -2, 2)
            sq.drop = Border(sq, 2, 2)                      -- outline while dragging a spell
            sq.drop:Set(ACCENT_DROP[1], ACCENT_DROP[2], ACCENT_DROP[3])
            sq.drop:SetAlpha(0)
            sq.hl = sq:CreateTexture(nil, "OVERLAY")        -- the square you'd drop on
            sq.hl:SetAllPoints()
            sq.hl:SetTexture("Interface\\Buttons\\ButtonHilight-Square")
            sq.hl:SetBlendMode("ADD")
            sq.hl:Hide()

            function sq:Refresh()
                local v = Binds()[self.key]
                local low = v and v:lower()
                self.icon:Hide()
                self.label:SetText("")
                self.rank:SetText("")
                self.edge:Set(0.35, 0.36, 0.42)
                if not v then
                    -- defaults for plain left / right
                    if mod == "" and click == 1 then self.label:SetText("|cff707070Target|r")
                    elseif mod == "" and click == 2 then self.label:SetText("|cff707070Menu|r") end
                elseif low == "target" then
                    self.label:SetText("Target")
                elseif low == "menu" then
                    self.label:SetText("Menu")
                elseif low == "focus" then
                    self.label:SetText("Focus")
                else
                    local base, rank = SplitRank(v)
                    local name, tex = SpellInfo(base)
                    self.icon:SetTexture(tex or 134400)     -- question mark if unknown
                    self.icon:Show()
                    if not name then self.edge:Set(1, 0.25, 0.25) end
                    if rank then self.rank:SetText(rank) end
                end
            end

            local function Assign(self, v)
                Binds()[self.key] = v
                self:Refresh()
                if not ApplyBindingsAll() then Msg("bindings will update after combat.") end
                if GameTooltip:IsOwned(self) then self:GetScript("OnEnter")(self) end
            end

            -- a spell dragged from the spellbook and dropped (or clicked) here
            local function TakeCursorSpell(self)
                local kind, a1, a2, a3 = GetCursorInfo()
                if kind ~= "spell" then return false end
                local name, rank
                if a3 then name = SpellInfo(a3); rank = RankOf(a3) end    -- spell ID
                if not name and a1 and GetSpellBookItemName then
                    local sub
                    name, sub = GetSpellBookItemName(a1, a2)              -- book slot
                    rank = sub and tonumber(sub:match("Rank (%d+)"))
                end
                if not name and C_SpellBook and C_SpellBook.GetSpellBookItemName and a1 then
                    name = C_SpellBook.GetSpellBookItemName(a1, a2)
                end
                -- a lower rank dropped here stays that rank; the top rank
                -- follows you up as you learn new ones
                if name and rank then
                    local ranks = KnownRanks(name)
                    if ranks[#ranks] and rank < ranks[#ranks] then
                        name = name .. "(Rank " .. rank .. ")"
                    end
                end
                -- The cursor is left alone: clearing it from addon code makes the
                -- action and totem bars update as this addon's work and trip over
                -- hidden cooldowns. Right-click or Escape lets go of the spell.
                if name then Assign(self, name) end
                return true
            end

            sq:SetScript("OnReceiveDrag", TakeCursorSpell)
            -- drag a filled square onto another to move it there (the two swap).
            -- Done entirely inside the window; the game cursor is never touched.
            sq:RegisterForDrag("LeftButton")
            sq:SetScript("OnDragStart", function(self)
                if GetCursorInfo() or not Binds()[self.key] then return end
                f:StartMove(self)
            end)
            sq:SetScript("OnDragStop", function(self) f:EndMove() end)
            -- mouse wheel over a spell: down for a lower rank, up for a higher one
            sq:EnableMouseWheel(true)
            sq:SetScript("OnMouseWheel", function(self, delta)
                local v = Binds()[self.key]
                local low = v and v:lower()
                if not v or low == "target" or low == "menu" or low == "focus" then return end
                local base, rank = SplitRank(v)
                local ranks = KnownRanks(base)
                local top = ranks[#ranks]
                if not top then return end
                local cur = rank or top
                local pick
                if delta < 0 then
                    for i = #ranks, 1, -1 do if ranks[i] < cur then pick = ranks[i]; break end end
                else
                    for i = 1, #ranks do if ranks[i] > cur then pick = ranks[i]; break end end
                end
                if not pick then return end
                Assign(self, pick >= top and base or (base .. "(Rank " .. pick .. ")"))
            end)
            sq:SetScript("OnClick", function(self, button)
                if TakeCursorSpell(self) then return end
                if button == "RightButton" then
                    local v = Binds()[self.key]
                    local low = v and v:lower()
                    if v and low ~= "target" and low ~= "menu" and low ~= "focus" then Assign(self, nil)   -- clear a spell
                    elseif not v then Assign(self, "target")
                    elseif low == "target" then Assign(self, "menu")
                    elseif low == "menu" then Assign(self, "focus")
                    else Assign(self, nil) end
                end
            end)
            sq:SetScript("OnEnter", function(self)
                if GetCursorInfo() == "spell" or f.moving then self.hl:Show() end
                GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
                local v = Binds()[self.key]
                local low = v and v:lower()
                local where = (MOD_LABEL[mod] == "Click" and "" or (MOD_LABEL[mod] .. " + ")) .. CLICK_LABEL[c]
                GameTooltip:SetText(where, 1, 1, 1)
                if not v then
                    local def = (mod == "" and click == 1 and "Target (default)") or
                        (mod == "" and click == 2 and "Menu (default)") or "Empty"
                    GameTooltip:AddLine(def, 0.7, 0.7, 0.7)
                    GameTooltip:AddLine("Drag a spell here. Right-click for Target / Menu / Focus.", 0.5, 0.5, 0.5, true)
                elseif low == "target" or low == "menu" or low == "focus" then
                    GameTooltip:AddLine(low == "target" and "Target" or low == "menu" and "Menu" or "Focus", 1, 0.82, 0)
                    if low == "menu" and not (mod == "" and click == 2) then
                        GameTooltip:AddLine("Set Focus doesn't work from this menu (the game only allows it from plain right click). Use Focus instead.", 1, 0.5, 0.25, true)
                    elseif low == "focus" then
                        GameTooltip:AddLine("Makes this player your focus. Click your current focus to clear it.", 0.8, 0.8, 0.8, true)
                    end
                    GameTooltip:AddLine("Right-click to change. Drag to another square to move.", 0.5, 0.5, 0.5, true)
                else
                    local base, rank = SplitRank(v)
                    local name = SpellInfo(base)
                    GameTooltip:AddLine(base, 1, 0.82, 0)
                    if not name then
                        GameTooltip:AddLine("Not in your spellbook yet.", 1, 0.3, 0.3)
                    else
                        local ranks = KnownRanks(base)
                        if rank then
                            GameTooltip:AddLine("Rank " .. rank .. " (of " .. (ranks[#ranks] or "?") .. ")", 1, 1, 1)
                        elseif #ranks > 1 then
                            GameTooltip:AddLine("Highest rank (" .. ranks[#ranks] .. ")", 1, 1, 1)
                        end
                        if #ranks > 1 then
                            GameTooltip:AddLine("Scroll down for a lower rank, up for a higher one.", 0.5, 0.5, 0.5, true)
                        end
                    end
                    GameTooltip:AddLine("Right-click to clear. Drag to another square to move.", 0.5, 0.5, 0.5, true)
                end
                GameTooltip:Show()
            end)
            sq:SetScript("OnLeave", function(self)
                self.hl:Hide()
                GameTooltip_Hide()
            end)
            f.boxes[#f.boxes + 1] = sq
        end
    end

    -- moving a binding between squares: a copy of the icon follows the mouse
    local ghost = CreateFrame("Frame", nil, f)
    ghost:SetSize(SLOT, SLOT)
    ghost:SetFrameStrata("TOOLTIP")
    ghost:SetAlpha(0.85)
    ghost:Hide()
    ghost.icon = ghost:CreateTexture(nil, "ARTWORK")
    ghost.icon:SetAllPoints()
    ghost.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    ghost.label = ghost:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    ghost.label:SetPoint("CENTER")
    local ghostBg = ghost:CreateTexture(nil, "BACKGROUND")
    ghostBg:SetAllPoints()
    ghostBg:SetColorTexture(0.06, 0.07, 0.1, 0.95)

    function f:StartMove(src)
        self.moving = src
        ghost.icon:SetShown(src.icon:IsShown())
        ghost.icon:SetTexture(src.icon:GetTexture())
        ghost.label:SetText(src.label:GetText() or "")
        src:SetAlpha(0.4)
        ghost:Show()
        GameTooltip_Hide()
    end

    function f:EndMove()
        local src = self.moving
        if not src then return end
        self.moving = nil
        ghost:Hide()
        src:SetAlpha(1)
        for _, sq in ipairs(self.boxes) do
            if sq ~= src and sq:IsMouseOver() then
                local b = Binds()
                b[src.key], b[sq.key] = b[sq.key], b[src.key]     -- swap
                src:Refresh()
                sq:Refresh()
                if not ApplyBindingsAll() then Msg("bindings will update after combat.") end
                break
            end
        end
    end
    f:HookScript("OnHide", function(self) self:EndMove() end)

    -- while a spell is on the cursor (or a square is being moved), outline
    -- every square and light up the one under the mouse
    f.dragging = false
    f:SetScript("OnUpdate", function(self)
        if self.moving then
            local x, y = GetCursorPosition()
            local sc = ghost:GetEffectiveScale()
            ghost:ClearAllPoints()
            ghost:SetPoint("CENTER", UIParent, "BOTTOMLEFT", x / sc, y / sc)
        end
        local dragging = GetCursorInfo() == "spell" or self.moving ~= nil
        if dragging ~= self.dragging then
            self.dragging = dragging
            for _, sq in ipairs(self.boxes) do sq.drop:SetAlpha(dragging and 0.8 or 0) end
        end
        if dragging then
            for _, sq in ipairs(self.boxes) do sq.hl:SetShown(sq ~= self.moving and sq:IsMouseOver()) end
        end
    end)

    local hide = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
    hide:SetSize(22, 22)
    hide:SetPoint("BOTTOMLEFT", 12, 36)
    local hideLabel = hide.Text or hide.text or hide:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    hideLabel:ClearAllPoints()
    hideLabel:SetPoint("LEFT", hide, "RIGHT", 2, 0)
    hideLabel:SetFontObject("GameFontHighlightSmall")
    hideLabel:SetText("Hide Blizzard party and raid frames")
    hide:SetScript("OnClick", function(self) SetHideBlizzard(self:GetChecked() and true or false) end)

    local remind = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
    remind:SetSize(22, 22)
    remind:SetPoint("LEFT", hideLabel, "RIGHT", 24, 0)
    local remindLabel = remind.Text or remind.text or remind:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    remindLabel:ClearAllPoints()
    remindLabel:SetPoint("LEFT", remind, "RIGHT", 2, 0)
    remindLabel:SetFontObject("GameFontHighlightSmall")
    remindLabel:SetText("Buffwatch")
    remind:SetScript("OnClick", function(self)
        DB.buffwatch = self:GetChecked() and true or false
        for _, b in ipairs(buttons) do if b.c then UpdateBuffNeeds(b) end end
    end)
    f.showReminders = remind
    f.hideBlizz = hide

    local pwr = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
    pwr:SetSize(22, 22)
    pwr:SetPoint("BOTTOMLEFT", hide, "TOPLEFT", 0, 0)
    local pwrLabel = pwr.Text or pwr.text or pwr:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    pwrLabel:ClearAllPoints()
    pwrLabel:SetPoint("LEFT", pwr, "RIGHT", 2, 0)
    pwrLabel:SetFontObject("GameFontHighlightSmall")
    pwrLabel:SetText("Show mana / rage / energy bar")
    pwr:SetScript("OnClick", function(self)
        DB.showPower = self:GetChecked() and true or false
        for _, b in ipairs(buttons) do
            ApplyPowerShown(b)
            if b.unit and b:IsShown() then UpdatePower(b) end
        end
    end)
    f.showPower = pwr

    local pets = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
    pets:SetSize(22, 22)
    pets:SetPoint("LEFT", pwrLabel, "RIGHT", 24, 0)
    local petsLabel = pets.Text or pets.text or pets:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    petsLabel:ClearAllPoints()
    petsLabel:SetPoint("LEFT", pets, "RIGHT", 2, 0)
    petsLabel:SetFontObject("GameFontHighlightSmall")
    petsLabel:SetText("Show pets")
    pets:SetScript("OnClick", function(self)
        DB.pets = self:GetChecked() and true or false
        if ApplyPets() then C_Timer.After(0.1, UpdateMover) else Msg("pets will update after combat.") end
    end)
    f.showPets = pets

    local rowsBox = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
    rowsBox:SetSize(22, 22)
    rowsBox:SetPoint("LEFT", petsLabel, "RIGHT", 24, 0)
    local rowsLabel = rowsBox.Text or rowsBox.text or rowsBox:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    rowsLabel:ClearAllPoints()
    rowsLabel:SetPoint("LEFT", rowsBox, "RIGHT", 2, 0)
    rowsLabel:SetFontObject("GameFontHighlightSmall")
    rowsLabel:SetText("Groups in rows")
    rowsBox:SetScript("OnClick", function(self)
        DB.groupRows = self:GetChecked() and true or false
        if OutOfCombat(LayoutColumns) then C_Timer.After(0.1, UpdateMover)
        else Msg("the layout will change after combat.") end
    end)
    f.groupRows = rowsBox

    local fitBox = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
    fitBox:SetSize(22, 22)
    fitBox:SetPoint("LEFT", rowsLabel, "RIGHT", 24, 0)
    local fitLabel = fitBox.Text or fitBox.text or fitBox:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    fitLabel:ClearAllPoints()
    fitLabel:SetPoint("LEFT", fitBox, "RIGHT", 2, 0)
    fitLabel:SetFontObject("GameFontHighlightSmall")
    fitLabel:SetText("Shrink in big raids")
    fitBox:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:SetText("Shrink in big raids", 1, 1, 1)
        GameTooltip:AddLine("With more than 5 groups, the frames get smaller so the whole raid takes the space 5 groups do.", nil, nil, nil, true)
        GameTooltip:Show()
    end)
    fitBox:SetScript("OnLeave", GameTooltip_Hide)
    fitBox:SetScript("OnClick", function(self)
        DB.shrinkBig = self:GetChecked() and true or false
        if not OutOfCombat(LayoutColumns) then Msg("the size will change after combat.") end
    end)
    f.shrinkBig = fitBox


    local note = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    note:SetPoint("BOTTOMLEFT", 16, 14)
    note:SetText("Red border: not in your spellbook yet. Saved per character.")

    local reset = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    reset:SetSize(150, 22)
    reset:SetPoint("BOTTOMRIGHT", -14, 10)
    reset:SetText("Reset to class defaults")
    reset:SetScript("OnClick", function()
        DB.binds[charKey] = ClassDefaults()
        for _, e in ipairs(f.boxes) do e:Refresh() end
        if not ApplyBindingsAll() then Msg("bindings will update after combat.") end
    end)


    f:HookScript("OnShow", function(self)
        for _, e in ipairs(self.boxes) do e:Refresh() end
        self.hideBlizz:SetChecked(DB.hideBlizzard)
        self.showPower:SetChecked(DB.showPower)
        self.showPets:SetChecked(DB.pets ~= false)
        self.groupRows:SetChecked(DB.groupRows and true or false)
        self.shrinkBig:SetChecked(DB.shrinkBig ~= false)
        self.showReminders:SetChecked(DB.buffwatch and true or false)
    end)
    f:Hide()
    return f
end

ToggleConfig = function()
    config = config or CreateConfig()
    config:SetShown(not config:IsShown())
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------
local ev = CreateFrame("Frame")
local function ForUnit(unit, fn)
    local list = byUnit[unit]
    if list then for _, b in ipairs(list) do fn(b) end end
end

---------------------------------------------------------------------------
-- Resurrection in progress: a dead player's frame glows gold and says
-- "Rezzing...". The cast is matched to the frame by who the caster is
-- targeting (your own: the frame you clicked), or the game says so.
---------------------------------------------------------------------------
local NoteRezClick
do
    -- (kept in one table: the file is near Lua's limit on local names)
    local R = {
        REZ = { ["Resurrection"] = true, ["Redemption"] = true, ["Ancestral Spirit"] = true,
            ["Rebirth"] = true, ["Revive"] = true },
        casts = {},                  -- caster unit -> { unit = target, start, finish }
        shown = {},                  -- buttons showing the rez look
        driver = CreateFrame("Frame"),
        ev = CreateFrame("Frame"),
    }

    NoteRezClick = function(unit)
        if unit and UnitIsDeadOrGhost(unit) then R.lastClick = { unit = unit, t = GetTime() } end
    end

    function R.UI(btn)
        if btn.rezGlow then return end
        local parent = btn.c.status:GetParent()
        local g = parent:CreateTexture(nil, "OVERLAY", nil, -1)
        g:SetAllPoints(btn)
        g:SetColorTexture(1, 0.82, 0.2, 0.35)
        g:SetBlendMode("ADD")
        g:Hide()
        btn.rezGlow = g
        local t = parent:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        t:SetPoint("BOTTOM", btn, "BOTTOM", 0, 6)
        t:SetTextColor(1, 0.85, 0.3)
        t:SetShadowOffset(1, -1)
        t:Hide()
        btn.rezText = t
    end

    -- The frame (unit token) one of YOUR rezzes is going to. The game names
    -- the target of each spell you send, so no guessing: match that name to a
    -- frame (or, failing that, the frame you just clicked). Other players'
    -- rezzes are shown from the game's own "being rezzed" flag only.
    function R.TargetOf(caster)
        if not UnitIsUnit(caster, "player") then return nil end
        local sent = R.sent
        if sent and GetTime() - sent.t < 3 and type(sent.name) == "string" and sent.name ~= "" then
            local want = sent.name
            for unit in pairs(byUnit) do
                local n, r = UnitName(unit)
                if n and (n == want or (r and r ~= "" and (n .. " " .. r == want or n .. "-" .. r == want))) then
                    return unit
                end
            end
        end
        local lc = R.lastClick
        if lc and GetTime() - lc.t < 2 then return lc.unit end
    end

    function R.Refresh()
        local now = GetTime() * 1000
        local active = {}
        for _, c in pairs(R.casts) do
            do
            -- (pcall: in combat another player's cast times can be hidden values)
            local ok, pct = pcall(function()
                return c.finish > c.start and math.min(100, math.max(0, (now - c.start) / (c.finish - c.start) * 100)) or 0
            end)
            if not ok then pct = false end
            if active[c.unit] == nil or (pct and (not active[c.unit] or pct > active[c.unit])) then
                active[c.unit] = pct
            end
            end
        end
        -- someone is rezzing them but we can't see the cast: no %
        if UnitHasIncomingResurrection then
            for unit in pairs(byUnit) do
                if not active[unit] then
                    local ok, yes = pcall(UnitHasIncomingResurrection, unit)
                    if ok and yes == true then active[unit] = false end
                end
            end
        end
        local alpha = 0.55 + 0.45 * math.sin(GetTime() * 6)
        local still = {}
        for unit, pct in pairs(active) do
            for _, b in ipairs(byUnit[unit] or {}) do
                R.UI(b)
                b.rezGlow:SetAlpha(alpha)
                b.rezGlow:Show()
                b.rezText:SetText("Rezzing...")
                b.rezText:Show()
                still[b] = true
            end
        end
        for b in pairs(R.shown) do
            if not still[b] then b.rezGlow:Hide(); b.rezText:Hide() end
        end
        R.shown = still
        if not next(active) then R.driver:SetScript("OnUpdate", nil) end
    end
    function R.Wake() R.driver:SetScript("OnUpdate", R.Refresh) end

    R.ev:SetScript("OnEvent", function(_, event, caster, arg2, arg3, arg4)
        if event == "INCOMING_RESURRECT_CHANGED" then R.Wake(); return end
        if event == "UNIT_SPELLCAST_SENT" then
            -- (unit, target name, cast id, spell id): who your next cast is for
            if caster == "player" then
                local hidden = issecretvalue and issecretvalue(arg2)
                R.sent = { name = (not hidden and type(arg2) == "string") and arg2 or nil, t = GetTime() }
            end
            return
        end
        local spellID = arg3
        if event == "UNIT_SPELLCAST_START" then
            local name = C_Spell and C_Spell.GetSpellName and C_Spell.GetSpellName(spellID)
                or (GetSpellInfo and GetSpellInfo(spellID))
            local ok, isRez = pcall(function() return R.REZ[name] end)
            if not (ok and isRez) then return end
            local okt, target = pcall(R.TargetOf, caster)
            if not okt then target = nil end
            if target then
                local okc, _, _, _, startMS, endMS = pcall(UnitCastingInfo, caster)
                if okc and type(startMS) == "number" and type(endMS) == "number" then
                    R.casts[caster] = { unit = target, start = startMS, finish = endMS }
                end
            end
            R.Wake()
        elseif R.casts[caster] then
            R.casts[caster] = nil
            R.Wake()
        end
    end)
    for _, e in ipairs({ "UNIT_SPELLCAST_SENT", "UNIT_SPELLCAST_START", "UNIT_SPELLCAST_STOP", "UNIT_SPELLCAST_FAILED",
        "UNIT_SPELLCAST_INTERRUPTED", "UNIT_SPELLCAST_SUCCEEDED", "INCOMING_RESURRECT_CHANGED" }) do
        pcall(R.ev.RegisterEvent, R.ev, e)
    end
end

local UNIT_EVENTS = {
    UNIT_HEALTH = OnHealthChanged,
    UNIT_HEALTH_FREQUENT = UpdateHealth,
    UNIT_MAXHEALTH = function(b) UpdateHealth(b); UpdateShield(b) end,
    UNIT_HEAL_PREDICTION = UpdateHealth,
    UNIT_ABSORB_AMOUNT_CHANGED = UpdateShield,
    UNIT_CONNECTION = UpdateAll,
    UNIT_FLAGS = UpdateHealth,
    UNIT_AURA = UpdateAuras,
    UNIT_POWER_UPDATE = UpdatePower,
    UNIT_POWER_FREQUENT = UpdatePower,
    UNIT_MAXPOWER = UpdatePower,
    UNIT_DISPLAYPOWER = UpdatePower,
    UNIT_THREAT_SITUATION_UPDATE = UpdateThreat,
    UNIT_THREAT_LIST_UPDATE = UpdateThreat,
    UNIT_NAME_UPDATE = UpdateIdentity,
}

local CAST_END = { UNIT_SPELLCAST_STOP = true, UNIT_SPELLCAST_FAILED = true,
    UNIT_SPELLCAST_INTERRUPTED = true, UNIT_SPELLCAST_SUCCEEDED = true }

ev:SetScript("OnEvent", function(_, event, arg1, arg2, arg3)
    if event == "UNIT_SPELLCAST_START" then
        local list = byUnit[arg1]
        if list then for _, b in ipairs(list) do ShowCastCost(b, arg3) end end
        return
    elseif CAST_END[event] then
        local list = byUnit[arg1]
        if list then for _, b in ipairs(list) do HideCastCost(b) end end
        return
    end
    if event == "UNIT_AURA" and byUnit[arg1] and C_UnitAuras and C_UnitAuras.GetAuraDataByIndex then
        pcall(NoteAuras, arg1, arg2)
    end
    local fn = UNIT_EVENTS[event]
    if fn then ForUnit(arg1, fn) return end

    if event == "ADDON_LOADED" and arg1 == ADDON then
        ForeverHealBarsDB = ForeverHealBarsDB or {}
        DB = ForeverHealBarsDB
        DB.binds = DB.binds or {}
        DB.defaulted = DB.defaulted or {}
        if DB.locked == nil then DB.locked = true end
        if DB.hideBlizzard == nil then DB.hideBlizzard = true end
        if DB.showPower == nil then DB.showPower = false end
        if DB.pets == nil then DB.pets = true end
        DB.tremorBoxOK, DB.tremorLearned, DB.tremorTest = nil, nil, nil   -- (removed feature)
        -- Buffwatch is off until you turn it on (the old setting, on by default, is dropped)
        DB.buffReminders = nil
        if DB.buffwatch == nil then DB.buffwatch = false end
    elseif event == "PLAYER_LOGIN" then
        -- The game sometimes reports a blank realm name: use the last one seen,
        -- or the realm this character's bindings are already saved under.
        local name = UnitName("player")
        local realm = GetRealmName()
        if not realm or realm == "" then realm = GetNormalizedRealmName and GetNormalizedRealmName() end
        if realm and realm ~= "" then
            DB.lastRealm = realm
        else
            realm = DB.lastRealm
            if not realm then
                local found, many = nil, false
                local prefix = name .. "-"
                for k in pairs(DB.binds) do
                    local r = k:sub(1, #prefix) == prefix and k:sub(#prefix + 1)
                    if r and r ~= "" then
                        if found and found ~= r then many = true end
                        found = found or r
                    end
                end
                realm = not many and found or nil
                DB.lastRealm = realm
            end
            realm = realm or ""
        end
        charKey = name .. "-" .. realm
        -- bindings saved while the realm name was blank: keep them only if
        -- you changed them (stock defaults never replace your real bindings)
        local blankKey = name .. "-"
        if charKey ~= blankKey and DB.binds[blankKey] then
            local blank, real = DB.binds[blankKey], DB.binds[charKey]
            local _, class = UnitClass("player")
            local stock = SameBinds(blank, ClassDefaults())
            for _, set in ipairs(OLD_DEFAULTS) do
                if set[class] and SameBinds(blank, set[class]) then stock = true end
            end
            if not real or not stock then DB.binds[charKey] = blank end
            DB.binds[blankKey] = nil
            DB.defaulted[blankKey] = nil
        end
        -- give defaults to characters with no bindings, and upgrade ones still
        -- on the previous defaults; anything customised is left alone
        if DB.defaulted[charKey] ~= 3 then
            local b = DB.binds[charKey]
            local _, class = UnitClass("player")
            local stock = not b or not next(b)
            for _, set in ipairs(OLD_DEFAULTS) do
                if b and set[class] and SameBinds(b, set[class]) then stock = true end
            end
            if stock then DB.binds[charKey] = ClassDefaults() end
            DB.defaulted[charKey] = 3
        end
        OutOfCombat(function()
            CreateHeader()
            ApplySize(DB.w or W, DB.h or H)
            CreateLockButton()
            HideBlizzard()
            SetLocked(DB.locked)
        end)
        for e in pairs(UNIT_EVENTS) do pcall(ev.RegisterEvent, ev, e) end
        pcall(ev.RegisterEvent, ev, "UNIT_SPELLCAST_START")
        for e in pairs(CAST_END) do pcall(ev.RegisterEvent, ev, e) end
        ev:RegisterEvent("GROUP_ROSTER_UPDATE")
        ev:RegisterEvent("PLAYER_TARGET_CHANGED")
        pcall(ev.RegisterEvent, ev, "PLAYER_FOCUS_CHANGED")
        pcall(ev.RegisterEvent, ev, "PLAYER_ROLES_ASSIGNED")
        ev:RegisterEvent("PLAYER_ENTERING_WORLD")
        ev:RegisterEvent("PLAYER_REGEN_ENABLED")
        ev:RegisterEvent("PLAYER_REGEN_DISABLED")
        pcall(ev.RegisterEvent, ev, "SPELLS_CHANGED")
        RefreshCures()
        RefreshMyBuffs()
    elseif event == "PLAYER_ROLES_ASSIGNED" then
        for _, b in ipairs(buttons) do if b.unit and b:IsShown() then UpdateRole(b) end end
    elseif event == "PLAYER_FOCUS_CHANGED" then
        SyncFocus()
    elseif event == "PLAYER_TARGET_CHANGED" then
        for _, b in ipairs(buttons) do if b.unit and b:IsShown() then UpdateSelected(b) end end
    elseif event == "SPELLS_CHANGED" then
        RefreshCures()
        RefreshMyBuffs()
        for _, b in ipairs(buttons) do if b.unit and b:IsShown() then UpdateAuras(b) end end
    elseif event == "PLAYER_REGEN_DISABLED" then
        for _, b in ipairs(buttons) do if b.c then UpdateBuffNeeds(b) end end
        -- Freeze the raid columns for the fight: each group's column lists its
        -- players by name, so someone moved to another group mid-fight stays
        -- where they are (the game won't let your own group's list change in
        -- combat, and the columns going out of step duplicated names). Back
        -- to normal when combat ends. (Still allowed: lockdown starts after
        -- this event.)
        if IsInRaid() and not InCombatLockdown() then
            local byGroup = {}
            for i = 1, GetNumGroupMembers() do
                local name, _, sub = GetRaidRosterInfo(i)
                if name and sub and not UnitIsUnit("raid" .. i, "player") then
                    byGroup[sub] = byGroup[sub] or {}
                    table.insert(byGroup[sub], name)
                end
            end
            for g, h in ipairs(groupHeaders) do
                if h:GetAttribute("sortMethod") ~= "NAMELIST" then    -- (yours already is)
                    local names = byGroup[g]
                    h:SetAttribute("groupFilter", nil)
                    h:SetAttribute("sortMethod", "NAMELIST")
                    h:SetAttribute("nameList", names and table.concat(names, ",") or "-")
                end
            end
        end
        if mover and mover:IsShown() then SetHint("|cffff5555Can't move or resize in combat|r") end
    elseif event == "PLAYER_REGEN_ENABLED" then
        if mover and mover:IsShown() then SetHint(DEFAULT_HINT) end
        SyncFocus()
        LayoutColumns()
        C_Timer.After(0.1, UpdateMover)
        local list = pending
        pending = {}
        for _, f in ipairs(list) do f() end
    elseif event == "GROUP_ROSTER_UPDATE" or event == "PLAYER_ENTERING_WORLD" then
        Remap()
        wipe(auraBook)                          -- unit tokens may now be other players
        if C_UnitAuras and C_UnitAuras.GetAuraDataByIndex then
            for u in pairs(byUnit) do pcall(NoteAuras, u, nil) end
        end
        C_Timer.After(0.05, LayoutColumns)      -- groups may have filled or emptied
        C_Timer.After(0.1, UpdateMover)
        C_Timer.After(0.2, SyncFocus)           -- frames may now show other players
        HideBlizzard()
        for _, b in ipairs(buttons) do if b:IsShown() then UpdateAll(b) end end
    end
end)
ev:RegisterEvent("ADDON_LOADED")
ev:RegisterEvent("PLAYER_LOGIN")

-- Range is polled (there is no event for it). Buffs and debuffs are also
-- re-checked every half second as a safety net, in case the game's aura
-- events arrive late; that also keeps HoT segments ticking down.
local elapsed, auraTick = 0, 0
ev:SetScript("OnUpdate", function(_, dt)
    elapsed = elapsed + dt
    if elapsed < 0.2 then return end
    elapsed = 0
    auraTick = auraTick + 1
    local auras = auraTick % 2 == 0                    -- ~every 0.4s
    for _, b in ipairs(buttons) do
        if b.unit and b:IsShown() then
            UpdateRange(b)
            UpdateThreat(b)
            if auras then UpdateAuras(b) end
        end
    end
end)

---------------------------------------------------------------------------
-- /fhb
---------------------------------------------------------------------------
SLASH_FOREVERHEALBARS1 = "/fhb"
SLASH_FOREVERHEALBARS2 = "/healbars"
SlashCmdList.FOREVERHEALBARS = function(msg)
    local cmd, arg = (msg or ""):match("^(%S*)%s*(.-)$")
    cmd = cmd:lower()
    if cmd == "" or cmd == "bind" or cmd == "config" then
        ToggleConfig()
    elseif cmd == "unlock" or cmd == "move" then
        SetLocked(false)
    elseif cmd == "lock" then
        SetLocked(true)
    elseif cmd == "debug" then
        local u = (arg ~= "" and arg) or (UnitExists("target") and "target") or "player"
        local function show(v)
            if v == nil then return "nil" end
            if issecretvalue and issecretvalue(v) then return "<hidden>" end
            return tostring(v)
        end
        local cures = {}
        for t in pairs(canDispel) do cures[#cures + 1] = t end
        Msg("debuffs on %s  |  you can cure: %s", u, #cures > 0 and table.concat(cures, ", ") or "nothing")
        local secretNow = C_Secrets and C_Secrets.ShouldAurasBeSecret
        Msg("  in combat=%s  auras hidden=%s", tostring(InCombatLockdown()),
            secretNow and tostring(select(2, pcall(secretNow))) or "?")
        local okList, listErr = pcall(function()
            for i = 1, 40 do
                local a = C_UnitAuras.GetAuraDataByIndex(u, i, "HARMFUL")
                if not a then
                    if i == 1 then Msg("  no debuffs found") end
                    break
                end
                Msg("  %d. %s  type=%s  id=%s  lasts=%s  left=%s", i, show(a.name), show(a.dispelName), show(a.spellId),
                    show(a.duration), (Readable(a.expirationTime) and a.expirationTime > 0)
                        and string.format("%.0f", a.expirationTime - GetTime()) or show(a.expirationTime))
            end
        end)
        if not okList then Msg("  full debuff list: refused") end
        local ids = {}
        for id in pairs(DB.ignoredDebuffIDs or {}) do ids[#ids + 1] = tostring(id) end
        Msg("  hidden debuff IDs learned: %s  |  debuff icons: %s",
            #ids > 0 and table.concat(ids, ", ") or "none", debuffRowMode)
        -- the tracked-ID route, per frame showing this player
        local isOut = C_UnitAuras.IsAuraFilteredOutByInstanceID
        Msg("  ID readers: by ID=%s  filter check=%s  ID list=%s",
            tostring(C_UnitAuras.GetAuraDataByAuraInstanceID ~= nil), tostring(isOut ~= nil),
            tostring(C_UnitAuras.GetUnitAuraInstanceIDs ~= nil))
        if C_UnitAuras.GetUnitAuraInstanceIDs then
            local okI, ids = pcall(C_UnitAuras.GetUnitAuraInstanceIDs, u, "HARMFUL")
            Msg("  ID list for debuffs: %s", not okI and ("error: " .. tostring(ids))
                or (type(ids) == "table" and (#ids .. " found") or show(ids)))
        end
        for _, b in ipairs(buttons) do
            local fu = b.unit
            if fu and b:IsShown() and ((fu == u) or select(2, pcall(UnitIsUnit, fu, u)) == true) then
                local list = auraBook[fu] or {}
                local n = 0
                for id, e in pairs(list) do
                    n = n + 1
                    if e.harmful ~= false and n <= 12 then
                        local answers = {}
                        for _, flt in ipairs(DISPEL_FILTERS) do
                            local okf, out = isOut and pcall(isOut, fu, id, flt)
                            answers[#answers + 1] = (flt:gsub("HARMFUL|", "")) .. "="
                                .. (not isOut and "-" or not okf and "error" or show(out))
                        end
                        local oka, a = pcall(C_UnitAuras.GetAuraDataByAuraInstanceID, fu, id)
                        Msg("  tracked %s on %s: harmful=%s type=%s  %s  by ID=%s", tostring(id), fu,
                            tostring(e.harmful), tostring(e.dtype), table.concat(answers, " "),
                            not oka and "error" or (a and ("ok, name " .. show(a.name)) or "nil"))
                    end
                end
                Msg("  %s: %d tracked auras", fu, n)
                for _, line in ipairs(auraLog[fu] or {}) do Msg("    announced %s", line) end
            end
        end
        local okAll, err = pcall(function()
            for _, flt in ipairs({ "HARMFUL|RAID_PLAYER_DISPELLABLE", "HARMFUL|RAID" }) do
                local okf, r = pcall(C_UnitAuras.GetAuraDataByIndex, u, 1, flt)
                Msg("  game filter %s: %s", (flt:gsub("|", "||")), not okf and "not supported"
                    or (r and ("found " .. show(r.name)) or "nothing"))
            end
            -- what each frame showing this player computed for its HoT segment
            for _, b in ipairs(buttons) do
                if b.unit and b:IsShown() then
                    local same = (b.unit == u) or select(2, pcall(UnitIsUnit, b.unit, u)) == true
                    if same then
                        Msg("  dispel glow on %s: %s  (effect shown=%s)", b.unit,
                            tostring(lastDispel[b.unit]), tostring(b.c.dispel and b.c.dispel.shown))
                        local hot = b.c.hot
                        local okv, v = pcall(hot.GetValue, hot)
                        local okw, w = pcall(function() return hot:GetStatusBarTexture():GetWidth() end)
                        Msg("  HoT segment on %s: amount=%s  shown=%s  bar value=%s  fill width=%s  frame width=%s",
                            b.unit, show(b.hotAmount), tostring(hot:IsShown()), okv and show(v) or "?",
                            okw and show(w) or "?", show(hot:GetWidth()))
                    end
                end
            end
            Msg("buffs on %s:", u)
            for i = 1, 40 do
                local b = C_UnitAuras.GetAuraDataByIndex(u, i, "HELPFUL")
                if not b then
                    if i == 1 then Msg("  no buffs found") end
                    break
                end
                local okp, p1 = pcall(function() return b.points and b.points[1] end)
                if not okp then p1 = "<hidden>" end
                Msg("  %d. %s  from=%s  duration=%s  tick=%s", i, show(b.name), show(b.sourceUnit),
                    show(b.duration), show(p1))
            end
        end)
        if not okAll then Msg("  couldn't read debuffs: %s", tostring(err)) end
    elseif cmd == "buffs" then
        DB.buffwatch = not DB.buffwatch
        if config and config.showReminders then config.showReminders:SetChecked(DB.buffwatch) end
        for _, b in ipairs(buttons) do if b.c then UpdateBuffNeeds(b) end end
        Msg("Buffwatch %s.", DB.buffwatch and "on" or "off")
    elseif cmd == "pets" then
        DB.pets = not DB.pets
        if config and config.showPets then config.showPets:SetChecked(DB.pets) end
        Msg("pets %s.", DB.pets and "shown beside the raid" or "hidden")
        if ApplyPets() then C_Timer.After(0.1, UpdateMover) else Msg("will update after combat.") end
    elseif cmd == "blizzard" then
        SetHideBlizzard(not DB.hideBlizzard)
    elseif cmd == "reset" then
        DB.pos, DB.w, DB.h = nil, nil, nil
        if not OutOfCombat(function() PlaceAnchor(); ApplySize(W, H) end) then
            Msg("will reset after combat.")
        end
    else
        Msg("/fhb  (settings)  |  unlock  |  lock  |  pets  |  buffs  |  blizzard  |  reset  |  debug")
    end
end
