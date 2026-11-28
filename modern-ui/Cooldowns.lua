local ADDON, ns = ...
local UI = ns.UI

-- Cooldown manager. Blizzard's cooldown viewers (Essential / Utility /
-- Buffs / Buff bars) are Edit Mode systems: they are anchored through the
-- saved C methods to holders we own (so the Mover can place them - by default
-- Essential sits between the player and target frames), scaled, and their
-- icons are re-skinned: square, cropped, thin border, no ring art.
-- fit: widest the viewer may get (layout units at scale 1); a longer row of
-- icons is scaled down below its scale setting so it still fits there.
local CD = ns:NewModule("cooldowns")
ns.Cooldowns = CD

local VIEWERS = {
    { key = "essential", global = "EssentialCooldownViewer", label = "Cooldowns: Essential", w = 220, h = 52, fit = 212 },   -- the 220 gap between player and target, 4 px clear of each
    { key = "utility", global = "UtilityCooldownViewer", label = "Cooldowns: Utility", w = 220, h = 34 },
    { key = "buffs", global = "BuffIconCooldownViewer", label = "Cooldowns: Buffs", w = 220, h = 34 },
    { key = "bars", global = "BuffBarCooldownViewer", label = "Cooldowns: Buff bars", w = 255, h = 90 },
}
CD.viewers = VIEWERS

local OVERLAY_ATLAS, OVERLAY_FILE = "UI-HUD-CoolDownManager-IconOverlay", 6707800

local holders = {}
local NONE = {}
local hooked = {}
local started = false
local skinQueued, placeQueued = false, false

local function cfg() return ns.db.cooldowns end

----------------------------------------------------------------------
-- Skin
----------------------------------------------------------------------
local function skinItem(frame)
    local c = cfg()
    pcall(function()
        for _, k in ipairs({ "Border", "Shadow", "IconShadow", "DebuffBorder", "CooldownFlash" }) do
            local part = frame[k]
            if type(part) == "table" and part.SetAlpha then part:SetAlpha(0) end
        end
        -- square the icon: replace the rounded masks with a plain one
        for _, rgn in ipairs({ frame:GetRegions() }) do
            if type(rgn) == "table" and rgn.IsObjectType then
                if rgn:IsObjectType("MaskTexture") then
                    rgn:SetTexture("Interface\\Buttons\\WHITE8X8")
                elseif rgn:IsObjectType("Texture") and rgn ~= frame.Icon then
                    local atlas = rgn.GetAtlas and rgn:GetAtlas()
                    local tex = rgn.GetTexture and rgn:GetTexture()
                    if atlas == OVERLAY_ATLAS or tex == OVERLAY_FILE then rgn:SetAlpha(0) end
                end
            end
        end
        local cdFrame = frame.Cooldown
        if type(cdFrame) == "table" and cdFrame.GetRegions then
            for _, rgn in ipairs({ cdFrame:GetRegions() }) do
                if type(rgn) == "table" and rgn.IsObjectType and rgn:IsObjectType("MaskTexture") then
                    rgn:SetTexture("Interface\\Buttons\\WHITE8X8")
                end
            end
        end
        local icon = frame.Icon
        if type(icon) == "table" and icon.SetTexCoord and c.zoom then
            icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
        end
        if c.borders then
            if not frame.molBorderFrame then
                frame.molBorderFrame = CreateFrame("Frame", nil, frame)
                frame.molBorderFrame:SetAllPoints(type(icon) == "table" and icon or frame)
                frame.molBorderFrame:EnableMouse(false)
                frame.molBorder = UI.AddBorder(frame.molBorderFrame, 1, 0, 0, 0, 1, "OVERLAY")
            end
            frame.molBorderFrame:SetFrameLevel(frame:GetFrameLevel() + 5)
            frame.molBorderFrame:Show()
        elseif frame.molBorderFrame then
            frame.molBorderFrame:Hide()
        end
    end)
end

local function eachItem(viewer, fn)
    local pool = viewer.itemFramePool
    if pool and pool.EnumerateActive then
        for frame in pool:EnumerateActive() do fn(frame) end
    end
end

