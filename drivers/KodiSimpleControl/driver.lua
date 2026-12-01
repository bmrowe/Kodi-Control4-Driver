require("lib.utils")
require("drivers-common-public.global.handlers")
require("drivers-common-public.global.lib")
require("drivers-common-public.global.timer")

local log = require("lib.logging")
local WebSocket = require("drivers-common-public.module.websocket")

local KodiRpc = require("kodi.rpc")
local AvDetails = require("kodi.av_details")
local Notifications = require("kodi.notifications")
local Commands = require("kodi.commands")

local MEDIA_PLAYER_BINDING_ID = 5001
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
  playbackType = nil, -- "video" | "audio" | nil
  playerId = nil, -- Kodi playerid of the active player, or nil
}

-- Forward declarations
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
    C4:SendToProxy(MEDIA_PLAYER_BINDING_ID, "ON", {})
  end,
  sendOff = function()
    C4:SendToProxy(MEDIA_PLAYER_BINDING_ID, "OFF", {})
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

local kodiRpc

local function disconnectWebSocket(reason)
  if reason then
    logInfo("Disconnecting WebSocket (" .. tostring(reason) .. ")")
  else
    logInfo("Disconnecting WebSocket")
  end

  setWsStatus(false, false)
  state.reconnectTimerId = cancelTimer(state.reconnectTimerId)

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
})
local notificationHandlers = notifications.handlers

commandHandlers = Commands.createHandlers({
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
  log:trace("Message received: %s", rawData)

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
  releaseOwnWebSocketBinding()
  connectKodiWebSocket()
end

function OnDriverDestroyed()
  log:trace("OnDriverDestroyed()")
  state.isShuttingDown = true
  state.reconnectTimerId = cancelTimer(state.reconnectTimerId)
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
  DEBUG_WEBSOCKET = verbose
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

RFP[MEDIA_PLAYER_BINDING_ID] = function(_, strCommand, tParams)
  local handler = commandHandlers[strCommand]
  if handler then
    logDebug("Command: " .. strCommand)
    handler(tParams)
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
