-- Tests for src/kodi/rpc.lua: request ids, callbacks, timeouts, and how a send to a
-- dead socket is reported.
--
-- Run from the driver root:
--   make test
-- or:
--   ./test/run_test.sh test_kodi_rpc.lua

local T = require("testlib")
require("c4_shim")
require("lib.utils")

local JSON = require("JSON")
local KodiRpc = require("kodi.rpc")

local function fakeSocket()
  local ws = { connected = true, sent = {} }
  function ws:Send(payload)
    table.insert(self.sent, payload)
  end
  return ws
end

local function newRpc(opts)
  opts = opts or {}
  local connected = opts.connected ~= false
  local transportErrors = {}
  local rpc = KodiRpc:new({
    jsonEncode = function(v)
      return JSON:encode(v)
    end,
    setTimer = function(ms, cb)
      return C4:SetTimer(ms, cb)
    end,
    callbackTimeoutMs = 1000,
    isConnectedFn = function()
      return connected
    end,
    onTransportError = function(why)
      table.insert(transportErrors, why)
    end,
  })
  return rpc, transportErrors
end

T.section("sendRequest sends JSON-RPC 2.0 and routes the response to its callback")
do
  local rpc = newRpc()
  local ws = fakeSocket()
  rpc:setWebSocket(ws)

  local got, gotErr
  T.truthy(
    "sent",
    rpc:sendRequest("Player.GetActivePlayers", {}, function(result, err)
      got, gotErr = result, err
    end)
  )
  local req = JSON:decode(ws.sent[1])
  T.eq("jsonrpc", req.jsonrpc, "2.0")
  T.eq("method", req.method, "Player.GetActivePlayers")
  T.eq("first id", req.id, 1)

  rpc:handleResponse({ id = req.id, result = { { playerid = 1, type = "video" } } })
  T.eq("result delivered", got[1].type, "video")
  T.eq("no error", gotErr, nil)

  rpc:handleResponse({ id = req.id, result = {} })
  T.eq("a second response for the same id is ignored", got[1].type, "video")
end

T.section("A JSON-RPC error reaches the callback as err")
do
  local rpc = newRpc()
  local ws = fakeSocket()
  rpc:setWebSocket(ws)
  local got, gotErr = "unset", nil
  rpc:sendRequest("Player.SetSpeed", { playerid = 1, speed = 8 }, function(result, err)
    got, gotErr = result, err
  end)
  rpc:handleResponse({ id = 1, error = { code = -32602, message = "Invalid params." } })
  T.eq("no result", got, nil)
  T.eq("error passed through", gotErr.code, -32602)
end

T.section("A request nobody answers times out")
do
  local rpc = newRpc()
  rpc:setWebSocket(fakeSocket())
  local gotErr
  rpc:sendRequest("Player.GetItem", { playerid = 1 }, function(_, err)
    gotErr = err
  end)
  ShimFireTimers()
  T.eq("timeout reported", gotErr, "timeout")
end

T.section("clearPendingCallbacks cancels every request")
do
  local rpc = newRpc()
  rpc:setWebSocket(fakeSocket())
  local errs = {}
  for _ = 1, 3 do
    rpc:sendRequest("JSONRPC.Ping", {}, function(_, err)
      table.insert(errs, err)
    end)
  end
  rpc:clearPendingCallbacks()
  T.eq("all three cancelled", #errs, 3)
  T.eq("reason", errs[1], "cancelled")
  ShimFireTimers()
  T.eq("their timeouts do not fire again", #errs, 3)
end

T.section("Sending while disconnected fails the transport instead of queueing")
do
  local rpc, transportErrors = newRpc({ connected = false })
  rpc:setWebSocket(fakeSocket())
  local called = false
  T.falsy(
    "not sent",
    rpc:sendRequest("Input.Up", {}, function()
      called = true
    end)
  )
  T.eq("transport error", transportErrors[1], "not_connected")
  T.falsy("callback not registered", called)
end

T.section("A socket that dropped under us aborts the callback with send_failed")
do
  local rpc, transportErrors = newRpc()
  local ws = fakeSocket()
  ws.connected = false
  rpc:setWebSocket(ws)
  local gotErr
  rpc:sendRequest("Input.Up", {}, function(_, err)
    gotErr = err
  end)
  T.eq("callback told", gotErr, "send_failed")
  T.contains("transport error names the socket", transportErrors[1], "socket_not_connected")
  T.eq("nothing written", #ws.sent, 0)
end

T.section("GetInfoLabels and raw params keep their arrays as JSON arrays")
do
  local rpc = newRpc()
  local ws = fakeSocket()
  rpc:setWebSocket(ws)
  rpc:sendInfoLabelsRequest({ "VideoPlayer.VideoCodec", "Player.Process(videowidth)" }, function() end)
  local req = JSON:decode(ws.sent[1])
  T.eq("method", req.method, "XBMC.GetInfoLabels")
  T.eq("labels is a list", req.params.labels[2], "Player.Process(videowidth)")

  rpc:sendRawParamsRequest("Player.GetProperties", '{"playerid":1,"properties":["speed"]}', function() end)
  req = JSON:decode(ws.sent[2])
  T.eq("properties is a list", req.params.properties[1], "speed")
  T.eq("ids keep counting", req.id, 2)
end

T.section("Request ids wrap after 9999")
do
  local rpc = newRpc()
  rpc:setWebSocket(fakeSocket())
  rpc.nextRequestId = 9999
  T.eq("wraps to 1", rpc:_allocateRequestId(), 1)
end

T.finish()
