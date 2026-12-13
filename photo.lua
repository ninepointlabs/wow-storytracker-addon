-- StoryTracker photo mode: frame a shot by hand with the UI hidden, then
-- take it. Shots go through the same capture and log as the automatic
-- ones (screenshots.lua), marked event = "photo", source = "MANUAL".
--
-- Frame mode hides UIParent; the camera still moves, turns and zooms.
-- In frame mode an area can be dragged out with the mouse; WoW always saves
-- the full screen, so the area is logged (crop, as screen fractions) and
-- tools/wowshots.py crops the copy it files.
-- Leaving it (frame key again, Esc, combat, loading screen, logout) always
-- shows the UI again. UIParent parents protected frames, so it is never
-- hidden in combat; PLAYER_REGEN_DISABLED fires just before lockdown, which
-- is the last moment it can be shown again.

local _, ST = ...

local PHOTO_EVENT = ST.PHOTO_EVENT
local PHOTO_SOURCE = "MANUAL"
-- WoW names screenshots by the second; never shoot twice in one second.
local PHOTO_MIN_GAP_SECONDS = 1.1
local ESCAPE_BUTTON = "StoryTrackerFrameModeEscape"
-- A drag smaller than this (fraction of the screen, either side) is a
-- click, which clears the area.
local MIN_AREA_FRACTION = 0.03
-- The area outline is hidden this long before the shot so it isn't in it.
local AREA_HIDE_SECONDS = 0.1
-- If WoW never reports the capture, show the outline again after this long.
local AREA_RESTORE_SECONDS = 3

local shots = ST.shots
local photo = {
    escapeBound = false,     -- our Esc override binding is set
    restorePending = false,  -- UI or binding left to clean up after combat
    hinted = false,          -- frame mode help printed this session
}
ST.photo = photo

local function Locked()
    return InCombatLockdown and InCombatLockdown() or false
end

local function Round1(value)
    return math.floor(value * 10 + 0.5) / 10
end

local function Round4(value)
    return math.floor(value * 10000 + 0.5) / 10000
end

local function Clamp01(value)
    if value < 0 then return 0 end
    if value > 1 then return 1 end
    return value
end

------------------------------------------------------------------------
-- Area selection (drawn above everything, with no parent, so it shows
-- while UIParent is hidden)
------------------------------------------------------------------------

local area = {
    selecting = false,     -- the overlay takes the mouse; drag to select
    dragging = false,
    startX = nil, startY = nil,
    rect = nil,            -- { x, y, w, h }: fractions, top-left origin
    hiddenForShot = false, -- outline hidden while a photo is taken
}
photo.area = area

local overlay = CreateFrame("Frame", "StoryTrackerAreaOverlay")
overlay:SetFrameStrata("FULLSCREEN_DIALOG")
if WorldFrame then overlay:SetAllPoints(WorldFrame) end
overlay:EnableMouse(false)
overlay:Hide()
photo.overlay = overlay

-- Dims the screen while selecting, so it's clear the mouse draws now.
local dim = overlay:CreateTexture(nil, "BACKGROUND")
dim:SetAllPoints(overlay)
dim:SetColorTexture(0, 0, 0, 0.25)
dim:Hide()

local box = CreateFrame("Frame", nil, overlay)
box:Hide()
photo.box = box
local EDGE = 2
for _, edge in ipairs({
    { "TOPLEFT", "TOPRIGHT", nil, EDGE },
    { "BOTTOMLEFT", "BOTTOMRIGHT", nil, EDGE },
    { "TOPLEFT", "BOTTOMLEFT", EDGE, nil },
    { "TOPRIGHT", "BOTTOMRIGHT", EDGE, nil },
}) do
    local line = box:CreateTexture(nil, "OVERLAY")
    line:SetColorTexture(1, 0.82, 0, 0.9)
    line:SetPoint(edge[1], box, edge[1])
    line:SetPoint(edge[2], box, edge[2])
    if edge[3] then line:SetWidth(edge[3]) end
    if edge[4] then line:SetHeight(edge[4]) end
end

-- Cursor as screen fractions, top-left origin (like image pixels).
local function CursorFraction()
    local x, y = GetCursorPosition()
    local scale = overlay:GetEffectiveScale()
    local width, height = overlay:GetWidth(), overlay:GetHeight()
    if not (width and height and width > 0 and height > 0) then return 0, 0 end
    return Clamp01(x / scale / width), Clamp01(1 - y / scale / height)
