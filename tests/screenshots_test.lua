-- Plain-Lua checks for auto-screenshots: event mapping, debounce, merge,
-- timer conditions, new-zone tracking, log shape and 30-day trim; and for
-- photo mode: frame mode on/off/Esc/combat/loading/logout, the shutter with
-- and without frame mode and in combat, photo log fields, pruning exemption,
-- and dragging out a crop area.
-- Run from the repo root: lua tests/screenshots_test.lua
local out = {}
print = function(s) table.insert(out, tostring(s)) end -- luacheck: ignore

-- Clocks: GetTime() is monotonic seconds, time() is epoch seconds.
local clock = 1000
local epoch = 1798380000 -- 2026-12-27-ish; exact value doesn't matter
GetTime = function() return clock end
local realDate = os.date
time = function() return epoch end
date = function(fmt, t) return realDate(fmt, t or epoch) end

-- C_Timer: callbacks run when the test advances the clock.
local timers = {}
local tickers = {}
C_Timer = {
    After = function(delay, fn) table.insert(timers, { at = clock + delay, fn = fn }) end,
    NewTicker = function(interval, fn)
        local t = { interval = interval, fn = fn, Cancel = function(self) self.cancelled = true end }
        table.insert(tickers, t)
        return t
    end,
}
local function Advance(seconds)
    local target = clock + seconds
    while true do
        table.sort(timers, function(a, b) return a.at < b.at end)
        local nextTimer = timers[1]
        if not nextTimer or nextTimer.at > target then break end
        table.remove(timers, 1)
        clock = nextTimer.at
        nextTimer.fn()
    end
    clock = target
end

local shotsTaken = 0
Screenshot = function() shotsTaken = shotsTaken + 1 end

local combat, afk = false, false
InCombatLockdown = function() return combat end
UnitAffectingCombat = function() return combat end
UnitIsAFK = function() return afk end

local zone, subzone = "Elwynn Forest", "Goldshire"
GetZoneText = function() return zone end
GetSubZoneText = function() return subzone end
GetCVar = function(name) if name == "screenshotFormat" then return "jpeg" end end
local targetName = nil
UnitName = function(unit)
    if unit == "target" then return targetName end
    return "Tim"
end
UnitExists = function(unit) return unit == "target" and targetName ~= nil end
local mapID, mapPos = 1429, { 0.42345, 0.6789 }
C_Map = {
    GetBestMapForUnit = function() return mapID end,
    GetPlayerMapPosition = function()
        if not mapPos then return nil end
        return { GetXY = function() return mapPos[1], mapPos[2] end }
    end,
}
local gameHours, gameMinutes = 7, 5
GetGameTime = function() return gameHours, gameMinutes end
local overrides = {}
SetOverrideBindingClick = function(_, _, key, button)
    assert(not combat, "override binding set in combat")
    overrides[key] = button
end
ClearOverrideBindings = function()
    assert(not combat, "override bindings cleared in combat")
    overrides = {}
end
GetRealmName = function() return "Wyrmrest Accord" end
UnitClass = function() return "Warrior", "WARRIOR" end
UnitRace = function() return "Human", "Human" end
UnitLevel = function() return 12 end
UnitFactionGroup = function() return "Alliance" end
GetGuildInfo = function() return nil end

local uiShown = true
local onShowHooks = {}
UIParent = {
    IsShown = function() return uiShown end,
    Hide = function() assert(not combat, "UIParent hidden in combat"); uiShown = false end,
    Show = function()
        assert(not combat, "UIParent shown in combat")
        local was = uiShown
        uiShown = true
        if not was then for _, fn in ipairs(onShowHooks) do fn() end end
    end,
    HookScript = function(_, script, fn) if script == "OnShow" then table.insert(onShowHooks, fn) end end,
}

