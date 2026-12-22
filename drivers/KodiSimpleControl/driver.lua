require("lib.utils")
require("drivers-common-public.global.handlers")
require("drivers-common-public.global.lib")
require("drivers-common-public.global.timer")

local log = require("lib.logging")
local bindings = require("lib.bindings")
local WebSocket = require("drivers-common-public.module.websocket")

local KodiRpc = require("kodi.rpc")
local AvDetails = require("kodi.av_details")
local Notifications = require("kodi.notifications")
local Commands = require("kodi.commands")
local Artwork = require("kodi.artwork")
local NowPlaying = require("kodi.now_playing")
local MediaService = require("kodi.media_service")

local KODI_WEBSOCKET_PORT = 9090
local DEFAULT_SKIP_INTERVAL_SECONDS = 30

-- websocket.lua pings every pingInterval seconds and closes the connection when a
-- pong takes longer than pongResponseTimeout. Each ping re-arms that deadline, so
-- the pong timeout only ever fires if it is SHORTER than the ping interval.
-- Keep PONG < PING. The library clamps constructor options to at least 15 s and
-- 5 s; Kodi is on the LAN and these are set on the socket directly so a dead
-- player is noticed within seconds.
local WEBSOCKET_PING_INTERVAL_SECONDS = 5
local WEBSOCKET_PONG_TIMEOUT_SECONDS = 3

-- websocket.lua's Close() releases the net binding on a 3 s timer, and until then
-- WebSocket:new() for the same URL hands back the dying socket. Every reconnect
-- must outlast it.
local WEBSOCKET_TEARDOWN_MS = 3000
local RECONNECT_DELAY_MS = 5000

local JSONRPC_CALLBACK_TIMEOUT_MS = 10000
local AV_DETAILS_DEBOUNCE_MS = 500

-- One pick in Watch can arrive as DEVICE_SELECTED, SELECT_SOURCE, SET_INPUT and ON.
local SELECTION_QUIET_MS = 10000
-- One pick on Halo asks for the menu twice; the room's variable lags behind the first.
local BROWSE_QUIET_MS = 3000
-- How long Kodi can be away before Now Playing is cleared; reconnects take 5-8 s.
local OFFLINE_CLEAR_MS = 30000
-- The proxies may not exist yet when the driver first starts.
local PROXY_SETUP_DELAYS_MS = { 3000, 15000 }

assert(RECONNECT_DELAY_MS > WEBSOCKET_TEARDOWN_MS, "reconnect must outlast socket teardown")
assert(
  WEBSOCKET_PONG_TIMEOUT_SECONDS < WEBSOCKET_PING_INTERVAL_SECONDS,
  "pong timeout must be shorter than ping interval"
)

local function logInfo(message)
  log:info("%s", message)
end

local function logDebug(message)
  log:debug("%s", message)
end

local function updateProperty(name, value)
  C4:UpdateProperty(name, value)
end

local function setTimer(ms, callback)
  return C4:SetTimer(ms, callback)
end

--- Cancels a C4:SetTimer handle (or a legacy numeric id) and returns nil, so
--- callers can write `id = cancelTimer(id)`.
local function cancelTimer(timerId)
  if type(timerId) == "number" and timerId ~= 0 then
    pcall(function()
      C4:KillTimer(timerId)
    end)
  elseif type(timerId) == "userdata" and timerId.Cancel then
    pcall(function()
      timerId:Cancel()
    end)
  end
  return nil
end

local state = {
  webSocket = nil,

  directionalsMode = "PM4K", -- "PM4K" or "Kodi"

  initialized = false,
  isShuttingDown = false,
  teardownPending = false, -- a deleted socket has not released its binding yet

  wsConnecting = false,
  wsConnected = false,

  reconnectTimerId = nil,
  offlineTimerId = nil, -- clears Now Playing when Kodi stays away
  playbackType = nil, -- "video" | "audio" | nil
  playerId = nil, -- Kodi playerid of the active player, or nil

  browsedAt = {}, -- room id -> when it last asked for the menu, in C4:GetTime() ms
  selectedAt = nil, -- when a room last picked Kodi, in C4:GetTime() ms
}

