-- Loads the real driver.lua under the shim and drives it through init, the
-- WebSocket connection to Kodi, proxy commands, notifications, reconnects and
-- teardown. Catches wiring mistakes the module tests cannot see.
--
-- Run from the driver root:
--   make test
-- or:
--   ./test/run_test.sh test_driver_smoke.lua

local T = require("testlib")
require("c4_shim")

local JSON = require("JSON")

function C4:JsonEncode(v)
  return JSON:encode(v)
end
function C4:JsonDecode(s)
  return JSON:decode(s)
end
-- websocket.lua logs on every frame.
function C4:DebugLog() end

local configInfo = C4.GetDriverConfigInfo
function C4:GetDriverConfigInfo(section)
  if section == "minimum_os_version" then
    return "3.3.0"
  elseif section == "version" then
    return "20261130"
  end
  return configInfo(self, section)
end

-- Director writes property updates back into Properties; the shim does not.
function C4:UpdateProperty(name, value)
  Properties[name] = value
end

local sentToProxy = {}
function C4:SendToProxy(binding, command, params)
  table.insert(sentToProxy, { binding = binding, command = command, params = params })
end

-- A binding a previous load of this driver left behind (OnDriverDestroyed never
-- ran), and one another driver owns.
local released = {}
function C4:SetBindingAddress(binding, address)
  released[binding] = address
end
C4:CreateNetworkConnection(6100, "10.0.0.5")
C4:CreateNetworkConnection(6101, "10.0.0.99")
C4:PersistSetValue("ws_binding", "6100|10.0.0.5")
ShimPersistLand()

Properties = {
  ["Driver Status"] = "",
  ["Driver Version"] = "",
  ["Log Mode"] = "Off",
  ["Log Level"] = "3 - Info",
  ["IP Address"] = "10.0.0.5",
  ["Playback Directionals"] = "Kodi",
  ["Startup Action on ON"] = "Kodi Home",
  ["Skip Interval (seconds)"] = "30",
  ["Program A Button (Red)"] = "Show OSD",
  ["Program B Button (Green)"] = "No Operation",
  ["Program C Button (Yellow)"] = "No Operation",
  ["Program D Button (Blue)"] = "No Operation",
  ["Auto Room On"] = "ON",
  ["Auto Room Off"] = "OFF",
  ["WebSocket Status"] = "Disconnected",
  ["Player State"] = "Stopped",
  ["Media Type"] = "-",
  ["Video Details"] = "N/A",
  ["Audio Details"] = "N/A",
}

-- Record what the driver sends over the socket, decoded.
local WebSocket = require("drivers-common-public.module.websocket")
local sent = {}
function WebSocket:Send(payload)
  table.insert(sent, (JSON:decode(payload)))
  return self
end

