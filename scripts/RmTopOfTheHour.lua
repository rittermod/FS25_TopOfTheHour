--[[
    RmTopOfTheHour.lua

    Main module for TopOfTheHour: one key fast-forwards game time to the next whole hour,
    then puts back the time scale the player had before the press.

    The skip runs the clock at a high time scale, so every per-minute and per-hour system
    runs as in normal play. Single player only.

    Author: Ritter
]]

RmTopOfTheHour = {}
RmTopOfTheHour.modDirectory = g_currentModDirectory
RmTopOfTheHour.modName = g_currentModName

local Log = RmLogging.getLogger("TopOfTheHour")

RmTopOfTheHour.ACTION_NAME = "RM_TOPOFTHEHOUR_SKIP"
RmTopOfTheHour.SKIP_TIME_SCALE = 5000
RmTopOfTheHour.MS_PER_HOUR = 3600000
RmTopOfTheHour.MS_PER_DAY = 86400000
-- The clock already shows the next hour a fraction of a second early; this offset treats that moment as the new hour.
RmTopOfTheHour.HOUR_DISPLAY_OFFSET = 0.0001
-- Landing exactly on midnight does not turn the day, so the skip lands just past the hour.
RmTopOfTheHour.LANDING_MARGIN_MS = 1

-- The running skip, or nil when none runs.
RmTopOfTheHour.skip = nil

-- ============================================================================
-- INTERNAL HELPERS
-- ============================================================================

---@param dayTime number game ms since midnight
---@return string the time as HH:MM:SS
local function formatDayTime(dayTime)
    local totalSeconds = math.floor(dayTime / 1000)
    local hours = math.floor(totalSeconds / 3600)
    local minutes = math.floor(totalSeconds / 60) % 60
    local seconds = totalSeconds % 60
    return string.format("%02d:%02d:%02d", hours, minutes, seconds)
end

---@param environment table the mission environment
---@param skip table the running skip
---@return number game ms passed since the skip started
local function getElapsedMs(environment, skip)
    local days = environment.currentMonotonicDay - skip.startDay
    return days * RmTopOfTheHour.MS_PER_DAY + environment.dayTime - skip.startDayTime
end

---@param scale number the time scale to apply
local function applyTimeScale(scale)
    g_currentMission:setTimeScale(scale)
    RmTopOfTheHour.skip.appliedScale = scale
end

---Ends the running skip and logs one summary line.
---@param outcome string what ended the skip, for the log
---@param restoreScale boolean true to put the pre-skip time scale back
local function endSkip(outcome, restoreScale)
    local skip = RmTopOfTheHour.skip
    RmTopOfTheHour.skip = nil

    local mission = g_currentMission
    local scaleText
    if restoreScale then
        mission:setTimeScale(skip.savedTimeScale)
        scaleText = string.format("time scale x%s restored", tostring(skip.savedTimeScale))
    else
        scaleText = string.format("time scale x%s kept", tostring(mission.missionInfo.timeScale))
    end

    local environment = mission.environment
    local realSeconds = (mission.time - skip.startMissionTime) / 1000
    Log:info("Skip %s: %s (day %d) -> %s (day %d), %.2f s real time, %s",
        outcome,
        formatDayTime(skip.startDayTime), skip.startDay,
        formatDayTime(environment.dayTime), environment.currentMonotonicDay,
        realSeconds, scaleText)
end

-- ============================================================================
-- PUBLIC METHODS
-- ============================================================================

---Returns the game time from dayTime to the next whole hour after the hour the clock shows.
---@param dayTime number game ms since midnight
---@return number game ms to that hour
function RmTopOfTheHour.getMsToNextHour(dayTime)
    local shownHour = math.floor(dayTime / RmTopOfTheHour.MS_PER_HOUR + RmTopOfTheHour.HOUR_DISPLAY_OFFSET)
    return (shownHour + 1) * RmTopOfTheHour.MS_PER_HOUR - dayTime
end

---Input callback: starts a skip to the next whole hour.
function RmTopOfTheHour.onSkipAction()
    Log:trace(">>> onSkipAction()")
    local mission = g_currentMission

    if not mission:getIsServer() and not mission.isMasterUser then
        Log:trace("<<< onSkipAction: refused, not server or master user")
        return
    end
    if RmTopOfTheHour.skip ~= nil then
        Log:trace("<<< onSkipAction: refused, a skip is already running")
        return
    end
    if g_savegameController:getIsSaving() then
        Log:trace("<<< onSkipAction: refused, a save is running")
        return
    end

    local environment = mission.environment
    local msToHour = RmTopOfTheHour.getMsToNextHour(environment.dayTime)
    RmTopOfTheHour.skip = {
        savedTimeScale = mission.missionInfo.timeScale,
        startDay = environment.currentMonotonicDay,
        startDayTime = environment.dayTime,
        startMissionTime = mission.time,
        msToHour = msToHour,
        appliedScale = nil,
    }
    applyTimeScale(RmTopOfTheHour.SKIP_TIME_SCALE)

    Log:debug("SKIP: start at %s (day %d), %.1f game s to the hour, saved time scale x%s",
        formatDayTime(environment.dayTime), environment.currentMonotonicDay, msToHour / 1000,
        tostring(RmTopOfTheHour.skip.savedTimeScale))
    Log:trace("<<< onSkipAction: skip started")