end

local function RectFrom(x1, y1, x2, y2)
    local left, top = math.min(x1, x2), math.min(y1, y2)
    return { x = left, y = top, w = math.abs(x2 - x1), h = math.abs(y2 - y1) }
end

local function DrawBox(rect)
    local width, height = overlay:GetWidth(), overlay:GetHeight()
    box:ClearAllPoints()
    box:SetPoint("TOPLEFT", overlay, "TOPLEFT", rect.x * width, -rect.y * height)
    box:SetSize(math.max(rect.w * width, 1), math.max(rect.h * height, 1))
    box:Show()
end

local function StopSelecting()
    area.selecting = false
    area.dragging = false
    overlay:EnableMouse(false)
    dim:Hide()
    if area.rect then
        DrawBox(area.rect)
    else
        box:Hide()
        overlay:Hide()
    end
end

-- Forget the area and take the overlay away.
local function ClearArea()
    area.selecting = false
    area.dragging = false
    area.rect = nil
    area.hiddenForShot = false
    overlay:EnableMouse(false)
    dim:Hide()
    box:Hide()
    overlay:Hide()
end

overlay:SetScript("OnMouseDown", function(_, button)
    if not area.selecting then return end
    if button == "RightButton" then
        StopSelecting() -- keep the area there was
        return
    end
    area.dragging = true
    area.startX, area.startY = CursorFraction()
    DrawBox(RectFrom(area.startX, area.startY, area.startX, area.startY))
end)

overlay:SetScript("OnUpdate", function()
    if not area.dragging then return end
    local x, y = CursorFraction()
    DrawBox(RectFrom(area.startX, area.startY, x, y))
end)

overlay:SetScript("OnMouseUp", function(_, button)
    if not area.dragging or button == "RightButton" then return end
    area.dragging = false
    local x, y = CursorFraction()
    local rect = RectFrom(area.startX, area.startY, x, y)
    if rect.w < MIN_AREA_FRACTION or rect.h < MIN_AREA_FRACTION then
        area.rect = nil -- a click: back to full screen
    else
        area.rect = { x = Round4(rect.x), y = Round4(rect.y), w = Round4(rect.w), h = Round4(rect.h) }
    end
    StopSelecting()
end)

------------------------------------------------------------------------
-- Frame mode
------------------------------------------------------------------------

-- Esc while the UI is hidden: a priority override binding clicks this
-- button, which leaves frame mode. It has no parent, so it works while
-- UIParent is hidden. Override bindings can't change in combat; frame mode
-- is left (and the binding cleared) on PLAYER_REGEN_DISABLED, before lockdown.
local escapeButton = CreateFrame("Button", ESCAPE_BUTTON)
if escapeButton.RegisterForClicks then
    escapeButton:RegisterForClicks("AnyUp", "AnyDown")
end
escapeButton:SetScript("OnClick", function()
    -- Fires on key down and up; only the first one does anything.
    if shots.frameMode then ST:ExitFrameMode() end
end)

local function BindEscape()
    if photo.escapeBound or not SetOverrideBindingClick then return end
    SetOverrideBindingClick(escapeButton, true, "ESCAPE", ESCAPE_BUTTON)
    photo.escapeBound = true
end

local function ClearEscape()
    if not photo.escapeBound then return end
    if Locked() then
        photo.restorePending = true
        return
    end
    if ClearOverrideBindings then ClearOverrideBindings(escapeButton) end
    photo.escapeBound = false
end

local function ShowUI()
    if not UIParent or UIParent:IsShown() then return end
    if Locked() then
        photo.restorePending = true
        return
    end
    UIParent:Show()
end

-- Leave frame mode and show the UI. `reason` is printed when given.
-- Returns true if frame mode was on.
function ST:ExitFrameMode(reason)
    if not shots.frameMode then
        -- Still finish any cleanup combat deferred.
        if photo.restorePending and not Locked() then
            photo.restorePending = false
            ClearEscape()
        end
        return false
    end
    shots.frameMode = false
    ClearArea()
    ClearEscape()
    ShowUI()
    if reason then print("StoryTracker frame mode off: " .. reason) end
    return true
