-- StoryTracker photo mode: frame a shot by hand with the UI hidden, then
-- take it. Shots go through the same capture and log as the automatic
-- ones (screenshots.lua), marked event = "photo", source = "MANUAL".
--
-- Frame mode hides UIParent; the camera still moves, turns and zooms.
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

-- Anything else that shows the UI (Alt+Z, Blizzard's own Esc handling)
-- ends frame mode, so its state and the Esc binding never go stale.
if UIParent and UIParent.HookScript then
    UIParent:HookScript("OnShow", function()
        if shots.frameMode then
            shots.frameMode = false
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
-- Returns the log entry, or nil and "busy" / "unavailable".
function ST:TakePhoto()
    if not (self.db and self.db.screenshotLog and self.db.screenshotSettings) then
        print("StoryTracker: not initialized")
        return nil, "unavailable"
    end
    if shots.lastShotAt and (GetTime() - shots.lastShotAt) < PHOTO_MIN_GAP_SECONDS then
        return nil, "busy"
    end
    local zone = GetZoneText() or ""
    local sub = GetSubZoneText and GetSubZoneText() or ""
    local description = sub ~= "" and (sub .. ", " .. zone) or zone
    -- This also resets the automatic shots' 20 s debounce: the scene has
    -- just been photographed, and two shots in one second share a file name.
    return ST.CaptureScreenshot(PHOTO_EVENT, description, PHOTO_SOURCE, {
        hideUI = true,
        recordHud = true,
        extra = PhotoDetails(),
    })
end

------------------------------------------------------------------------
-- Key bindings (Bindings.xml) and slash commands
------------------------------------------------------------------------

BINDING_HEADER_STORYTRACKER = "StoryTracker"
BINDING_NAME_STORYTRACKER_FRAME = "Photo mode: frame (hide UI)"
BINDING_NAME_STORYTRACKER_PHOTO = "Photo mode: take photo"

function StoryTracker_ToggleFrameMode()
    ST:ToggleFrameMode()
end

function StoryTracker_TakePhoto()
    ST:TakePhoto()
end

-- `word` is "frame" or "photo" (from /storytracker or /st).
function ST:PhotoCommand(word)
    if word == "frame" then
        self:ToggleFrameMode()
    elseif word == "photo" then
        self:TakePhoto()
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