end

---Per-frame step of a running skip; runs before the clock moves by dt.
---@param environment table the mission environment
---@param dt number frame time in real ms
function RmTopOfTheHour.updateSkip(environment, dt)
    local skip = RmTopOfTheHour.skip
    if skip == nil then
        return
    end

    local currentScale = g_currentMission.missionInfo.timeScale
    if currentScale ~= skip.appliedScale then
        Log:trace("updateSkip: time scale is x%s, skip set x%s", tostring(currentScale), tostring(skip.appliedScale))
        endSkip("stopped by a time scale change", false)
        return
    end

    local elapsed = getElapsedMs(environment, skip)
    if elapsed > skip.msToHour then
        endSkip("done", true)
        return
    end

    local remaining = skip.msToHour + RmTopOfTheHour.LANDING_MARGIN_MS - elapsed
    if dt > 0 and remaining < dt * RmTopOfTheHour.SKIP_TIME_SCALE then
        local landingScale = remaining / dt
        Log:debug("SKIP: landing, %.1f game ms left, dt %.2f ms, time scale x%.3f", remaining, dt, landingScale)
        applyTimeScale(landingScale)
        return
    end

    Log:trace("updateSkip: %.1f game s left", remaining / 1000)
end

---Registers the skip action in the current input context.
---@param inputComponent table the PlayerInputComponent
---@param context string|nil the input context name
function RmTopOfTheHour.registerActionEvents(inputComponent, context)
    Log:trace(">>> registerActionEvents(context=%s)", tostring(context))
    if not inputComponent.player.isOwner then
        Log:trace("<<< registerActionEvents: not the local player")
        return
    end

    local triggerUp, triggerDown, triggerAlways = false, true, false
    local startActive, callbackState, disableConflictingBindings = true, nil, true

    local success, actionEventId = g_inputBinding:registerActionEvent(
        InputAction[RmTopOfTheHour.ACTION_NAME],
        RmTopOfTheHour,
        RmTopOfTheHour.onSkipAction,
        triggerUp, triggerDown, triggerAlways,
        startActive, callbackState, disableConflictingBindings
    )
    -- False means the action is already registered in this input context; that event keeps its hidden text.
    if not success then
        Log:debug("INPUT: skip action already registered (context=%s)", tostring(context))
        return
    end

    g_inputBinding:setActionEventTextVisibility(actionEventId, false)
    Log:debug("INPUT: skip action registered (context=%s)", tostring(context))
end

-- ============================================================================
-- GAME HOOKS
-- ============================================================================

---@param environment table the mission environment
---@param dt number frame time in real ms
local function onEnvironmentUpdate(environment, dt)
    RmTopOfTheHour.updateSkip(environment, dt)
end

---@param savegameController table the savegame controller
local function onSaveSavegame(savegameController)
    if RmTopOfTheHour.skip == nil then
        return
    end
    Log:trace("onSaveSavegame: a save starts during a skip")
    endSkip("stopped by a save", true)
end

---@param inputComponent table the PlayerInputComponent
---@param actionName string the input action name
---@param inputValue number the input value
---@param indexStep number +1 for faster, -1 for slower
local function onChangeTimescale(inputComponent, actionName, inputValue, indexStep)
    if RmTopOfTheHour.skip == nil then
        return
    end
    Log:trace("onChangeTimescale: step %s during a skip", tostring(indexStep))
    endSkip("stopped by a time scale key", true)
end

local function onDeleteMap()
    if RmTopOfTheHour.skip ~= nil then
        Log:debug("SKIP: map unloads during a skip, state cleared")
    end
    RmTopOfTheHour.skip = nil
end

-- Prepend: the landing scale needs this frame's dt before the clock steps by it.
Environment.update = Utils.prependedFunction(Environment.update, onEnvironmentUpdate)

-- Prepend: the save may write the time scale before the call returns.
SavegameController.saveSavegame = Utils.prependedFunction(SavegameController.saveSavegame, onSaveSavegame)

-- Prepend: the key handler steps from the scale it reads, so the old scale must be back first.
PlayerInputComponent.onInputChangeTimescale = Utils.prependedFunction(
    PlayerInputComponent.onInputChangeTimescale,
    onChangeTimescale
)

BaseMission.delete = Utils.appendedFunction(BaseMission.delete, onDeleteMap)

PlayerInputComponent.registerGlobalPlayerActionEvents = Utils.appendedFunction(
    PlayerInputComponent.registerGlobalPlayerActionEvents,
    RmTopOfTheHour.registerActionEvents
)

Log:info("TopOfTheHour mod loaded (v%s)",
    g_modManager:getModByName(RmTopOfTheHour.modName).version)