-- Forward declarations
local mediaService
local connectKodiWebSocket
local commandHandlers

local function isAutoRoomOnEnabled()
  return Properties and Properties["Auto Room On"] == "ON"
end

local function isAutoRoomOffEnabled()
  return Properties and Properties["Auto Room Off"] == "ON"
end

local function loadDirectionalsModeFromProperties()
  if not Properties then
    return
  end

  if Properties["Playback Directionals"] == "Kodi" then
    state.directionalsMode = "Kodi"
  else
    state.directionalsMode = "PM4K"
  end

  logDebug("Playback Directionals mode set to: " .. state.directionalsMode)
end

local function shouldUseKodiPlaybackDirectionals()
  return state.playbackType == "video" and state.directionalsMode == "Kodi"
end

local function getSkipIntervalSeconds()
  if not Properties then
    return DEFAULT_SKIP_INTERVAL_SECONDS
  end
  return tonumber(Properties["Skip Interval (seconds)"]) or DEFAULT_SKIP_INTERVAL_SECONDS
end

local autoRoom = {
  isOnEnabled = isAutoRoomOnEnabled,
  isOffEnabled = isAutoRoomOffEnabled,
  sendOn = function()
    -- A room that has just picked Kodi is already on its way here.
    if not state.selectedAt or C4:GetTime() - state.selectedAt > SELECTION_QUIET_MS then
      mediaService:selectInRoom(C4:RoomGetId(), "Auto Room On")
    end
  end,
  sendOff = function()
    mediaService:turnRoomOff(C4:RoomGetId())
  end,
}

local function setWsStatus(connected, connecting)
  state.wsConnected = connected and true or false
  state.wsConnecting = connecting and true or false
  updateProperty(
    "WebSocket Status",
    state.wsConnected and "Connected" or (state.wsConnecting and "Connecting" or "Disconnected")
  )
end

-------------------------------------------------------------------------------
-- Leftover net binding from a previous load
--
-- websocket.lua allocates a net binding from 6100-6199, a range shared by every
-- driver built on the library, so it must never be cleared wholesale: blanking a
-- binding another driver's live socket uses leaves that socket connecting to
-- 0.0.0.0:0 forever. Within one load the library reuses one binding per endpoint
-- and releases it on delete(). A reload where OnDriverDestroyed never ran is the
-- one case it cannot cover, because its endpoint table starts empty.
--
-- Stored as "<bindingId>|<address>". After a clean teardown the library frees the
-- binding and another driver may already have claimed it, so only clear it if it
-- still carries the address we set.
-------------------------------------------------------------------------------

local PERSIST_KEY_WS_BINDING = "ws_binding"

local function rememberWebSocketBinding(bindingId, address)
  if type(bindingId) == "number" and type(address) == "string" and address ~= "" then
    pcall(C4.PersistSetValue, C4, PERSIST_KEY_WS_BINDING, bindingId .. "|" .. address)
  end
end

local function forgetWebSocketBinding()
  pcall(C4.PersistSetValue, C4, PERSIST_KEY_WS_BINDING, "")
end

local function releaseOwnWebSocketBinding()
  local ok, stored = pcall(C4.PersistGetValue, C4, PERSIST_KEY_WS_BINDING)
  if not ok or type(stored) ~= "string" then
    return
  end

  local id, address = stored:match("^(%d+)|(.+)$")
  local bindingId = tonumber(id)
  if not bindingId or bindingId < 6100 or bindingId > 6199 then
    forgetWebSocketBinding()
    return
  end

  local gotAddress, current = pcall(C4.GetBindingAddress, C4, bindingId)
  if gotAddress and current == address then
    logInfo("Releasing web socket binding " .. bindingId .. " left over from a previous load")
    pcall(C4.SetBindingAddress, C4, bindingId, "")
  else
    logDebug("Binding " .. bindingId .. " is no longer ours; leaving it alone")
  end

  forgetWebSocketBinding()
end

-------------------------------------------------------------------------------
-- Connection
-------------------------------------------------------------------------------

local kodiRpc, nowPlaying