local function lastSent()
  return sent[#sent]
end

local function currentSocket()
  return WebSocket.Sockets and WebSocket.Sockets["ws://10.0.0.5:9090/jsonrpc"]
end

--- Take the socket online and past the handshake (the library's own tests cover that).
local function establish(ws)
  OnConnectionStatusChanged(ws.netBinding, 9090, "ONLINE")
  ws.running = true
  ws:Established()
end

--- An unmasked server text frame, as Kodi sends.
local function frame(tbl)
  local payload = JSON:encode(tbl)
  local len = #payload
  if len < 126 then
    return string.char(0x81, len) .. payload
  end
  return string.char(0x81, 126, math.floor(len / 256), len % 256) .. payload
end

--- Fire timers until a socket other than `old` is open to url. The shim fires every
--- pending timer at once, in no set order, so the driver's reconnect can run before
--- the library's close timer; the driver must wait for the close either way.
local function settle(url, old)
  for _ = 1, 4 do
    ShimFireTimers()
    local ws = WebSocket.Sockets and WebSocket.Sockets[url]
    if ws and ws ~= old and Properties["WebSocket Status"] == "Connecting" then
      return ws
    end
  end
end

local function receive(ws, tbl)
  ReceivedFromNetwork(ws.netBinding, 9090, frame(tbl))
end

T.section("The driver loads and initialises")
local here = debug.getinfo(1, "S").source:match("^@(.*/)") or "./"
local ok, err = pcall(dofile, here .. "../drivers/KodiSimpleControl/driver.lua")
T.check("driver.lua loads", ok, err)
ok, err = pcall(OnDriverInit)
T.check("OnDriverInit", ok, err)
ok, err = pcall(OnDriverLateInit)
T.check("OnDriverLateInit", ok, err)
T.eq("Driver Version shown", Properties["Driver Version"], "20261130")

T.section("Only our own leftover binding is released")
T.eq("ours cleared", released[6100], "")
T.eq("the other driver's left alone", released[6101], nil)

T.section("It connects to Kodi on 9090 with fast keepalives")
local ws = currentSocket()
T.truthy("socket created", ws)
T.eq("status", Properties["WebSocket Status"], "Connecting")
T.eq("ping every 5 s", ws.pingInterval, 5)
T.eq("pong within 3 s", ws.pongResponseTimeout, 3)
local firstBinding = ws.netBinding
ShimPersistLand()
T.eq("binding recorded", C4:PersistGetValue("ws_binding"), firstBinding .. "|10.0.0.5")

establish(ws)
T.eq("connected", Properties["WebSocket Status"], "Connected")
T.eq("driver status", Properties["Driver Status"], "Connected")
T.eq("resync asks for active players", lastSent().method, "Player.GetActivePlayers")
receive(ws, { jsonrpc = "2.0", id = lastSent().id, result = {} })
T.eq("idle shows Stopped", Properties["Player State"], "Stopped")

T.section("Proxy commands reach Kodi")
sent = {}
ok, err = pcall(ReceivedFromProxy, 5001, "UP", {})
T.check("handled", ok, err)
T.eq("navigates when idle", sent[1].method, "Input.Up")
ReceivedFromProxy(5001, "PROGRAM_A", {})
T.eq("program button", sent[2].params.action, "osd")
sentToProxy = {}
ReceivedFromProxy(5001, "ON", {})
T.eq("home", sent[3].method, "Input.Home")
for _, p in ipairs(sentToProxy) do
  T.neq("no media_player ON notification", p.command, "ON")
end

T.section("A Kodi notification arriving as a frame drives the properties")
sent = {}
receive(ws, { jsonrpc = "2.0", method = "Player.OnPlay", params = { data = { item = { type = "movie" } } } })
T.eq("asks for players", sent[1].method, "Player.GetActivePlayers")
receive(ws, { jsonrpc = "2.0", id = sent[1].id, result = { { playerid = 1, type = "video" } } })
T.eq("playing", Properties["Player State"], "Playing")
T.eq("movie", Properties["Media Type"], "movie")

sent = {}
ReceivedFromProxy(5001, "UP", {})
T.eq("Kodi directionals seek during video", sent[1].params.action, "bigstepforward")

T.section("A frame split across two packets still arrives (v18 fix)")
sent = {}
ReceivedFromProxy(5001, "START_SCAN_FWD", {})
local whole =
  frame({ jsonrpc = "2.0", method = "Player.OnSpeedChanged", params = { data = { player = { speed = 0 } } } })
ReceivedFromNetwork(ws.netBinding, 9090, whole:sub(1, 1))
T.eq("not yet", Properties["Player State"], "Playing")
ReceivedFromNetwork(ws.netBinding, 9090, whole:sub(2))
T.eq("paused once whole", Properties["Player State"], "Paused")

T.section("Going offline reconnects on the same binding")
OnConnectionStatusChanged(ws.netBinding, 9090, "OFFLINE")
T.eq("disconnected", Properties["WebSocket Status"], "Disconnected")
local ws2 = settle("ws://10.0.0.5:9090/jsonrpc", ws)
T.truthy("new socket", ws2 and ws2 ~= ws)
T.eq("binding reused, not leaked", ws2.netBinding, firstBinding)
establish(ws2)
T.eq("connected again", Properties["WebSocket Status"], "Connected")

T.section("Changing the IP address reconnects to the new host")
Properties["IP Address"] = "10.0.0.6"
OnPropertyChanged("IP Address")
T.eq("disconnected", Properties["WebSocket Status"], "Disconnected")
local ws3 = settle("ws://10.0.0.6:9090/jsonrpc", nil)
T.truthy("socket to the new host", ws3)
ShimPersistLand()
T.eq("recorded", C4:PersistGetValue("ws_binding"), ws3.netBinding .. "|10.0.0.6")

T.section("A reconnect that fires before the old socket has closed waits for it")
establish(ws3)
OnConnectionStatusChanged(ws3.netBinding, 9090, "OFFLINE")
EC.ACTION_ReconnectWebSocket() -- reconnects at once: no socket left to tear down
T.eq("waits instead of reusing the closing socket", Properties["WebSocket Status"], "Disconnected")
local ws4 = settle("ws://10.0.0.6:9090/jsonrpc", ws3)
T.truthy("then connects with a fresh socket", ws4)

T.section("Driver actions")
ok, err = pcall(ExecuteCommand, "LUA_ACTION", { ACTION = "ACTION_DisconnectWebSocket" })
T.check("disconnect", ok, err)
T.eq("disconnected", Properties["WebSocket Status"], "Disconnected")
ShimFireTimers()
ok, err = pcall(ExecuteCommand, "LUA_ACTION", { ACTION = "ACTION_ReconnectWebSocket" })
T.check("reconnect", ok, err)
T.eq("connecting", Properties["WebSocket Status"], "Connecting")

T.section("Teardown forgets the binding and stops reconnecting")
ok, err = pcall(OnDriverDestroyed)
T.check("OnDriverDestroyed", ok, err)
ShimPersistLand()
T.eq("record dropped", C4:PersistGetValue("ws_binding"), nil)
ShimFireTimers()
ShimFireTimers()
T.eq("stays disconnected", Properties["WebSocket Status"], "Disconnected")

T.finish()
