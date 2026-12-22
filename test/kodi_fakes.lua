-- Shared fakes for the Kodi module tests: an RPC whose requests are answered by
-- hand, and a property recorder.

local M = {}

--- An RPC stand-in. Each request is recorded; answer it with fake:answer(method, result, err).
function M.rpc()
  local fake = { requests = {}, actions = {}, inputs = {} }

  local function record(method, params, cb)
    table.insert(fake.requests, { method = method, params = params, cb = cb })
    return true
  end

  function fake:sendRequest(method, params, cb)
    return record(method, params, cb)
  end
  function fake:sendRawParamsRequest(method, paramsJson, cb)
    return record(method, paramsJson, cb)
  end
  function fake:sendInfoLabelsRequest(labels, cb)
    return record("XBMC.GetInfoLabels", labels, cb)
  end
  function fake:executeAction(action)
    table.insert(self.actions, action)
    return true
  end
  function fake:sendInput(input)
    table.insert(self.inputs, input)
    return true
  end

  --- Answer the oldest outstanding request for method. Returns false if there is none.
  function fake:answer(method, result, err)
    for i, r in ipairs(self.requests) do
      if r.method == method then
        table.remove(self.requests, i)
        if r.cb then
          r.cb(result, err)
        end
        return true
      end
    end
    return false
  end

  function fake:pending(method)
    local n = 0
    for _, r in ipairs(self.requests) do
      if r.method == method then
        n = n + 1
      end
    end
    return n
  end

  return fake
end

function M.properties()
  local props = {}
  return props, function(name, value)
    props[name] = value
  end
end

function M.autoRoom(onEnabled, offEnabled)
  local room = { on = 0, off = 0 }
  room.isOnEnabled = function()
    return onEnabled
  end
  room.isOffEnabled = function()
    return offEnabled
  end
  room.sendOn = function()
    room.on = room.on + 1
  end
  room.sendOff = function()
    room.off = room.off + 1
  end
  return room
end

--- Records what notifications tell Now Playing.
function M.nowPlaying()
  local np = { playing = false }
  function np:setItem(item)
    self.item = item
  end
  function np:setPlaying(playing)
    self.playing = playing
  end
  function np:clear()
    self.item, self.playing = nil, false
  end
  return np
end

return M