local function skinAll()
    if not cfg().enabled or not cfg().skin then return end
    for _, v in ipairs(VIEWERS) do
        local viewer = _G[v.global]
        if viewer and cfg().viewers[v.key].enabled then eachItem(viewer, skinItem) end
    end
end

local function requestSkin()
    if skinQueued then return end
    skinQueued = true
    C_Timer.After(0, function() skinQueued = false; skinAll() end)
end

----------------------------------------------------------------------
-- Recast highlight
----------------------------------------------------------------------
-- A border on an Essential / Utility icon whose spell puts a debuff on the target (its cooldown info has an aura
-- that is not on yourself, and the spell is harmful: Soulstone has a non-self aura too) while an enemy is targeted
-- and the debuff is missing from it (recastGone) or has recastSeconds or less left (recastExpiring).
-- Your debuffs on the target are read once per update (HARMFUL|PLAYER, so only your own count) and matched to the
-- icon's spells (base, override and the linked ranks); the viewer item's own aura data is used when it has some.
-- A secret spell id or expiry time (combat on some clients) means "cannot tell": no border then.
local RECAST_VIEWERS = { "EssentialCooldownViewer", "UtilityCooldownViewer" }
local RECAST_COLOR = { 1, 0.5, 0 }
-- debuff spells that are no rotation to keep up (crowd control): never highlighted
local RECAST_SKIP = {
    [5484] = true, [17928] = true,   -- Howl of Terror
}

local function harmful(id)
    if not id then return false end
    if C_Spell and C_Spell.IsSpellHarmful then
        local ok, r = pcall(C_Spell.IsSpellHarmful, id)
        if ok and not ns.IsSecret(r) then return r and true or false end
    end
    if IsHarmfulSpell and GetSpellInfo then
        local name = GetSpellInfo(id)
        if name then return IsHarmfulSpell(name) and true or false end
    end
    return true   -- no way to ask: the cooldown info alone decides
end

-- your debuffs on the target: spell id -> aura, plus true when one of them could not be read
local function targetDebuffs()
    local list, unreadable = {}, false
    for i = 1, 40 do
        local a = ns.GetAuraAt("target", i, "HARMFUL|PLAYER", false)
        if not a then break end
        local id = a.spellId
        if ns.IsSecret(id) or not id then unreadable = true else list[id] = a end
    end
    return list, unreadable
end

local function findDebuff(info, debuffs)
    for _, id in ipairs(info.linkedSpellIDs or NONE) do
        if debuffs[id] then return debuffs[id] end
    end
    return debuffs[info.overrideSpellID or 0] or debuffs[info.spellID or 0]
end

local function needsRecast(item, c, now, debuffs, unreadable)
    local info = item:GetCooldownInfo()
    if not (info and info.hasAura and not info.selfAura) then return false end
    if item.CanUseAuraForDisplay and not item:CanUseAuraForDisplay() then return false end
    if RECAST_SKIP[info.spellID] or not harmful(info.spellID) then return false end
    local aura = item:GetAuraDataUnit() == "target" and item:GetAuraDataCached() or findDebuff(info, debuffs)
    if not aura then return c.recastGone and not unreadable end
    local exp = aura.expirationTime
    if ns.IsSecret(exp) or not exp or exp == 0 then return false end   -- unreadable, or no expiry
    local left = exp - now
    if left <= 0 then return c.recastGone end
    return c.recastExpiring and left <= c.recastSeconds
end

local function setRecast(item, on)
    if on and not item.molRecast then
        local f = CreateFrame("Frame", nil, item)
        f:SetAllPoints(type(item.Icon) == "table" and item.Icon or item)
        f:EnableMouse(false)
        UI.AddBorder(f, 2, RECAST_COLOR[1], RECAST_COLOR[2], RECAST_COLOR[3], 1, "OVERLAY")
        item.molRecast = f
    end
    local f = item.molRecast
    if not f then return end
    if on then f:SetFrameLevel(item:GetFrameLevel() + 6) end   -- above the skin's border
    f:SetShown(on)
end

