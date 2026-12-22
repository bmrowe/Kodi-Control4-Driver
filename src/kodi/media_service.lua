--- Control4's side of the driver: the media service proxy (Now Playing and
--- the dashboard buttons), its output switch, and the rooms watching them.
--- @module "kodi.media_service"
require("lib.bindings")

local MediaService = {}
MediaService.__index = MediaService

MediaService.PROXY = 5001
MediaService.SWITCH = 5002
MediaService.SWITCH_INPUT = 1002
--- The device rooms list in Watch. Picking the media service itself opens its menu on
--- Halo; picking this plain player does not, and the driver then moves the room on to the
--- media service, which puts Halo on Now Playing.
MediaService.TILE = 5003
MediaService.ICON = "controller://driver/KodiSimpleControl/icons/device/device_512.png"

local CURRENT_DEVICE = 1000 -- room variable: the selected device
local LINKS = {
  { MediaService.PROXY, "video", 2002, MediaService.SWITCH_INPUT },
  { MediaService.PROXY, "audio", 4002, 3002 },
  { MediaService.TILE, "tile video", 2003, 1003 },
  { MediaService.TILE, "tile audio", 4003, 3003 },
}
local HAND_OVER_MS = 500 -- lets the room finish selecting the tile first
local TILE_NAME = "Kodi" -- its name in driver.xml

local XML = { ["<"] = "&lt;", [">"] = "&gt;", ["&"] = "&amp;", ['"'] = "&quot;", ["'"] = "&apos;" }

local function escape(value)
  return (tostring(value or ""):gsub("[<>&\"']", XML))
end

local function tag(name, value)
  return "<" .. name .. ">" .. escape(value) .. "</" .. name .. ">"
end

--- Asks the controller something, treating an error as no answer.
local function ask(method, ...)
  local ok, answer = pcall(C4[method], C4, ...)
  return ok and answer or nil
end

--- @param context table nowPlaying, logInfo, logDebug
function MediaService:new(context)
  return setmetatable({
    nowPlaying = assert(context.nowPlaying, "nowPlaying is required"),
    logInfo = context.logInfo or function() end,
    logDebug = context.logDebug or function() end,
    onTilePicked = context.onTilePicked or function() end,
    roomSources = {}, -- room id -> selected device id
    lastKey = nil,
  }, self)
end

-- Rooms ------------------------------------------------------------------------

--- The device id of the proxy on one of the driver's proxy bindings.
function MediaService:proxyId(binding)
  local consumers = ask("GetBoundConsumerDevices", C4:GetDeviceID(), binding)
  return type(consumers) == "table" and tonumber((next(consumers))) or nil
end

function MediaService:isOwnDevice(deviceId)
  deviceId = tonumber(deviceId)
  return deviceId ~= nil
    and deviceId ~= 0
    and (deviceId == self:proxyId(MediaService.PROXY) or deviceId == self:proxyId(MediaService.SWITCH))
end

--- Follows what each room is watching, so its Now Playing bar is right when it arrives.
function MediaService:watchRooms()
  for roomId in pairs(ask("GetDevicesByC4iName", "roomdevice.c4i") or {}) do
    roomId = tonumber(roomId)
    self.roomSources[roomId] = tonumber(ask("GetDeviceVariable", roomId, CURRENT_DEVICE)) or 0
    RegisterVariableListener(roomId, CURRENT_DEVICE, function(_, _, value)
      self.roomSources[roomId] = tonumber(value) or 0
      if self:isOwnDevice(value) then
        self:_roomBar(self:_view(), roomId)
      elseif self:isTile(value) then
        self:handOver(roomId)
      end
    end)
  end
end

function MediaService:isTile(deviceId)
  deviceId = tonumber(deviceId)
  return deviceId ~= nil and deviceId ~= 0 and deviceId == self:proxyId(MediaService.TILE)
end

--- A room picked the tile: launch, then move the room to the media service.
function MediaService:handOver(roomId)
  self.onTilePicked()
  SetTimer("KodiHandOver" .. roomId, HAND_OVER_MS, function()
    -- The room may have been switched to something else meanwhile.
    if self:isTile(self.roomSources[roomId]) then
      self:selectInRoom(roomId, "picked in Watch")
    end
  end)