local function disconnectWebSocket(reason)
  if reason then
    logInfo("Disconnecting WebSocket (" .. tostring(reason) .. ")")
  else
    logInfo("Disconnecting WebSocket")
  end

  setWsStatus(false, false)
  state.reconnectTimerId = cancelTimer(state.reconnectTimerId)
  -- Every failed reconnect comes through here too; only the first starts the clock.
  if not state.isShuttingDown and not state.offlineTimerId then
    state.offlineTimerId = setTimer(OFFLINE_CLEAR_MS, function()
      nowPlaying:clear()
    end)
  end

  if state.webSocket then
    -- delete() closes the socket, drops the library's URL cache entry, and
    -- releases the net binding, but only WEBSOCKET_TEARDOWN_MS later. Until its
    -- callback runs, WebSocket:new() for the same URL would hand back this dying
    -- socket, so connecting waits for it.
    local ws = state.webSocket
    state.teardownPending = true
    local ok = pcall(function()
      ws:delete(function()
        state.teardownPending = false
      end)
    end)
    if not ok then
      state.teardownPending = false
    end
    state.webSocket = nil
  end

  if kodiRpc then
    kodiRpc:setWebSocket(nil)
    kodiRpc:clearPendingCallbacks()
  end

  if commandHandlers and commandHandlers.STOP_REPEAT then
    commandHandlers.STOP_REPEAT()
  end
end

local function scheduleWebSocketReconnect()
  if state.isShuttingDown then
    return
  end
  -- Already pending: re-arming here would let repeated failures (e.g. button
  -- presses against a dead player) push the reconnect out indefinitely.
  if state.reconnectTimerId then
    return
  end

  state.reconnectTimerId = C4:SetTimer(RECONNECT_DELAY_MS, function()
    state.reconnectTimerId = nil
    if state.isShuttingDown then
      return
    end
    logInfo("Attempting to reconnect...")
    connectKodiWebSocket()
  end)
end

-- Reconnect without racing an in-progress teardown.
local function reconnectWebSocket(reason)
  local hadSocket = (state.webSocket ~= nil)
  disconnectWebSocket(reason)
  if hadSocket then
    scheduleWebSocketReconnect()
  else
    connectKodiWebSocket()
  end
end

kodiRpc = KodiRpc:new({
  jsonEncode = function(value)
    return C4:JsonEncode(value)
  end,
  setTimer = setTimer,
  callbackTimeoutMs = JSONRPC_CALLBACK_TIMEOUT_MS,
  logDebug = logDebug,
  logInfo = logInfo,

  isConnectedFn = function()
    return state.wsConnected
  end,

  onTransportError = function(why)
    if state.isShuttingDown then
      return
    end

    -- Already down with a reconnect pending: tearing down again would cancel
    -- that timer and re-arm it, so a stream of failures would push reconnection
    -- out indefinitely.
    if not state.wsConnected and not state.wsConnecting then
      scheduleWebSocketReconnect()
      return
    end

    logInfo("Transport error: " .. tostring(why))
    disconnectWebSocket(why)
    scheduleWebSocketReconnect()
  end,
})

local artwork = Artwork:new({
  kodiRpc = kodiRpc,
  getHost = function()
    return Properties["IP Address"]
  end,
  setTimer = setTimer,
  cancelTimer = cancelTimer,
  logInfo = logInfo,
  logDebug = logDebug,
})

nowPlaying = NowPlaying:new({
  artwork = artwork,
  onChange = function()
    mediaService:publish()
  end,
})

local roomSelected
mediaService = MediaService:new({
  nowPlaying = nowPlaying,
  logInfo = logInfo,
  logDebug = logDebug,
  onTilePicked = function()
    roomSelected("Tile", {})
  end,
})

local avDetails = AvDetails:new({
  kodiRpc = kodiRpc,
  updateProperty = updateProperty,
  setTimer = setTimer,
  cancelTimer = cancelTimer,
  debounceMs = AV_DETAILS_DEBOUNCE_MS,
  logDebug = logDebug,
})

local notifications = Notifications.create({
  state = state,
  kodiRpc = kodiRpc,
  updateProperty = updateProperty,
  logDebug = logDebug,
  autoRoom = autoRoom,
  avDetails = avDetails,
  nowPlaying = nowPlaying,
})
local notificationHandlers = notifications.handlers

