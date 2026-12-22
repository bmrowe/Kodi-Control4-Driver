-- Tests for src/kodi/notifications.lua: how Kodi's player notifications drive
-- the Player State and Media Type properties and Auto Room On/Off.
--
-- Run from the driver root:
--   make test
-- or:
--   ./test/run_test.sh test_kodi_notifications.lua

local T = require("testlib")
require("c4_shim")
require("lib.utils")

local fakes = require("kodi_fakes")
local Notifications = require("kodi.notifications")

local VIDEO = { { playerid = 1, type = "video" } }

local function setup(onEnabled, offEnabled)
  local rpc = fakes.rpc()
  local props, updateProperty = fakes.properties()
  local room = fakes.autoRoom(onEnabled, offEnabled)
  local av = { scheduled = 0, cleared = 0, reset = 0 }
  function av:scheduleUpdate()
    self.scheduled = self.scheduled + 1
  end
  function av:clear()
    self.cleared = self.cleared + 1
  end
  function av:resetProperties()
    self.reset = self.reset + 1
  end
  local state = {}
  local nowPlaying = fakes.nowPlaying()
  local n = Notifications.create({
    state = state,
    kodiRpc = rpc,
    updateProperty = updateProperty,
    logDebug = function() end,
    autoRoom = room,
    avDetails = av,
    nowPlaying = nowPlaying,
  })
  return n, rpc, props, room, av, state, nowPlaying
end

T.section("OnPlay of a video sets Playing and turns the room on once")
do
  local n, rpc, props, room, _, state = setup(true, false)
  n.handlers["Player.OnPlay"]({ item = { type = "movie" } })
  rpc:answer("Player.GetActivePlayers", VIDEO)
  T.eq("state", props["Player State"], "Playing")
  T.eq("media type", props["Media Type"], "movie")
  T.eq("playerId tracked", state.playerId, 1)
  T.eq("room on", room.on, 1)

  n.handlers["Player.OnPlay"]({ item = { type = "movie" } })
  rpc:answer("Player.GetActivePlayers", VIDEO)
  T.eq("already in video: no second ON", room.on, 1)
end

T.section("OnPlay of audio only is not playback mode")
do
  local n, rpc, props, room, _, state = setup(true, false)
  n.handlers["Player.OnPlay"]({ item = { type = "song" } })
  rpc:answer("Player.GetActivePlayers", { { playerid = 0, type = "audio" } })
  T.eq("state untouched", props["Player State"], nil)
  T.eq("audio tracked", state.playbackType, "audio")
  T.eq("no room on", room.on, 0)
end

T.section("Video wins over audio when both players are active")
do
  local n, rpc, _, _, _, state = setup(false, false)
  n.handlers["Player.OnPlay"]({})
  rpc:answer("Player.GetActivePlayers", { { playerid = 0, type = "audio" }, { playerid = 1, type = "video" } })
  T.eq("video", state.playbackType, "video")
  T.eq("its player", state.playerId, 1)
end

T.section("OnStop after video clears the details and turns the room off")
do
  local n, rpc, props, room, av = setup(false, true)
  n.handlers["Player.OnPlay"]({})
  rpc:answer("Player.GetActivePlayers", VIDEO)
  n.handlers["Player.OnStop"]({})
  rpc:answer("Player.GetActivePlayers", {})
  T.eq("stopped", props["Player State"], "Stopped")
  T.eq("media type reset", props["Media Type"], "-")
  T.eq("details cleared", av.cleared, 1)
  T.eq("room off", room.off, 1)
end

T.section("A failed GetActivePlayers on OnStop leaves the room alone")
do
  local n, rpc, props, room, _, state = setup(false, true)
  n.handlers["Player.OnPlay"]({})
  rpc:answer("Player.GetActivePlayers", VIDEO)
  n.handlers["Player.OnStop"]({})
  rpc:answer("Player.GetActivePlayers", nil, "timeout")
  T.eq("still video", state.playbackType, "video")
  T.eq("still playing", props["Player State"], "Playing")
  T.eq("no room off", room.off, 0)
end

T.section("OnSpeedChanged maps speeds only during video")
do
  local n, rpc, props = setup(false, false)
  n.handlers["Player.OnSpeedChanged"]({ player = { speed = 0 } })
  T.eq("ignored before video", props["Player State"], nil)
  n.handlers["Player.OnPlay"]({})
  rpc:answer("Player.GetActivePlayers", VIDEO)
  n.handlers["Player.OnSpeedChanged"]({ player = { speed = 0 } })
  T.eq("paused", props["Player State"], "Paused")
  n.handlers["Player.OnSpeedChanged"]({ player = { speed = 8 } })
  T.eq("ff", props["Player State"], "Fast Forward/Rewind")
  n.handlers["Player.OnSpeedChanged"]({ player = { speed = 1 } })
  T.eq("playing", props["Player State"], "Playing")
end

T.section("Resync on reconnect reads the real state back from Kodi")
do
  local n, rpc, props, _, av = setup(false, false)
  n.resyncPlaybackState()
  rpc:answer("Player.GetActivePlayers", VIDEO)
  T.eq("speed asked", rpc:pending("Player.GetProperties"), 1)
  rpc:answer("Player.GetProperties", { speed = 0 })
  rpc:answer("Player.GetItem", { item = { type = "episode" } })
  T.eq("paused", props["Player State"], "Paused")
  T.eq("episode", props["Media Type"], "episode")
  T.eq("AV details refreshed", av.scheduled, 1)

  local n2, rpc2, props2, _, av2 = setup(false, false)
  n2.resyncPlaybackState()
  rpc2:answer("Player.GetActivePlayers", {})
  T.eq("idle shows Stopped", props2["Player State"], "Stopped")
  T.eq("details reset", av2.reset, 1)
end

T.section("Now Playing follows the video, and only the video")
do
  local n, rpc, _, _, _, _, np = setup(false, false)
  n.handlers["Player.OnAVStart"]({})
  rpc:answer("Player.GetActivePlayers", { { playerid = 0, type = "audio" } })
  T.eq("PM4K theme music asks for nothing", rpc:pending("Player.GetItem"), 0)
  n.handlers["Player.OnAVStart"]({})
  rpc:answer("Player.GetActivePlayers", VIDEO)
  rpc:answer("Player.GetProperties", { speed = 1 })
  rpc:answer("Player.GetItem", { item = { type = "movie", title = "A Movie" } })
  T.eq("item handed over", np.item and np.item.title, "A Movie")
  T.eq("playing", np.playing, true)
  n.handlers["Player.OnPause"]({})
  rpc:answer("Player.GetActivePlayers", VIDEO)
  T.eq("paused", np.playing, false)
  T.eq("but still shown", np.item ~= nil, true)
  n.handlers["Player.OnStop"]({})
  rpc:answer("Player.GetActivePlayers", nil, "timeout")
  T.eq("an unanswered stop clears nothing", np.item ~= nil, true)
  n.handlers["Player.OnStop"]({})
  rpc:answer("Player.GetActivePlayers", {})
  T.eq("cleared on stop", np.item, nil)
end

T.finish()