-- Frames and textures: enough of the widget API for photo.lua's overlay.
-- Every frame is 1000 x 500 at scale 1, so cursor pixels map to fractions.
local function NewRegion()
    local r = { shown = true, points = {} }
    r.Show = function(self) self.shown = true end
    r.Hide = function(self) self.shown = false end
    r.IsShown = function(self) return self.shown end
    r.SetPoint = function(self, ...) table.insert(self.points, { ... }) end
    r.ClearAllPoints = function(self) self.points = {} end
    r.SetAllPoints = function() end
    r.SetSize = function(self, w, h) self.width, self.height = w, h end
    r.SetWidth = function(self, w) self.width = w end
    r.SetHeight = function(self, h) self.height = h end
    r.SetColorTexture = function() end
    return r
end
local cursorX, cursorY = 0, 0
GetCursorPosition = function() return cursorX, cursorY end
WorldFrame = NewRegion()

local frames = {}
CreateFrame = function()
    local f = NewRegion()
    f.events = {}
    f.SetFrameStrata = function() end
    f.EnableMouse = function(self, on) self.mouse = on end
    f.CreateTexture = function() return NewRegion() end
    f.GetWidth = function() return 1000 end
    f.GetHeight = function() return 500 end
    f.GetEffectiveScale = function() return 1 end
    f.RegisterEvent = function(self, e) self.events[e] = true end
    f.UnregisterEvent = function(self, e) self.events[e] = nil end
    f.scripts = {}
    f.SetScript = function(self, name, fn) self.scripts[name] = fn; self.onEvent = fn end
    table.insert(frames, f)
    return f
end
SlashCmdList = {}

local ST = {}
assert(loadfile("core.lua"))("StoryTracker", ST)
assert(loadfile("screenshots.lua"))("StoryTracker", ST)
assert(loadfile("photo.lua"))("StoryTracker", ST)
local coreFrame, shotFrame = frames[1], frames[2]
local escapeButton
for _, f in ipairs(frames) do if f.scripts.OnClick then escapeButton = f end end
local photoFrame = frames[#frames]
local overlay, box = ST.photo.overlay, ST.photo.box

-- Existing SavedVariables: an old log entry and a zone already on record.
StoryTrackerDB = {
    screenshotLog = {
        { time = epoch - 31 * 86400, event = "quest", description = "too old" },
        { time = epoch - 29 * 86400, event = "quest", description = "keep me" },
    },
    characters = {
        ["Tim-WyrmrestAccord"] = {
            events = { { type = "ZONE_CHANGED_NEW_AREA", data = { zone = "Westfall" } } },
            sessions = {},
        },
    },
}
coreFrame.onEvent(coreFrame, "ADDON_LOADED", "StoryTracker")

local log = StoryTrackerDB.screenshotLog
local settings = StoryTrackerDB.screenshotSettings
local checks = 0
local function eq(actual, expected, what)
    checks = checks + 1
    assert(actual == expected, what .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual))
end

