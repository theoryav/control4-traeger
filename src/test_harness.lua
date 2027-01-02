-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
-- Simulated controller: Traeger Cloud Agent + Traeger Grill, with a fake Traeger cloud and AWS IoT MQTT broker.
-- Run: lua5.1 test_harness.lua agent grill mytraeger
local cjson = require("cjson")
local AGENT_DIR, GRILL_DIR, PAGE_DIR = arg[1], arg[2], arg[3] or "mytraeger"

local clock = 0
local timers = {}
local queue = {}
local function defer(fn) queue[#queue + 1] = fn end
local fakeTime = 1700000000
os.time = function() return fakeTime + math.floor(clock / 1000) end

-- ---------------- fake cloud
local cloud = {
  logins = { Current = 0, Legacy = 0 }, currentDown = false, commands = {}, mqtt = {}, token = nil,
  status = {
    connected = true, system_status = 3, units = 1, grill = 68, set = 0, ambient = 66,
    probe = 0, probe_set = 0, probe_con = 0, probe_alarm_fired = 0, smoke = 0, keepwarm = 0,
    pellet_level = 80, cook_timer_start = 0, cook_timer_end = 0, cook_timer_complete = 0, errors = 0, time = 0,
    acc = {},
  },
  limits = { max_grill_temp = 500 },
  features = { pellet_sensor_connected = 1 },
}

local ws = { env = nil, stage = "closed" }

local function bxor(a, b)
  local r, m = 0, 1
  while a > 0 or b > 0 do
    local x, y = a % 2, b % 2
    if x ~= y then r = r + m end
    a, b, m = (a - x) / 2, (b - y) / 2, m * 2
  end
  return r
end
local function serverFrame(data)
  local len = #data
  if len < 126 then return string.char(0x82, len) .. data end
  return string.char(0x82, 126, math.floor(len / 256), len % 256) .. data
end
local function unmask(d)
  local frames = {}
  while #d >= 2 do
    local b2 = d:byte(2)
    assert(b2 >= 128, "client frames must be masked")
    local len, pos = b2 % 128, 3
    if len == 126 then len = d:byte(3) * 256 + d:byte(4); pos = 5 end
    local m = { d:byte(pos, pos + 3) }; pos = pos + 4
    local p = d:sub(pos, pos + len - 1)
    local t = {}
    for i = 1, #p do t[i] = string.char(bxor(p:byte(i), m[(i - 1) % 4 + 1])) end
    frames[#frames + 1] = { op = d:byte(1) % 16, data = table.concat(t) }
    d = d:sub(pos + len)
  end
  return frames
end
local function varlen(n)
  local out = {}
  repeat
    local dg = n % 128; n = math.floor(n / 128)
    if n > 0 then dg = dg + 128 end
    out[#out + 1] = string.char(dg)
  until n == 0
  return table.concat(out)
end
local function u16(n) return string.char(math.floor(n / 256), n % 256) end

-- raw bytes to the agent (optionally split in two network reads)
local function toAgent(bytes, split)
  local env = ws.env
  if split then
    local cut = math.floor(#bytes / 2)
    defer(function() env.ReceivedFromNetwork(6001, 443, bytes:sub(1, cut)) end)
    defer(function() env.ReceivedFromNetwork(6001, 443, bytes:sub(cut + 1)) end)
  else
    defer(function() env.ReceivedFromNetwork(6001, 443, bytes) end)
  end
end

local pid = 0
local function publish(thing, obj, qos, split)
  local body = u16(#("prod/thing/update/" .. thing)) .. "prod/thing/update/" .. thing
  if qos == 1 then pid = pid + 1; body = body .. u16(pid) end
  body = body .. cjson.encode(obj)
  toAgent(serverFrame(string.char(0x30 + (qos or 0) * 2) .. varlen(#body) .. body), split)
end
local function fullStatus()
  cloud.status.time = os.time()
  return { thingName = "GRILL1", status = cloud.status, limits = cloud.limits, features = cloud.features,
    details = { friendlyName = "Backyard Ironwood" } }
end
local function subscribed() return ws.subscribed end

local function cloudHttp(method, url, body, headers)
  if url == "https://auth-api.iot.traegergrills.io/tokens" then
    if cloud.currentDown then return 404, "{}" end
    local j = cjson.decode(body)
    if j.username ~= "pit@example.com" or j.password ~= "smoke&1" then return 401, '{"message":"bad"}' end
    cloud.logins.Current = cloud.logins.Current + 1
    cloud.token = "T" .. cloud.logins.Current; cloud.base = "https://mobile-iot-api.iot.traegergrills.io"
    return 200, cjson.encode({ idToken = cloud.token, expiresIn = 3600 })
  end
  if url == "https://cognito-idp.us-west-2.amazonaws.com/" then
    assert(headers["X-Amz-Target"] == "AWSCognitoIdentityProviderService.InitiateAuth")
    local j = cjson.decode(body)
    assert(j.ClientId == "2fuohjtqv1e63dckp5v84rau0j" and j.AuthFlow == "USER_PASSWORD_AUTH")
    if j.AuthParameters.USERNAME ~= "pit@example.com" or j.AuthParameters.PASSWORD ~= "smoke&1" then return 400, '{}' end
    cloud.logins.Legacy = cloud.logins.Legacy + 1
    cloud.token = "L" .. cloud.logins.Legacy; cloud.base = "https://1ywgyc65d1.execute-api.us-west-2.amazonaws.com/prod"
    return 200, cjson.encode({ AuthenticationResult = { IdToken = cloud.token, ExpiresIn = 3600 } })
  end
  if url:sub(1, #cloud.base) ~= cloud.base then return 404, "{}" end
  local path = url:sub(#cloud.base + 1)
  if headers["Authorization"] ~= cloud.token then return 401, "{}" end
  if path == "/users/self" then
    return 200, cjson.encode({ things = { { thingName = "GRILL1", friendlyName = "Backyard Ironwood", deviceTypeId = "2205" } } })
  end
  if path == "/mqtt-connections" then
    return 200, cjson.encode({ signedUrl = "wss://iot.example.com/mqtt?X-Amz-Signature=abc&X-Amz-Security-Token=xyz", expirationSeconds = 3600 })
  end
  local thing = path:match("^/things/([^/]+)/commands$")
  if thing and method == "POST" then
    local c = cjson.decode(body).command
    cloud.commands[#cloud.commands + 1] = c
    if cloud.rejectCommands then return 400, '{"message":"grill busy"}' end
    if c == "90" and subscribed() then publish(thing, fullStatus(), 1, true) end
    return 200, ""
  end
  return 404, "{}"
end

-- ---------------- per-driver environment
local function newEnv(name, dir, devId)
  local env = setmetatable({}, { __index = _G })
  env.Properties = {}
  env._vars, env._events, env._proxy, env._persist, env._lists = {}, {}, {}, {}, {}
  local C4 = {}
  env.C4 = C4
  function C4:GetDeviceID() return devId end
  function C4:UpdateProperty(n, v) env.Properties[n] = v end
  function C4:UpdatePropertyList(n, items, cur) env._lists[n] = items; env.Properties[n] = cur end
  function C4:AddVariable(n, v) env._vars[n] = v end
  function C4:SetVariable(n, v) env._vars[n] = v end
  function C4:FireEvent(e) env._events[#env._events + 1] = e end
  function C4:GetTime() return fakeTime * 1000 + clock end
  function C4:PersistSetValue(k, v) env._persist[k] = v end
  function C4:PersistGetValue(k) return env._persist[k] end
  function C4:JsonEncode(t) return cjson.encode(t) end
  function C4:JsonDecode(s) return cjson.decode(s) end
  function C4:SendToProxy(b, cmd, p) env._proxy[#env._proxy + 1] = { b = b, c = cmd, p = p } end
  function C4:SetTimer(ms, fn, rep)
    local t = { ms = ms, fn = fn, rep = rep, next = clock + ms }
    function t:Cancel() t.dead = true end
    timers[#timers + 1] = t
    return t
  end
  function C4:GetDevicesByC4iName(n) return env._find(n) end
  function C4:SendToDevice(dev, cmd, p) local copy = {}; for k, v in pairs(p) do copy[k] = v end; defer(function() env._route(dev, cmd, copy) end) end
  function C4:url()
    local u = {}
    function u:SetOption() end
    function u:OnDone(f) u.cb = f end
    local function go(method, url, body, headers)
      defer(function()
        local code, rb = cloudHttp(method, url, body, headers)
        u.cb(u, { { code = code, body = rb } }, 0, nil)
      end)
    end
    function u:Get(url, h) go("GET", url, nil, h) end
    function u:Post(url, b, h) go("POST", url, b, h) end
    return u
  end
  function C4:CreateNetworkConnection(b, host) ws.host = host end
  function C4:NetPortOptions() end
  function C4:NetConnect(b, p)
    ws.env = env; ws.stage = "tcp"; ws.subscribed = false; ws.connects = (ws.connects or 0) + 1
    defer(function() env.OnConnectionStatusChanged(b, p, "ONLINE") end)
  end
  function C4:NetDisconnect() ws.stage = "closed"; ws.subscribed = false end
  function C4:SendToNetwork(b, p, data)
    if ws.stage == "tcp" then
      assert(ws.host == "iot.example.com", "host " .. tostring(ws.host))
      assert(data:find("GET /mqtt?X-Amz-Signature=abc&X-Amz-Security-Token=xyz HTTP/1.1", 1, true), "handshake path")
      assert(data:find("Sec-WebSocket-Protocol: mqtt", 1, true), "mqtt subprotocol")
      ws.stage = "open"
      defer(function() env.ReceivedFromNetwork(b, p, "HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Protocol: mqtt\r\n\r\n") end)
      return
    end
    if ws.stage ~= "open" then return end
    for _, f in ipairs(unmask(data)) do
      assert(f.op == 2, "MQTT must use binary frames")
      local d = f.data
      local ptype = math.floor(d:byte(1) / 16)
      cloud.mqtt[#cloud.mqtt + 1] = d
      if ptype == 1 then
        assert(d:find("MQTT", 1, true) and d:find("c4-", 1, true), "CONNECT packet")
        toAgent(serverFrame(string.char(0x20, 2, 0, 0)))
      elseif ptype == 8 then
        assert(d:byte(1) == 0x82, "SUBSCRIBE flags")
        assert(d:find("prod/thing/update/GRILL1" .. string.char(1), 1, true), "subscribe topic qos1")
        ws.subscribed = true
        toAgent(serverFrame(string.char(0x90, 3) .. d:sub(3, 4) .. string.char(1)))
      elseif ptype == 4 then
        ws.pubacks = (ws.pubacks or 0) + 1
      elseif ptype == 12 then
        ws.pings = (ws.pings or 0) + 1
        toAgent(serverFrame(string.char(0xD0, 0)))
      end
    end
  end
  env.print = function(...) end
  function C4:GetDriverFileName() return ({ agent = "traeger_cloud_agent.c4z", grill = "traeger_grill.c4z", mytraeger = "my_traeger.c4z" })[name] end
  function C4:GetProxyDevicesByName() return {} end
  -- add-ons in the .c4z root load into this driver's environment, like on a controller
  env.require = function(mod)
    env._loaded = env._loaded or {}
    if env._loaded[mod] then return end
    local c = assert(loadfile(dir .. "/" .. mod .. ".lua"))
    setfenv(c, env); c()
    env._loaded[mod] = true
  end
  local chunk = assert(loadfile(dir .. "/driver.lua"))
  setfenv(chunk, env)
  chunk()
  return env
end

local agent = newEnv("agent", AGENT_DIR, 100)
local grill = newEnv("grill", GRILL_DIR, 200)
local page = newEnv("mytraeger", PAGE_DIR, 300)
local devs = { [100] = agent, [200] = grill, [300] = page }
local function route(dev, cmd, p) local e = devs[dev]; if e then e.ExecuteCommand(cmd, p) end end
local function agentFind(n)
  if n == "traeger_grill.c4z" then return { ["200"] = "Grill" } end
  if n == "my_traeger.c4z" then return { ["300"] = "My Traeger" } end
  return {}
end
agent._route, grill._route, page._route = route, route, route
agent._find = agentFind
grill._find = function(n) if n == "traeger_cloud_agent.c4z" then return { ["100"] = "Agent" } end return {} end
page._find = grill._find

local function loadDefaults(env, dir)
  local x = io.open(dir .. "/driver.xml"):read("*a")
  for p in x:gmatch("<property>(.-)</property>") do
    local n = p:match("<name>(.-)</name>")
    env.Properties[n] = p:match("<default>(.-)</default>") or ""
  end
end
loadDefaults(agent, AGENT_DIR); loadDefaults(grill, GRILL_DIR); loadDefaults(page, PAGE_DIR)

local function pump()
  for _ = 1, 500 do
    if #queue == 0 then return end
    local q = queue; queue = {}
    for _, f in ipairs(q) do f() end
  end
end
local function advance(ms)
  local target = clock + ms
  while true do
    pump()
    local nt
    for _, t in ipairs(timers) do if not t.dead and t.next <= target and (not nt or t.next < nt.next) then nt = t end end
    if not nt then break end
    clock = nt.next
    nt.fn()
    if nt.rep then nt.next = nt.next + nt.ms else nt.dead = true end
  end
  clock = target
  pump()
end

local function last(env, cmd, b)
  for i = #env._proxy, 1, -1 do if env._proxy[i].c == cmd and env._proxy[i].b == (b or 5001) then return env._proxy[i].p end end
end
local function has(t, v) for _, x in ipairs(t) do if x == v then return true end end end
local function count(t, v) local n = 0; for _, x in ipairs(t) do if x == v then n = n + 1 end end return n end
local function lastCmd() return cloud.commands[#cloud.commands] end
local pass = 0
local function check(c, m) if not c then error("FAIL: " .. m, 2) end pass = pass + 1; print("ok  " .. m) end
local function push(changes)
  for k, v in pairs(changes) do cloud.status[k] = v end
  publish("GRILL1", { thingName = "GRILL1", status = cloud.status }, 1)
  advance(200)
end

-- ---------------- scenario
agent.OnDriverInit(); grill.OnDriverInit(); page.OnDriverInit()
agent.OnDriverLateInit(); grill.OnDriverLateInit(); page.OnDriverLateInit()
advance(4000)
check(agent.Properties["Account Status"]:find("Not signed in") ~= nil, "agent starts signed out")
check(grill.Properties["Status"]:find("Sign in") ~= nil, "grill asks for sign-in: " .. grill.Properties["Status"])
check(last(grill, "ALLOWED_HVAC_MODES_CHANGED").MODES == "Off,Cook,Smoke", "HVAC modes Off,Cook,Smoke")

-- wrong password: both endpoint sets tried
agent.Properties["Email"] = "pit@example.com"; agent.Properties["Password"] = "wrong"
agent.ExecuteCommand("LUA_ACTION", { ACTION = "SignIn" }); advance(1000)
check(agent.Properties["Account Status"] == "Email or password was not accepted", "bad password reported: " .. agent.Properties["Account Status"])
check(has(agent._events, "Sign-In Failed"), "Sign-In Failed event")

-- good password: current endpoints, grill found, MQTT connected
agent.Properties["Password"] = "smoke&1"
agent.OnPropertyChanged("Password"); advance(2000)
check(agent.Properties["Account Status"] == "Signed in (Current endpoints)", "signed in: " .. agent.Properties["Account Status"])
check(agent.Properties["Grills Found"] == "Backyard Ironwood", "grill found")
check(agent.Properties["Live Updates"] == "Connected (1 grill)", "live updates: " .. agent.Properties["Live Updates"])
check(has(cloud.commands, "90"), "full status requested after subscribe")
check(ws.pubacks and ws.pubacks >= 1, "QoS 1 PUBLISH acknowledged")
check(agent._vars.SIGNED_IN == "1", "SIGNED_IN variable")
check(agent._persist.Api == "Current" and not (agent._persist.Password), "endpoint choice persisted, no password persisted")

-- grill driver auto-picks the only grill and shows status from the split PUBLISH
advance(1000)
check(grill._persist.Grill == "GRILL1", "only grill auto-selected")
check(grill._lists["Grill"] == "Backyard Ironwood", "selector list: " .. tostring(grill._lists["Grill"]))
check(agent.Properties["Linked Grills"]:find("Backyard Ironwood (device 200)", 1, true) and agent.Properties["Linked Grills"]:find("(device 300)", 1, true), "agent shows both links: " .. agent.Properties["Linked Grills"])
check(grill.Properties["Status"] == "Connected", "grill connected: " .. grill.Properties["Status"])
check(last(grill, "CONNECTION").CONNECTED == "true", "proxy connection true")
check(grill.Properties["Grill State"] == "Idle" and last(grill, "HVAC_STATE_CHANGED").STATE == "Idle", "idle state")
check(last(grill, "TEMPERATURE_CHANGED").TEMPERATURE == "68", "grill temp 68F")
check(grill.Properties["Pellet Level"] == "80%", "pellet level")
check(grill.Properties["Probe"] == "Not connected", "probe not connected")
check(last(grill, "DYNAMIC_CAPABILITIES_CHANGED").SINGLE_SETPOINT_MAX_F == 500, "max from grill limits")

-- Cook while idle with remote start off: refused, nothing sent
local n0 = #cloud.commands
grill.ReceivedFromProxy(5001, "SET_MODE_HVAC", { MODE = "Cook" }); advance(500)
check(#cloud.commands == n0, "no command when remote start is off")
check(last(grill, "HVAC_MODE_CHANGED").MODE == "Off" and grill.Properties["Status"]:find("Allow Remote Start") ~= nil, "refusal shown")
check(has(grill._events, "Command Failed"), "Command Failed event on refusal")

-- the user starts the grill at the grill: igniting -> preheating -> cooking at 225
push({ system_status = 4, set = 225, grill = 90 })
check(has(grill._events, "Cooking Started") and last(grill, "HVAC_MODE_CHANGED").MODE == "Cook", "Cooking Started, mode Cook")
check(last(grill, "SINGLE_SETPOINT_CHANGED").SETPOINT == "225", "setpoint follows grill")
push({ system_status = 5, grill = 180 })
check(last(grill, "HVAC_STATE_CHANGED").STATE == "Preheating", "preheating")
push({ system_status = 6, grill = 226 })
check(has(grill._events, "Preheat Complete") and grill._vars.IS_COOKING == "1", "Preheat Complete event")

-- arrows: three presses -> one 11,240
n0 = #cloud.commands
grill.ReceivedFromProxy(5001, "SET_SETPOINT_SINGLE", { FAHRENHEIT = "230" })
grill.ReceivedFromProxy(5001, "SET_SETPOINT_SINGLE", { FAHRENHEIT = "235" })
grill.ReceivedFromProxy(5001, "SET_SETPOINT_SINGLE", { FAHRENHEIT = "241" })
advance(500)
check(#cloud.commands == n0, "no command while arrows are pressed")
check(last(grill, "SINGLE_SETPOINT_CHANGED").SETPOINT == "240", "setpoint rounded to 5 and shown at once")
advance(2000)
check(#cloud.commands == n0 + 1 and lastCmd() == "11,240", "one command 11,240: " .. tostring(lastCmd()))
push({ set = 225 })   -- stale update inside the grace period
check(last(grill, "SINGLE_SETPOINT_CHANGED").SETPOINT == "240", "stale setpoint ignored during grace period")
advance(21000)
push({ set = 240 })
grill.ExecuteCommand("Set Grill Temperature", { ["Temperature F"] = "900" }); advance(2000)
check(lastCmd() == "11,500", "setpoint clamped to grill max 500")

-- probe, timer, super smoke, keep warm
grill.ExecuteCommand("Set Probe Target", { ["Temperature F"] = "203" }); advance(200)
check(lastCmd() == "14,203", "probe target command")
push({ probe_con = 1, probe = 150, probe_set = 203 })
check(grill.Properties["Probe"] == "150 F (target 203 F)" and grill._vars.PROBE_TEMP_F == "150", "probe shown")
push({ probe = 197 })
check(not has(grill._events, "Probe Close to Target"), "no Probe Close to Target 6 F away (default 5)")
push({ probe = 198 })
check(count(grill._events, "Probe Close to Target") == 1, "Probe Close to Target at 5 F before the target")
push({ probe = 200 })
check(count(grill._events, "Probe Close to Target") == 1, "Probe Close to Target fires once per approach")
push({ probe = 203, probe_alarm_fired = 1 })
check(has(grill._events, "Probe Target Reached"), "Probe Target Reached event")
check(count(grill._events, "Probe Close to Target") == 1, "no second close event at the target")
push({ errors = 1 })
check(count(grill._events, "Grill Error") == 1, "Grill Error event")
push({ errors = 1 })
check(count(grill._events, "Grill Error") == 1, "Grill Error fires once per new error")
push({ errors = 0 })
grill.ExecuteCommand("Set Timer", { Minutes = "90" }); advance(200)
check(lastCmd() == "12,5400", "timer command in seconds")
push({ cook_timer_start = os.time(), cook_timer_end = os.time() + 5400 })
check(grill.Properties["Timer"] == "1:30:00 left" and grill._vars.TIMER_REMAINING_MIN == "90", "timer shown: " .. grill.Properties["Timer"])
advance(60000)
check(grill._vars.TIMER_REMAINING_MIN == "89", "timer counts down")
push({ cook_timer_complete = 1 })
check(has(grill._events, "Timer Done") and grill.Properties["Timer"] == "Done", "Timer Done event")

grill.ExecuteCommand("Super Smoke", { State = "On" }); advance(200)
check(lastCmd() == "20", "Super Smoke on = 20")
push({ smoke = 1 })
check(has(grill._events, "Super Smoke On") and last(grill, "MATCH_LED_STATE", 300).STATE == "1", "Super Smoke event + LED")
grill.OnBindingChanged(301, "BUTTON_LINK", true); advance(1000)
check(last(grill, "BUTTON_COLORS", 301).ON_COLOR.COLOR_STR == "ff6000", "button colors sent on bind")
grill.ReceivedFromProxy(301, "DO_PUSH", {}); advance(200)
check(lastCmd() == "18", "keep warm button toggles on = 18")
grill.ReceivedFromProxy(301, "DO_PUSH", {}); advance(200)
check(lastCmd() == "18", "second press within 1 s ignored: " .. tostring(lastCmd()))
advance(1500)
grill.ExecuteCommand("Keep Warm", { State = "Toggle" }); advance(200)
check(lastCmd() == "19", "keep warm toggle off = 19")
grill.ExecuteCommand("Super Smoke", { State = "Off" }); advance(200)
check(lastCmd() == "21", "Super Smoke off = 21")

-- pellets low
push({ pellet_level = 15 })
check(has(grill._events, "Pellets Low"), "Pellets Low event at 20%")

-- Off -> shutdown 17, cool down, then off
grill.ReceivedFromProxy(5001, "SET_MODE_HVAC", { MODE = "Off" }); advance(200)
check(lastCmd() == "17", "Off sends shutdown 17")
push({ system_status = 8 })
check(has(grill._events, "Cool Down Started") and last(grill, "HVAC_STATE_CHANGED").STATE == "Cool Down", "cool down")
check(last(grill, "HVAC_MODE_CHANGED").MODE == "Off", "mode Off during cool down")
push({ system_status = 9 })
check(has(grill._events, "Grill Off"), "Grill Off event")

-- remote start allowed
grill.Properties["Allow Remote Start"] = "Yes"
push({ system_status = 3 })
grill.ExecuteCommand("Set Grill Temperature", { ["Temperature F"] = "275" }); advance(200)
check(lastCmd() == "11,275" and last(grill, "HVAC_MODE_CHANGED").MODE == "Cook", "remote start sends 11,275: " .. tostring(lastCmd()) .. " " .. last(grill, "HVAC_MODE_CHANGED").MODE)
advance(21000)

-- grill powered off
push({ connected = false })
check(last(grill, "CONNECTION").CONNECTED == "false" and has(grill._events, "Grill Offline"), "offline reported")
check(grill.Properties["Grill State"] == "Offline", "state Offline")
push({ connected = true, system_status = 3 })
check(has(grill._events, "Grill Online"), "online again")

-- rejected command reaches the grill driver
cloud.rejectCommands = true
grill.ExecuteCommand("Super Smoke", { State = "On" }); advance(500)
check(grill.Properties["Last Error"]:find("Super Smoke was not accepted") ~= nil, "rejected command reported")
cloud.rejectCommands = false

-- Celsius grill shown in F when the scale is forced to Fahrenheit
grill.Properties["Temperature Scale"] = "Fahrenheit"; grill.OnPropertyChanged("Temperature Scale")
push({ units = 0, grill = 100, system_status = 6, set = 120, smoke = 0 })
check(last(grill, "TEMPERATURE_CHANGED").TEMPERATURE == "212" and last(grill, "TEMPERATURE_CHANGED").SCALE == "FAHRENHEIT", "Celsius grill temp converted to F")
check(last(grill, "SINGLE_SETPOINT_CHANGED").SETPOINT == "248", "Celsius setpoint converted")
grill.ReceivedFromProxy(5001, "SET_SETPOINT_SINGLE", { FAHRENHEIT = "300" }); advance(2000)
check(lastCmd() == "11,149", "setpoint sent in C: " .. tostring(lastCmd()))
advance(21000)

-- Grill Setting follows the grill: Celsius on the proxy
grill.Properties["Temperature Scale"] = "Grill Setting"; grill.OnPropertyChanged("Temperature Scale")
push({ set = 120 })
check(last(grill, "SCALE_CHANGED").SCALE == "CELSIUS", "scale follows grill (Celsius)")
check(last(grill, "TEMPERATURE_CHANGED").TEMPERATURE == "100" and last(grill, "TEMPERATURE_CHANGED").SCALE == "CELSIUS", "temp shown in C")
check(last(grill, "SINGLE_SETPOINT_CHANGED").SETPOINT == "120" and grill.Properties["Set Temperature"] == "120 C", "setpoint shown in C")
check(grill.Properties["Grill Temperature"] == "100 C", "property in C")
grill.ReceivedFromProxy(5001, "SET_SETPOINT_SINGLE", { CELSIUS = "125", FAHRENHEIT = "257" }); advance(2000)
check(lastCmd() == "11,125" and last(grill, "SINGLE_SETPOINT_CHANGED").SETPOINT == "125", "C setpoint sent exactly: " .. tostring(lastCmd()))
grill.ReceivedFromProxy(5001, "INC_SETPOINT_HEAT", {}); advance(2000)
check(lastCmd() == "11,126", "arrow steps 1 C: " .. tostring(lastCmd()))
advance(21000)
push({ set = 126 })
check(last(grill, "SINGLE_SETPOINT_CHANGED").SETPOINT == "126", "C setpoint stable")
-- proxy scale change to Fahrenheit
grill.ReceivedFromProxy(5001, "SET_SCALE", { SCALE = "FAHRENHEIT" }); advance(200)
check(grill.Properties["Temperature Scale"] == "Fahrenheit" and last(grill, "SCALE_CHANGED").SCALE == "FAHRENHEIT", "SET_SCALE switches to F")
check(last(grill, "TEMPERATURE_CHANGED").TEMPERATURE == "212", "temp re-sent in F")
grill.Properties["Temperature Scale"] = "Grill Setting"; grill.OnPropertyChanged("Temperature Scale")
push({ units = 1, grill = 226, set = 300 })
check(last(grill, "SCALE_CHANGED").SCALE == "FAHRENHEIT", "back to F with the grill")
advance(21000)

-- Smoke mode: Super Smoke on, setpoint capped at 225 F
n0 = #cloud.commands
grill.ReceivedFromProxy(5001, "SET_MODE_HVAC", { MODE = "Smoke" }); advance(500)
check(cloud.commands[n0 + 1] == "11,225" and cloud.commands[n0 + 2] == "20", "Smoke sends 11,225 then 20")
check(last(grill, "HVAC_MODE_CHANGED").MODE == "Smoke" and last(grill, "DYNAMIC_CAPABILITIES_CHANGED").SINGLE_SETPOINT_MAX_F == 225, "Smoke mode, range max 225")
push({ smoke = 1, set = 225 })
check(last(grill, "HVAC_MODE_CHANGED").MODE == "Smoke" and grill._vars.GRILL_MODE == "Smoke", "Smoke mode from status")
grill.ReceivedFromProxy(5001, "SET_SETPOINT_SINGLE", { FAHRENHEIT = "300" }); advance(2000)
check(lastCmd() == "11,225", "setpoint capped at 225 in Smoke")
advance(21000)
grill.ReceivedFromProxy(5001, "SET_MODE_HVAC", { MODE = "Cook" }); advance(500)
check(lastCmd() == "21" and last(grill, "DYNAMIC_CAPABILITIES_CHANGED").SINGLE_SETPOINT_MAX_F == 500, "Cook turns Super Smoke off, range back to 500")
push({ smoke = 0 })
check(last(grill, "HVAC_MODE_CHANGED").MODE == "Cook", "Cook mode")
advance(21000)

-- Extras
local function extras() return last(grill, "EXTRAS_SETUP_CHANGED").XML end
check(extras():find('label="Super Smoke: Off" command="TR_EXTRA_SMOKE"', 1, true) ~= nil, "extras show Super Smoke Off: " .. extras())
grill.ReceivedFromProxy(5001, "TR_EXTRA_WARM", {}); advance(200)
check(lastCmd() == "18" and extras():find('label="Keep Warm: On"', 1, true) ~= nil and extras():find("Turn Off", 1, true) ~= nil, "Keep Warm extra button")
push({ keepwarm = 1 })
grill.ReceivedFromProxy(5001, "TR_EXTRA_WARM", {}); advance(200)
check(lastCmd() == "19", "Keep Warm extra toggles off")
push({ keepwarm = 0 })

-- probe doneness presets (Extras list + programming)
check(extras():find('<object type="list" id="probePreset"', 1, true) ~= nil and extras():find('text="Brisket (203 F)" value="brisket"', 1, true) ~= nil, "probe preset list in extras")
grill.ReceivedFromProxy(5001, "TR_EXTRA_PROBE", { VALUE = "brisket" }); advance(200)
check(lastCmd() == "14,203", "extras preset Brisket sends 14,203")
push({ probe_con = 1, probe_set = 203, probe = 120, probe_alarm_fired = 0 })
check(extras():find('label="Probe Target: 203 F" command="TR_EXTRA_PROBE" value="brisket"', 1, true) ~= nil, "selected preset shown: " .. extras())
grill.ReceivedFromProxy(5001, "TR_EXTRA_PROBE", { SELECTED = "pork" }); advance(200)
check(lastCmd() == "14,145", "preset found under any parameter name")
grill.ExecuteCommand("Set Probe Preset", { Doneness = "Chicken/Turkey" }); advance(200)
check(lastCmd() == "14,165", "Set Probe Preset command")
push({ probe_set = 165 })
check(extras():find('value="poultry"', 1, true) ~= nil, "poultry selected")

-- Set Temperature Reached
local r0 = count(grill._events, "Set Temperature Reached")
grill.ReceivedFromProxy(5001, "SET_SETPOINT_SINGLE", { FAHRENHEIT = "250" }); advance(2000)
push({ set = 250, grill = 230 })
check(count(grill._events, "Set Temperature Reached") == r0, "not reached at 230")
advance(21000)
push({ grill = 247 })
check(count(grill._events, "Set Temperature Reached") == r0 + 1, "Set Temperature Reached within 5 F")
push({ grill = 252 }); push({ grill = 249 })
check(count(grill._events, "Set Temperature Reached") == r0 + 1, "fires once per setpoint")

-- Hold = cook timer
push({ cook_timer_complete = 0, cook_timer_start = 0, cook_timer_end = 0 })
check(last(grill, "HOLD_MODE_CHANGED").MODE == "Off", "no hold without timer")
grill.ReceivedFromProxy(5001, "SET_MODE_HOLD", { MODE = "2 Hours" }); advance(200)
check(lastCmd() == "12,7200" and last(grill, "HOLD_MODE_CHANGED").MODE == "2 Hours", "2 Hours hold sets 2 h timer")
push({ cook_timer_start = os.time(), cook_timer_end = os.time() + 7200 })
check(last(grill, "HOLD_MODE_CHANGED").MODE == "2 Hours", "hold stays while timer runs")
grill.ReceivedFromProxy(5001, "SET_MODE_HOLD", { MODE = "Hold Until", TIME = tostring(os.time() + 3600) }); advance(200)
check(lastCmd() == "12,3600" and last(grill, "HOLD_MODE_CHANGED").MODE == "Hold Until", "Hold Until epoch")
grill.ReceivedFromProxy(5001, "SET_MODE_HOLD", { MODE = "Off" }); advance(200)
check(lastCmd() == "12,0" and last(grill, "HOLD_MODE_CHANGED").MODE == "Off", "hold Off clears timer")
advance(21000)
push({ cook_timer_start = os.time(), cook_timer_end = os.time() + 600 })
check(last(grill, "HOLD_MODE_CHANGED").MODE == "Hold Until", "timer set in the app shows as Hold Until")
grill.Properties["When Timer Ends"] = "Keep Warm"
push({ cook_timer_complete = 1 })
check(lastCmd() == "18" and last(grill, "HOLD_MODE_CHANGED").MODE == "Off", "When Timer Ends = Keep Warm; hold ends")
push({ keepwarm = 1 })
grill.Properties["When Timer Ends"] = "Alert Only"
push({ system_status = 3, cook_timer_complete = 0, cook_timer_end = 0 })
n0 = #cloud.commands
grill.ReceivedFromProxy(5001, "SET_MODE_HOLD", { MODE = "1 Hour" }); advance(200)
check(#cloud.commands == n0 and last(grill, "HOLD_MODE_CHANGED").MODE == "Off", "hold refused when not cooking")
push({ system_status = 6, keepwarm = 0 })
advance(21000)

-- My Traeger driver (page tile on proxy 5001), same grill as the thermostat driver
check(last(page, "URL_CHANGED", 5001) and last(page, "URL_CHANGED", 5001).url == "controller://driver/my_traeger/index.html", "page tile URL sent to proxy 5001")
check(page.Properties["Grill"] == "Backyard Ironwood" and page.Properties["Status"] == "Connected", "My Traeger links to the grill: " .. tostring(page.Properties["Status"]))
local thermo = 0; for _, x in ipairs(page._proxy) do if x.b == 5001 and x.c ~= "URL_CHANGED" and x.c ~= "ICON_CHANGED" then thermo = thermo + 1 end end
check(thermo == 0, "no thermostat notifications to the page tile")
page.Properties["Allow Remote Start"] = "Yes"; page.OnPropertyChanged("Allow Remote Start")
local function pageState() advance(400); return cjson.decode(page._vars["PANEL_STATE"]) end
local ps = pageState()
local function icon() advance(400); local p = last(page, "ICON_CHANGED", 5001); return p and p.icon end
check(icon() == "cooking", "tile icon: cooking")
check(ps.tg == 1 and ps.cooking == true and ps.unit == "F" and ps.online == true, "page state: cooking, F, online")
check(ps.name == "Backyard Ironwood" and type(ps.pellet) == "number" and ps.remoteStart == true, "page state: name, pellets, remote start")
check(#ps.presets == 12 and #ps.holds == 8 and ps.setMaxSmoke == 225 and ps.setMaxCook == 500, "page state: presets, holds, limits")
local seq0 = ps.seq
page.ExecuteCommand("PANEL", { ACTION = "GET_STATE" }); advance(100)
check(pageState().seq == seq0 + 1, "GET_STATE re-sends the state")
-- the page's JSON may arrive as one string parameter
page.ExecuteCommand("PANEL", { PARAMS = '{"action":"SET_TEMP","value":275}' }); advance(2000)
check(lastCmd() == "11,275", "page set temperature: " .. tostring(lastCmd()))
check(pageState().set == 275, "page shows the new set temperature")
page.UIRequest("PANEL", { ACTION = "MODE", VALUE = "Smoke" }); advance(500)
check(has(cloud.commands, "20") and lastCmd() == "20" and cloud.commands[#cloud.commands - 1] == "11,225", "page Smoke: 225 F then Super Smoke on")
check(pageState().mode == "Smoke" and pageState().smoke == true, "page shows Smoke")
check(icon() == "smoking", "tile icon: smoking")
push({ smoke = 1, set = 225 })
check(last(grill, "HVAC_MODE_CHANGED").MODE == "Smoke", "thermostat driver on the same grill follows")
page.ExecuteCommand("PANEL", { ACTION = "MODE", VALUE = "Cook" }); advance(500)
check(lastCmd() == "21", "page Cook: Super Smoke off")
push({ smoke = 0 })
page.ExecuteCommand("PANEL", { ACTION = "KEEP_WARM", VALUE = "1" }); advance(500)
check(lastCmd() == "18" and pageState().warm == true, "page Keep Warm on")
check(icon() == "keepwarm", "tile icon: keep warm")
push({ keepwarm = 1 })
page.ExecuteCommand("PANEL", { ACTION = "KEEP_WARM", VALUE = "0" }); advance(500)
check(lastCmd() == "19", "page Keep Warm off")
push({ keepwarm = 0, probe_con = 1, probe = 150, probe_set = 0 })
check(pageState().probeOn == true and pageState().probe == 150 and pageState().probeTarget == cjson.null, "page shows the probe")
page.ExecuteCommand("PANEL", { ACTION = "PROBE_PRESET", VALUE = "brisket" }); advance(500)
check(lastCmd() == "14,203", "page doneness preset")
push({ probe_set = 203 })
check(pageState().preset == "brisket" and pageState().probeTarget == 203, "page shows the preset as chosen")
page.ExecuteCommand("PANEL", { ACTION = "PROBE_TARGET", VALUE = "160" }); advance(500)
check(lastCmd() == "14,160", "page probe target")
push({ probe_set = 160 })
check(pageState().preset == "beefWell", "matching preset shown for 160 F")
page.Properties["Probe Close Alert"] = "10"; page.OnPropertyChanged("Probe Close Alert")
push({ probe = 151 })
check(has(page._events, "Probe Close to Target"), "My Traeger: Probe Close to Target uses the property (10 F)")
push({ probe = 150 })
page.ExecuteCommand("PANEL", { ACTION = "TIMER", VALUE = "1 Hour" }); advance(500)
check(lastCmd() == "12,3600", "page timer = 1 hour")
push({ cook_timer_start = os.time(), cook_timer_end = os.time() + 3600 })
local tl = pageState().timerLeft
check(tl > 3500 and tl <= 3600 and pageState().hold == "1 Hour", "page shows the timer: " .. tl)
page.ExecuteCommand("PANEL", { ACTION = "TIMER", VALUE = "Off" }); advance(500)
check(lastCmd() == "12,0", "page cancels the timer")
push({ cook_timer_start = 0, cook_timer_end = 0, probe_con = 0, probe_set = 0 })
page.ExecuteCommand("PANEL", { ACTION = "LOG", TEXT = "page loaded: test" }); advance(100)
check(page.GrillReport():find("page loaded: test", 1, true) ~= nil, "page log in the grill report")
local nP = #page._proxy
page.ReceivedFromProxy(5001, "SELECT", {}); advance(100)
check(#page._proxy == nP, "page tile SELECT ignored")
page.ExecuteCommand("PANEL", { ACTION = "MODE", VALUE = "Off" }); advance(500)
check(lastCmd() == "17", "page shut down")
check(pageState().mode == "Off", "page shows Off")
push({ system_status = 8 })
check(icon() == "cooldown", "tile icon: cooling down")
push({ system_status = 3 })
check(icon() == "off", "tile icon: off")
push({ system_status = 2 })
check(icon() == "off", "tile icon: sleeping grill shows the off (sleeping) icon")
push({ connected = false, system_status = 2 })
check(icon() == "offline", "tile icon: offline only when the grill is disconnected")
push({ connected = true, system_status = 3 })
check(icon() == "off", "tile icon: back to off when reconnected")
check(pageState().cooking == false, "page not cooking after shutdown")
local n1 = #cloud.commands
page.ExecuteCommand("PANEL", { ACTION = "SET_TEMP", VALUE = "300" }); advance(2000)
check(#cloud.commands == n1 and pageState().set == 300, "set temperature while off is kept for the next start")
page.ExecuteCommand("PANEL", { ACTION = "MODE", VALUE = "Cook" }); advance(500)
check(lastCmd() == "11,300", "page start sends the chosen temperature")
cloud.rejectCommands = true
page.ExecuteCommand("PANEL", { ACTION = "KEEP_WARM", VALUE = "1" }); advance(1500)
cloud.rejectCommands = false
check(pageState().error ~= "", "page gets the error: " .. tostring(pageState().error))
push({ system_status = 6, set = 300, keepwarm = 0, smoke = 0 })
advance(21000)
local nPv = #cloud.commands
page.ExecuteCommand("LUA_ACTION", { ACTION = "PreviewBackground" }); advance(500)
local pv = pageState()
check(pv.preview > 0 and pv.previewLen == 30 and #cloud.commands == nPv, "Preview Background: page only, nothing sent to the grill")
advance(32000)
check(pageState().preview == 0 and #cloud.commands == nPv, "preview ends after 30 s")
check(page._persist["ComfortShown"] == nil, "no Comfort change without a room (harness)")

-- MQTT keep-alive pings
local p0 = ws.pings or 0
advance(46000)
check((ws.pings or 0) > p0, "MQTT PINGREQ sent")

-- connection drop -> retry -> reconnect
local c0 = ws.connects
defer(function() agent.ReceivedFromNetwork(6001, 443, string.char(0x88, 2, 0x03, 0xE8)) end); advance(100)
check(agent.Properties["Live Updates"]:find("retrying") ~= nil, "close schedules retry")
check(grill.Properties["Live Updates"]:find("Down") ~= nil, "grill shows live updates down")
advance(16000)
check(ws.connects == c0 + 1 and agent.Properties["Live Updates"] == "Connected (1 grill)", "reconnected")

-- address renewal before expiry
c0 = ws.connects
advance(3600 * 1000)
check(ws.connects > c0, "reconnects with a fresh address before expiry")
check(agent.Properties["Live Updates"] == "Connected (1 grill)", "still connected after renewal")

-- token expiry: re-login on demand
local l0 = cloud.logins.Current
advance(3600 * 1000)
grill.ExecuteCommand("Super Smoke", { State = "On" }); advance(500)
check(cloud.logins.Current > l0 and lastCmd() == "20", "signs in again after token expiry")

-- Current endpoints gone: Auto falls back to Legacy
cloud.currentDown = true
agent.ExecuteCommand("LUA_ACTION", { ACTION = "SignIn" }); advance(3000)
check(agent.Properties["Account Status"] == "Signed in (Legacy endpoints)", "falls back to Legacy: " .. agent.Properties["Account Status"])
check(agent.Properties["Live Updates"] == "Connected (1 grill)", "live updates via legacy endpoints")
grill.ExecuteCommand("Keep Warm", { State = "On" }); advance(500)
check(lastCmd() == "18", "commands via legacy endpoints")

-- restart: agent signs in from properties; grill re-links
local persisted = agent._persist
agent = newEnv("agent", AGENT_DIR, 100); devs[100] = agent
agent._route = route; agent._find = agentFind; agent._persist = persisted
loadDefaults(agent, AGENT_DIR)
agent.Properties["Email"] = "pit@example.com"; agent.Properties["Password"] = "smoke&1"
local leg0 = cloud.logins.Legacy
agent.OnDriverInit(); agent.OnDriverLateInit(); advance(6000)
check(cloud.logins.Legacy == leg0 + 1, "restart tries the last working endpoints first")
check(agent.Properties["Live Updates"] == "Connected (1 grill)", "restart reconnects live updates")
grill.ExecuteCommand("LUA_ACTION", { ACTION = "Refresh" }); advance(2000)
check(agent.Properties["Linked Grills"]:find("device 200") ~= nil, "grill re-links after agent restart")
check(grill.Properties["Status"] == "Connected", "grill status after restart: " .. grill.Properties["Status"])

-- sign out
agent.ExecuteCommand("LUA_ACTION", { ACTION = "SignOut" }); advance(1000)
check(agent.Properties["Live Updates"] == "Idle" and grill.Properties["Status"]:find("Sign in") ~= nil, "sign out clears grills: " .. grill.Properties["Status"])

-- add-ons: updater version, hub reports, no secrets in reports
check(agent.Properties["Current Version"] == agent.DRIVER_VERSION and grill.Properties["Current Version"] == grill.DRIVER_VERSION, "updater shows Current Version")
check(agent.HubReporter.cfg ~= nil and grill.HubReporter.cfg ~= nil, "hub reporter set up")
local red = agent.Redact('{"idToken":"abc.def","expiresIn":3600,"signedUrl":"wss://h/mqtt?X-Amz-Security-Token=xyz"}')
check(not red:find("abc.def", 1, true) and not red:find("xyz", 1, true) and red:find("3600", 1, true), "tokens redacted: " .. red)
check(agent.Short("GRILL12345678") == "...5678", "grill id shortened")
local rep = agent.GrillStatusReport()
check(not rep:find("GRILL1", 1, true), "raw status report hides the grill id")
check(grill.GrillReport():find("Traeger Grill " .. grill.DRIVER_VERSION, 1, true) ~= nil, "grill report")

print(pass .. " checks passed")
