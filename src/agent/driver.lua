-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
--[[
  Traeger Cloud Agent for Control4
  Manufacturer: THEORY   Creator: Steven Stogrin

  Signs in to a Traeger account, lists the WiFire grills on it, keeps one
  live-update connection (MQTT over secure WebSocket to AWS IoT) for all of
  them and sends commands for the "Traeger Grill" drivers.

  The Traeger cloud API is unofficial and undocumented; Traeger can change it.
  "Current" = the endpoints Traeger moved to in 2026, "Legacy" = the older
  AWS Cognito sign-in and API gateway. "Auto" tries Current, then Legacy.

  Add-ons in the .c4z root: hub_reporter.lua (Driver Hub reports) and
  theory_updater.lua (updates from GitHub).
]]

DRIVER_VERSION = "2027.01.01.3"
UPDATE_REPO = "theoryav/control4-traeger"
GRILL_C4Z = "traeger_grill.c4z"
PAGE_C4Z = "my_traeger.c4z"   -- My Traeger page driver (same messages as the grill driver)

require("hub_reporter")
require("theory_updater")

local USER_AGENT = "Traeger/11 CFNetwork/1209 Darwin/20.2.0"

APIS = {
  Current = {
    auth = "https://auth-api.iot.traegergrills.io/tokens",
    base = "https://mobile-iot-api.iot.traegergrills.io",
  },
  Legacy = {
    auth = "https://cognito-idp.us-west-2.amazonaws.com/",
    base = "https://1ywgyc65d1.execute-api.us-west-2.amazonaws.com/prod",
    clientId = "2fuohjtqv1e63dckp5v84rau0j",
  },
}

local WS_BINDING = 6001
local WS_PORT = 443
local MQTT_KEEPALIVE = 60          -- s, promised in CONNECT
local PING_EVERY = 45000           -- ms
local BACKOFF_MIN, BACKOFF_MAX = 15, 300
local TOPIC_PREFIX = "prod/thing/update/"

-- grill command codes
CODES = {
  REFRESH = "90", SET_TEMP = "11", SET_TIMER = "12", SET_PROBE = "14", SHUTDOWN = "17",
  KEEPWARM_ON = "18", KEEPWARM_OFF = "19", SMOKE_ON = "20", SMOKE_OFF = "21",
}

S = {
  auth = {},          -- token, expires, api ("Current"/"Legacy")
  grills = {},        -- thingName -> { thing, name, model, data = {status=,details=,limits=,features=}, seen }
  order = {},
  linked = {},        -- grill driver device id -> thingName ("" = none chosen)
  ws = { state = "Idle", backoff = BACKOFF_MIN },
}

---------------------------------------------------------------------------
-- helpers
---------------------------------------------------------------------------
local function Prop(n) return (Properties and Properties[n]) or "" end

DEBUG_MINUTES = 10
DEBUG_ON = false
local debugTimer = nil