end

-- Returns "on", "combat" or "unavailable".
function ST:EnterFrameMode()
    if shots.frameMode then return "on" end
    if not UIParent then return "unavailable" end
    if ST.InCombat() then
        print("StoryTracker: the UI can't be hidden in combat")
        return "combat"
    end
    if not photo.hinted then
        photo.hinted = true
        print("StoryTracker frame mode: UI hidden. Press Esc or your frame key to show it again.")
    end
    shots.frameMode = true
    -- Photo mode owns UIParent from here, even if an automatic shot hid it.
    shots.uiHidden = false
    if UIParent:IsShown() then UIParent:Hide() end
    BindEscape()
    return "on"
end

function ST:ToggleFrameMode()
    if shots.frameMode then
        self:ExitFrameMode()
        return "off"
    end
    return self:EnterFrameMode()
end

-- Start (or stop) dragging out an area to crop to. Turns frame mode on
-- first. Left-drag selects, a click clears, right-click stops selecting.
-- Returns "selecting", "stopped", "combat" or "unavailable".
function ST:SelectArea()
    if area.selecting then
        StopSelecting()
        return "stopped"
    end
    local state = self:EnterFrameMode()
    if state ~= "on" then return state end
    area.selecting = true
    overlay:Show()
    overlay:EnableMouse(true)
    dim:Show()
    return "selecting"
end

function ST:ClearArea()
    ClearArea()
end

