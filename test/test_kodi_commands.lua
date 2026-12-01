-- Tests for src/kodi/commands.lua: directionals modes, skip sizes, scan speeds,
-- held buttons, program buttons and launching PM4K on ON.
--
-- Run from the driver root:
--   make test
-- or:
--   ./test/run_test.sh test_kodi_commands.lua

local T = require("testlib")
require("c4_shim")
require("lib.utils")

local fakes = require("kodi_fakes")
local Commands = require("kodi.commands")

local function setup(opts)
  opts = opts or {}
  local rpc = fakes.rpc()
  local room = fakes.autoRoom(opts.autoRoomOn, false)
  local state = { playbackType = opts.playbackType, playerId = opts.playerId }
  local clock = opts.clock or { t = 1000 }
  local h = Commands.createHandlers({
    state = state,
    kodiRpc = rpc,
    getSkipIntervalSeconds = function()
      return opts.skip or 30
    end,
    shouldUseKodiPlaybackDirectionals = function()
      return opts.kodiDirectionals and state.playbackType == "video"
    end,
    autoRoom = room,
    setTimer = function(ms, cb)
      return C4:SetTimer(ms, cb)
    end,
    cancelTimer = function(t)
      if t then
        t:Cancel()
      end
      return nil
    end,
    now = function()
      return clock.t
    end,
  })
  return h, rpc, room, state, clock
end

T.section("Directionals navigate, or seek in Kodi mode during video")
do
  local h, rpc = setup()
  h.UP()
  h.ENTER()
  T.eq("up", rpc.inputs[1], "Up")
  T.eq("select", rpc.inputs[2], "Select")

  h, rpc = setup({ kodiDirectionals = true, playbackType = "video" })
  h.UP()
  h.LEFT()
  h.ENTER()
  T.eq("big step", rpc.actions[1], "bigstepforward")
  T.eq("step back", rpc.actions[2], "stepback")
  T.eq("osd", rpc.actions[3], "osd")
end

T.section("Skip size follows the Skip Interval")
for _, case in ipairs({ { 10, "smallstepforward" }, { 30, "stepforward" }, { 600, "bigstepforward" } }) do
  local h, rpc = setup({ skip = case[1] })
  h.SKIP_FWD()
  T.eq(case[1] .. " s", rpc.actions[1], case[2])
end

T.section("Scan needs a known player")
do
  local h, rpc = setup()
  h.START_SCAN_FWD()
  T.eq("nothing sent without a player", #rpc.requests, 0)

  h, rpc = setup({ playbackType = "video", playerId = 1 })
  h.START_SCAN_FWD()
  h.STOP_SCAN_FWD()
  T.eq("speed 8", rpc.requests[1].params.speed, 8)
  T.eq("on its player", rpc.requests[1].params.playerid, 1)
  T.eq("back to 1", rpc.requests[2].params.speed, 1)
end

T.section("A held button repeats until released")
do
  local h, rpc = setup()
  h.START_UP()
  T.eq("first press at once", #rpc.inputs, 1)
  ShimFireTimers()
  ShimFireTimers()
  T.eq("repeats", #rpc.inputs, 3)
  h.STOP_UP()
  ShimFireTimers()
  T.eq("stops on release", #rpc.inputs, 3)
end

T.section("Program buttons send the configured action")
do
  Properties["Program A Button (Red)"] = "Show Codec Info"
  Properties["Program B Button (Green)"] = "No Operation"
  local h, rpc = setup()
  h.PROGRAM_A()
  h.PROGRAM_B()
  T.eq("codec info", rpc.actions[1], "codecinfo")
  T.eq("no-op sends nothing", #rpc.actions, 1)
end

T.section("ON goes Home by default and turns the room on")
do
  Properties["Startup Action on ON"] = "Kodi Home"
  local h, rpc, room = setup({ autoRoomOn = true })
  h.ON()
  T.eq("home", rpc.inputs[1], "Home")
  T.eq("room on", room.on, 1)
end

T.section("ON launches PM4K only when Kodi is idle and PM4K is not on screen")
do
  Properties["Startup Action on ON"] = "Launch PM4K (script.plexmod)"

  local h, rpc = setup()
  h.ON()
  rpc:answer("Player.GetActivePlayers", { { playerid = 1, type = "video" } })
  T.eq("playing: no launch", rpc:pending("XBMC.GetInfoLabels"), 0)

  h, rpc = setup()
  h.ON()
  rpc:answer("Player.GetActivePlayers", {})
  rpc:answer("XBMC.GetInfoLabels", { ["Window.Property(xmlfile)"] = "script-plex-home.xml script.plexmod" })
  T.eq("already on screen: no launch", rpc:pending("Player.Open"), 0)

  local clock
  h, rpc, _, _, clock = setup()
  h.ON()
  rpc:answer("Player.GetActivePlayers", {})
  rpc:answer("XBMC.GetInfoLabels", { ["Window.Property(xmlfile)"] = "Home.xml" })
  T.eq("idle: launched", rpc:pending("Player.Open"), 1)
  T.eq("plugin url", rpc.requests[1].params.item.file, "plugin://script.plexmod/")

  h.ON()
  T.eq("a second ON within 10 s is ignored", rpc:pending("Player.GetActivePlayers"), 0)
  clock.t = clock.t + 11
  h.ON()
  T.eq("after 10 s it checks again", rpc:pending("Player.GetActivePlayers"), 1)

  h, rpc = setup()
  h.ON()
  rpc:answer("Player.GetActivePlayers", nil, "timeout")
  T.eq("unknown state: no launch", rpc:pending("XBMC.GetInfoLabels"), 0)
end

T.finish()