function Dbg(...)
  local t = {}
  for i = 1, select("#", ...) do t[#t + 1] = tostring(select(i, ...)) end
  local line = table.concat(t, " ")
  if HubReporter then HubReporter.Log("debug", line) end
  if DEBUG_ON then print("[Traeger Agent] " .. line) end
end

-- tokens and signed addresses never go to logs or reports
function Redact(s)
  s = tostring(s or "")
  for _, k in ipairs({ "idToken", "IdToken", "accessToken", "AccessToken", "refreshToken", "RefreshToken",
      "signedUrl", "password", "PASSWORD" }) do
    s = s:gsub('("' .. k .. '"%s*:%s*")[^"]*"', '%1***"')
  end
  return (s:gsub("(X%-Amz%-[%w%-]+=)[^&\"%s]*", "%1***"))
end

-- grill ids are serial-like: show only the last 4 characters
function Short(id)
  id = tostring(id or "")
  if #id <= 4 then return id end
  return "..." .. id:sub(-4)
end

-- Debug Mode: Off by default, and turns itself Off after 10 minutes
function SetDebug(on)
  if debugTimer then debugTimer:Cancel(); debugTimer = nil end
  local was = DEBUG_ON
  DEBUG_ON = on and true or false
  if DEBUG_ON then
    print("[Traeger Agent] Debug Mode On - turns Off automatically in " .. DEBUG_MINUTES .. " minutes")
    debugTimer = C4:SetTimer(DEBUG_MINUTES * 60000, function()
      debugTimer = nil
      DEBUG_ON = false
      if Properties then Properties["Debug Mode"] = "Off" end
      C4:UpdateProperty("Debug Mode", "Off")
      print("[Traeger Agent] Debug Mode Off (" .. DEBUG_MINUTES .. " minute limit reached)")
    end)
  elseif was then
    print("[Traeger Agent] Debug Mode Off")
  end
end

local lastProps = {}
function SetProp(n, v)
  v = tostring(v == nil and "" or v)
  if lastProps[n] == v then return end
  lastProps[n] = v
  C4:UpdateProperty(n, v)
end

function SetError(msg)
  SetProp("Last Error", os.date("%Y-%m-%d %H:%M:%S") .. "  " .. tostring(msg))
  if HubReporter then HubReporter.Log("error", tostring(msg)) end
  if DEBUG_ON then print("[Traeger Agent] ERROR: " .. tostring(msg)) end
end

function SetStatus(s) SetProp("Account Status", s) end

local function JsonEncode(t)
  local ok, s = pcall(C4.JsonEncode, C4, t)
  if ok and s then return s end
  return nil
end

local function JsonDecode(s)
  if type(s) ~= "string" or s == "" then return nil end
  local ok, t = pcall(C4.JsonDecode, C4, s)
  if ok and type(t) == "table" then return t end
  return nil
end

local bxor = (bit and bit.bxor) or function(a, b)
  local r, m = 0, 1
  while a > 0 or b > 0 do
    local x, y = a % 2, b % 2
    if x ~= y then r = r + m end
    a, b, m = (a - x) / 2, (b - y) / 2, m * 2
  end
  return r
end

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
function Base64(s)
  local out = {}
  for i = 1, #s, 3 do
    local a, b, c = s:byte(i, i + 2)
    local n = a * 65536 + (b or 0) * 256 + (c or 0)
    out[#out + 1] = B64:sub(math.floor(n / 262144) % 64 + 1, math.floor(n / 262144) % 64 + 1)
      .. B64:sub(math.floor(n / 4096) % 64 + 1, math.floor(n / 4096) % 64 + 1)
      .. (b and B64:sub(math.floor(n / 64) % 64 + 1, math.floor(n / 64) % 64 + 1) or "=")
      .. (c and B64:sub(n % 64 + 1, n % 64 + 1) or "=")
  end
  return table.concat(out)
end

local function RandomBytes(n)
  local t = {}
  for i = 1, n do t[i] = string.char(math.random(0, 255)) end
  return table.concat(t)
end

local function RandomHex(n)
  local t = {}
  for i = 1, n do t[i] = string.format("%x", math.random(0, 15)) end
  return table.concat(t)
end

local function Clean(s) return (tostring(s or ""):gsub("[|,\r\n%[%]]", " ")) end

local function Str(v)
  if v == nil then return "" end
  if v == true then return "1" end
  if v == false then return "0" end
  if type(v) == "number" then
    if v == math.floor(v) then return string.format("%d", v) end
    return tostring(v)
  end
  if type(v) == "table" then return "" end
  return tostring(v)
end

local function Api() return APIS[S.auth.api or "Current"] end

---------------------------------------------------------------------------
-- HTTP
---------------------------------------------------------------------------
-- cb(ok, code, json, body)
function Http(method, url, body, headers, cb)
  Dbg("HTTP", method, url)
  local t = C4:url()
  t:SetOption("timeout", 30)
  t:SetOption("fail_on_error", false)
  t:OnDone(function(_, responses, errCode, errMsg)
    local r = responses and responses[#responses] or {}
    local code = tonumber(r.code) or 0
    if errCode and errCode ~= 0 and code == 0 then
      SetError(method .. " " .. url .. " failed: " .. tostring(errMsg))
      if cb then cb(false, 0, nil, nil) end
      return
    end
    Dbg("HTTP", code, Redact((r.body or ""):sub(1, 400)))
    if cb then
      local okcb, err = pcall(cb, code >= 200 and code < 300, code, JsonDecode(r.body), r.body)
      if not okcb then SetError("Handler error: " .. tostring(err)) end
    end
  end)
  if method == "GET" then t:Get(url, headers)
  else t:Post(url, body or "", headers) end
end

local function AuthHeaders()
  return {
    ["Authorization"] = tostring(S.auth.token),
    ["Content-Type"] = "application/json",
    ["Accept-Language"] = "en-us",
    ["User-Agent"] = USER_AGENT,
  }
end

-- Authenticated call: signs in again first if needed and retries once on 401/403.
function Call(method, path, body, cb, retried)
  EnsureToken(function(ok)
    if not ok then if cb then cb(false, 401) end return end
    Http(method, Api().base .. path, body and JsonEncode(body) or nil, AuthHeaders(), function(ok2, code, j, raw)
      if (code == 401 or code == 403) and not retried then
        S.auth.expires = 0
        Call(method, path, body, cb, true)
        return
      end
      if cb then cb(ok2, code, j, raw) end
    end)
  end)
end

---------------------------------------------------------------------------
-- sign-in
---------------------------------------------------------------------------
-- cb(ok, code) after one sign-in attempt against one set of endpoints
function Login(apiName, cb)
  local api = APIS[apiName]
  local function accept(token, expiresIn)
    S.auth.token = token
    S.auth.expires = os.time() + (tonumber(expiresIn) or 3600)
    S.auth.api = apiName
    C4:PersistSetValue("Api", apiName)
    cb(true, 200)
  end
  if apiName == "Current" then
    Http("POST", api.auth, JsonEncode({ username = Prop("Email"), password = Prop("Password") }), {
      ["Content-Type"] = "application/json", ["User-Agent"] = USER_AGENT,
    }, function(ok, code, j)
      local token = j and (j.idToken or j.IdToken or (j.AuthenticationResult and j.AuthenticationResult.IdToken))
      if ok and token then accept(token, j.expiresIn or j.ExpiresIn)
      else cb(false, code) end
    end)
  else
    Http("POST", api.auth, JsonEncode({
      AuthFlow = "USER_PASSWORD_AUTH", ClientId = api.clientId,
      AuthParameters = { USERNAME = Prop("Email"), PASSWORD = Prop("Password") },
    }), {
      ["Content-Type"] = "application/x-amz-json-1.1",
      ["X-Amz-Target"] = "AWSCognitoIdentityProviderService.InitiateAuth",
      ["User-Agent"] = USER_AGENT,
    }, function(ok, code, j)
      local r = j and j.AuthenticationResult
      if ok and r and r.IdToken then accept(r.IdToken, r.ExpiresIn)
      else cb(false, code) end
    end)
  end
end

local tokenWaiters = nil

-- cb(ok) once a valid token is available
function EnsureToken(cb)
  if S.auth.token and (S.auth.expires or 0) > os.time() + 120 then cb(true); return end
  if tokenWaiters then tokenWaiters[#tokenWaiters + 1] = cb; return end
  tokenWaiters = { cb }
  local function done(ok)
    local w = tokenWaiters
    tokenWaiters = nil
    for _, f in ipairs(w) do pcall(f, ok) end
  end
  if Prop("Email") == "" or Prop("Password") == "" then
    SetStatus("Enter the Traeger app email and password, then run Sign In")
    done(false)
    return
  end
  local choice = Prop("API Endpoints")
  local tries
  if choice == "Current" or choice == "Legacy" then
    tries = { choice }
  else
    local first = (C4:PersistGetValue("Api") == "Legacy") and "Legacy" or "Current"
    tries = { first, first == "Current" and "Legacy" or "Current" }
  end
  local codes = {}
  local function attempt(i)
    if i > #tries then
      S.auth.token = nil
      local bad = false
      for _, c in ipairs(codes) do if c == 400 or c == 401 or c == 403 then bad = true end end
      SetStatus(bad and "Email or password was not accepted" or ("Sign-in failed (HTTP " .. table.concat(codes, ", ") .. ")"))
      C4:FireEvent("Sign-In Failed")
      pcall(C4.SetVariable, C4, "SIGNED_IN", "0")
      done(false)
      return
    end
    Login(tries[i], function(ok, code)
      if ok then
        SetStatus("Signed in (" .. tries[i] .. " endpoints)")
        pcall(C4.SetVariable, C4, "SIGNED_IN", "1")
        done(true)
      else
        codes[#codes + 1] = tonumber(code) or 0
        Dbg("Sign-in with", tries[i], "endpoints failed, HTTP", code)
        attempt(i + 1)
      end
    end)
  end
  attempt(1)
end

function SignedIn() return S.auth.token ~= nil end

function SignIn()
  StopSocket()
  S.auth = {}
  SetStatus("Signing in...")
  EnsureToken(function(ok) if ok then LoadGrills() end end)
end

function SignOut()
  StopSocket()
  S.auth, S.grills, S.order = {}, {}, {}
  SetStatus("Signed out")
  SetProp("Grills Found", "None")
  pcall(C4.SetVariable, C4, "SIGNED_IN", "0")
  CallGrills()
end

---------------------------------------------------------------------------
-- grill list
---------------------------------------------------------------------------
function LoadGrills()
  Call("GET", "/users/self", nil, function(ok, code, j)
    if not (ok and j) then
      SetError("Could not read the grill list (HTTP " .. tostring(code) .. ")")
      return
    end
    local seen, order, names = {}, {}, {}
    for _, t in ipairs(type(j.things) == "table" and j.things or {}) do
      local thing = type(t) == "table" and t.thingName and tostring(t.thingName)
      if thing and not seen[thing] then
        seen[thing] = true
        local g = S.grills[thing] or { thing = thing, data = { status = {} } }
        g.name = (t.friendlyName and t.friendlyName ~= "") and tostring(t.friendlyName) or thing
        g.model = tostring(t.deviceTypeId or (type(t.grillModel) == "table" and t.grillModel.name) or "")
        S.grills[thing] = g
        order[#order + 1] = thing
        names[#names + 1] = g.name
      end
    end
    for thing in pairs(S.grills) do if not seen[thing] then S.grills[thing] = nil end end
    S.order = order
    SetProp("Grills Found", #names > 0 and table.concat(names, ", ") or "None on this account")
    CallGrills()
    if #order > 0 then StartSocket() else StopSocket() end
  end)
end

---------------------------------------------------------------------------
-- live updates: MQTT 3.1.1 over secure WebSocket (AWS IoT pre-signed URL)
---------------------------------------------------------------------------
local function SetWs(state)
  S.ws.state = state
  SetProp("Live Updates", state)
end

local function KillWsTimers()
  for _, k in ipairs({ "pingTimer", "retryTimer", "watchTimer", "renewTimer" }) do
    if S.ws[k] then pcall(function() S.ws[k]:Cancel() end); S.ws[k] = nil end
  end
end

local function CloseNet()
  if S.ws.netUp or S.ws.connecting then pcall(C4.NetDisconnect, C4, WS_BINDING, WS_PORT) end
  S.ws.netUp, S.ws.connecting, S.ws.open, S.ws.mqtt = false, false, false, false
end

function StopSocket()
  KillWsTimers()
  S.ws.want = false
  CloseNet()
  SetWs("Idle")
  SendAllStatus()
end

function ScheduleWsRetry(why)
  KillWsTimers()
  local wasLive = S.ws.mqtt
  CloseNet()
  if wasLive then SendAllStatus() end
  if not S.ws.want then return end
  local wait = S.ws.backoff or BACKOFF_MIN
  S.ws.backoff = math.min(wait * 2, BACKOFF_MAX)
  SetWs((why or "Disconnected") .. " - retrying in " .. wait .. "s")
  S.ws.retryTimer = C4:SetTimer(wait * 1000, function() S.ws.retryTimer = nil; StartSocket() end)
end

function StartSocket()
  if #S.order == 0 then return end
  KillWsTimers()
  CloseNet()
  S.ws.want = true
  SetWs("Requesting live update address")
  Call("POST", "/mqtt-connections", nil, function(ok, code, j)
    local url = ok and j and j.signedUrl
    local host, path = tostring(url or ""):match("^wss://([^/:]+)[^/]*(/.*)$")
    if not host then
      SetError("Live update address not returned (HTTP " .. tostring(code) .. ")")
      ScheduleWsRetry("No live update address")
      return
    end
    S.ws.host, S.ws.path = host, path
    S.ws.expires = os.time() + (tonumber(j.expirationSeconds) or 3600)
    OpenSocket()
  end)
end

function OpenSocket()
  S.ws.rx, S.ws.mrx = "", ""
  S.ws.netUp, S.ws.open, S.ws.mqtt = false, false, false
  S.ws.connecting = true
  SetWs("Connecting to " .. S.ws.host)
  C4:CreateNetworkConnection(WS_BINDING, S.ws.host, "SSL")
  C4:NetPortOptions(WS_BINDING, WS_PORT, "SSL", {
    AUTO_CONNECT = false, MONITOR_CONNECTION = false, KEEP_CONNECTION = false,
    KEEP_ALIVE = true, DELIMITER = "", SUPPRESS_CONNECTION_EVENTS = true,
  })
  C4:NetConnect(WS_BINDING, WS_PORT)
  S.ws.watchTimer = C4:SetTimer(30000, function()
    S.ws.watchTimer = nil
    if not S.ws.mqtt then ScheduleWsRetry("Connection timed out") end
  end)
end

function OnConnectionStatusChanged(idBinding, nPort, strStatus)
  if idBinding ~= WS_BINDING then return end
  Dbg("Net", idBinding, nPort, strStatus)
  if strStatus == "ONLINE" then
    if S.ws.netUp or not S.ws.connecting then return end
    S.ws.netUp = true
    S.ws.key = Base64(RandomBytes(16))
    C4:SendToNetwork(WS_BINDING, WS_PORT, table.concat({
      "GET " .. S.ws.path .. " HTTP/1.1",
      "Host: " .. S.ws.host,
      "Upgrade: websocket",
      "Connection: Upgrade",
      "Sec-WebSocket-Key: " .. S.ws.key,
      "Sec-WebSocket-Version: 13",
      "Sec-WebSocket-Protocol: mqtt",
      "User-Agent: " .. USER_AGENT,
    }, "\r\n") .. "\r\n\r\n")
  else
    local was = S.ws.netUp
    S.ws.netUp = false
    if S.ws.want and was then ScheduleWsRetry("Connection closed") end
  end
end

function WsFrame(payload, opcode)
  local len = #payload
  local hdr
  if len < 126 then
    hdr = string.char(0x80 + opcode, 0x80 + len)
  elseif len < 65536 then
    hdr = string.char(0x80 + opcode, 0x80 + 126, math.floor(len / 256), len % 256)
  else
    local b, n = {}, len
    for i = 8, 1, -1 do b[i] = n % 256; n = math.floor(n / 256) end
    hdr = string.char(0x80 + opcode, 0x80 + 127, unpack(b))
  end
  local mask = RandomBytes(4)
  local m = { mask:byte(1, 4) }
  local out = {}
  for i = 1, len do out[i] = string.char(bxor(payload:byte(i), m[(i - 1) % 4 + 1])) end
  return hdr .. mask .. table.concat(out)
end

-- MQTT encoding
local function U16(n) return string.char(math.floor(n / 256) % 256, n % 256) end
local function MStr(s) return U16(#s) .. s end
local function VarLen(n)
  local out = {}
  repeat
    local d = n % 128
    n = math.floor(n / 128)
    if n > 0 then d = d + 128 end
    out[#out + 1] = string.char(d)
  until n == 0
  return table.concat(out)
end
function MqttPacket(first, body) return string.char(first) .. VarLen(#body) .. body end

local function SendMqtt(pkt)
  C4:SendToNetwork(WS_BINDING, WS_PORT, WsFrame(pkt, 2))
end

function ReceivedFromNetwork(idBinding, nPort, strData)
  if idBinding ~= WS_BINDING then return end
  S.ws.rx = (S.ws.rx or "") .. strData
  if not S.ws.open then
    local e = S.ws.rx:find("\r\n\r\n", 1, true)
    if not e then return end
    local head = S.ws.rx:sub(1, e - 1)
    S.ws.rx = S.ws.rx:sub(e + 4)
    local status = tonumber(head:match("^HTTP/%d%.%d (%d+)"))
    if status ~= 101 then
      Dbg("Handshake rejected:", head)
      ScheduleWsRetry("Cloud rejected connection (HTTP " .. tostring(status) .. ")")
      return
    end
    S.ws.open = true
    SetWs("Signing in to live updates")
    S.ws.clientId = "c4-" .. RandomHex(24)
    SendMqtt(MqttPacket(0x10, MStr("MQTT") .. string.char(4, 0x02) .. U16(MQTT_KEEPALIVE) .. MStr(S.ws.clientId)))
  end
  ParseWsFrames()
end

function ParseWsFrames()
  while true do
    local d = S.ws.rx
    if #d < 2 then return end
    local b1, b2 = d:byte(1, 2)
    local opcode = b1 % 16
    local masked = b2 >= 128
    local len = b2 % 128
    local pos = 3
    if len == 126 then
      if #d < 4 then return end
      len = d:byte(3) * 256 + d:byte(4); pos = 5
    elseif len == 127 then
      if #d < 10 then return end
      len = 0
      for i = 3, 10 do len = len * 256 + d:byte(i) end
      pos = 11
    end
    local mask
    if masked then
      if #d < pos + 3 then return end
      mask = { d:byte(pos, pos + 3) }; pos = pos + 4
    end
    if #d < pos + len - 1 then return end
    local payload = d:sub(pos, pos + len - 1)
    S.ws.rx = d:sub(pos + len)
    if mask then
      local t = {}
      for i = 1, #payload do t[i] = string.char(bxor(payload:byte(i), mask[(i - 1) % 4 + 1])) end
      payload = table.concat(t)
    end
    if opcode == 0 or opcode == 1 or opcode == 2 then
      S.ws.mrx = (S.ws.mrx or "") .. payload
      ParseMqtt()
      if not S.ws.open then return end
    elseif opcode == 8 then
      local codeNum = #payload >= 2 and (payload:byte(1) * 256 + payload:byte(2)) or 0
      ScheduleWsRetry("Cloud closed connection (" .. codeNum .. ")")
      return
    elseif opcode == 9 then
      C4:SendToNetwork(WS_BINDING, WS_PORT, WsFrame(payload, 10))
    end
  end
end

-- MQTT packets can be split across WebSocket frames or share one
function ParseMqtt()
  while S.ws.open do
    local d = S.ws.mrx
    if #d < 2 then return end
    local mult, len, i = 1, 0, 2
    while true do
      if i > #d then return end
      local b = d:byte(i)
      len = len + (b % 128) * mult
      mult = mult * 128
      i = i + 1
      if b < 128 then break end
      if i > 5 then ScheduleWsRetry("Bad live update data"); return end
    end
    if #d < i + len - 1 then return end
    local first = d:byte(1)
    local body = d:sub(i, i + len - 1)
    S.ws.mrx = d:sub(i + len)
    local ok, err = pcall(HandleMqtt, math.floor(first / 16), first % 16, body)
    if not ok then SetError("Live update handler: " .. tostring(err)) end
  end
end

function HandleMqtt(ptype, flags, body)
  if ptype == 2 then                                    -- CONNACK
    local rc = body:byte(2) or 255
    if rc ~= 0 then
      ScheduleWsRetry("Live updates refused (code " .. rc .. ")")
      return
    end
    Dbg("MQTT connected as", S.ws.clientId)
    local subs = {}
    for _, thing in ipairs(S.order) do subs[#subs + 1] = MStr(TOPIC_PREFIX .. thing) .. string.char(1) end
    SendMqtt(MqttPacket(0x82, U16(1) .. table.concat(subs)))
  elseif ptype == 9 then                                -- SUBACK
    S.ws.mqtt = true
    S.ws.backoff = BACKOFF_MIN
    if S.ws.watchTimer then S.ws.watchTimer:Cancel(); S.ws.watchTimer = nil end
    SetWs("Connected (" .. #S.order .. (#S.order == 1 and " grill)" or " grills)"))
    S.ws.pingTimer = C4:SetTimer(PING_EVERY, function() SendMqtt(string.char(0xC0, 0)) end, true)
    -- reconnect with a fresh address shortly before this one expires
    local left = (S.ws.expires or 0) - os.time() - 60
    if left < 300 then left = 300 end
    S.ws.renewTimer = C4:SetTimer(left * 1000, function()
      S.ws.renewTimer = nil
      Dbg("Renewing live update address")
      S.ws.backoff = BACKOFF_MIN
      StartSocket()
    end)
    -- ask every grill for a full status message
    for _, thing in ipairs(S.order) do SendCode(thing, CODES.REFRESH) end
    SendAllStatus()
  elseif ptype == 3 then                                -- PUBLISH
    local qos = math.floor(flags / 2) % 4
    local tlen = body:byte(1) * 256 + body:byte(2)
    local topic = body:sub(3, 2 + tlen)
    local pos = 3 + tlen
    if qos > 0 then
      local pid = body:sub(pos, pos + 1)
      pos = pos + 2
      SendMqtt(MqttPacket(0x40, pid))                   -- PUBACK
    end
    OnGrillMessage(topic, body:sub(pos))
  elseif ptype == 13 then                               -- PINGRESP
    Dbg("MQTT ping ok")
  end
end

---------------------------------------------------------------------------
-- grill status
---------------------------------------------------------------------------
local function Merge(dst, src)
  for k, v in pairs(src) do
    if type(v) == "table" and type(dst[k]) == "table" and #v == 0 and next(v) ~= nil then Merge(dst[k], v)
    else dst[k] = v end
  end
end

function OnGrillMessage(topic, payload)
  if topic:sub(1, #TOPIC_PREFIX) ~= TOPIC_PREFIX then return end
  local thing = topic:sub(#TOPIC_PREFIX + 1)
  local g = S.grills[thing]
  local m = JsonDecode(payload)
  if not g or not m then return end
  Dbg("Grill", thing, payload:sub(1, 600))
  for _, part in ipairs({ "status", "details", "limits", "features", "settings" }) do
    if type(m[part]) == "table" then
      g.data[part] = g.data[part] or {}
      Merge(g.data[part], m[part])
    end
  end
  g.seen = os.time()
  SetProp("Last Message", os.date("%Y-%m-%d %H:%M:%S") .. "  " .. g.name)
  SendStatus(g)
end

-- the first probe accessory, for grills that report the probe only there
local function ProbeAcc(st)
  for _, a in ipairs(type(st.acc) == "table" and st.acc or {}) do
    if type(a) == "table" and type(a.probe) == "table" then return a end
  end
end

function StatusParams(g)
  local st = g.data.status or {}
  local lim = g.data.limits or {}
  local feat = g.data.features or {}
  local p = {
    THING = g.thing, NAME = Clean(g.name), LIVE = S.ws.mqtt and "1" or "0",
    HAVE = g.seen and "1" or "0",
    CONNECTED = Str(st.connected), SYSTEM_STATUS = Str(st.system_status), UNITS = Str(st.units),
    GRILL = Str(st.grill), SET = Str(st.set), AMBIENT = Str(st.ambient),
    PROBE = Str(st.probe), PROBE_SET = Str(st.probe_set), PROBE_CON = Str(st.probe_con),
    PROBE_ALARM = Str(st.probe_alarm_fired),
    SMOKE = Str(st.smoke), KEEPWARM = Str(st.keepwarm),
    PELLET = Str(st.pellet_level), PELLET_SENSOR = Str(feat.pellet_sensor_connected),
    TIMER_START = Str(st.cook_timer_start), TIMER_END = Str(st.cook_timer_end),
    TIMER_DONE = Str(st.cook_timer_complete), ERRORS = Str(st.errors), TIME = Str(st.time),
    MAX_TEMP = Str(lim.max_grill_temp),
  }
  local acc = ProbeAcc(st)
  if acc then
    if p.PROBE == "" then p.PROBE = Str(acc.probe.get_temp) end
    if p.PROBE_SET == "" then p.PROBE_SET = Str(acc.probe.set_temp) end
    if p.PROBE_CON == "" then p.PROBE_CON = Str(acc.con) end
  end
  return p
end

function SendStatus(g)
  local p = nil
  for dev, thing in pairs(S.linked) do
    if thing == g.thing then
      p = p or StatusParams(g)
      C4:SendToDevice(dev, "TR_STATUS", p, true)
    end
  end
end

function SendAllStatus()
  for _, thing in ipairs(S.order) do
    if S.grills[thing] then SendStatus(S.grills[thing]) end
  end
end

---------------------------------------------------------------------------
-- commands
---------------------------------------------------------------------------
function SendCode(thing, code, dev, what)
  Dbg("Command", thing, code)
  Call("POST", "/things/" .. thing .. "/commands", { command = code }, function(ok, httpCode, j, raw)
    if ok then return end
    local msg = (what or ("Command " .. code)) .. " was not accepted (HTTP " .. tostring(httpCode) .. ")"
    SetError(msg .. " " .. tostring(raw or ""):sub(1, 200))
    if dev then C4:SendToDevice(dev, "TR_ERROR", { MESSAGE = msg }, true) end
  end)
end

-- returns an error text, or nil when the command was sent
function GrillCommand(g, action, p, dev)
  local v = tonumber(p.VALUE)
  if action == "SET_TEMP" then
    if not v then return "Set temperature needs a value" end
    SendCode(g.thing, CODES.SET_TEMP .. "," .. math.floor(v + 0.5), dev, "Set grill temperature")
  elseif action == "SET_PROBE" then
    if not v then return "Set probe target needs a value" end
    SendCode(g.thing, CODES.SET_PROBE .. "," .. math.floor(v + 0.5), dev, "Set probe target")
  elseif action == "SET_TIMER" then
    if not v or v < 0 then return "Set timer needs seconds" end
    SendCode(g.thing, CODES.SET_TIMER .. "," .. math.floor(v + 0.5), dev, "Set timer")
  elseif action == "SHUTDOWN" then
    SendCode(g.thing, CODES.SHUTDOWN, dev, "Shut down")
  elseif action == "SMOKE" then
    SendCode(g.thing, p.VALUE == "1" and CODES.SMOKE_ON or CODES.SMOKE_OFF, dev, "Super Smoke")
  elseif action == "KEEPWARM" then
    SendCode(g.thing, p.VALUE == "1" and CODES.KEEPWARM_ON or CODES.KEEPWARM_OFF, dev, "Keep Warm")
  elseif action == "REFRESH" then
    SendStatus(g)
    if S.ws.mqtt then SendCode(g.thing, CODES.REFRESH) end
  else
    return "Unknown action " .. tostring(action)
  end
end

---------------------------------------------------------------------------
-- grill driver discovery
---------------------------------------------------------------------------
function GrillDriverIds()
  local ids = {}
  for _, file in ipairs({ GRILL_C4Z, PAGE_C4Z }) do
    local ok, devs = pcall(C4.GetDevicesByC4iName, C4, file)
    if ok and type(devs) == "table" then
      for k in pairs(devs) do
        local id = tonumber(k)
        if id then ids[#ids + 1] = id end
      end
    end
  end
  return ids
end

function GrillListText()
  local items = {}
  for _, thing in ipairs(S.order) do
    local g = S.grills[thing]
    if g then items[#items + 1] = Clean(g.name) .. " [" .. thing .. "]" end
  end
  return table.concat(items, "|")
end

function SendList(dev)
  C4:SendToDevice(dev, "TR_GRILL_LIST", {
    ITEMS = GrillListText(), SIGNED_IN = SignedIn() and "1" or "0",
    BRIDGE = tostring(C4:GetDeviceID()),
  }, true)
end

function CallGrills()
  for _, dev in ipairs(GrillDriverIds()) do
    SendList(dev)
    local g = S.grills[S.linked[dev] or ""]
    if g then C4:SendToDevice(dev, "TR_STATUS", StatusParams(g), true) end
  end
  UpdateLinked()
end

function UpdateLinked()
  local t = {}
  for dev, thing in pairs(S.linked) do
    local g = S.grills[thing]
    t[#t + 1] = (g and g.name or (thing ~= "" and thing or "none")) .. " (device " .. dev .. ")"
  end
  table.sort(t)
  SetProp("Linked Grills", #t > 0 and table.concat(t, ", ") or "None")
end

---------------------------------------------------------------------------
-- Control4 entry points
---------------------------------------------------------------------------
function ExecuteCommand(strCommand, tParams)
  tParams = tParams or {}
  if strCommand == "LUA_ACTION" then
    local a = tParams.ACTION
    if a == "SignIn" then SignIn()
    elseif a == "Refresh" then LoadGrills()
    elseif a == "Reconnect" then StopSocket(); S.ws.backoff = BACKOFF_MIN; StartSocket()
    elseif a == "SignOut" then SignOut()
    end
    return
  end
  local dev = tonumber(tParams.DEVICE)
  if strCommand == "TR_HELLO" then
    if dev then
      S.linked[dev] = tParams.GRILL or ""
      SendList(dev)
      local g = S.grills[S.linked[dev]]
      if g then C4:SendToDevice(dev, "TR_STATUS", StatusParams(g), true) end
      UpdateLinked()
    end
  elseif strCommand == "TR_BYE" then
    if dev then S.linked[dev] = nil; UpdateLinked() end
  elseif strCommand == "TR_COMMAND" then
    local g = S.grills[tostring(tParams.GRILL or "")]
    local err
    if not SignedIn() then err = "Not signed in on the Traeger Cloud Agent"
    elseif not g then err = "Grill not found on the account"
    else err = GrillCommand(g, tParams.ACTION, tParams, dev) end
    if err then
      SetError(err)
      if dev then C4:SendToDevice(dev, "TR_ERROR", { MESSAGE = err }, true) end
    end
  end
end

function OnPropertyChanged(strProperty)
  local v = Prop(strProperty)
  if strProperty == "Email" or strProperty == "API Endpoints" then
    if SignedIn() then
      SignOut()
      SetStatus(strProperty .. " changed - run Sign In")
    end
  elseif strProperty == "Password" then
    if v ~= "" and Prop("Email") ~= "" then SignIn() end
  elseif strProperty == "Debug Mode" then
    SetDebug(v == "On")
  end
end

function OnDriverInit()
  math.randomseed(os.time() + (C4:GetDeviceID() or 0))
  C4:AddVariable("SIGNED_IN", "0", "BOOL", true, false)
end

function OnDriverLateInit()
  SetDebug(Prop("Debug Mode") == "On")
  lastProps["Debug Mode"] = nil
  HubSetup()
  SetProp("Grills Found", "None")
  SetProp("Linked Grills", "None")
  SetWs("Idle")
  pcall(C4.SetVariable, C4, "SIGNED_IN", "0")
  if Prop("Email") ~= "" and Prop("Password") ~= "" then
    SetStatus("Signing in...")
    C4:SetTimer(2000, function() EnsureToken(function(ok) if ok then LoadGrills() end end) end)
  else
    SetStatus("Not signed in - enter email and password, then run Sign In")
  end
  C4:SetTimer(3000, function() CallGrills() end)
  -- pick up newly added grill drivers
  C4:SetTimer(300000, function() CallGrills() end, true)
  -- re-read the grill list now and then (renamed or added grills)
  C4:SetTimer(6 * 3600000, function() if SignedIn() then LoadGrills() end end, true)
end

---------------------------------------------------------------------------
-- Driver Hub reports and GitHub updates
---------------------------------------------------------------------------
function StatusReport()
  local lines = {
    "Traeger Cloud Agent " .. DRIVER_VERSION,
    "Account Status: " .. Prop("Account Status"),
    "API Endpoints setting: " .. Prop("API Endpoints") .. ", in use: " .. tostring(S.auth.api or "-"),
    "Token: " .. ((S.auth.token and (S.auth.expires or 0) > os.time()) and
      ("valid for " .. math.floor(((S.auth.expires or 0) - os.time()) / 60) .. " min") or "not held"),
    "Grills Found: " .. Prop("Grills Found"),
    "Live Updates: " .. Prop("Live Updates"),
    "Linked Grills: " .. Prop("Linked Grills"),
    "Last Message: " .. Prop("Last Message"),
    "Last Error: " .. Prop("Last Error"),
  }
  for _, thing in ipairs(S.order) do
    local g = S.grills[thing]
    if g then
      lines[#lines + 1] = string.format("Grill %s (%s), model id %s, last status %s", g.name or "?", Short(thing),
        g.model ~= "" and g.model or "?", g.seen and os.date("%Y-%m-%d %H:%M:%S", g.seen) or "never")
    end
  end
  return table.concat(lines, "\n")
end

-- raw cloud status of every grill, as last received over live updates
function GrillStatusReport()
  local out = {}
  for _, thing in ipairs(S.order) do
    local g = S.grills[thing]
    if g then
      out[#out + 1] = "---- " .. (g.name or "?") .. " (" .. Short(thing) .. ") ----"
      for _, part in ipairs({ "status", "details", "limits", "features", "settings" }) do
        local d = g.data[part]
        if type(d) == "table" and next(d) ~= nil then
          local txt = Redact(JsonEncode(d) or "")
          txt = txt:gsub(thing, Short(thing))
          out[#out + 1] = part .. ": " .. txt
        end
      end
    end
  end
  if #out == 0 then out[1] = "No grills loaded" end
  return table.concat(out, "\n")
end

function HubSetup()
  HubReporter.Setup({
    name = "Traeger Cloud Agent",
    version = DRIVER_VERSION,
    actions = {
      { id = "status_report", label = "Status Report", readonly = true,
        description = "Sign-in, endpoints in use, grill list, live updates and last error (no passwords or tokens)",
        run = function() return StatusReport() end },
      { id = "grill_status", label = "Grill Raw Status", readonly = true,
        description = "The last status each grill sent over live updates (grill ids shortened)",
        run = function() return GrillStatusReport() end },
    },
    state = function()
      local linked = 0
      for _ in pairs(S.linked) do linked = linked + 1 end
      return { signed_in = SignedIn(), endpoints = S.auth.api, grills = #S.order,
        live_updates = Prop("Live Updates"), linked_grills = linked, account_status = Prop("Account Status") }
    end,
  })
  TheoryUpdater.Setup({ repo = UPDATE_REPO, version = DRIVER_VERSION, log = function(m) Dbg("Updater:", m) end })
end

function OnDriverDestroyed()
  StopSocket()
end
