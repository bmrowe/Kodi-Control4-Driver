--- Finds a picture address a Navigator can load, for what Kodi is playing.
---
--- PM4K gives Kodi Plex picture addresses that carry the owner's Plex token. Those
--- must never reach a Navigator or a log. Kodi keeps its own copy of each picture,
--- and serves it from an address without the token, so that is the only address this
--- module ever hands out.
--- @module "kodi.artwork"
local Artwork = {}
Artwork.__index = Artwork

local FETCH_TIMEOUT_MS = 10000
local LOOKUP_RETRY_MS = 1000
local LOOKUP_ATTEMPTS = 3

local function urlEncode(s)
  return (tostring(s):gsub("[^%w%-%._~]", function(c)
    return string.format("%%%02X", c:byte())
  end))
end

local function urlDecode(s)
  return (tostring(s):gsub("%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end))
end

local function jsonString(s)
  return '"' .. tostring(s):gsub('[%c"\\]', function(c)
    return string.format("\\u%04x", c:byte())
  end) .. '"'
end

--- "image://<encoded address>/" to the address Kodi files the picture under.
function Artwork.unwrap(image)
  local inner = tostring(image or ""):match("^image://(.-)/?$")
  return inner and urlDecode(inner) or tostring(image or "")
end

--- The poster, else the thumbnail, else the fanart. nil when there is none.
function Artwork.choose(item)
  local art = type(item) == "table" and type(item.art) == "table" and item.art or {}
  for _, image in ipairs({ art.poster or "", art.thumb or "", art.fanart or "" }) do
    if image ~= "" then
      return image
    end
  end
end

--- The address of Kodi's saved copy, or nil unless `cached` looks like one.
function Artwork.cachedUrl(host, port, cached)
  if type(cached) ~= "string" or not cached:match("^%x/%x+%.%a+$") then
    return nil
  end
  local path = "image://" .. urlEncode("special://profile/Thumbnails/" .. cached) .. "/"
  return string.format("http://%s:%d/image/%s", host, port, urlEncode(path))
end

--- @param context table kodiRpc, getHost, setTimer, cancelTimer, logInfo, logDebug
function Artwork:new(context)
  return setmetatable({
    kodiRpc = assert(context.kodiRpc, "kodiRpc is required"),
    getHost = assert(context.getHost, "getHost is required"),
    setTimer = assert(context.setTimer, "setTimer is required"),
    cancelTimer = assert(context.cancelTimer, "cancelTimer is required"),
    logInfo = context.logInfo or function() end,
    logDebug = context.logDebug or function() end,
    port = nil, -- Kodi's web server port, once known to be usable
  }, self)
end

--- Asks Kodi whether its web server can hand pictures to a Navigator: it has to be on,
--- without a password or a self-signed certificate. Calls done() when settled.
function Artwork:readWebServer(done)
  self.port = nil
  local values, waiting, failed = {}, 4, false
  local function got(name)
    return function(result, err)
      if err or type(result) ~= "table" then
        failed = true
      else
        values[name] = result.value
      end
      waiting = waiting - 1
      if waiting > 0 then
        return
      end
      if failed then
        self.logInfo("Artwork is off: could not read Kodi's web server settings")
      elseif values.webserver ~= true then
        self.logInfo("Artwork is off: turn on Settings > Services > Control > Allow remote control via HTTP in Kodi")
      elseif values.webserverauthentication ~= false then
        self.logInfo("Artwork is off: Kodi's web server asks for a password")
      elseif values.webserverssl ~= false then
        self.logInfo("Artwork is off: Kodi's web server uses SSL")
      else
        self.port = tonumber(values.webserverport)
      end
      done()
    end
  end
  for _, name in ipairs({ "webserver", "webserverport", "webserverauthentication", "webserverssl" }) do
    self.kodiRpc:sendRequest("Settings.GetSettingValue", { setting = "services." .. name }, got(name))
  end
end

--- Has Kodi load the picture, which makes it save a copy. A plain TCP request, because
--- the address holds the token and Director may log the addresses given to C4:url.
function Artwork:_prime(image, done)
  local finished, timer = false, nil
  local client
  local function finish()
    if finished then
      return
    end
    finished = true
    self.cancelTimer(timer)
    pcall(function()
      client:Close()
    end)
    done()
  end
  timer = self.setTimer(FETCH_TIMEOUT_MS, finish)
  local ok = pcall(function()
    client = C4:CreateTCPClient()
    client
      :OnConnect(function(c)
        c:Write(
          "GET /image/"
            .. urlEncode(image)
            .. " HTTP/1.1\r\nHost: "
            .. self.getHost()
            .. "\r\nConnection: close\r\n\r\n"
        )
        c:ReadUpTo(4096)
      end)
      :OnRead(function(c)
        if not finished then
          c:ReadUpTo(4096)
        end
      end)
      :OnDisconnect(finish)
      :OnError(finish)
    client:Connect(self.getHost(), self.port)
  end)
  if not ok then
    finish()
  end
end

function Artwork:_lookup(image, done)
  self.kodiRpc:sendRawParamsRequest(
    "Textures.GetTextures",
    '{"properties":["cachedurl"],"filter":{"field":"url","operator":"is","value":'
      .. jsonString(Artwork.unwrap(image))
      .. "}}",
    function(result, err)
      local textures = not err and type(result) == "table" and result.textures
      local first = type(textures) == "table" and textures[1]
      done(first and Artwork.cachedUrl(self.getHost(), self.port, first.cachedurl) or nil)
    end
  )
end

--- Calls done(url) once, with an address safe for a Navigator, or nil when there is none.
--- `stillWanted` stops the work when something else has started playing.
function Artwork:find(image, stillWanted, done)
  if not image or not self.port then
    return done(nil)
  end
  local attempts = 0
  local function try()
    if not stillWanted() then
      return
    end
    attempts = attempts + 1
    self:_lookup(image, function(url)
      if not stillWanted() then
        return
      end
      if url then
        done(url)
      elseif attempts == 1 then
        self.logDebug("Kodi has no saved copy of the artwork yet; asking it to load it")
        self:_prime(image, try)
      elseif attempts < LOOKUP_ATTEMPTS then
        self.setTimer(LOOKUP_RETRY_MS, try)
      else
        self.logInfo("Kodi has no saved copy of the artwork; using the icon")
        done(nil)
      end
    end)
  end
  try()
end

return Artwork
