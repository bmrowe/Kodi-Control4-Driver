local NowPlaying = require("kodi.now_playing")

local Notifications = {}

-- Kodi reports one player per active stream. Video wins outright; audio only
-- counts when no video player is present. Anything else (e.g. pictures) is not
-- playback as far as this driver is concerned.
local function parseActivePlayers(players)
  if type(players) ~= "table" then
    return nil, nil
  end

  local playerId, playbackType
  for _, p in ipairs(players) do
    if p.type == "video" then
      return p.playerid, "video"
    elseif p.type == "audio" and playbackType == nil then
      playerId, playbackType = p.playerid, "audio"
    end
  end
  return playerId, playbackType
end

function Notifications.create(context)
  local state = assert(context.state, "state is required")
  local kodiRpc = assert(context.kodiRpc, "kodiRpc is required")
  local updateProperty = assert(context.updateProperty, "updateProperty is required")
  local logDebug = assert(context.logDebug, "logDebug is required")
  local autoRoom = assert(context.autoRoom, "autoRoom is required")
  local avDetails = assert(context.avDetails, "avDetails is required")
  local nowPlaying = assert(context.nowPlaying, "nowPlaying is required")

  local handlers = {}

  local function setPlayerState(playerState)
    updateProperty("Player State", playerState)
    nowPlaying:setPlaying(playerState ~= "Paused" and playerState ~= "Stopped")
  end

  local function setStoppedProperties()
    setPlayerState("Stopped")
    updateProperty("Media Type", "-")
    avDetails:resetProperties()
    nowPlaying:clear()
  end

  local function playerStateForSpeed(speed)
    if speed == 0 then
      return "Paused"
    end
    if speed == 1 then
      return "Playing"
    end
    return "Fast Forward/Rewind"
  end

  -- Player.OnPlay is the only event that sets the displayed state, and its
  -- GetActivePlayers lookup can race playback startup (some builds send OnPlay
  -- with playerid -1 before the video player is registered). Re-read the real
  -- state from Kodi whenever we confirm a video player so the properties
  -- can't stay stuck on "Stopped" for the whole movie.
  local function syncVideoProperties(playerId)
    if playerId == nil then
      return
    end

    local paramsJson = string.format('{"playerid":%d,"properties":["speed"]}', playerId)
    kodiRpc:sendRawParamsRequest("Player.GetProperties", paramsJson, function(result, err)
      if err or type(result) ~= "table" or result.speed == nil then
        return
      end
      if state.playbackType ~= "video" then
        return
      end
      setPlayerState(playerStateForSpeed(result.speed))
    end)

    local itemParams = string.format('{"playerid":%d,"properties":%s}', playerId, NowPlaying.ITEM_PROPERTIES)
    kodiRpc:sendRawParamsRequest("Player.GetItem", itemParams, function(result, err)
      if err or type(result) ~= "table" or type(result.item) ~= "table" then
        return
      end
      if state.playbackType ~= "video" then
        return
      end
      if result.item.type and result.item.type ~= "" then
        updateProperty("Media Type", result.item.type)
      end
      nowPlaying:setItem(result.item)
    end)
  end

  local function refreshPlaybackState(afterFn)
    kodiRpc:sendRequest("Player.GetActivePlayers", {}, function(players, err)
      -- A timeout, cancel, or JSON-RPC error yields a nil result. Treating that
      -- as "no active players" would wrongly clear playbackType mid-playback --
      -- flipping the directionals out of playback mode and, on OnStop, firing
      -- Auto Room Off on a room that is still watching something.
      if err then
        logDebug("Player.GetActivePlayers failed; leaving playback state unchanged")
        return
      end

      local playerId, pType = parseActivePlayers(players)
      state.playerId = playerId
      state.playbackType = pType

      if afterFn then
        afterFn(pType)
      end
    end)
  end

  handlers["Player.OnPlay"] = function(data)
    logDebug("Player.OnPlay notification")

    local wasInVideo = (state.playbackType == "video")

    refreshPlaybackState(function(pType)
      -- Only treat VIDEO as "playback mode" for UI + auto room + AV details.
      if pType ~= "video" then
        return
      end

      setPlayerState("Playing")

      if data and data.item and data.item.type then
        updateProperty("Media Type", data.item.type)
      end

      if (not wasInVideo) and autoRoom.isOnEnabled() then
        logDebug("Auto Room On: sending ON to proxy")
        autoRoom.sendOn()
      end
    end)
  end

  handlers["Player.OnPause"] = function(_)
    logDebug("Player.OnPause notification")

    refreshPlaybackState(function(pType)
      if pType == "video" then
        setPlayerState("Paused")
      end
    end)
  end

  handlers["Player.OnResume"] = function(_)
    logDebug("Player.OnResume notification")

    refreshPlaybackState(function(pType)
      if pType == "video" then
        setPlayerState("Playing")
      end
    end)
  end

  handlers["Player.OnStop"] = function(_)
    logDebug("Player.OnStop notification")

    local wasInVideo = (state.playbackType == "video")

    refreshPlaybackState(function(pType)
      -- Only consider "stop" as end-of-session when VIDEO playback ended.
      if pType ~= "video" then
        nowPlaying:clear()
      end
      if wasInVideo and pType ~= "video" then
        avDetails:clear()
        setStoppedProperties()

        if autoRoom.isOffEnabled() then
          logDebug("Auto Room Off: sending OFF to proxy")
          autoRoom.sendOff()
        end
      end
    end)
  end

  handlers["Player.OnSpeedChanged"] = function(data)
    logDebug("Player.OnSpeedChanged notification")

    -- Only update video transport UI when in video playback.
    if state.playbackType ~= "video" then
      return
    end

    if data and data.player and data.player.speed ~= nil then
      if data.player.speed == 0 then
        setPlayerState("Paused")
      elseif data.player.speed == 1 then
        setPlayerState("Playing")
      else
        setPlayerState("Fast Forward/Rewind")
      end
    end
  end

  handlers["Player.OnAVChange"] = function(_)
    logDebug("Player.OnAVChange notification")
    avDetails:scheduleUpdate()
  end

  handlers["Player.OnAVStart"] = function(_)
    logDebug("Player.OnAVStart notification")
    refreshPlaybackState(function(pType)
      if pType == "video" then
        syncVideoProperties(state.playerId)
      end
      avDetails:scheduleUpdate()
    end)
  end

  -- Used on (re)connect: the driver may have missed every transition while
  -- offline, so make the displayed properties match whatever Kodi says now.
  local function resyncPlaybackState()
    refreshPlaybackState(function(pType)
      if pType == "video" then
        syncVideoProperties(state.playerId)
        avDetails:scheduleUpdate()
      else
        setStoppedProperties()
      end
    end)
  end

  return {
    handlers = handlers,
    refreshPlaybackState = refreshPlaybackState,
    resyncPlaybackState = resyncPlaybackState,
  }
end

return Notifications