end

function MediaService:roomsWatching()
  local rooms = {}
  for roomId, deviceId in pairs(self.roomSources) do
    if self:isOwnDevice(deviceId) then
      rooms[#rooms + 1] = roomId
    end
  end
  table.sort(rooms)
  return rooms
end

function MediaService:isRoomWatching(roomId)
  return self:isOwnDevice(ask("GetDeviceVariable", roomId, CURRENT_DEVICE) or self.roomSources[roomId])
end

--- Puts a room on Kodi unless it already is.
function MediaService:selectInRoom(roomId, why)
  local id = self:proxyId(MediaService.PROXY)
  roomId = tonumber(roomId)
  if not id or not roomId or roomId == 0 or self:isRoomWatching(roomId) then
    return
  end
  self.logInfo("Selecting Kodi in room " .. roomId .. " (" .. why .. ")")
  C4:SendToDevice(roomId, "SELECT_VIDEO_DEVICE", { deviceid = id })
end

--- Turns a room off, only while it is watching Kodi.
function MediaService:turnRoomOff(roomId)
  roomId = tonumber(roomId)
  if roomId and self:isRoomWatching(roomId) then
    self.logInfo("Turning off room " .. roomId)
    C4:SendToDevice(roomId, "ROOM_OFF", {})
  end
end

--- Connects the hidden links to the output switch. Director only makes them itself when
--- it creates the proxies, so after an update Kodi can be left with no path to a room.
--- @return boolean ready false while a proxy is still missing
function MediaService:linkSwitch()
  local switch = self:proxyId(MediaService.SWITCH)
  if not (switch and self:proxyId(MediaService.PROXY) and self:proxyId(MediaService.TILE)) then
    return false
  end
  for _, link in ipairs(LINKS) do
    local ok, made = pcall(Bind, self:proxyId(link[1]), link[3], switch, link[4], "HDMI")
    if not ok then
      self.logInfo("Could not connect the hidden " .. link[2] .. " link: " .. tostring(made))
    elseif made then
      self.logInfo("Connected the hidden " .. link[2] .. " link to the output switch")
    end
  end
  return true
end

--- Rooms list only the tile: the switch is plumbing, and the media service opens a menu.
function MediaService:showOnlyTile()
  local tile = self:proxyId(MediaService.TILE)
  if not tile then
    return
  end
  for _, binding in ipairs({ MediaService.SWITCH, MediaService.PROXY }) do
    local id = self:proxyId(binding)
    for roomId in pairs(id and ask("GetDevicesByC4iName", "roomdevice.c4i") or {}) do
      C4:SendToDevice(roomId, "SET_DEVICE_HIDDEN_STATE", { PROXY_GROUP = "ALL", DEVICE_ID = id, IS_HIDDEN = true })
    end
  end
  -- A new tile takes the name the installer gave the media service.
  local name = ask("GetDeviceDisplayName", self:proxyId(MediaService.PROXY))
  if name and name ~= TILE_NAME and ask("GetDeviceDisplayName", tile) == TILE_NAME then
    RenameDevice(tile, name)
  end
end

-- Now Playing ------------------------------------------------------------------

function MediaService:_send(name, body, navId, roomId)
  C4:SendToProxy(
    MediaService.PROXY,
    "SEND_EVENT",
    { NAVID = navId, ROOMS = roomId, NAME = name, EVTARGS = body },
    "COMMAND"
  )
end

--- Answers a Navigator's request.
function MediaService:reply(params, data)
  if params.NAVID and params.SEQ then
    C4:SendToProxy(MediaService.PROXY, "DATA_RECEIVED", { NAVID = params.NAVID, SEQ = params.SEQ, DATA = data or "" })
  end
end

--- What to show: the video, or the device's name and icon when nothing is playing.
function MediaService:_view()
  local current = self.nowPlaying.current
  if current then
    return { title = current.title, subtitle = current.subtitle, image = current.image or MediaService.ICON }
  end
  local id = self:proxyId(MediaService.PROXY)
  local name = id and ask("GetDeviceDisplayName", id)
  return { title = name and name ~= "" and name or "Kodi", subtitle = "", image = MediaService.ICON }
end

function MediaService:_dashboard()
  if not self.nowPlaying.current then
    return ""
  end
  return self.nowPlaying.playing and "SkipRev Pause SkipFwd" or "SkipRev Play SkipFwd"
end

function MediaService:publishDashboard(navId, roomId)
  self:_send("DashboardChanged", tag("Items", self:_dashboard()), navId, roomId)
end

--- The Now Playing screen reads its art from the queue item's ImageUrl. navId and roomId
--- answer the Navigator that asked; without them every Navigator hears it.
function MediaService:publishQueue(navId, roomId)
  local view = self:_view()
  local item = tag("id", 1)
    .. tag("mediatype", "music")
    .. tag("Title", view.title)
    .. tag("SubTitle", view.subtitle)
    .. tag("ImageUrl", view.image)
    .. '<image_list width="512" height="512">'
    .. escape(view.image)
    .. "</image_list>"
  self:_send(
    "QueueChanged",
    tag("NowPlayingIndex", 1)
      .. "<List><item>"
      .. item
      .. "</item></List>"
      .. "<NowPlaying><can_shuffle>false</can_shuffle><can_repeat>false</can_repeat></NowPlaying>",
    navId,
    roomId
  )
end

function MediaService:_roomBar(view, roomId)
  C4:SendToProxy(MediaService.PROXY, "UPDATE_MEDIA_INFO", {
    LINE1 = view.title,
    LINE2 = view.subtitle,
    LINE3 = "",
    LINE4 = "",
    TITLE = view.title,
    ARTIST = view.subtitle,
    ALBUM = "",
    GENRE = "",
    IMAGEURL = C4:Base64Encode(view.image),
    MERGE = "False",
    ROOMID = roomId and tostring(roomId) or nil,
  }, "COMMAND", true)
end

--- Sends Now Playing everywhere, if it changed since last time or `force` is set.
function MediaService:publish(force)
  local view = self:_view()
  local key = table.concat({ view.title, view.subtitle, view.image, self:_dashboard() }, "\n")
  if key == self.lastKey and not force then
    return
  end
  self.lastKey = key
  self:_roomBar(view)
  for _, roomId in ipairs(self:roomsWatching()) do
    self:_roomBar(view, roomId)
  end
  self:publishQueue()
  self:publishDashboard()
end

-- Menu -------------------------------------------------------------------------

--- Sends a Navigator to the Now Playing screen. Only an answer to a tapped item may say
--- this: put in front of the menu's own list, Halo shows "No results found".
MediaService.GO_TO_NOW_PLAYING = "<NextScreen>#nowplaying</NextScreen>"

local function menuItem(id, title, subtitle, image)
  return "<item>"
    .. tag("id", id)
    .. tag("title", title)
    .. tag("subtitle", subtitle)
    .. tag("default_action", "OpenPlex")
    .. '<image_list width="300" height="300">'
    .. escape(image)
    .. "</image_list></item>"
end

--- The page Halo lands on when Kodi is picked in Watch: what is playing, or what the pick
--- is doing. It stays up as it was sent, so the wording has to hold once Plex is open.
--- Tapping the item launches again if Plex is not on screen, then goes to Now Playing.
--- @param status table `online`: Kodi is connected; `launches`: a pick launches PM4K
function MediaService:menu(status)
  if not status.online then
    return "<List>"
      .. menuItem("plex", "Kodi isn't responding", "Check that the player is on", MediaService.ICON)
      .. "</List>"
  end
  if self.nowPlaying.current then
    local view = self:_view()
    return "<List><item>"
      .. tag("title", self.nowPlaying.playing and "Now Playing" or "Paused")
      .. tag("isHeader", "true")
      .. "</item>"
      .. menuItem("nowplaying", view.title, view.subtitle, view.image)
      .. "</List>"
  end
  local title, subtitle = "Open Plex", "Nothing is playing"
  if status.launches then
    title, subtitle = "Plex is opening on your TV", "Use the remote to choose something to watch"
  end
  return "<List>" .. menuItem("plex", title, subtitle, MediaService.ICON) .. "</List>"
end

return MediaService