-- Defaults and trim on load.
eq(settings.enabled, true, "enabled default")
eq(settings.hideUI, false, "hideUI default")
eq(settings.timer, true, "timer default")
eq(settings.timerMinutes, 15, "timer minutes default")
for _, key in ipairs(ST.SCREENSHOT_EVENTS) do eq(settings.events[key], true, key .. " default") end
eq(#log, 1, "old entry trimmed on load")
eq(log[1].description, "keep me", "recent entry kept")
eq(#tickers, 1, "timer started")
eq(tickers[1].interval, 900, "timer interval seconds")
eq(shotFrame.events.SCREENSHOT_SUCCEEDED, true, "shot frame registered")

-- Quest turn-in: shot after the delay, not before; logged with full shape.
ST:RecordEvent("QUEST_COMPLETED", { questName = "The Fargodeep Mine", questID = 62 })
eq(shotsTaken, 0, "no shot before delay")
Advance(1)
eq(shotsTaken, 1, "quest shot taken")
local e = log[#log]
eq(e.event, "quest", "log event")
eq(e.source, "QUEST_COMPLETED", "log source")
eq(e.description, "The Fargodeep Mine", "log description")
eq(e.zone, "Elwynn Forest", "log zone")
eq(e.subzone, "Goldshire", "log subzone")
eq(e.character, "Tim-WyrmrestAccord", "log character")
eq(e.name, "Tim", "log name")
eq(e.realm, "WyrmrestAccord", "log realm")
eq(e.level, 12, "log level")
eq(e.time, epoch, "log time")
eq(e.stamp, realDate("%m%d%y_%H%M%S", epoch), "log stamp")
eq(e.file, "WoWScrnShot_" .. e.stamp .. ".jpg", "log file")
eq(e.date, realDate("%Y-%m-%d %H:%M:%S", epoch), "log date")

-- Debounce: another moment within 20 s is dropped, after 20 s it fires.
Advance(5)
eq(ST:RequestScreenshot("boss", "Hogger", "DUNGEON_BOSS_KILLED"), "debounced", "debounced inside 20 s")
Advance(15)
ST:RecordEvent("PLAYER_LEVEL_UP", { level = 13 })
Advance(1)
eq(shotsTaken, 2, "level-up shot after debounce window")
eq(log[#log].description, "Reached level 13", "level-up description")

-- Two moments inside the delay: one shot, labelled with the bigger one.
Advance(30)
ST:RecordEvent("QUEST_COMPLETED", { questName = "Report to Goldshire" })
ST:RecordEvent("PLAYER_LEVEL_UP", { level = 14 })
Advance(1)
eq(shotsTaken, 3, "merged into one shot")
eq(log[#log].event, "levelup", "merged shot uses higher priority")

-- Routine records don't trigger shots; story moments do.
Advance(30)
ST:RecordEvent("PLAYER_MONEY", { delta = 50000 })
ST:RecordEvent("CHAT_MSG_LOOT", { itemName = "Blue Thing", quality = 3 })
ST:RecordEvent("UPDATE_FACTION", { faction = "Stormwind", change = "discovered" })
Advance(1)
eq(shotsTaken, 3, "routine records ignored")
ST:RecordEvent("NOTABLE_KILL", { name = "Mother Fang", classification = "rare" })
Advance(1)
eq(shotsTaken, 4, "story moment shot")
eq(log[#log].description, "Killed Mother Fang (rare)", "story description")
eq(log[#log].source, "NOTABLE_KILL", "story source")

-- Boss kill and achievement.
Advance(30)
ST:RecordEvent("DUNGEON_BOSS_KILLED", { bossName = "Edwin VanCleef", instanceName = "The Deadmines" })
Advance(1)
eq(log[#log].description, "Edwin VanCleef (The Deadmines)", "boss description")
Advance(30)
ST:RecordEvent("ACHIEVEMENT_EARNED", { achievementName = "Level 10", alreadyEarned = true })
Advance(1)
eq(shotsTaken, 5, "already-earned achievement ignored")
ST:RecordEvent("ACHIEVEMENT_EARNED", { achievementName = "Level 20" })
Advance(1)
eq(shotsTaken, 6, "achievement shot")

-- New zones: first visit only; zones already on record don't count.
Advance(30)
ST:RecordEvent("ZONE_CHANGED_NEW_AREA", { zone = "Westfall" })
Advance(1)
eq(shotsTaken, 6, "zone from history is not new")
ST:RecordEvent("ZONE_CHANGED_NEW_AREA", { zone = "Redridge Mountains" })
Advance(1)
eq(shotsTaken, 7, "new zone shot")
eq(ST.char.visitedZones["Redridge Mountains"], true, "visited zone saved")
Advance(30)
ST:RecordEvent("ZONE_CHANGED_NEW_AREA", { zone = "Redridge Mountains" })
Advance(1)
eq(shotsTaken, 7, "revisit not shot")

-- Loading screen: the shot waits until it's over.
Advance(30)
shotFrame.onEvent(shotFrame, "LOADING_SCREEN_ENABLED")
ST:RecordEvent("ZONE_CHANGED_NEW_AREA", { zone = "Duskwood" })
Advance(3)
eq(shotsTaken, 7, "no shot during loading screen")
shotFrame.onEvent(shotFrame, "LOADING_SCREEN_DISABLED")
Advance(1)
eq(shotsTaken, 8, "shot after loading screen")

-- Timer: skipped in combat, AFK, or loading; otherwise shoots.
Advance(30)
combat = true
eq(ST:TimedScreenshot(), "skipped", "timer skipped in combat")
combat = false
afk = true
eq(ST:TimedScreenshot(), "skipped", "timer skipped while AFK")
afk = false
shotFrame.onEvent(shotFrame, "LOADING_SCREEN_ENABLED")
eq(ST:TimedScreenshot(), "skipped", "timer skipped while loading")
shotFrame.onEvent(shotFrame, "LOADING_SCREEN_DISABLED")
tickers[#tickers].fn()
Advance(1)
eq(shotsTaken, 9, "timer shot")
eq(log[#log].event, "timer", "timer event")
eq(log[#log].description, "Goldshire, Elwynn Forest", "timer description")

-- Hide UI: hidden around the shot out of combat, restored on success.
SlashCmdList.STORYTRACKER("shots hideui on")
eq(settings.hideUI, true, "hideui set")
Advance(30)
ST:RecordEvent("PLAYER_LEVEL_UP", { level = 15 })
Advance(0.8)
eq(uiShown, false, "UI hidden for shot")
Advance(0.2)
eq(shotsTaken, 10, "hidden-UI shot taken")
shotFrame.onEvent(shotFrame, "SCREENSHOT_SUCCEEDED")
eq(uiShown, true, "UI restored")
-- In combat the UI is left alone (UIParent asserts if touched).
Advance(30)
combat = true
ST:RecordEvent("DUNGEON_BOSS_KILLED", { bossName = "Ragnaros" })
Advance(1)
eq(shotsTaken, 11, "combat shot taken")
eq(uiShown, true, "UI untouched in combat")
combat = false
shotFrame.onEvent(shotFrame, "SCREENSHOT_FAILED")
eq(log[#log].failed, true, "failed shot flagged")

-- Settings via slash command.
SlashCmdList.STORYTRACKER("shots quest off")
eq(settings.events.quest, false, "quest toggle off")
Advance(30)
ST:RecordEvent("QUEST_COMPLETED", { questName = "Ignored" })
Advance(1)
eq(shotsTaken, 11, "disabled event not shot")
SlashCmdList.STORYTRACKER("shots timer 5")
eq(settings.timerMinutes, 5, "timer minutes set")
eq(tickers[#tickers].interval, 300, "ticker restarted with new interval")
eq(tickers[#tickers - 1].cancelled, true, "old ticker cancelled")
SlashCmdList.STORYTRACKER("shots timer 500")
eq(settings.timerMinutes, 5, "out-of-range interval rejected")
SlashCmdList.STORYTRACKER("shots timer off")
eq(settings.timer, false, "timer off")
eq(tickers[#tickers].cancelled, true, "ticker cancelled when timer off")
SlashCmdList.STORYTRACKER("shots off")
eq(settings.enabled, false, "master off")
eq(ST:RequestScreenshot("boss", "x"), "disabled", "nothing shot when off")
SlashCmdList.STORYTRACKER("shots on ")
eq(settings.enabled, true, "master on (trailing space)")
SlashCmdList.STORYTRACKER("shots")
assert(table.concat(out, "\n"):find("StoryTracker screenshots: on", 1, true), "status printed")

-- 30-day trim as time passes.
epoch = epoch + 31 * 86400
Advance(30)
ST:RecordEvent("PLAYER_LEVEL_UP", { level = 16 })
Advance(1)
eq(#log, 1, "log trimmed to last 30 days on add")
eq(log[1].description, "Reached level 16", "only the new entry remains")

-- A screenshot error must not stop the event being recorded.
local realOnStoryEvent = ST.OnStoryEvent
ST.OnStoryEvent = function() error("boom") end
local before = #ST.char.events
local record = ST:RecordEvent("QUEST_COMPLETED", { questName = "Unaffected" })
eq(#ST.char.events, before + 1, "event recorded")
eq(record and record.type, "QUEST_COMPLETED", "record returned")
ST.OnStoryEvent = realOnStoryEvent


------------------------------------------------------------------------
-- Photo mode
------------------------------------------------------------------------
local function Printed(text) return table.concat(out, "\n"):find(text, 1, true) ~= nil end
local function PressEscape()
    eq(overrides.ESCAPE, "StoryTrackerFrameModeEscape", "Esc bound to the exit button")
    escapeButton.scripts.OnClick(escapeButton, "LeftButton", true)  -- key down
    escapeButton.scripts.OnClick(escapeButton, "LeftButton", false) -- key up
end
SlashCmdList.STORYTRACKER("shots hideui off")
eq(settings.hideUI, false, "hideui off for photo tests")
eq(photoFrame.events.PLAYER_REGEN_DISABLED, true, "photo frame registered")
eq(BINDING_HEADER_STORYTRACKER, "StoryTracker", "binding header")
eq(type(StoryTracker_ToggleFrameMode), "function", "frame binding function")
eq(type(StoryTracker_TakePhoto), "function", "photo binding function")

-- Frame mode on and off via the slash command; Esc not bound when off.
Advance(30)
SlashCmdList.STORYTRACKER("frame")
eq(ST.shots.frameMode, true, "frame mode on")
eq(uiShown, false, "frame mode hides the UI")
assert(Printed("Press Esc"), "frame mode hint printed")
SlashCmdList.STORYTRACKER("frame")
eq(ST.shots.frameMode, false, "frame mode off")
eq(uiShown, true, "UI back after frame mode")
eq(overrides.ESCAPE, nil, "Esc binding cleared")

-- Shutter in frame mode: immediate shot, UI stays hidden, full log entry.
targetName = "Hogger"
StoryTracker_ToggleFrameMode()
local shotsBefore, logBefore = shotsTaken, #log
local entry = ST:TakePhoto()
eq(shotsTaken, shotsBefore + 1, "photo taken at once in frame mode")
eq(#log, logBefore + 1, "photo logged")
eq(log[#log], entry, "TakePhoto returns the entry")
eq(entry.event, "photo", "photo event")
eq(entry.source, "MANUAL", "photo source")
eq(entry.hud, "hidden", "photo hud hidden in frame mode")
eq(entry.x, 42.3, "photo x percent, 1 decimal")
eq(entry.y, 67.9, "photo y percent, 1 decimal")
eq(entry.mapID, 1429, "photo mapID")
eq(entry.target, "Hogger", "photo target")
eq(entry.gameTime, "07:05", "photo game time HH:MM")
eq(entry.description, "Goldshire, Elwynn Forest", "photo description")
eq(entry.zone, "Elwynn Forest", "photo zone")
eq(entry.subzone, "Goldshire", "photo subzone")
eq(entry.character, "Tim-WyrmrestAccord", "photo character")
eq(entry.name, "Tim", "photo name")
eq(entry.level, 12, "photo level")
eq(entry.file, "WoWScrnShot_" .. entry.stamp .. ".jpg", "photo file")
shotFrame.onEvent(shotFrame, "SCREENSHOT_SUCCEEDED")
eq(uiShown, false, "UI still hidden after the shot in frame mode")
assert(Printed("StoryTracker photo saved: " .. entry.file), "photo saved message")

-- Two presses inside a second: the second is refused (same file name).
local again, why = ST:TakePhoto()
eq(again, nil, "second photo in the same second refused")
eq(why, "busy", "refused as busy")
eq(shotsTaken, shotsBefore + 1, "no extra shot")

-- A photo resets the automatic shots' debounce.
eq(ST:RequestScreenshot("boss", "Hogger", "DUNGEON_BOSS_KILLED"), "debounced", "auto shot debounced after a photo")

-- Esc leaves frame mode and shows the UI.
PressEscape()
eq(ST.shots.frameMode, false, "Esc leaves frame mode")
eq(uiShown, true, "Esc shows the UI")
eq(overrides.ESCAPE, nil, "Esc binding cleared after Esc")

-- Shutter without frame mode (hide UI setting off): hidden just for the shot.
Advance(2)
targetName = nil
mapPos = nil -- e.g. inside an instance: map ID but no position
shotsBefore = shotsTaken
StoryTracker_TakePhoto()
entry = log[#log]
eq(uiShown, false, "UI hidden for a photo outside frame mode")
eq(shotsTaken, shotsBefore, "shot waits a frame for the UI to go")
Advance(0.1)
eq(shotsTaken, shotsBefore + 1, "photo taken")
eq(entry.hud, "hidden", "photo hud hidden")
eq(entry.x, nil, "no x without a position")
eq(entry.y, nil, "no y without a position")
eq(entry.mapID, 1429, "map ID still logged")
eq(entry.target, nil, "no target")
shotFrame.onEvent(shotFrame, "SCREENSHOT_SUCCEEDED")
eq(uiShown, true, "UI restored after the photo")
mapPos = { 0.5, 0.25 }

-- Shutter in combat: taken with the HUD showing; the UI is never touched.
Advance(2)
combat = true
shotsBefore = shotsTaken
entry = ST:TakePhoto()
eq(shotsTaken, shotsBefore + 1, "photo taken in combat")
eq(entry.hud, "shown", "photo hud shown in combat")
eq(uiShown, true, "UI untouched in combat")
eq(entry.x, 50, "x in combat")

-- Frame mode can't start in combat.
eq(ST:ToggleFrameMode(), "combat", "frame mode refused in combat")
eq(ST.shots.frameMode, false, "frame mode stays off in combat")
eq(uiShown, true, "UI stays shown in combat")
combat = false

-- Entering combat in frame mode: UI back before lockdown, Esc unbound.
ST:ToggleFrameMode()
eq(uiShown, false, "frame mode on before combat")
photoFrame.onEvent(photoFrame, "PLAYER_REGEN_DISABLED") -- fires before lockdown
shotFrame.onEvent(shotFrame, "PLAYER_REGEN_DISABLED")
combat = true
eq(ST.shots.frameMode, false, "combat leaves frame mode")
eq(uiShown, true, "combat shows the UI")
eq(overrides.ESCAPE, nil, "combat clears the Esc binding")
assert(Printed("frame mode off: entering combat"), "combat exit message")
combat = false
photoFrame.onEvent(photoFrame, "PLAYER_REGEN_ENABLED")

-- Lockdown already on when frame mode ends: cleanup waits for combat end.
ST:ToggleFrameMode()
combat = true
eq(ST:ExitFrameMode(), true, "exit in lockdown")
eq(uiShown, false, "UI not shown during lockdown")
eq(ST.photo.restorePending, true, "restore deferred")
combat = false
photoFrame.onEvent(photoFrame, "PLAYER_REGEN_ENABLED")
eq(uiShown, true, "UI shown after combat")
eq(overrides.ESCAPE, nil, "Esc binding cleared after combat")
eq(ST.photo.restorePending, false, "nothing left pending")

-- Loading screens, leaving the world and logout all end frame mode.
for _, event in ipairs({ "LOADING_SCREEN_ENABLED", "PLAYER_LEAVING_WORLD", "PLAYER_ENTERING_WORLD", "PLAYER_LOGOUT" }) do
    ST:ToggleFrameMode()
    eq(uiShown, false, "frame mode on before " .. event)
    photoFrame.onEvent(photoFrame, event)
    eq(ST.shots.frameMode, false, event .. " leaves frame mode")
    eq(uiShown, true, event .. " shows the UI")
    eq(overrides.ESCAPE, nil, event .. " clears the Esc binding")
end

-- Something else showing the UI (Alt+Z) ends frame mode cleanly.
ST:ToggleFrameMode()
UIParent:Show()
eq(ST.shots.frameMode, false, "external show ends frame mode")
eq(overrides.ESCAPE, nil, "external show clears the Esc binding")

-- An automatic shot's UI restore never breaks frame mode.
SlashCmdList.STORYTRACKER("shots hideui on")
Advance(30)
ST:RecordEvent("PLAYER_LEVEL_UP", { level = 17 })
Advance(0.8)
eq(uiShown, false, "auto shot hid the UI")
ST:ToggleFrameMode()
Advance(0.2)
shotFrame.onEvent(shotFrame, "SCREENSHOT_SUCCEEDED")
Advance(5)
eq(uiShown, false, "auto shot restore leaves frame mode alone")
eq(log[#log].event, "levelup", "auto shot keeps its own event")
eq(log[#log].hud, nil, "auto shots get no hud field")
ST:ToggleFrameMode()
eq(uiShown, true, "frame mode off shows the UI")
SlashCmdList.STORYTRACKER("shots hideui off")

-- Pruning: photos are kept however old; story shots still go after 30 days.
local photoCount = 0
for _, e in ipairs(log) do if e.event == "photo" then photoCount = photoCount + 1 end end
eq(photoCount, 3, "three photos logged")
epoch = epoch + 400 * 86400
Advance(30)
ST:RecordEvent("PLAYER_LEVEL_UP", { level = 18 })
Advance(1)
local kept, others = 0, 0
for _, e in ipairs(log) do
    if e.event == "photo" then kept = kept + 1 else others = others + 1 end
end
eq(kept, 3, "photos survive pruning")
eq(others, 1, "old story shots pruned, new one kept")
eq(log[#log].description, "Reached level 18", "new story shot last")
ST:TrimScreenshotLog()
eq(#log, 4, "trim on load keeps photos too")

-- Area: drag out a rectangle in frame mode; the photo logs it as a crop.
local function Drag(x1, y1, x2, y2, button)
    cursorX, cursorY = x1, y1
    overlay.scripts.OnMouseDown(overlay, button or "LeftButton")
    cursorX, cursorY = x2, y2
    overlay.scripts.OnUpdate(overlay)
    overlay.scripts.OnMouseUp(overlay, button or "LeftButton")
end
local function Shown(region) return region.shown end
local area = ST.photo.area
eq(Shown(overlay), false, "no overlay at start")
eq(BINDING_NAME_STORYTRACKER_AREA ~= nil, true, "area binding name")

combat = true
eq(ST:SelectArea(), "combat", "area refused in combat")
eq(Shown(overlay), false, "no overlay in combat")
combat = false

eq(ST:SelectArea(), "selecting", "area selection starts")
eq(ST.shots.frameMode, true, "area selection turns frame mode on")
eq(uiShown, false, "UI hidden while selecting")
eq(Shown(overlay), true, "overlay shown while selecting")
eq(overlay.mouse, true, "overlay takes the mouse while selecting")

-- Cursor pixels are bottom-left origin; the crop is top-left fractions.
cursorX, cursorY = 100, 400
overlay.scripts.OnMouseDown(overlay, "LeftButton")
cursorX, cursorY = 600, 150
overlay.scripts.OnUpdate(overlay)
eq(box.width, 500, "box follows the drag (width)")
eq(box.height, 250, "box follows the drag (height)")
overlay.scripts.OnMouseUp(overlay, "LeftButton")
eq(area.selecting, false, "selection ends on mouse up")
eq(overlay.mouse, false, "mouse back to the camera after selecting")
eq(Shown(overlay), true, "outline stays up")
eq(Shown(box), true, "box shown")
eq(area.rect.x, 0.1, "crop x")
eq(area.rect.y, 0.2, "crop y")
eq(area.rect.w, 0.5, "crop w")
eq(area.rect.h, 0.5, "crop h")

-- The shutter hides the outline, waits a frame, then shoots with the crop.
Advance(30)
shotsBefore, logBefore = shotsTaken, #log
local queued, state = ST:TakePhoto()
eq(queued, nil, "area photo is queued")
eq(state, "queued", "queued state")
eq(Shown(overlay), false, "outline hidden for the shot")
eq(shotsTaken, shotsBefore, "no shot until the outline is gone")
local busy, busyState = ST:TakePhoto()
eq(busyState, "busy", "second press while queued is busy")
Advance(0.1)
eq(shotsTaken, shotsBefore + 1, "area photo taken")
eq(#log, logBefore + 1, "area photo logged once")
entry = log[#log]
eq(entry.event, "photo", "area photo event")
eq(entry.hud, "hidden", "area photo hud")
eq(entry.crop.x, 0.1, "logged crop x")
eq(entry.crop.y, 0.2, "logged crop y")
eq(entry.crop.w, 0.5, "logged crop w")
eq(entry.crop.h, 0.5, "logged crop h")
eq(Shown(overlay), false, "outline still hidden until the capture is done")
photoFrame.onEvent(photoFrame, "SCREENSHOT_SUCCEEDED")
shotFrame.onEvent(shotFrame, "SCREENSHOT_SUCCEEDED")
eq(Shown(overlay), true, "outline back after the shot")
eq(uiShown, false, "UI still hidden (frame mode)")

-- Right-click while selecting keeps the area; a click clears it.
ST:SelectArea()
Drag(0, 0, 0, 0, "RightButton")
eq(area.selecting, false, "right-click stops selecting")
eq(area.rect and area.rect.w, 0.5, "right-click keeps the area")
ST:SelectArea()
Drag(300, 300, 305, 302)
eq(area.rect, nil, "a click clears the area")
eq(Shown(overlay), false, "no outline without an area")
Advance(2)
entry = ST:TakePhoto()
eq(entry and entry.crop, nil, "full-screen photo has no crop")

-- Shutter while still selecting: selection ends, the area is used.
ST:SelectArea()
Drag(0, 500, 500, 0)
ST:SelectArea()
eq(area.selecting, true, "selecting again")
Advance(2)
ST:TakePhoto()
eq(area.selecting, false, "shutter ends selecting")
Advance(0.1)
eq(log[#log].crop.w, 0.5, "previous area used")
photoFrame.onEvent(photoFrame, "SCREENSHOT_SUCCEEDED")

-- Leaving frame mode (Esc) or combat forgets the area.
PressEscape()
eq(area.rect, nil, "Esc clears the area")
eq(Shown(overlay), false, "Esc hides the outline")
eq(uiShown, true, "Esc shows the UI")
ST:SelectArea()
Drag(0, 500, 500, 0)
photoFrame.onEvent(photoFrame, "PLAYER_REGEN_DISABLED")
eq(area.rect, nil, "combat clears the area")
eq(Shown(overlay), false, "combat hides the outline")
eq(uiShown, true, "combat shows the UI")
photoFrame.onEvent(photoFrame, "PLAYER_REGEN_ENABLED")

-- Combat between the shutter and the capture: shot taken without a crop.
ST:SelectArea()
Drag(0, 500, 500, 0)
Advance(2)
eq(select(2, ST:TakePhoto()), "queued", "area photo queued before combat")
photoFrame.onEvent(photoFrame, "PLAYER_REGEN_DISABLED")
combat = true
shotsBefore = shotsTaken
Advance(0.1)
eq(shotsTaken, shotsBefore + 1, "queued photo still taken in combat")
eq(log[#log].crop, nil, "no crop once combat ended frame mode")
eq(log[#log].hud, "shown", "HUD shown in that shot")
combat = false
photoFrame.onEvent(photoFrame, "PLAYER_REGEN_ENABLED")
photoFrame.onEvent(photoFrame, "SCREENSHOT_SUCCEEDED")
eq(Shown(overlay), false, "no outline after combat")
Advance(5)

-- Slash commands.
SlashCmdList.STORYTRACKER("area")
eq(area.selecting, true, "/storytracker area selects")
Drag(0, 500, 500, 0)
SlashCmdList.STORYTRACKER("area  clear")
eq(area.rect, nil, "/storytracker area clear")
eq(ST.shots.frameMode, true, "area clear keeps frame mode")
SlashCmdList.STORYTRACKER("frame")
eq(uiShown, true, "frame mode off")

-- /st: registered only when nobody else uses it.
SLASH_STORYTRACKER2 = nil
SLASH_OTHERADDON1 = "/ST"
eq(ST:RegisterShortSlash(), false, "/st taken: not registered")
eq(SLASH_STORYTRACKER2, nil, "no alias when taken")
SLASH_OTHERADDON1 = nil
photoFrame.onEvent(photoFrame, "PLAYER_LOGIN")
eq(SLASH_STORYTRACKER2, "/st", "/st registered when free")
eq(SLASH_STORYTRACKER1, "/storytracker", "main command kept")

io.stdout:write("screenshots_test: ok (" .. checks .. " checks)\n")