local commandActions
commandHandlers, commandActions = Commands.createHandlers({
  state = state,
  kodiRpc = kodiRpc,
  getSkipIntervalSeconds = getSkipIntervalSeconds,
  shouldUseKodiPlaybackDirectionals = shouldUseKodiPlaybackDirectionals,
  autoRoom = autoRoom,
  setTimer = setTimer,
  cancelTimer = cancelTimer,
  logInfo = logInfo,
})

local function handleKodiNotification(method, data)
  local handler = notificationHandlers[method]
  if handler then
    handler(data)
  else
    logDebug("Unhandled notification: " .. tostring(method))
  end
end

local function processWebSocketMessage(_, rawData)
  -- Never log the message itself: PM4K's artwork addresses hold the Plex token.
  log:trace("Message received: %d bytes", #rawData)

  local ok, response = pcall(function()
    return C4:JsonDecode(rawData)
  end)
  if not ok or type(response) ~= "table" then
    log:warn("Failed to decode JSON message")
    return
  end

  if response.id then
    kodiRpc:handleResponse(response)
  elseif response.method then
    logDebug("Notification: " .. response.method)
    handleKodiNotification(response.method, response.params and response.params.data)
  end
end

connectKodiWebSocket = function()
  if state.isShuttingDown then
    return
  end

  local ipAddress = Properties and Properties["IP Address"]
  if not ipAddress or ipAddress == "" then
    logInfo("No IP address configured")
    UpdateProperty("Driver Status", "Set the IP Address property")
    return
  end

  if state.wsConnected or state.wsConnecting then
    logDebug("WebSocket already connected/connecting")
    return
  end

  if state.teardownPending then
    logDebug("Previous WebSocket still closing; retrying shortly")
    scheduleWebSocketReconnect()
    return
  end

  if state.webSocket then
    -- Shouldn't happen: callers disconnect first. Tear the old socket down and
    -- retry once its binding has actually been released.
    logInfo("Unexpected live WebSocket at connect; tearing down first")
    disconnectWebSocket("connect_start")
    scheduleWebSocketReconnect()
    return
  end

  local url = "ws://" .. ipAddress .. ":" .. KODI_WEBSOCKET_PORT .. "/jsonrpc"
  logInfo("Connecting to " .. url)
  setWsStatus(false, true)

  local ws, err = WebSocket:new(url)
  if not ws then
    log:error("Failed to create WebSocket: %s", err)
    setWsStatus(false, false)
    scheduleWebSocketReconnect()
    return
  end

  ws.pingInterval = WEBSOCKET_PING_INTERVAL_SECONDS
  ws.pongResponseTimeout = WEBSOCKET_PONG_TIMEOUT_SECONDS

  -- Record which binding the library claimed, so a load that never reaches
  -- OnDriverDestroyed can release exactly this one and nothing else.
  rememberWebSocketBinding(ws.netBinding, ipAddress)

  state.webSocket = ws
  kodiRpc:setWebSocket(ws)

  ws:SetProcessMessageFunction(processWebSocketMessage)

  ws:SetEstablishedFunction(function(_)
    logInfo("WebSocket connected")
    setWsStatus(true, false)
    UpdateProperty("Driver Status", "Connected")
    state.reconnectTimerId = cancelTimer(state.reconnectTimerId)
    state.offlineTimerId = cancelTimer(state.offlineTimerId)
    artwork:readWebServer(function()
      nowPlaying:findArtwork()
    end)
    notifications.resyncPlaybackState()
  end)

  ws:SetOfflineFunction(function(_)
    logInfo("WebSocket offline")
    if state.isShuttingDown then
      return
    end
    UpdateProperty("Driver Status", "Disconnected, retrying")
    disconnectWebSocket("offline")
    scheduleWebSocketReconnect()
  end)

  ws:SetClosedByRemoteFunction(function(_)
    logInfo("WebSocket closed by remote")
    if state.isShuttingDown then
      return
    end
    UpdateProperty("Driver Status", "Disconnected, retrying")
    disconnectWebSocket("closed_by_remote")
    scheduleWebSocketReconnect()
  end)

  ws:Start()
end

-------------------------------------------------------------------------------
-- Lifecycle
-------------------------------------------------------------------------------

function OnDriverInit()
  C4:AllowExecute(true)
  state.initialized = false
  state.isShuttingDown = false
  log:setLogName(C4:GetDeviceData(C4:GetDeviceID(), "name"))
  log:setLogLevel(Properties["Log Level"])
  log:setLogMode(Properties["Log Mode"])
  log:trace("OnDriverInit()")
  bindings:restoreBindings()
end

function OnDriverLateInit()
  log:trace("OnDriverLateInit()")
  if not CheckMinimumVersion("Driver Status") then
    return
  end

  -- Run every property handler once, before connecting, so the IP Address
  -- handler sees state.initialized == false and leaves connecting to us.
  for p, _ in pairs(Properties) do
    local ok, err = pcall(OnPropertyChanged, p)
    if not ok and err then
      log:error("Error in OnPropertyChanged for property '%s': %s", p, err)
    end
  end
  state.initialized = true

  UpdateProperty("Driver Status", "Running")
  mediaService:watchRooms()
  local linked = mediaService:linkSwitch()
  for i, delay in ipairs(PROXY_SETUP_DELAYS_MS) do
    SetTimer("KodiProxySetup" .. i, delay, function()
      linked = mediaService:linkSwitch()
      if not linked and i == #PROXY_SETUP_DELAYS_MS then
        log:error("Cannot connect Kodi and its tile to the output switch: a proxy is missing")
      end
      mediaService:showOnlyTile()
      mediaService:publish(true)
    end)
  end
  mediaService:publish(true)
  releaseOwnWebSocketBinding()
  connectKodiWebSocket()
end

function OnDriverDestroyed()
  log:trace("OnDriverDestroyed()")
  state.isShuttingDown = true
  state.reconnectTimerId = cancelTimer(state.reconnectTimerId)
  state.offlineTimerId = cancelTimer(state.offlineTimerId)
  avDetails:clear()
  disconnectWebSocket("driver_destroyed")
  -- delete() hands the binding back on its own timer, so there is nothing left
  -- for the next load to clean up. Drop the record rather than let it point at a
  -- binding some other driver will have claimed by then.
  forgetWebSocketBinding()
end

-------------------------------------------------------------------------------
-- Properties
-------------------------------------------------------------------------------

function OPC.Driver_Version()
  C4:UpdateProperty("Driver Version", C4:GetDriverConfigInfo("version"))
end

function OPC.Log_Mode(propertyValue)
  log:setLogMode(propertyValue)
  CancelTimer("LogMode")
  if not log:isEnabled() then
    return
  end
  log:warn("Log mode '%s' will expire in 3 hours", propertyValue)
  SetTimer("LogMode", 3 * ONE_HOUR, function()
    log:warn("Setting log mode to 'Off' (timer expired)")
    UpdateProperty("Log Mode", "Off", true)
  end)
  OnPropertyChanged("Log Level")
end

function OPC.Log_Level(propertyValue)
  log:setLogLevel(propertyValue)
  local verbose = log:getLogLevel() >= 6 and log:isPrintEnabled()
  DEBUGPRINT = verbose
  DEBUG_TIMER = verbose
  -- DEBUG_WEBSOCKET stays off: it prints whole messages, and those hold the Plex token.
end

function OPC.Playback_Directionals()
  loadDirectionalsModeFromProperties()
end

function OPC.IP_Address()
  if not state.initialized or state.isShuttingDown then
    return
  end
  logInfo("IP address changed, reconnecting")
  reconnectWebSocket("ip_changed")
end

-------------------------------------------------------------------------------
-- Proxy commands and actions
-------------------------------------------------------------------------------

--- A remote key or transport button, from either proxy.
local function remoteCommand(command, params)
  -- Navigators end a hold with END_, the remotes with STOP_.
  command = tostring(command or ""):gsub("^END_", "STOP_")
  local handler = commandHandlers[command]
  if handler then
    logDebug("Command: " .. command)
    handler(params)
  end
  return handler ~= nil
end

--- A room picked Kodi: run the startup action once, however many ways it is announced.
function roomSelected(command, params)
  local now = C4:GetTime()
  local repeated = state.selectedAt and now - state.selectedAt <= SELECTION_QUIET_MS
  state.selectedAt = now
  if repeated then
    return
  end
  -- Only ON means the room was off. Picking Kodi again mid-movie must not leave the movie.
  if command ~= "ON" and state.playbackType == "video" then
    return
  end
  remoteCommand("ON", params)
end

local SELECTION = { ON = true, DEVICE_SELECTED = true, SELECT_SOURCE = true }

--- A room opened Kodi's menu, which is all Halo sends when Kodi is picked in Watch.
local function roomBrowsed(params)
  local roomId, now = tonumber(params.ROOMID), C4:GetTime()
  if not roomId or roomId == 0 then
    return
  end
  local last = state.browsedAt[roomId]
  state.browsedAt[roomId] = now
  if last and now - last <= BROWSE_QUIET_MS then
    return
  end
  roomSelected("Browse", params)
  mediaService:selectInRoom(roomId, "picked in Watch")
end

--- handlers.lua parses the Navigator's ARGS into `args` and clears tParams.ARGS.
RFP[MediaService.PROXY] = function(_, strCommand, tParams, args)
  tParams = tParams or {}
  if strCommand == "Browse" then
    local launches = Properties["Startup Action on ON"] == "Launch PM4K (script.plexmod)"
    mediaService:reply(tParams, mediaService:menu({ online = state.wsConnected, launches = launches }))
    roomBrowsed(tParams)
    return
  end

  mediaService:reply(tParams, strCommand == "OpenPlex" and MediaService.GO_TO_NOW_PLAYING or "")
  if strCommand == "OpenPlex" then
    -- The menu's items share this action; only Open Plex launches.
    if (args or {}).id ~= "nowplaying" then
      commandActions.launchPm4k()
    end
    -- The room's own ON must not run the startup action on top of this.
    state.selectedAt = C4:GetTime()
    mediaService:selectInRoom(tParams.ROOMID, "Open Plex")
  elseif strCommand == "GetDashboard" then
    mediaService:publishDashboard(tParams.NAVID, tParams.ROOMID)
  elseif strCommand == "GetQueue" then
    mediaService:publishQueue(tParams.NAVID, tParams.ROOMID)
  elseif SELECTION[strCommand] then
    roomSelected(strCommand, tParams)
    mediaService:publish(true)
  elseif strCommand == "OFF" then
    state.selectedAt = nil
  elseif not remoteCommand(strCommand, tParams) then
    logDebug("Media service command not used: " .. strCommand)
  end
end

--- The output switch: the path to the TV or receiver, and the remote's PASSTHROUGH keys.
RFP[MediaService.SWITCH] = function(_, strCommand, tParams)
  tParams = tParams or {}
  if strCommand == "SET_INPUT" then
    C4:SendToProxy(MediaService.SWITCH, "INPUT_OUTPUT_CHANGED", { INPUT = tParams.INPUT, OUTPUT = tParams.OUTPUT })
    if tonumber(tParams.INPUT) == MediaService.SWITCH_INPUT then
      roomSelected(strCommand, tParams)
      mediaService:publish(true)
    end
  elseif strCommand == "PASSTHROUGH" then
    remoteCommand(tParams.PASSTHROUGH_COMMAND, tParams)
  elseif strCommand == "ON" then
    roomSelected(strCommand, tParams)
  elseif strCommand == "OFF" then
    state.selectedAt = nil
  else
    remoteCommand(strCommand, tParams)
  end
end

--- The tile holds a room only until the hand-over; keys pressed in between still work.
--- Its ON and OFF do nothing here: the room variable announces the pick.
RFP[MediaService.TILE] = function(_, strCommand, tParams)
  if strCommand ~= "ON" and strCommand ~= "OFF" then
    remoteCommand(strCommand, tParams or {})
  end
end

function EC.ACTION_ReconnectWebSocket()
  logInfo("Driver Action: Reconnect WebSocket")
  state.isShuttingDown = false
  reconnectWebSocket("action_reconnect")
end

function EC.ACTION_DisconnectWebSocket()
  logInfo("Driver Action: Disconnect WebSocket")
  disconnectWebSocket("action_disconnect")
end
