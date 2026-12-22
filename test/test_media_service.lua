-- The media service side end to end: Now Playing events, artwork without the Plex
-- token, the output switch, rooms, and the driver.xml that declares them.
--
-- Run from the driver root:
--   ./test/run_test.sh test_media_service.lua

local T = require("testlib")
require("c4_shim")
local F = require("c4_fixtures")
local JSON = require("JSON")

local clock = F.virtualClock()
-- The PM4K launch guard counts in os.time seconds.
local realTime = os.time
function os.time(t)
  return t and realTime(t) or math.floor(clock.now() / 1000)
end
local DRIVER, KODI, OUTPUT, TILE, DEN, OFFICE = C4:GetDeviceID(), 101, 102, 103, 12, 260
local HOST = "10.0.0.5"
local TOKEN = "SECRETplextoken12345"
local ICON = "controller://driver/KodiSimpleControl/icons/device/device_512.png"

function C4:JsonEncode(v)
  return JSON:encode(v)
end
function C4:JsonDecode(s)
  return JSON:decode(s)
end
function C4:UpdateProperty(name, value)
  Properties[name] = value
end
local configInfo = C4.GetDriverConfigInfo
function C4:GetDriverConfigInfo(section)
  local known = { minimum_os_version = "3.3.0", version = "20261221" }
  return known[section] or configInfo(self, section)
end

