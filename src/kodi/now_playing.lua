--- What Kodi is playing, in the words Control4 shows.
--- @module "kodi.now_playing"
local Artwork = require("kodi.artwork")

local NowPlaying = {}
NowPlaying.__index = NowPlaying

NowPlaying.ITEM_PROPERTIES = '["title","showtitle","season","episode","year","art"]'

local function text(value)
  return type(value) == "string" and value or ""
end

local function count(value)
  value = tonumber(value)
  return value and value >= 0 and math.floor(value) or nil
end

--- Title and subtitle for a Kodi item: "Episode" and "Show S1 E2", or "Movie" and "2022".
function NowPlaying.describe(item)
  local title = text(item.title) ~= "" and item.title or text(item.label)
  local show = text(item.showtitle)
  local subtitle = show
  local season, episode = count(item.season), count(item.episode)
  if show ~= "" and season and episode then
    subtitle = string.format("%s S%d E%d", show, season, episode)
  elseif show == "" then
    local year = count(item.year)
    subtitle = year and year > 0 and tostring(year) or ""
  end
  if title == "" then
    title, subtitle = subtitle, ""
  end
  return title, subtitle
end

--- @param context table artwork, onChange, logDebug
function NowPlaying:new(context)
  return setmetatable({
    artwork = assert(context.artwork, "artwork is required"),
    onChange = assert(context.onChange, "onChange is required"),
    current = nil, -- { title, subtitle, image, source }
    playing = false,
    generation = 0,
  }, self)
end

--- A video is on screen. Shows its title at once and its artwork when it is found.
function NowPlaying:setItem(item)
  local title, subtitle = NowPlaying.describe(item)
  if title == "" then
    return
  end
  local source = Artwork.choose(item)
  local last = self.current
  if last and last.title == title and last.subtitle == subtitle and last.source == source and last.image then
    return
  end
  self.current = { title = title, subtitle = subtitle, source = source }
  self.onChange()
  self:findArtwork()
end

--- Looks for the current video's artwork, unless it already has it.
function NowPlaying:findArtwork()
  local current = self.current
  if not current or current.image then
    return
  end
  self.generation = self.generation + 1
  local mine = self.generation
  self.artwork:find(current.source, function()
    return self.generation == mine
  end, function(url)
    if url then
      current.image = url
      self.onChange()
    end
  end)
end

function NowPlaying:setPlaying(playing)
  if self.playing ~= playing then
    self.playing = playing
    if self.current then
      self.onChange()
    end
  end
end

function NowPlaying:clear()
  self.generation = self.generation + 1
  self.playing = false
  if self.current then
    self.current = nil
    self.onChange()
  end
end

return NowPlaying