local function updateRecast()
    local c = cfg()
    local on = c.enabled and (c.recastGone or c.recastExpiring)
        and UnitExists("target") and UnitCanAttack("player", "target") and not UnitIsDeadOrGhost("target")
    local now = GetTime()
    local debuffs, unreadable
    if on then debuffs, unreadable = targetDebuffs() end
    for _, name in ipairs(RECAST_VIEWERS) do
        local viewer = _G[name]
        if viewer then
            eachItem(viewer, function(item)
                local show = false
                if on then
                    local ok, r = pcall(needsRecast, item, c, now, debuffs, unreadable)
                    show = ok and r or false
                end
                if show or item.molRecast then setRecast(item, show) end
            end)
        end
    end
end

-- /mui cdm: what each Essential / Utility icon tells the recast highlight
function CD:DebugRecast()
    local function s(v)
        if ns.IsSecret(v) then return "secret" end
        if type(v) == "table" then
            local t = {}
            for _, x in ipairs(v) do t[#t + 1] = s(x) end
            return "{" .. table.concat(t, ",") .. "}"
        end
        return tostring(v)
    end
    local c = cfg()
    local debuffs, unreadable = targetDebuffs()
    local ids = {}
    for id, a in pairs(debuffs) do
        local exp = a.expirationTime
        local left = (ns.IsSecret(exp) and "secret") or ((exp or 0) == 0 and "no expiry")
            or string.format("%.1fs", exp - GetTime())
        ids[#ids + 1] = id .. "=" .. left
    end
    ns:Print("my debuffs on target: " .. (#ids > 0 and table.concat(ids, " ") or "none") .. (unreadable and " (some unreadable)" or ""))
    ns:Print(string.format("recast: enabled=%s gone=%s expiring=%s secs=%s target=%s canAttack=%s dead=%s",
        s(c.enabled), s(c.recastGone), s(c.recastExpiring), s(c.recastSeconds), s(UnitExists("target")),
        s(UnitCanAttack("player", "target")), s(UnitIsDeadOrGhost("target"))))
    for _, name in ipairs(RECAST_VIEWERS) do
        local viewer = _G[name]
        local n = 0
        if viewer then
            eachItem(viewer, function(item)
                n = n + 1
                local info = item.GetCooldownInfo and item:GetCooldownInfo() or item.cooldownInfo
                local aura = item.auraDataCached
                local ok, r = pcall(needsRecast, item, c, GetTime(), debuffs, unreadable)
                ns:Print(string.format("%s #%d: spell=%s hasAura=%s selfAura=%s harmful=%s linked=%s flags=%s canAura=%s | auraUnit=%s aura=%s auraSpell=%s exp=%s | fromAura=%s | recast=%s %s",
                    name:gsub("CooldownViewer", ""), n, s(info and info.spellID), s(info and info.hasAura),
                    s(info and info.selfAura), s(harmful(info and info.spellID)), s(info and info.linkedSpellIDs), s(info and info.flags),
                    s(item.CanUseAuraForDisplay and item:CanUseAuraForDisplay()), s(item.auraDataUnit),
                    s(aura ~= nil), s(aura and aura.spellId), s(aura and aura.expirationTime), s(item.wasSetFromAura),
                    s(ok), s(r)))
            end)
        end
        if n == 0 then ns:Print(name .. ": " .. (viewer and "no active icons" or "not found")) end
    end
end

----------------------------------------------------------------------
-- Placement
----------------------------------------------------------------------
local function anchored(viewer, holder)
    local ok, _, rel = pcall(viewer.GetPoint, viewer, 1)
    return ok and rel == holder
end

-- the viewer's scale: its setting, lowered when the icons would be wider than v.fit
local function viewerScale(v, viewer)
    local s = cfg().viewers[v.key].scale
    if v.fit then
        pcall(function()
            local w = viewer:GetWidth()
            if w > 0 and w * s > v.fit then s = v.fit / w end
        end)
    end
    return s * ns.db.general.scale
end

local function scaled(v, viewer)
    local ok, cur = pcall(viewer.GetScale, viewer)
    return ok and math.abs(cur - viewerScale(v, viewer)) < 0.001
end

local function placeViewer(v)
    local viewer, holder = _G[v.global], holders[v.key]
    local vc = cfg().viewers[v.key]
    if not (viewer and holder and vc.enabled) then return end
    viewer.molPlacing = true
    pcall(function()
        holder:SetScale(vc.scale * ns.db.general.scale)
        ns.SetScale(viewer, viewerScale(v, viewer))
        viewer:SetAlpha(vc.alpha)
        ns.ClearPoints(viewer)
        ns.SetPoint(viewer, "CENTER", holder, "CENTER", 0, 0)
    end)
    viewer.molPlacing = false
    ns.Mover:Position("cdm_" .. v.key)
end

local function placeAll()
    if not cfg().enabled then return end
    for _, v in ipairs(VIEWERS) do placeViewer(v) end
end

-- Blizzard moves its viewers around (Edit Mode applies, layout refreshes,
-- spec changes, icons added): every time, check that ours is still where we
-- put it and at the scale that fits its icons.
local function enforce()
    if not cfg().enabled then return end
    for _, v in ipairs(VIEWERS) do
        local viewer, holder = _G[v.global], holders[v.key]
        if viewer and holder and cfg().viewers[v.key].enabled
            and not (anchored(viewer, holder) and scaled(v, viewer)) then
            placeViewer(v)
        end
    end
end

local function requestPlace()
    if placeQueued then return end
    placeQueued = true
    C_Timer.After(0, function() placeQueued = false; enforce(); requestSkin() end)
end

local function hookViewers()
    for _, v in ipairs(VIEWERS) do
        local viewer = _G[v.global]
        if viewer and not hooked[viewer] then
            hooked[viewer] = true
            if viewer.ApplySystemAnchor then hooksecurefunc(viewer, "ApplySystemAnchor", requestPlace) end
            for _, m in ipairs({ "SetPoint", "ClearAllPoints", "SetScale" }) do
                pcall(hooksecurefunc, viewer, m, function(self)
                    if not self.molPlacing then requestPlace() end
                end)
            end
            for _, m in ipairs({ "RefreshLayout", "UpdateLayout", "Layout" }) do
                if type(viewer[m]) == "function" then
                    pcall(hooksecurefunc, viewer, m, requestPlace)
                end
            end
            if viewer.itemFramePool and viewer.itemFramePool.Acquire then
                pcall(hooksecurefunc, viewer.itemFramePool, "Acquire", requestSkin)
            end
        end
    end
end

----------------------------------------------------------------------
-- Module API
----------------------------------------------------------------------
function CD:Init()
    if not ns.db.cooldowns.enabled then return end
    self:Start()
end

function CD:Start()
    if started then return end
    started = true
    for _, v in ipairs(VIEWERS) do
        local h = CreateFrame("Frame", "ModernUI_cdm_" .. v.key, UIParent)
        h:SetSize(v.w, v.h)
        holders[v.key] = h
        ns.Mover:Register("cdm_" .. v.key, h, v.label)
    end
    ns:On("EDIT_MODE_LAYOUTS_UPDATED", requestPlace)
    ns:On("PLAYER_ENTERING_WORLD", function() hookViewers(); placeAll(); requestPlace() end)
    ns:On("PLAYER_REGEN_ENABLED", requestPlace)
    -- safety net: a slow check that catches anything the hooks miss
    local wd, acc = CreateFrame("Frame"), 0
    wd:SetScript("OnUpdate", function(_, e)
        acc = acc + e
        if acc < 0.5 then return end
        acc = 0
        if ns.db and ns.db.cooldowns.enabled then hookViewers(); enforce() end
    end)
    -- recast highlight: a tenth of a second, so the expiry border comes on close to the set time
    local rc, racc = CreateFrame("Frame"), 0
    rc:SetScript("OnUpdate", function(_, e)
        racc = racc + e
        if racc < 0.1 then return end
        racc = 0
        if ns.db then updateRecast() end
    end)
    ns:On("PLAYER_SPECIALIZATION_CHANGED", requestPlace)
    ns:On("TRAIT_CONFIG_UPDATED", requestSkin)
    ns:On("PLAYER_TALENT_UPDATE", requestSkin)
end

function CD:Apply()
    if not ns.db then return end
    if not cfg().enabled then
        if started then ns:Print("Cooldown manager takeover disabled: /reload to restore Blizzard's position.") end
        return
    end
    if not started then self:Start() end
    hookViewers()
    placeAll()
    requestSkin()
end