-- Anything else that shows the UI (Alt+Z, Blizzard's own Esc handling)
-- ends frame mode, so its state and the Esc binding never go stale.
if UIParent and UIParent.HookScript then
    UIParent:HookScript("OnShow", function()
        if shots.frameMode then
            shots.frameMode = false
            ClearArea()
            ClearEscape()
        end
    end)
end

------------------------------------------------------------------------
-- Shutter
------------------------------------------------------------------------

-- Map ID and player position (percent, 1 decimal). Instances often have
-- no position; then only the map ID (or nothing) is returned.
local function MapPosition()
    if not (C_Map and C_Map.GetBestMapForUnit) then return nil end
    local mapID = C_Map.GetBestMapForUnit("player")
    if not mapID then return nil end
    if not C_Map.GetPlayerMapPosition then return mapID end
    local ok, pos = pcall(C_Map.GetPlayerMapPosition, mapID, "player")
    if not ok or not pos then return mapID end
    local x, y
    if pos.GetXY then x, y = pos:GetXY() else x, y = pos.x, pos.y end
    if not (x and y) or (x == 0 and y == 0) then return mapID end
    return mapID, Round1(x * 100), Round1(y * 100)
end

local function PhotoDetails()
    local mapID, x, y = MapPosition()
    local details = { mapID = mapID, x = x, y = y }
    if UnitExists and UnitExists("target") then
        details.target = UnitName("target")
    end
    if GetGameTime then
        local hours, minutes = GetGameTime()
        if hours and minutes then
            details.gameTime = string.format("%02d:%02d", hours, minutes)
        end
    end
    return details
end

-- Take a photo. With frame mode on the UI is already hidden; otherwise it
-- is hidden just for the shot. In combat it can't be hidden, so the shot
-- is taken with the HUD showing (logged hud = "shown").
local function Shoot(crop)
    local zone = GetZoneText() or ""
    local sub = GetSubZoneText and GetSubZoneText() or ""
    local description = sub ~= "" and (sub .. ", " .. zone) or zone
    local extra = PhotoDetails()
    if crop then extra.crop = { x = crop.x, y = crop.y, w = crop.w, h = crop.h } end
    -- This also resets the automatic shots' 20 s debounce: the scene has
    -- just been photographed, and two shots in one second share a file name.
    return ST.CaptureScreenshot(PHOTO_EVENT, description, PHOTO_SOURCE, {
        hideUI = true,
        recordHud = true,
        extra = extra,
    })
end

local function ShowAreaAgain()
    if not area.hiddenForShot then return end
    area.hiddenForShot = false
    if area.rect and shots.frameMode then overlay:Show() end
end

-- Returns the log entry; nil and "queued" when an area outline has to go
-- first (the entry is logged a moment later); or nil and "busy" /
-- "unavailable".
function ST:TakePhoto()
    if not (self.db and self.db.screenshotLog and self.db.screenshotSettings) then
        print("StoryTracker: not initialized")
        return nil, "unavailable"
    end
    if photo.queued or (shots.lastShotAt and (GetTime() - shots.lastShotAt) < PHOTO_MIN_GAP_SECONDS) then
        return nil, "busy"
    end
    if area.selecting then StopSelecting() end
    local crop = shots.frameMode and area.rect or nil
    if not (crop and overlay:IsShown()) then
        return Shoot(crop)
    end
    -- Give the client a frame without the outline before capturing.
    overlay:Hide()
    area.hiddenForShot = true
    photo.queued = true
    C_Timer.After(AREA_HIDE_SECONDS, function()
        photo.queued = false
        -- Combat in between ended frame mode (and the area): full screen.
        Shoot(shots.frameMode and crop or nil)
        C_Timer.After(AREA_RESTORE_SECONDS, ShowAreaAgain)
    end)
    return nil, "queued"
end

------------------------------------------------------------------------
-- Key bindings (Bindings.xml) and slash commands
------------------------------------------------------------------------

BINDING_HEADER_STORYTRACKER = "StoryTracker"
BINDING_NAME_STORYTRACKER_FRAME = "Photo mode: frame (hide UI)"
BINDING_NAME_STORYTRACKER_PHOTO = "Photo mode: take photo"
BINDING_NAME_STORYTRACKER_AREA = "Photo mode: select area (drag)"

function StoryTracker_ToggleFrameMode()
    ST:ToggleFrameMode()
end

function StoryTracker_TakePhoto()
    ST:TakePhoto()
end

function StoryTracker_SelectArea()
    ST:SelectArea()
end

-- `word` is "frame", "photo", "area" or "area clear" (from /storytracker or /st).
function ST:PhotoCommand(word)
    if word == "frame" then
        self:ToggleFrameMode()
    elseif word == "photo" then
        self:TakePhoto()
    elseif word == "area" then
        self:SelectArea()
    elseif word == "area clear" then
        self:ClearArea()
        print("StoryTracker: photo area cleared, photos are full screen")
    end
end

-- /st as a short alias, only if no other addon (or the game) uses it.
-- Checked at PLAYER_LOGIN, when every addon has loaded.
local function SlashTaken(command)
    for key, value in pairs(_G) do
        if type(key) == "string" and type(value) == "string"
            and key:find("^SLASH_") and value:lower() == command then
            return true
        end
    end
    return false
end

function ST:RegisterShortSlash()
    if SLASH_STORYTRACKER2 then return SLASH_STORYTRACKER2 == "/st" end
    if SlashTaken("/st") then return false end
    SLASH_STORYTRACKER2 = "/st"
    return true
end

------------------------------------------------------------------------
-- Events: the UI always comes back
------------------------------------------------------------------------

local photoFrame = CreateFrame("Frame")
local photoEvents = {}

function photoEvents.PLAYER_REGEN_DISABLED()
    ST:ExitFrameMode("entering combat")
end

function photoEvents.PLAYER_REGEN_ENABLED()
    if not photo.restorePending then return end
    photo.restorePending = false
    if not shots.frameMode then
        ClearEscape()
        ShowUI()
    end
end

function photoEvents.LOADING_SCREEN_ENABLED() ST:ExitFrameMode() end
photoEvents.PLAYER_LEAVING_WORLD = photoEvents.LOADING_SCREEN_ENABLED
photoEvents.PLAYER_ENTERING_WORLD = photoEvents.LOADING_SCREEN_ENABLED
photoEvents.PLAYER_LOGOUT = photoEvents.LOADING_SCREEN_ENABLED

photoEvents.SCREENSHOT_SUCCEEDED = ShowAreaAgain
photoEvents.SCREENSHOT_FAILED = ShowAreaAgain

function photoEvents.PLAYER_LOGIN()
    ST:RegisterShortSlash()
end

photoFrame:SetScript("OnEvent", function(_, event, ...)
    local ok, err = pcall(photoEvents[event], ...)
    if not ok and ST.debug then
        print("|cffff6060StoryTracker photo mode error|r in " .. event .. ": " .. tostring(err))
    end
end)

for event in pairs(photoEvents) do
    pcall(photoFrame.RegisterEvent, photoFrame, event)
end