ShimSetDevices({
  [KODI] = { driverFileName = "media_service.c4i", deviceName = "Plex" },
  [OUTPUT] = { driverFileName = "avswitch.c4i", deviceName = "Kodi Output" },
  [TILE] = { driverFileName = "media_player.c4i", deviceName = "Kodi" },
  [DEN] = { driverFileName = "roomdevice.c4i", deviceName = "Den" },
  [OFFICE] = { driverFileName = "roomdevice.c4i", deviceName = "Office" },
})
ShimSetRoom(DEN)
C4:Bind(DRIVER, 5001, KODI, 5001, "MediaService")
C4:Bind(DRIVER, 5002, OUTPUT, 5001, "AVSWITCH")
C4:Bind(DRIVER, 5003, TILE, 5001, "MEDIA_PLAYER")
local renamed = {}
function C4:RenameDevice(device, name)
  renamed[#renamed + 1] = { device, name }
end

local roomDevice = { [DEN] = 0, [OFFICE] = 0 }
function C4:GetDeviceVariable(device)
  return tostring(roomDevice[device] or 0)
end

local toProxy, toDevice = {}, {}
function C4:SendToProxy(binding, command, params)
  local copy = {}
  for k, v in pairs(params) do
    copy[k] = v
  end
  toProxy[#toProxy + 1] = { binding = binding, command = command, params = copy }
end
local function putRoomOn(room, device)
  roomDevice[room] = device
  OnWatchedVariableChanged(room, 1000, tostring(device))
end
function C4:SendToDevice(device, command, params)
  toDevice[#toDevice + 1] = { device = device, command = command, params = params }
  if command == "SELECT_VIDEO_DEVICE" then
    putRoomOn(device, tonumber(params.deviceid))
  elseif command == "ROOM_OFF" then
    putRoomOn(device, 0)
  end
end

local logged = {}
local realPrint = print
local function capture(...)
  local parts = {}
  for i = 1, select("#", ...) do
    parts[i] = tostring((select(i, ...)))
  end
  logged[#logged + 1] = table.concat(parts, " ")
end
for _, name in ipairs({ "DebugLog", "ErrorLog" }) do
  C4[name] = function(_, message)
    capture(message)
  end
end

-- Kodi, answering the driver's requests ----------------------------------------
local function wrapped(kind)
  local plex = "https://plex.example/photo/:/transcode?url=%2F" .. kind .. "&X-Plex-Token=" .. TOKEN
  return "image://" .. plex:gsub("[^%w%-%._~]", function(c)
    return string.format("%%%02x", c:byte())
  end) .. "/",
    plex
end
local POSTER, POSTER_URL = wrapped("poster")
local MOVIE = { type = "movie", title = "Top Gun: Maverick", year = 2022, season = -1, episode = -1, showtitle = "" }
MOVIE.art = { poster = POSTER, thumb = (wrapped("thumb")), icon = "image://DefaultFolder.png/" }
local EPISODE = { type = "episode", title = "Such a Time", showtitle = "Nocturne <&>", season = 1, episode = 2 }
EPISODE.year, EPISODE.art = 2026, MOVIE.art

local kodi = {
  players = {},
  speed = 1,
  item = nil,
  window = "Home.xml",
  cached = {}, -- picture address -> saved file
  settings = { webserver = true, webserverport = 8080, webserverauthentication = false, webserverssl = false },
  requests = {},
}
function kodi:answer(request)
  local method, params = request.method, request.params
  if method == "Player.GetActivePlayers" then
    return self.players
  elseif method == "Player.GetProperties" then
    return { speed = self.speed }
  elseif method == "Player.GetItem" then
    return { item = self.item }
  elseif method == "Settings.GetSettingValue" then
    return { value = self.settings[params.setting:gsub("^services%.", "")] }
  elseif method == "Textures.GetTextures" then
    local file = self.cached[params.filter.value]
    return { textures = file and { { cachedurl = file, textureid = 1 } } or {} }
  elseif method == "XBMC.GetInfoLabels" then
    return { ["Window.Property(xmlfile)"] = self.window }
  end
  return "OK"
end

local WebSocket = require("drivers-common-public.module.websocket")
local receive
function WebSocket:Send(payload)
  local request = JSON:decode(payload)
  kodi.requests[#kodi.requests + 1] = request
  clock.at(1, function()
    receive({ jsonrpc = "2.0", id = request.id, result = kodi:answer(request) })
  end)
  return self
end
local function socket()
  return WebSocket.Sockets["ws://" .. HOST .. ":9090/jsonrpc"]
end
function receive(message)
  local ws = socket()
  if ws then
    ws.ProcessMessage(ws, JSON:encode(message))
  end
end
local function notify(method)
  receive({ jsonrpc = "2.0", method = method, params = { data = {} } })
  clock.run(50)
end

-- Loading a picture from Kodi's web server makes Kodi save a copy.
local fetched = {}
function C4:CreateTCPClient()
  local client = {}
  for _, event in ipairs({ "OnConnect", "OnRead", "OnDisconnect", "OnError" }) do
    client[event] = function(self, fn)
      self["_" .. event] = fn
      return self
    end
  end
  function client:Connect(host, port)
    self.to = host .. ":" .. port
    self._OnConnect(self)
    return self
  end
  function client:Write(data)
    fetched[#fetched + 1] = { to = self.to, data = data }
  end
  function client:ReadUpTo()
    if self.answered then
      return clock.at(1, function()
        self._OnDisconnect(self)
      end)
    end
    self.answered = true
    clock.at(1, function()
      kodi.cached[POSTER_URL] = kodi.savesAs
      self._OnRead(self, "HTTP/1.1 200 OK\r\n\r\n...")
    end)
  end
  function client:Close() end
  return client
end

-- Reading back what was sent ---------------------------------------------------
local function events(name)
  local out = {}
  for _, p in ipairs(toProxy) do
    if p.command == "SEND_EVENT" and p.params.NAME == name then
      out[#out + 1] = p.params
    end
  end
  return out
end
local function lastEvent(name)
  local all = events(name)
  return all[#all] or { EVTARGS = "" }
end
local function queue(field)
  return lastEvent("QueueChanged").EVTARGS:match("<" .. field .. ">(.-)</" .. field .. ">")
end
local function buttons()
  return lastEvent("DashboardChanged").EVTARGS:match("<Items>(.-)</Items>")
end
local function bars()
  local out = {}
  for _, p in ipairs(toProxy) do
    if p.command == "UPDATE_MEDIA_INFO" then
      out[#out + 1] = p.params
    end
  end
  return out
end
local function sentToDevice(command)
  local out = {}
  for _, d in ipairs(toDevice) do
    if d.command == command then
      out[#out + 1] = d.device
    end
  end
  table.sort(out)
  return out
end
local function asked(method)
  local n = 0
  for _, r in ipairs(kodi.requests) do
    if r.method == method then
      n = n + 1
    end
  end
  return n
end
local function forget()
  toProxy, toDevice, kodi.requests, fetched = {}, {}, {}, {}
end

-- Start ------------------------------------------------------------------------
local xmlFile = assert(io.open(F.repoRoot() .. "/drivers/KodiSimpleControl/driver.xml"))
local xml = xmlFile:read("*a")
xmlFile:close()
F.seedProperties(xml)
Properties["IP Address"] = HOST
Properties["Startup Action on ON"] = "Launch PM4K (script.plexmod)"
Properties["Log Level"] = "6 - Ultra"
Properties["Log Mode"] = "Print and Log"
print = capture

dofile(F.repoRoot() .. "/drivers/KodiSimpleControl/driver.lua")
OnDriverInit()
OnDriverLateInit()

T.section("The hidden links to the output switch are made when missing")
T.eq("video", C4:GetBoundProviderDevice(OUTPUT, 1002), KODI)
T.eq("audio", C4:GetBoundProviderDevice(OUTPUT, 3002), KODI)
T.eq("tile video", C4:GetBoundProviderDevice(OUTPUT, 1003), TILE)
T.eq("tile audio", C4:GetBoundProviderDevice(OUTPUT, 3003), TILE)
local binds = 0
local realBind = C4.Bind
function C4:Bind(...)
  binds = binds + 1
  return realBind(self, ...)
end

local function connect()
  local ws = socket()
  ws.connected, ws.running = true, true
  ws:Established()
  clock.run(50)
end
connect()
clock.run(16000)
T.eq("and left alone once made", binds, 0)

T.section("Rooms list only the tile")
local hidden = {}
for _, d in ipairs(toDevice) do
  if d.command == "SET_DEVICE_HIDDEN_STATE" then
    hidden[d.params.DEVICE_ID .. " in " .. d.device] = d.params.IS_HIDDEN
  end
end
T.eq("switch and media service hidden in both rooms", hidden, {
  [OUTPUT .. " in " .. DEN] = true,
  [OUTPUT .. " in " .. OFFICE] = true,
  [KODI .. " in " .. DEN] = true,
  [KODI .. " in " .. OFFICE] = true,
})
T.eq("the tile takes the media service's name", renamed[1], { TILE, "Plex" })

T.section("Idle: the device's name and icon, no buttons")
T.eq("title", queue("Title"), "Plex")
T.eq("icon", queue("ImageUrl"), ICON)
T.eq("no buttons", buttons(), "")

T.section("Picking Kodi in Watch launches PM4K once, however it is announced")
forget()
putRoomOn(DEN, KODI)
ReceivedFromProxy(5001, "DEVICE_SELECTED", { idRoom = DEN })
ReceivedFromProxy(5002, "SET_INPUT", { INPUT = "1002", OUTPUT = "2000" })
ReceivedFromProxy(5001, "ON", {})
clock.run(100)
T.eq("one launch", asked("Player.Open"), 1)
local feedback
for _, p in ipairs(toProxy) do
  feedback = p.command == "INPUT_OUTPUT_CHANGED" and p or feedback
end
T.eq("the switch confirms its input", feedback and { feedback.binding, feedback.params.INPUT }, { 5002, "1002" })
kodi.window = "/addons/script.plexmod/script-plex-home.xml"

T.section("A movie: title at once, then artwork once Kodi has saved a copy")
forget()
kodi.savesAs = "4/421bd1cf.jpg"
kodi.players, kodi.item = { { playerid = 1, type = "video" } }, MOVIE
receive({ jsonrpc = "2.0", method = "Player.OnAVStart", params = { data = {} } })
clock.run(4)
T.eq("title", queue("Title"), "Top Gun: Maverick")
T.eq("year", queue("SubTitle"), "2022")
T.eq("icon meanwhile", queue("ImageUrl"), ICON)
clock.run(100)
local ART = "http://10.0.0.5:8080/image/image%3A%2F%2Fspecial%253A%252F%252Fprofile"
  .. "%252FThumbnails%252F4%252F421bd1cf.jpg%2F"
T.eq("Kodi was asked to load it", #fetched, 1)
T.eq("from its own web server", fetched[1].to, "10.0.0.5:8080")
T.eq("artwork", queue("ImageUrl"), ART)
T.eq("pause button", buttons(), "SkipRev Pause SkipFwd")

T.section("The room's bar: once with no room, once per watching room")
local sent = bars()
local last, before = sent[#sent], sent[#sent - 1]
T.eq("no room", before.ROOMID, nil)
T.eq("the Den, not the Office", last.ROOMID, tostring(DEN))
T.eq("title", last.TITLE, "Top Gun: Maverick")
T.eq("base64 artwork", last.IMAGEURL, C4:Base64Encode(ART))
T.eq("replaces what was there", last.MERGE, "False")

T.section("GetQueue answers the Navigator that asked")
forget()
ReceivedFromProxy(5001, "GetQueue", { NAVID = "nav1", SEQ = "7", ROOMID = "12" })
T.eq("one queue", #events("QueueChanged"), 1)
T.eq("to it", { lastEvent("QueueChanged").NAVID, lastEvent("QueueChanged").ROOMS }, { "nav1", "12" })
T.eq("request closed", { toProxy[1].command, toProxy[1].params.SEQ }, { "DATA_RECEIVED", "7" })

T.section("A room that arrives later gets its own bar")
forget()
putRoomOn(OFFICE, KODI)
T.eq("Office", bars()[1] and bars()[1].ROOMID, tostring(OFFICE))
putRoomOn(OFFICE, 0)

T.section("Pause and play change the buttons, not the title")
kodi.speed = 0
notify("Player.OnPause")
T.eq("play button", buttons(), "SkipRev Play SkipFwd")
kodi.speed = 1
notify("Player.OnResume")
T.eq("pause button", buttons(), "SkipRev Pause SkipFwd")

T.section("Picking Kodi again mid-movie leaves the movie alone")
clock.run(11000)
forget()
Properties["Startup Action on ON"] = "Kodi Home"
ReceivedFromProxy(5001, "DEVICE_SELECTED", { idRoom = DEN })
clock.run(50)
T.eq("no Home", asked("Input.Home"), 0)
Properties["Startup Action on ON"] = "Launch PM4K (script.plexmod)"

T.section("Remote keys, on both proxies")
forget()
ReceivedFromProxy(5001, "PAUSE", {})
ReceivedFromProxy(5001, "SKIP_FWD", {})
ReceivedFromProxy(5001, "LEFT", {})
ReceivedFromProxy(5002, "PASSTHROUGH", { PASSTHROUGH_COMMAND = "ENTER" })
local seen = {}
for i, r in ipairs(kodi.requests) do
  seen[i] = r.params and r.params.action or r.method
end
T.eq("reach Kodi", seen, { "pause", "stepforward", "Input.Left", "Input.Select" })
forget()
ReceivedFromProxy(5001, "START_DOWN", {})
clock.run(450)
ReceivedFromProxy(5001, "END_DOWN", {})
clock.run(1000)
T.eq("a held key repeats until END_", asked("Input.Down"), 3)

T.section("Stopping clears the title and artwork")
kodi.players, kodi.item = {}, nil
notify("Player.OnStop")
T.eq("title", queue("Title"), "Plex")
T.eq("icon", queue("ImageUrl"), ICON)
T.eq("bar", bars()[#bars()].TITLE, "Plex")
T.eq("buttons", buttons(), "")

T.section("An episode: show, season and episode; a saved copy is used directly")
forget()
kodi.players, kodi.item = { { playerid = 1, type = "video" } }, EPISODE
notify("Player.OnAVStart")
T.eq("title", queue("Title"), "Such a Time")
T.eq("subtitle, escaped", queue("SubTitle"), "Nocturne &lt;&amp;&gt; S1 E2")
T.eq("artwork", queue("ImageUrl"), ART)
T.eq("nothing to load", #fetched, 0)

T.section("Kodi offline: kept through a reconnect, cleared after 30 seconds")
socket():Offline()
clock.run(20000)
T.eq("still shown", queue("Title"), "Such a Time")
clock.run(11000)
T.eq("cleared", queue("Title"), "Plex")

T.section("No artwork Navigators cannot load: a password on the web server means the icon")
kodi.settings.webserverauthentication = true
forget()
connect()
clock.run(3000)
T.eq("title is back", queue("Title"), "Such a Time")
T.eq("icon", queue("ImageUrl"), ICON)
T.eq("no lookup", asked("Textures.GetTextures"), 0)
kodi.players, kodi.item = {}, nil
notify("Player.OnStop")

T.section("One pick in Watch is enough: DEVICE_SELECTED alone launches PM4K")
putRoomOn(DEN, KODI)
clock.run(11000)
kodi.window = "Home.xml"
forget()
ReceivedFromProxy(5001, "DEVICE_SELECTED", { idRoom = DEN })
clock.run(50)
T.eq("one launch", asked("Player.Open"), 1)

T.section("So does the output switch being picked")
clock.run(11000)
forget()
ReceivedFromProxy(5002, "SET_INPUT", { INPUT = "1002", OUTPUT = "2000" })
clock.run(50)
T.eq("one launch", asked("Player.Open"), 1)

T.section("One pick on Halo: it only asks for the menu, twice, and that is enough")
putRoomOn(DEN, 708)
clock.run(11000)
forget()
local function browse(seq)
  local tab = '<args><arg name="screenId">PlexScreen</arg><arg name="tabId">Plex</arg></args>'
  ReceivedFromProxy(5001, "Browse", { NAVID = "halo", SEQ = seq, ROOMID = "12", ARGS = tab })
end
browse("55")
roomDevice[DEN] = 708 -- the room has not caught up yet
browse("56")
clock.run(50)
T.eq("room selected once", sentToDevice("SELECT_VIDEO_DEVICE"), { DEN })
T.eq("one launch", asked("Player.Open"), 1)
local answers = {}
for _, p in ipairs(toProxy) do
  if p.command == "DATA_RECEIVED" then
    answers[#answers + 1] = p.params
  end
end
T.eq("both requests answered", { answers[1].SEQ, answers[2].SEQ }, { "55", "56" })
T.eq("a plain list, or Halo finds no results", answers[1].DATA:match("^<List>.*</List>$") ~= nil, true)
T.excludes("no screen change in it", answers[1].DATA, "NextScreen")
T.contains("it says what is happening", answers[1].DATA, "<title>Plex is opening on your TV</title>")
T.excludes("and does not ask for it again", answers[1].DATA, "Open Plex")

T.section("The page when a pick does not launch PM4K, and when Kodi is away")
local menu = require("kodi.media_service").menu
local idle = { nowPlaying = {} }
T.contains("not launching: Open Plex", menu(idle, { online = true }), "<title>Open Plex</title>")
local away = menu(idle, { online = false, launches = true })
T.contains("Kodi away: says so", away, "responding</title>")
T.excludes("Kodi away: no false promise", away, "opening")
T.eq("still valid XML", type(C4:ParseXml(away)), "table")

T.section("Opening it mid-movie selects the room and leaves the movie alone")
putRoomOn(DEN, 708)
clock.run(11000)
kodi.players, kodi.item = { { playerid = 1, type = "video" } }, MOVIE
notify("Player.OnAVStart")
forget()
browse("57")
clock.run(50)
T.eq("room selected", sentToDevice("SELECT_VIDEO_DEVICE"), { DEN })
T.eq("no launch", asked("Player.Open"), 0)
local page
for _, p in ipairs(toProxy) do
  page = p.command == "DATA_RECEIVED" and p.params.DATA or page
end
T.contains(
  "what is playing comes first",
  page,
  "<List><item><title>Now Playing</title><isHeader>true</isHeader></item>"
)
T.contains("title and year", page, "<title>Top Gun: Maverick</title><subtitle>2022</subtitle>")
T.excludes("no launch button mid-movie", page, "Open Plex")
T.eq("the page holds valid XML", type(C4:ParseXml(page)), "table")
forget()
local tapped = { NAVID = "halo", SEQ = "58", ROOMID = "12", ARGS = '<args><arg name="id">nowplaying</arg></args>' }
ReceivedFromProxy(5001, "OpenPlex", tapped)
clock.run(50)
T.eq("tapping it goes to Now Playing", toProxy[1].params.DATA, "<NextScreen>#nowplaying</NextScreen>")
T.eq("without asking PM4K to launch", asked("Player.GetActivePlayers"), 0)
kodi.players, kodi.item = {}, nil
notify("Player.OnStop")

T.section("One click on the tile: launch, and on to the media service")
putRoomOn(DEN, 708)
clock.run(11000)
forget()
putRoomOn(DEN, TILE)
ReceivedFromProxy(5002, "SET_INPUT", { INPUT = "1003", OUTPUT = "2000" })
ReceivedFromProxy(5003, "ON", {})
clock.run(100)
T.eq("launched at once", asked("Player.Open"), 1)
T.eq("the room settles first", sentToDevice("SELECT_VIDEO_DEVICE"), {})
clock.run(500)
T.eq("then moves on", { sentToDevice("SELECT_VIDEO_DEVICE"), roomDevice[DEN] }, { { DEN }, KODI })
ReceivedFromProxy(5003, "OFF", {})
ReceivedFromProxy(5002, "SET_INPUT", { INPUT = "1002", OUTPUT = "2000" })
ReceivedFromProxy(5001, "ON", {})
clock.run(5000)
T.eq("still one launch, one move", { asked("Player.Open"), #sentToDevice("SELECT_VIDEO_DEVICE") }, { 1, 1 })

T.section("Changing your mind right after clicking the tile")
clock.run(11000)
putRoomOn(DEN, TILE)
forget()
putRoomOn(DEN, 708)
clock.run(1000)
T.eq("the room is not pulled back", { sentToDevice("SELECT_VIDEO_DEVICE"), roomDevice[DEN] }, { {}, 708 })

T.section("The Open Plex item")
putRoomOn(DEN, 708)
clock.run(11000)
forget()
local chosen = { NAVID = "halo", SEQ = "9", ROOMID = "12", ARGS = '<args><arg name="id">plex</arg></args>' }
ReceivedFromProxy(5001, "OpenPlex", chosen)
clock.run(50)
T.eq("room selected", sentToDevice("SELECT_VIDEO_DEVICE"), { DEN })
T.eq("one launch", asked("Player.Open"), 1)

T.section("Auto Room On and Off use the driver's own room")
Properties["Auto Room On"], Properties["Auto Room Off"] = "ON", "ON"
putRoomOn(DEN, 0)
clock.run(11000)
forget()
kodi.players, kodi.item = { { playerid = 1, type = "video" } }, MOVIE
notify("Player.OnPlay")
T.eq("on", sentToDevice("SELECT_VIDEO_DEVICE"), { DEN })
kodi.players = {}
notify("Player.OnStop")
T.eq("off", sentToDevice("ROOM_OFF"), { DEN })
putRoomOn(DEN, 555)
forget()
kodi.players = { { playerid = 1, type = "video" } }
Properties["Auto Room On"] = "OFF"
notify("Player.OnPlay")
kodi.players = {}
notify("Player.OnStop")
T.eq("a room watching something else is left on", sentToDevice("ROOM_OFF"), {})

T.section("The Plex token goes nowhere but Kodi, even at the most verbose log level")
print = realPrint
local leaks = 0
for _, line in ipairs(logged) do
  leaks = leaks + (line:find(TOKEN, 1, true) and 1 or 0)
end
T.eq("logs were captured", #logged > 20, true)
T.eq("none hold the token", leaks, 0)
T.eq("no timer errors", clock.errors, {})

-- driver.xml -------------------------------------------------------------------
T.section("driver.xml: proxies, routing and capabilities")
local function strip(block)
  return (block:gsub("%s+", " "))
end
T.eq(
  "primary media service",
  xml:match('proxybindingid="5001"[^>]*primary="True"[^>]*>([%w_]+)</proxy>'),
  "media_service"
)
T.eq("output switch", xml:match('<proxy proxybindingid="5002"[^>]*>([%w_]+)</proxy>'), "avswitch")
local connections = {}
for attrs, body in xml:gmatch("<connection([^>]*)>(.-)</connection>") do
  connections[tonumber(body:match("<id>(%d+)</id>"))] = {
    proxy = tonumber(attrs:match('"(%d+)"')),
    consumer = body:match("<consumer>(%a+)<"),
    autobind = body:match("<idautobind>(%d+)<"),
    hidden = body:match("<hidden>(%a+)<"),
    class = body:match("<classname>([%w_]+)<"),
  }
end
local function link(proxy, consumer, autobind)
  return { proxy = proxy, consumer = consumer, autobind = autobind, hidden = autobind and "True", class = "HDMI" }
end
T.eq("HDMI Out is on the switch", connections[2000], link(5002, "False"))
T.eq("video out of Kodi", connections[2002], link(5001, "False", "57002"))
T.eq("video into the switch", connections[1002], link(5002, "True", "57002"))
T.eq("audio out of Kodi", connections[4002], link(5001, "False", "57004"))
T.eq("audio into the switch", connections[3002], link(5002, "True", "57004"))
T.eq("tile", xml:match('<proxy proxybindingid="5003"[^>]*>([%w_]+)</proxy>'), "media_player")
T.eq("video out of the tile", connections[2003], link(5003, "False", "57003"))
T.eq("tile video into the switch", connections[1003], link(5002, "True", "57003"))
T.eq("audio out of the tile", connections[4003], link(5003, "False", "57005"))
T.eq("tile audio into the switch", connections[3003], link(5002, "True", "57005"))
T.contains("switch can be selected", xml, '<can_select proxybindingid="5002">True</can_select>')
T.contains("switch can be selected without a menu too", xml, "<ui_selects_device>True</ui_selects_device>")
T.contains("a pick is not held back", xml, "<list_no_autoselect>False</list_no_autoselect>")
T.contains("a pick asks Browse", strip(xml), "<DataCommand> <Name>Browse</Name>")
T.contains("menu action", strip(xml), "<Id>OpenPlex</Id> <Name>Open</Name> <Command> <Name>OpenPlex</Name>")
for _, button in ipairs({ "Play", "Pause", "SkipRev", "SkipFwd" }) do
  T.contains("button " .. button, strip(xml), "<Transport> <Id>" .. button .. "</Id>")
end
local missing = {}
for path in (xml .. ICON .. "<"):gmatch("controller://driver/KodiSimpleControl/([^<]+)<") do
  local f = io.open(F.repoRoot() .. "/drivers/KodiSimpleControl/www/" .. path)
  if f then
    f:close()
  else
    missing[#missing + 1] = path
  end
end
T.eq("every icon exists", missing, {})

T.finish()
