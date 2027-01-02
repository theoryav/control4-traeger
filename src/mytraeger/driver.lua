-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
--[[
  My Traeger for Control4
  Manufacturer: THEORY   Creator: Steven Stogrin

  One Traeger WiFire grill as a full page in the Navigator (UI button proxy
  with a web view). An alternative to the Traeger Grill thermostat driver.
  Probe, timer, pellets, Super Smoke and Keep Warm are also properties,
  variables, events, programming commands and keypad buttons. Talks to the
  cloud through the Traeger Cloud Agent, which this driver finds automatically.

  Add-ons in the .c4z root: hub_reporter.lua (Driver Hub reports) and
  theory_updater.lua (updates from GitHub).
]]

DRIVER_VERSION = "2027.01.01.4"
UPDATE_REPO = "theoryav/control4-traeger"
AGENT_C4Z = "traeger_cloud_agent.c4z"

require("hub_reporter")
require("theory_updater")

local PROXY = nil               -- no thermostat in this driver
PAGE_PROXY = 5001            -- the My Traeger page tile
PAGE_URL = "controller://driver/my_traeger/index.html"
local BTN_SMOKE, BTN_WARM = 300, 301
local BUTTONS = { BTN_SMOKE, BTN_WARM }
local SETPOINT_DELAY = 1500    -- ms; arrow presses are gathered into one command
local EXPECT_SECONDS = 20      -- after a command, older cloud updates do not undo it in the UI
MIN_F, DEFAULT_MAX_F = 165, 500
SMOKE_MAX_F = 225              -- Super Smoke only runs up to 225 F
HVAC_MODES = "Off,Cook,Smoke"
REACHED_WITHIN_F = 5           -- Set Temperature Reached fires within this many degrees
-- hold = the grill's cook timer
HOLDS = {
  { "30 Minutes", 1800 }, { "1 Hour", 3600 }, { "2 Hours", 7200 }, { "3 Hours", 10800 },
  { "4 Hours", 14400 }, { "6 Hours", 21600 }, { "8 Hours", 28800 }, { "12 Hours", 43200 },
}
local holdNames = { "Off" }
for _, h in ipairs(HOLDS) do holdNames[#holdNames + 1] = h[1] end
holdNames[#holdNames + 1] = "Hold Until"
HOLD_MODES = table.concat(holdNames, ",")

STATES = {
  ["2"] = "Sleeping", ["3"] = "Idle", ["4"] = "Igniting", ["5"] = "Preheating",
  ["6"] = "Cooking", ["7"] = "Custom Cook", ["8"] = "Cool Down", ["9"] = "Shutdown", ["99"] = "Offline",
}
local COOKING = { ["4"] = true, ["5"] = true, ["6"] = true, ["7"] = true }

S = {
  agent = nil, grill = "", items = {}, signedIn = false,
  st = {},                  -- last status from the agent
  mode = "Off", hvacState = "Offline",
  setpoint = 225,           -- F
  maxF = DEFAULT_MAX_F,
  pendingSetpoint = nil, setpointTimer = nil,
  holdMode = "Off",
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
  if DEBUG_ON then print("[My Traeger] " .. line) end
end

function SetDebug(on)
  if debugTimer then debugTimer:Cancel(); debugTimer = nil end
  local was = DEBUG_ON
  DEBUG_ON = on and true or false
  if DEBUG_ON then
    print("[My Traeger] Debug Mode On - turns Off automatically in " .. DEBUG_MINUTES .. " minutes")
    debugTimer = C4:SetTimer(DEBUG_MINUTES * 60000, function()
      debugTimer = nil
      DEBUG_ON = false
      if Properties then Properties["Debug Mode"] = "Off" end
      C4:UpdateProperty("Debug Mode", "Off")
    end)
  elseif was then
    print("[My Traeger] Debug Mode Off")
  end
end

local shown = {}
function SetProp(n, v)
  v = tostring(v == nil and "" or v)
  if shown[n] == v then return end
  shown[n] = v
  C4:UpdateProperty(n, v)
  if PublishSoon then PublishSoon() end
end

local vars = {}
local function SetVar(n, v)
  v = tostring(v)
  if vars[n] == v then return end
  vars[n] = v
  C4:SetVariable(n, v)
end

function SetError(msg)
  SetProp("Last Error", os.date("%Y-%m-%d %H:%M:%S") .. "  " .. tostring(msg))
  if HubReporter then HubReporter.Log("error", tostring(msg)) end
  S.pageError = { text = tostring(msg), at = os.time() }
  if DEBUG_ON then print("[My Traeger] ERROR: " .. tostring(msg)) end
end

local lastCommands = {}
function LogCommand(cmd, params)
  local parts = {}
  for k, v in pairs(params or {}) do
    if type(v) ~= "table" then parts[#parts + 1] = tostring(k) .. "=" .. tostring(v) end
  end
  table.sort(parts)
  table.insert(lastCommands, 1, os.date("%H:%M:%S") .. " " .. cmd .. (#parts > 0 and (" {" .. table.concat(parts, ", ") .. "}") or ""))
  while #lastCommands > 10 do table.remove(lastCommands) end
  SetProp("Last Commands Received", table.concat(lastCommands, " | "))
end

local function Notify(cmd, params)
  if PROXY then C4:SendToProxy(PROXY, cmd, params or {}, "NOTIFY") end
  if PublishSoon then PublishSoon() end
end

local function Fire(e) C4:FireEvent(e) end

-- the grill reports in its own units (units 1 = F, 0 = C)
local function Celsius() return S.st.units == "0" end
function ToF(v)
  local n = tonumber(v)
  if not n then return nil end
  if Celsius() then return n * 9 / 5 + 32 end   -- exact, so C values survive the round trip
  return math.floor(n + 0.5)
end
local function R(x) return x and math.floor(x + 0.5) or nil end

-- display scale: the grill's own setting unless the Temperature Scale property says otherwise
function Scale()
  local p = Prop("Temperature Scale")
  if p == "Celsius" then return "CELSIUS" end
  if p == "Fahrenheit" then return "FAHRENHEIT" end
  return Celsius() and "CELSIUS" or "FAHRENHEIT"
end
local function InC() return Scale() == "CELSIUS" end
function Out(f)
  if f == nil then return nil end
  if InC() then return math.floor((f - 32) * 5 / 9 + 0.5) end
  return math.floor(f + 0.5)
end
local function Txt(f) return f and (Out(f) .. (InC() and " C" or " F")) or "-" end
function FromF(f)
  if Celsius() then return math.floor((f - 32) * 5 / 9 + 0.5) end
  return math.floor(f + 0.5)
end
local function FToC(f) return math.floor((f - 32) * 5 / 9 + 0.5) end

-- Super Smoke / Keep Warm as shown: a command's value wins for a short while
S.override = {}
function Eff(key)
  local o = S.override[key]
  if o and os.time() < o.untilT then return o.value end
  return S.st[key]
end

local function IsCooking() return COOKING[S.st.system_status or ""] == true end
local function Online() return S.st.have and S.st.connected == "1" end

---------------------------------------------------------------------------
-- proxy state
---------------------------------------------------------------------------
function MaxFor(mode)
  if (mode or S.mode) == "Smoke" then return math.min(SMOKE_MAX_F, S.maxF) end
  return S.maxF
end

function Clamp(f, mode)
  local max = MaxFor(mode)
  if InC() then
    -- whole degrees C inside the range
    local c = math.floor((f - 32) * 5 / 9 + 0.5)
    local cmin, cmax = math.ceil((MIN_F - 32) * 5 / 9), math.floor((max - 32) * 5 / 9)
    if c < cmin then c = cmin end
    if c > cmax then c = cmax end
    return c * 9 / 5 + 32
  end
  f = math.floor(f / 5 + 0.5) * 5
  if f < MIN_F then f = MIN_F end
  if f > max then f = max end
  return f
end

function SendRange()
  local max = MaxFor()
  Notify("DYNAMIC_CAPABILITIES_CHANGED", {
    SINGLE_SETPOINT_MIN_F = MIN_F, SINGLE_SETPOINT_MAX_F = max, SINGLE_SETPOINT_RESOLUTION_F = 5,
    SINGLE_SETPOINT_MIN_C = FToC(MIN_F), SINGLE_SETPOINT_MAX_C = FToC(max), SINGLE_SETPOINT_RESOLUTION_C = 1,
    HEAT_SETPOINT_MIN_F = MIN_F, HEAT_SETPOINT_MAX_F = max, HEAT_SETPOINT_RESOLUTION_F = 5,
    HEAT_SETPOINT_MIN_C = FToC(MIN_F), HEAT_SETPOINT_MAX_C = FToC(max), HEAT_SETPOINT_RESOLUTION_C = 1,
  })
  S.rangeFor = max
end

function SendSetpoint()
  local sp = tostring(Out(S.setpoint))
  Notify("SINGLE_SETPOINT_CHANGED", { SETPOINT = sp, SCALE = Scale() })
  Notify("HEAT_SETPOINT_CHANGED", { SETPOINT = sp, SCALE = Scale() })
  SetProp("Set Temperature", Txt(S.setpoint))
  SetVar("TARGET_TEMP_F", R(S.setpoint))
end

function SendAll()
  S.sentScale = Scale()
  Notify("SCALE_CHANGED", { SCALE = S.sentScale })
  Notify("ALLOWED_HVAC_MODES_CHANGED", { MODES = HVAC_MODES })
  Notify("ALLOWED_HOLD_MODES_CHANGED", { MODES = HOLD_MODES })
  SendRange()
  Notify("HOLD_MODE_CHANGED", { MODE = S.holdMode })
  S.lastExtras = nil
  PushExtras()
  Notify("CONNECTION", { CONNECTED = S.connected and "true" or "false" })
  Notify("HVAC_MODE_CHANGED", { MODE = S.mode })
  Notify("HVAC_STATE_CHANGED", { STATE = S.hvacState })
  SendSetpoint()
  if S.tempF then Notify("TEMPERATURE_CHANGED", { TEMPERATURE = tostring(Out(S.tempF)), SCALE = Scale() }) end
end

local function Expecting() return S.expect and os.time() < S.expect.untilT end

local function TimerText()
  local finish = tonumber(S.st.timer_end) or 0
  if finish <= 0 then return "Off", 0 end
  if S.st.timer_done == "1" then return "Done", 0 end
  local left = finish - os.time()
  if left <= 0 then return "Done", 0 end
  local mins = math.ceil(left / 60)
  local h, m = math.floor(left / 3600), math.floor(left / 60) % 60
  local s = left % 60
  if h > 0 then return string.format("%d:%02d:%02d left", h, m, s), mins end
  return string.format("%d:%02d left", m, s), mins
end

function SetHoldMode(mode)
  if mode ~= S.holdMode then
    S.holdMode = mode
    Notify("HOLD_MODE_CHANGED", { MODE = mode })
  end
end

function UpdateTimer()
  local text, mins = TimerText()
  SetProp("Timer", text)
  SetVar("TIMER_REMAINING_MIN", mins)
  local running = mins > 0
  -- the hold follows the grill's timer (unless a hold was just set and the grill hasn't reported it yet)
  local settling = S.holdExpect and os.time() < S.holdExpect
  if not settling then
    if not running then SetHoldMode("Off")
    elseif S.holdMode == "Off" then SetHoldMode("Hold Until") end
  end
  if running and not S.timerTick then
    S.timerTick = C4:SetTimer(30000, function() UpdateTimer() end, true)
  elseif not running and S.timerTick then
    S.timerTick:Cancel(); S.timerTick = nil
  end
end

-- status from the agent for our grill
function ApplyStatus(p)
  S.lastP = p
  local prev = S.st
  local st = {
    have = p.HAVE == "1", live = p.LIVE == "1",
    connected = p.CONNECTED, system_status = p.SYSTEM_STATUS, units = p.UNITS ~= "" and p.UNITS or prev.units,
    grill = p.GRILL, set = p.SET, ambient = p.AMBIENT,
    probe = p.PROBE, probe_set = p.PROBE_SET, probe_con = p.PROBE_CON, probe_alarm = p.PROBE_ALARM,
    smoke = p.SMOKE, keepwarm = p.KEEPWARM, pellet = p.PELLET, pellet_sensor = p.PELLET_SENSOR,
    timer_end = p.TIMER_END, timer_done = p.TIMER_DONE, errors = p.ERRORS, max = p.MAX_TEMP,
  }
  S.st = st
  local wasKnown = prev.have == true
  if S.sentScale ~= Scale() then SendAll() end

  -- connection
  local connected = Online() and true or false
  if connected ~= S.connected then
    S.connected = connected
    Notify("CONNECTION", { CONNECTED = connected and "true" or "false" })
    if st.have then Fire(connected and "Grill Online" or "Grill Offline") end
  end
  SetVar("IS_ONLINE", connected and "1" or "0")

  -- setpoint range from the grill's limit
  local maxF = ToF(st.max)
  if maxF and maxF > MIN_F then S.maxF = math.floor(maxF / 5) * 5 end
  if S.rangeFor ~= S.maxF then SendRange() end

  -- a cloud update that agrees with the last command ends its override
  for _, k in ipairs({ "smoke", "keepwarm" }) do
    if S.override[k] and S.override[k].value == st[k] then S.override[k] = nil end
  end
  local smoke, warm = Eff("smoke"), Eff("keepwarm")

  -- mode and state (Smoke = cooking with Super Smoke on)
  local code = connected and (st.system_status or "") or "99"
  local cooking = connected and COOKING[code] == true
  local mode = cooking and (smoke == "1" and "Smoke" or "Cook") or "Off"
  local state = st.have and (STATES[code] or ("Status " .. code)) or "Offline"
  if Expecting() and mode ~= S.expect.mode then mode = S.expect.mode end
  if mode ~= S.mode then
    S.mode = mode
    Notify("HVAC_MODE_CHANGED", { MODE = mode })
  end
  if S.rangeFor ~= MaxFor() then SendRange() end
  if state ~= S.hvacState then
    S.hvacState = state
    Notify("HVAC_STATE_CHANGED", { STATE = state })
  end

  -- setpoint: follow the grill unless the user is mid-change
  local target = ToF(st.set)
  if target and target > 0 and cooking and not S.setpointTimer and not Expecting() and Out(target) ~= Out(S.setpoint) then
    S.setpoint = target
    S.reachArmed = true
    C4:PersistSetValue("Setpoint", tostring(target))
    SendSetpoint()
  end

  -- current grill temperature
  local temp = ToF(st.grill)
  if temp and connected and Out(temp) ~= (S.tempF and Out(S.tempF)) then
    S.tempF = temp
    Notify("TEMPERATURE_CHANGED", { TEMPERATURE = tostring(Out(temp)), SCALE = Scale() })
  end

  -- probe
  local probeOn = st.probe_con == "1"
  local probeF, probeSetF = ToF(st.probe), ToF(st.probe_set)
  local probeHit = st.probe_alarm == "1" or (probeOn and probeF and probeSetF and probeSetF > 0
    and (probeF >= probeSetF or (S.probeHit and probeF >= probeSetF - 3)))
  -- probe close to target: Probe Close Alert degrees (display scale) before the target, 0 = off
  local closeN = tonumber(Prop("Probe Close Alert")) or 5
  local closeF = InC() and closeN * 9 / 5 or closeN
  if probeSetF ~= S.probeNearTarget then S.probeNear = false; S.probeNearTarget = probeSetF end
  local probeNear = closeN > 0 and probeOn and probeF and probeSetF and probeSetF > 0
    and (probeF >= probeSetF - closeF or (S.probeNear and probeF >= probeSetF - closeF - 3)) or false
  local errNow, errWas = tonumber(st.errors) or 0, tonumber(prev.errors) or 0

  -- events (only once we have seen the grill before)
  if wasKnown then
    local pc, nc = prev.system_status or "", code
    if not COOKING[pc] and COOKING[nc] then Fire("Cooking Started"); S.reachArmed = true end
    if pc == "5" and (nc == "6" or nc == "7") then Fire("Preheat Complete") end
    if pc ~= "8" and nc == "8" then Fire("Cool Down Started") end
    if (COOKING[pc] or pc == "8") and not COOKING[nc] and nc ~= "8" then Fire("Grill Off") end
    if probeNear and not S.probeNear and not S.probeHit then Fire("Probe Close to Target") end
    if probeHit and not S.probeHit then Fire("Probe Target Reached") end
    if errNow > errWas then Fire("Grill Error") end
    if prev.timer_done ~= "1" and st.timer_done == "1" then Fire("Timer Done"); TimerEnded(cooking) end
    if prev.smoke ~= st.smoke and (st.smoke == "1" or st.smoke == "0") then Fire(st.smoke == "1" and "Super Smoke On" or "Super Smoke Off") end
    if prev.keepwarm ~= st.keepwarm and (st.keepwarm == "1" or st.keepwarm == "0") then Fire(st.keepwarm == "1" and "Keep Warm On" or "Keep Warm Off") end
    local low = tonumber(Prop("Pellet Low Alert %")) or 20
    local pp, np = tonumber(prev.pellet), tonumber(st.pellet)
    if pp and np and low > 0 and pp > low and np <= low then Fire("Pellets Low") end
  end
  S.probeHit = probeHit and true or false
  S.probeNear = probeNear and true or false
  if cooking and S.reachArmed and temp and wasKnown and temp >= S.setpoint - REACHED_WITHIN_F then
    S.reachArmed = false
    Fire("Set Temperature Reached")
  end
  if not cooking then S.reachArmed = false end

  local probeText = "Not connected"
  if probeOn then
    probeText = Txt(probeF) .. ((probeSetF and probeSetF > 0) and (" (target " .. Txt(probeSetF) .. ")") or " (no target)")
  end
  local pellet = tonumber(st.pellet)
  local pelletKnown = pellet and (st.pellet_sensor == "1" or pellet > 0)
  local ambientF = ToF(st.ambient)

  -- variables and read-only properties
  SetVar("GRILL_STATE", state)
  SetVar("GRILL_MODE", mode)
  SetVar("IS_COOKING", cooking and "1" or "0")
  SetVar("GRILL_TEMP_F", R(temp) or 0)
  SetVar("PROBE_CONNECTED", probeOn and "1" or "0")
  SetVar("PROBE_TEMP_F", probeOn and R(probeF) or 0)
  SetVar("PROBE_TARGET_F", R(probeSetF) or 0)
  SetVar("AMBIENT_TEMP_F", R(ambientF) or 0)
  SetVar("PELLET_LEVEL", pelletKnown and pellet or 0)
  SetVar("SUPER_SMOKE", smoke == "1" and "1" or "0")
  SetVar("KEEP_WARM", warm == "1" and "1" or "0")
  SetProp("Grill State", state)
  SetProp("Grill Temperature", connected and Txt(temp) or "-")
  SetProp("Probe", probeText)
  SetProp("Super Smoke", smoke == "1" and "On" or (smoke == "0" and "Off" or "-"))
  SetProp("Keep Warm", warm == "1" and "On" or (warm == "0" and "Off" or "-"))
  SetProp("Pellet Level", pelletKnown and (pellet .. "%") or "No pellet sensor")
  SetProp("Ambient Temperature", Txt(ambientF))
  SetProp("Live Updates", st.live and "Connected" or "Down (see the Traeger Cloud Agent)")
  if not st.have then
    SetProp("Status", st.live and "Waiting for the grill to report" or "Waiting for live updates")
  else
    SetProp("Status", connected and "Connected" or "Grill offline (power off or no Wi-Fi)")
  end
  UpdateTimer()
  UpdateLeds()
end

---------------------------------------------------------------------------
-- commands to the agent
---------------------------------------------------------------------------
function Send(action, value)
  if not S.agent then SetError("Traeger Cloud Agent not found"); Fire("Command Failed"); return false end
  if S.grill == "" then SetError("Choose a grill in the Grill property"); Fire("Command Failed"); return false end
  Dbg("Command", action, value)
  C4:SendToDevice(S.agent, "TR_COMMAND", {
    DEVICE = tostring(C4:GetDeviceID()), GRILL = S.grill, ACTION = action, VALUE = value and tostring(value) or "",
  }, true)
  return true
end

local function Refuse(msg)
  SetError(msg)
  SetProp("Status", msg)
  Fire("Command Failed")
end

function SendTemp()
  S.reachArmed = true
  Send("SET_TEMP", FromF(S.setpoint))
end

-- Cook or Smoke: starts the grill only if remote start is allowed; Smoke also
-- caps the setpoint at 225 F and turns Super Smoke on, Cook turns it off
function StartCook(mode)
  mode = (mode == "Smoke") and "Smoke" or "Cook"
  local cooking = IsCooking()
  if not cooking then
    if Prop("Allow Remote Start") ~= "Yes" then
      Refuse("Start the grill at the grill - remote start is off (Allow Remote Start)")
      return false
    end
    if not Online() then Refuse("The grill is offline - turn it on at the grill"); return false end
  end
  S.expect = { mode = mode, untilT = os.time() + EXPECT_SECONDS }
  if S.mode ~= mode then S.mode = mode; Notify("HVAC_MODE_CHANGED", { MODE = mode }) end
  local sp = Clamp(S.setpoint, mode)
  local changed = sp ~= S.setpoint
  S.setpoint = sp
  C4:PersistSetValue("Setpoint", tostring(sp))
  SendRange()
  SendSetpoint()
  if not cooking or changed or Out(ToF(S.st.set) or 0) ~= Out(sp) then SendTemp() end
  local smokeOn = Eff("smoke") == "1"
  if mode == "Smoke" and not smokeOn then Feature("SMOKE", true)
  elseif mode == "Cook" and smokeOn then Feature("SMOKE", false) end
  return true
end

function Shutdown()
  if S.mode ~= "Off" then
    S.mode = "Off"
    Notify("HVAC_MODE_CHANGED", { MODE = "Off" })
  end
  S.expect = { mode = "Off", untilT = os.time() + EXPECT_SECONDS }
  Send("SHUTDOWN")
end

function SetMode(mode)
  if mode == "Off" then
    if IsCooking() then Shutdown()
    elseif S.mode ~= "Off" then S.mode = "Off"; Notify("HVAC_MODE_CHANGED", { MODE = "Off" }) end
    return
  end
  if mode == "Cook" or mode == "Heat" or mode == "Smoke" then
    if StartCook(mode) then return end
  end
  Notify("HVAC_MODE_CHANGED", { MODE = S.mode })
end

-- setpoint changes: shown at once, sent after the arrows stop (only while cooking)
function SetSetpoint(f)
  f = Clamp(f)
  S.setpoint = f
  C4:PersistSetValue("Setpoint", tostring(f))
  SendSetpoint()
  if S.setpointTimer then S.setpointTimer:Cancel() end
  S.setpointTimer = C4:SetTimer(SETPOINT_DELAY, function()
    S.setpointTimer = nil
    if IsCooking() then
      S.expect = { mode = S.mode, untilT = os.time() + EXPECT_SECONDS }
      SendTemp()
    end
  end)
end

-- meat doneness presets for the probe target (F)
PROBE_PRESETS = {
  { id = "beefRare", name = "Beef/Lamb Rare", f = 125 },
  { id = "beefMedRare", name = "Beef/Lamb Medium Rare", f = 135 },
  { id = "beefMedium", name = "Beef/Lamb Medium", f = 145 },
  { id = "beefMedWell", name = "Beef/Lamb Medium Well", f = 150 },
  { id = "beefWell", name = "Beef/Lamb Well Done", f = 160 },
  { id = "pork", name = "Pork Chops/Loin", f = 145 },
  { id = "poultry", name = "Chicken/Turkey", f = 165 },
  { id = "fish", name = "Fish", f = 145 },
  { id = "ground", name = "Ground Meat", f = 160 },
  { id = "ribs", name = "Ribs", f = 195 },
  { id = "brisket", name = "Brisket", f = 203 },
  { id = "pulledPork", name = "Pulled Pork", f = 205 },
}

function ProbePresetBy(v)
  v = tostring(v or "")
  for _, pr in ipairs(PROBE_PRESETS) do
    if pr.id == v or pr.name:lower() == v:lower() then return pr end
  end
end

-- the preset shown as selected: the one last chosen if the grill still has its temperature
function CurrentProbePreset()
  local set = ToF(S.st.probe_set)
  if not set or set <= 0 then return nil end
  local function near(pr) return math.abs(pr.f - set) <= 1 end
  local last = ProbePresetBy(S.probePreset)
  if last and near(last) then return last end
  for _, pr in ipairs(PROBE_PRESETS) do if near(pr) then return pr end end
end

function SetProbePreset(v)
  local pr = ProbePresetBy(v)
  if not pr then SetError("Unknown probe preset " .. tostring(v)); return end
  S.probePreset = pr.id
  C4:PersistSetValue("ProbePreset", pr.id)
  SetProbeTarget(pr.f)
end

function SetProbeTarget(f)
  f = tonumber(f)
  if not f then return end
  if f < 100 then f = 100 end
  if f > 210 then f = 210 end
  Send("SET_PROBE", FromF(f))
end

function SetTimer(minutes)
  minutes = tonumber(minutes)
  if not minutes or minutes <= 0 then return end
  Send("SET_TIMER", math.floor(minutes * 60))
end

---------------------------------------------------------------------------
-- hold = cook timer on the set temperature
---------------------------------------------------------------------------
-- "Hold Until" end time: the proxy's parameter isn't documented, so accept the
-- common shapes (epoch s/ms, "YYYY-MM-DD HH:MM", "HH:MM") and record what came in
function ParseUntil(t)
  local raw = {}
  for k, v in pairs(t or {}) do raw[#raw + 1] = tostring(k) .. "=" .. tostring(v) end
  table.sort(raw)
  SetProp("Last Hold Params", table.concat(raw, ", "))
  for k, v in pairs(t or {}) do
    if k ~= "MODE" then
      local sv = tostring(v)
      local n = tonumber(sv)
      if n and n > 1e12 then return math.floor(n / 1000) end
      if n and n > 1e9 then return math.floor(n) end
      local Y, M, D, h, mi = sv:match("(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d?):(%d%d)")
      if Y then return os.time({ year = Y, month = M, day = D, hour = h, min = mi, sec = 0 }) end
      local h2, m2, ap = sv:match("^(%d%d?):(%d%d)%s*([AaPp]?)")
      if h2 then
        h2 = tonumber(h2)
        if ap ~= "" then
          ap = ap:upper()
          if ap == "A" and h2 == 12 then h2 = 0 elseif ap == "P" and h2 < 12 then h2 = h2 + 12 end
        end
        local d = os.date("*t")
        local tt = os.time({ year = d.year, month = d.month, day = d.day, hour = h2, min = tonumber(m2), sec = 0 })
        if tt <= os.time() then tt = tt + 86400 end
        return tt
      end
    end
  end
  return nil
end

function SetHold(mode, params)
  mode = tostring(mode or "Off")
  if mode == "Off" then
    S.holdExpect = os.time() + EXPECT_SECONDS
    SetHoldMode("Off")
    if (tonumber(S.st.timer_end) or 0) > os.time() and S.st.timer_done ~= "1" then Send("SET_TIMER", 0) end
    return
  end
  if not IsCooking() then
    Refuse("Start cooking before setting a hold (cook timer)")
    Notify("HOLD_MODE_CHANGED", { MODE = S.holdMode })
    return
  end
  local secs
  for _, h in ipairs(HOLDS) do if h[1] == mode then secs = h[2] end end
  if mode == "Hold Until" then
    local untilT = ParseUntil(params)
    if untilT then secs = untilT - os.time() end
  end
  if not secs or secs < 60 then
    Refuse("Hold time not understood (" .. mode .. ")")
    Notify("HOLD_MODE_CHANGED", { MODE = S.holdMode })
    return
  end
  S.holdExpect = os.time() + EXPECT_SECONDS
  SetHoldMode(mode)
  Send("SET_TIMER", math.floor(secs))
end

-- the grill's timer finished: optional follow-up action
function TimerEnded(cooking)
  local what = Prop("When Timer Ends")
  if not cooking then return end
  if what == "Keep Warm" then Feature("KEEPWARM", true)
  elseif what == "Shut Down" then Shutdown() end
end

-- Super Smoke ("SMOKE") / Keep Warm ("KEEPWARM"); on = nil toggles
function Feature(action, on)
  local key = action == "SMOKE" and "smoke" or "keepwarm"
  if on == nil then on = Eff(key) ~= "1" end
  S.override[key] = { value = on and "1" or "0", untilT = os.time() + EXPECT_SECONDS }
  -- Super Smoke needs 225 F or lower: bring the setpoint down with it
  if action == "SMOKE" and on and IsCooking() and S.setpoint > SMOKE_MAX_F then
    S.setpoint = math.min(SMOKE_MAX_F, S.maxF)
    C4:PersistSetValue("Setpoint", tostring(S.setpoint))
    SendSetpoint()
    SendTemp()
  end
  if IsCooking() then
    local mode = on and action == "SMOKE" and "Smoke" or (action == "SMOKE" and "Cook" or S.mode)
    S.expect = { mode = mode, untilT = os.time() + EXPECT_SECONDS }
    if mode ~= S.mode then S.mode = mode; Notify("HVAC_MODE_CHANGED", { MODE = mode }) end
    if S.rangeFor ~= MaxFor() then SendRange() end
  end
  SetProp(action == "SMOKE" and "Super Smoke" or "Keep Warm", on and "On" or "Off")
  SetVar(action == "SMOKE" and "SUPER_SMOKE" or "KEEP_WARM", on and "1" or "0")
  UpdateLeds()
  Send(action, on and "1" or "0")
end

---------------------------------------------------------------------------
-- keypad / switch buttons
---------------------------------------------------------------------------
local function Hex(v)
  local r, g, b = tostring(v or ""):match("(%d+)%s*,%s*(%d+)%s*,%s*(%d+)")
  if r then return string.format("%02x%02x%02x", tonumber(r), tonumber(g), tonumber(b)) end
  return nil
end

function SendColors(binding)
  local on = Hex(Prop("LED On Color")) or "ff6000"
  local off = Hex(Prop("LED Off Color")) or "000000"
  C4:SendToProxy(binding, "BUTTON_COLORS", { ON_COLOR = { COLOR_STR = on }, OFF_COLOR = { COLOR_STR = off } }, "NOTIFY")
end

local function Led(binding, on) C4:SendToProxy(binding, "MATCH_LED_STATE", { STATE = on and "1" or "0" }) end

function UpdateLeds()
  Led(BTN_SMOKE, Eff("smoke") == "1")
  Led(BTN_WARM, Eff("keepwarm") == "1")
  PushExtras()
end

-- thermostat Extras: Super Smoke and Keep Warm buttons, probe doneness list
local function ExtraButton(id, label, on, command)
  return '<object type="button" id="' .. id .. '" label="' .. label .. ': ' .. (on and "On" or "Off")
    .. '" command="' .. command .. '"><buttontext>' .. (on and "Turn Off" or "Turn On") .. '</buttontext></object>'
end

function ProbeList()
  local cur = CurrentProbePreset()
  local items = {}
  for _, pr in ipairs(PROBE_PRESETS) do
    items[#items + 1] = '<item text="' .. pr.name .. ' (' .. Txt(pr.f) .. ')" value="' .. pr.id .. '"/>'
  end
  local probeSet = ToF(S.st.probe_set)
  local label = "Probe Target" .. ((probeSet and probeSet > 0) and (": " .. Txt(probeSet)) or "")
  return '<object type="list" id="probePreset" label="' .. label .. '" command="TR_EXTRA_PROBE"'
    .. (cur and (' value="' .. cur.id .. '"') or '') .. '><list maxselections="1" minselections="1">'
    .. table.concat(items) .. '</list></object>'
end

function PushExtras()
  local xml = '<extras_setup><extra><section label="Grill">'
    .. ExtraButton("superSmoke", "Super Smoke", Eff("smoke") == "1", "TR_EXTRA_SMOKE")
    .. ExtraButton("keepWarm", "Keep Warm", Eff("keepwarm") == "1", "TR_EXTRA_WARM")
    .. '</section><section label="Probe">'
    .. ProbeList()
    .. '</section></extra></extras_setup>'
  if xml ~= S.lastExtras then
    S.lastExtras = xml
    Notify("EXTRAS_SETUP_CHANGED", { XML = xml })
  end
end

local function IsButton(id) return id == BTN_SMOKE or id == BTN_WARM end

---------------------------------------------------------------------------
-- My Traeger page (second tile, proxy 5002): a full web page in the
-- Navigator. The page sends C4.sendCommand("PANEL", '{"action":..}') and
-- reads its state from the PANEL_STATE variable (and DataToUI).
---------------------------------------------------------------------------
local function JsonStr(s)
  s = tostring(s or "")
  s = s:gsub('[%c"\\]', function(c)
    if c == '"' then return '\\"' elseif c == "\\" then return "\\\\" end
    return string.format("\\u%04x", c:byte())
  end)
  return '"' .. s .. '"'
end
local function JsonNum(n) return n and tostring(math.floor(n + 0.5)) or "null" end
local function JsonBool(b) return b and "true" or "false" end

-- display units -> F
local function InF(v)
  v = tonumber(v)
  if not v then return nil end
  if InC() then return v * 9 / 5 + 32 end
  return v
end

function GrillName()
  local n = Prop("Grill")
  if n == "" or n:sub(1, 1) == "(" then return "Traeger grill" end
  return n
end

-- Preview Background: the page plays its background from the lowest setting to the top
-- temperature. Page only: nothing is sent to the grill.
PREVIEW_SECONDS = 30
function PreviewBackground()
  S.previewAt = os.time()
  pcall(HubReporter.Log, "info", "Background preview started (page only)")
  PublishPage(true)
  C4:SetTimer((PREVIEW_SECONDS + 1) * 1000, function() PublishPage(true) end)
end

function PageJson()
  local st = S.st
  local connected = Online() and true or false
  local cooking = connected and IsCooking()
  local probeOn = connected and st.probe_con == "1"
  local pellet = tonumber(st.pellet)
  local pelletKnown = pellet and (st.pellet_sensor == "1" or pellet > 0)
  local finish = tonumber(st.timer_end) or 0
  local left = (finish > 0 and st.timer_done ~= "1") and math.max(0, finish - os.time()) or 0
  local presets = {}
  for _, pr in ipairs(PROBE_PRESETS) do
    presets[#presets + 1] = '{"id":' .. JsonStr(pr.id) .. ',"name":' .. JsonStr(pr.name) .. ',"t":' .. JsonNum(Out(pr.f)) .. '}'
  end
  local holds = {}
  for _, h in ipairs(HOLDS) do holds[#holds + 1] = JsonStr(h[1]) end
  local cur = CurrentProbePreset()
  local err = S.pageError and (os.time() - S.pageError.at < 60) and S.pageError.text or ""
  local status = Prop("Status")
  local body = table.concat({
    '"tg":1',
    '"name":' .. JsonStr(GrillName()),
    '"chosen":' .. JsonBool(S.grill ~= ""),
    '"agent":' .. JsonBool(S.agent ~= nil),
    '"have":' .. JsonBool(st.have == true),
    '"online":' .. JsonBool(connected),
    '"status":' .. JsonStr(status),
    '"state":' .. JsonStr(S.hvacState),
    '"cooking":' .. JsonBool(cooking),
    '"mode":' .. JsonStr(S.mode),
    '"unit":' .. JsonStr(InC() and "C" or "F"),
    '"temp":' .. ((connected and ToF(st.grill)) and JsonNum(Out(ToF(st.grill))) or "null"),
    '"set":' .. JsonNum(Out(S.setpoint)),
    '"setMin":' .. JsonNum(Out(MIN_F)),
    '"setMaxCook":' .. JsonNum(Out(MaxFor("Cook"))),
    '"setMaxSmoke":' .. JsonNum(Out(MaxFor("Smoke"))),
    '"step":' .. (InC() and "1" or "5"),
    '"smoke":' .. JsonBool(Eff("smoke") == "1"),
    '"warm":' .. JsonBool(Eff("keepwarm") == "1"),
    '"probeOn":' .. JsonBool(probeOn),
    '"probe":' .. ((probeOn and ToF(st.probe)) and JsonNum(Out(ToF(st.probe))) or "null"),
    '"probeTarget":' .. (((ToF(st.probe_set) or 0) > 0) and JsonNum(Out(ToF(st.probe_set))) or "null"),
    '"probeMin":' .. JsonNum(Out(100)), '"probeMax":' .. JsonNum(Out(210)),
    '"presets":[' .. table.concat(presets, ",") .. ']',
    '"preset":' .. JsonStr(cur and cur.id or ""),
    '"timerLeft":' .. left,
    '"timerDone":' .. JsonBool(finish > 0 and (st.timer_done == "1" or left == 0)),
    '"holds":[' .. table.concat(holds, ",") .. ']',
    '"hold":' .. JsonStr(S.holdMode),
    '"pellet":' .. (pelletKnown and tostring(pellet) or "null"),
    '"remoteStart":' .. JsonBool(Prop("Allow Remote Start") == "Yes"),
    '"error":' .. JsonStr(err),
    '"preview":' .. ((S.previewAt and os.time() - S.previewAt < PREVIEW_SECONDS) and S.previewAt or 0),
    '"previewLen":' .. PREVIEW_SECONDS,
  }, ",")
  return body
end

-- tile icon: off, heating, smoking, cooking, keepwarm, cooldown, error, offline
ICON_TEXT = { off = "Off", heating = "Heating", smoking = "Smoking", cooking = "Cooking", keepwarm = "Keep Warm",
  cooldown = "Cooling down", error = "Grill error", offline = "Offline" }
function IconState()
  local st = S.st
  if not st.have or not Online() then return "offline" end
  local err = tonumber(st.errors)
  if err and err > 0 then return "error" end
  local code = st.system_status or ""
  if code == "8" or code == "9" then return "cooldown" end
  if IsCooking() then
    if code == "4" or code == "5" then return "heating" end
    if Eff("keepwarm") == "1" then return "keepwarm" end
    if Eff("smoke") == "1" then return "smoking" end
    return "cooking"
  end
  return "off"
end

function UpdateIcon(force)
  local icon = IconState()
  if icon == S.icon and not force then return end
  S.icon = icon
  C4:SendToProxy(PAGE_PROXY, "ICON_CHANGED", { icon = icon, icon_description = ICON_TEXT[icon] or icon })
end

-- send the state to the page; unchanged state is not sent again (unless forced)
function PublishPage(force)
  if S.pageTimer then S.pageTimer:Cancel(); S.pageTimer = nil end
  UpdateIcon(force)
  local body = PageJson()
  if body == S.pageBody and not force then return end
  S.pageBody = body
  S.pageSeq = (S.pageSeq or 0) + 1
  local json = "{" .. body .. ',"seq":' .. S.pageSeq .. ',"time":' .. os.time() .. "}"
  S.pageJson = json
  pcall(C4.SetVariable, C4, "PANEL_STATE", json)
  pcall(C4.SendDataToUI, C4, "PANEL_STATE", { json = json })
  local x = json:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;")
  pcall(C4.SendDataToUI, C4, "<panel_state>" .. x .. "</panel_state>")
end

-- gather a burst of changes into one page update
function PublishSoon()
  if S.pageTimer or not S.pageReady then return end
  S.pageTimer = C4:SetTimer(300, function() S.pageTimer = nil; PublishPage() end)
end

local function PGet(t, k) return t[k] or t[k:lower()] or t[k:upper()] end

function PageCommand(tParams)
  local action = PGet(tParams, "ACTION")
  if not action then
    for _, v in pairs(tParams) do
      if type(v) == "string" and v:find('"action"') then
        local ok, t = pcall(C4.JsonDecode, C4, v)
        if ok and type(t) == "table" then tParams = t; action = PGet(t, "ACTION") end
      end
    end
  end
  action = tostring(action or ""):upper()
  local value = PGet(tParams, "VALUE")
  S.pageSeen = os.date("%Y-%m-%d %H:%M:%S") .. " " .. action
  if action == "LOG" then
    local text = tostring(PGet(tParams, "TEXT") or "")
    S.pageLog = S.pageLog or {}
    table.insert(S.pageLog, os.date("%H:%M:%S") .. " " .. text)
    while #S.pageLog > 20 do table.remove(S.pageLog, 1) end
    pcall(HubReporter.Log, "info", "Page: " .. text)
    Dbg("Page:", text)
    return
  end
  if action == "GET_STATE" or action == "" then PublishPage(true); return end
  LogCommand("Page " .. action .. (value ~= nil and (" " .. tostring(value)) or ""), {})
  pcall(HubReporter.Log, "info", "Page command " .. action)
  if action == "SET_TEMP" then
    local f = InF(value)
    if not f then return end
    if IsCooking() then SetSetpoint(f)
    else
      -- not cooking: remembered for the next start
      S.setpoint = Clamp(f, S.mode ~= "Off" and S.mode or "Cook")
      C4:PersistSetValue("Setpoint", tostring(S.setpoint))
      SendSetpoint()
    end
  elseif action == "MODE" then
    local m = tostring(value or "")
    if m == "Cook" or m == "Smoke" then SetMode(m)
    elseif m == "Off" then Shutdown() end
  elseif action == "KEEP_WARM" then
    Feature("KEEPWARM", tostring(value) == "1")
  elseif action == "PROBE_PRESET" then
    SetProbePreset(value)
  elseif action == "PROBE_TARGET" then
    local f = InF(value)
    if f then S.probePreset = nil; SetProbeTarget(f) end
  elseif action == "TIMER" then
    SetHold(tostring(value or "Off"), {})
  elseif action == "REFRESH" then
    Send("REFRESH")
  else
    SetError("Unknown page command " .. action)
  end
  PublishPage()
end

-- show the My Traeger tile under Comfort in the driver's room, once per
-- device. A later choice in Composer (for example hiding it) is left alone.
ShowPage = { status = "Not run" }

function ShowPage.proxyId()
  local id
  pcall(function()
    local t = C4:GetBoundConsumerDevices(0, PAGE_PROXY)
    if type(t) == "table" then for k in pairs(t) do id = tonumber(k) break end end
  end)
  return id
end

function ShowPage.run()
  local tile = ShowPage.proxyId()
  local room
  pcall(function() room = tonumber(C4:RoomGetId()) end)
  if not tile then ShowPage.status = "Page tile not found"; return false end
  if not room or room == 0 then ShowPage.status = "Room not found"; return false end
  pcall(function()
    C4:SendToDevice(room, "SET_DEVICE_HIDDEN_STATE", { PROXY_GROUP = "OrderedComfortList", DEVICE_ID = tile, IS_HIDDEN = false })
  end)
  ShowPage.status = "Sent to room " .. room .. " for tile " .. tile
  C4:SetTimer(2000, function()
    local listed
    pcall(function() listed = tostring(C4:SendUIRequest(room, "GET_COMFORT_DEVICES", {})) end)
    if listed and listed ~= "" and listed ~= "nil" then
      local found = listed:find("<id>" .. tile .. "</id>", 1, true) ~= nil
      ShowPage.status = ShowPage.status .. (found and ", listed under Comfort" or ", not listed under Comfort")
    else
      ShowPage.status = ShowPage.status .. ", Comfort list not readable"
    end
    pcall(HubReporter.Log, "info", "My Traeger tile: " .. ShowPage.status)
  end)
  return true
end

function ShowPage.firstInit()
  if (C4:PersistGetValue("ComfortShown")) == "1" then
    ShowPage.status = "Shown once already (left as set in Composer)"
    return
  end
  if ShowPage.run() then C4:PersistSetValue("ComfortShown", "1") end
end

---------------------------------------------------------------------------
-- agent link
---------------------------------------------------------------------------
function FindAgent()
  local ok, devs = pcall(C4.GetDevicesByC4iName, C4, AGENT_C4Z)
  if ok and type(devs) == "table" then
    for k in pairs(devs) do
      local id = tonumber(k)
      if id then return id end
    end
  end
end

function Hello()
  S.agent = S.agent or FindAgent()
  if not S.agent then
    SetProp("Bridge", "Not found - add the Traeger Cloud Agent")
    SetProp("Status", "Traeger Cloud Agent not found")
    return
  end
  SetProp("Bridge", "Traeger Cloud Agent (device " .. S.agent .. ")")
  C4:SendToDevice(S.agent, "TR_HELLO", { DEVICE = tostring(C4:GetDeviceID()), GRILL = S.grill }, true)
end

function ReceiveList(p)
  if tonumber(p.BRIDGE) then S.agent = tonumber(p.BRIDGE) end
  S.signedIn = p.SIGNED_IN == "1"
  local items, current = {}, nil
  S.items = {}
  for line in tostring(p.ITEMS or ""):gmatch("[^|]+") do
    local key = line:match("%[([^%]]+)%]$")
    local name = line:gsub("%s*%[[^%]]+%]$", "")
    if key then
      if S.items[name] then name = name .. " (" .. key .. ")" end
      items[#items + 1] = name
      S.items[name] = key
      if key == S.grill then current = name end
    end
  end
  if #items == 0 then
    C4:UpdatePropertyList("Grill", "(none found)", "(none found)")
    SetProp("Status", S.signedIn and "No grills on the account" or "Sign in on the Traeger Cloud Agent")
    return
  end
  -- one grill and nothing chosen yet: pick it
  if not current and S.grill == "" and #items == 1 then
    current = items[1]
    S.grill = S.items[current]
    C4:PersistSetValue("Grill", S.grill)
    Hello()
  end
  if not current then items[#items + 1] = "(choose a grill)"; current = "(choose a grill)" end
  C4:UpdatePropertyList("Grill", table.concat(items, ","), current)
  if S.grill == "" then SetProp("Status", "Choose a grill in the Grill property") end
end

---------------------------------------------------------------------------
-- Control4 entry points
---------------------------------------------------------------------------
local PROXY_CMDS = {
  SET_MODE_HVAC = function(p) SetMode(p.MODE) end,
  SET_SETPOINT_SINGLE = function(p)
    local c = tonumber(p.CELSIUS)
    local f = tonumber(p.FAHRENHEIT)
    if InC() and c then f = c * 9 / 5 + 32
    elseif not f and c then f = c * 9 / 5 + 32
    elseif not f and tonumber(p.SETPOINT) then
      f = tonumber(p.SETPOINT)
      if InC() then f = f * 9 / 5 + 32 end
    end
    if f then SetSetpoint(f) end
  end,
  SET_SCALE = function(p)
    if p.SCALE == "CELSIUS" or p.SCALE == "FAHRENHEIT" then
      local v = p.SCALE == "CELSIUS" and "Celsius" or "Fahrenheit"
      if Properties then Properties["Temperature Scale"] = v end
      C4:UpdateProperty("Temperature Scale", v)
    end
    RefreshScale()
  end,
  GET_STATE = function() SendAll(); Send("REFRESH") end,
  INC_SETPOINT_HEAT = function() SetSetpoint(S.setpoint + (InC() and 1.8 or 5)) end,
  DEC_SETPOINT_HEAT = function() SetSetpoint(S.setpoint - (InC() and 1.8 or 5)) end,
}
PROXY_CMDS.SET_SETPOINT_HEAT = PROXY_CMDS.SET_SETPOINT_SINGLE
PROXY_CMDS.INC_SETPOINT_SINGLE = PROXY_CMDS.INC_SETPOINT_HEAT
PROXY_CMDS.DEC_SETPOINT_SINGLE = PROXY_CMDS.DEC_SETPOINT_HEAT
PROXY_CMDS.SET_SETPOINT_COOL = function() SendSetpoint() end
PROXY_CMDS.SET_MODE_FAN = function() end
PROXY_CMDS.SET_MODE_HOLD = function(p) SetHold(p.MODE, p) end
PROXY_CMDS.TR_EXTRA_SMOKE = function() Feature("SMOKE", nil) end
PROXY_CMDS.TR_EXTRA_WARM = function() Feature("KEEPWARM", nil) end
-- the list's parameter name isn't documented: take any parameter that names a preset
PROXY_CMDS.TR_EXTRA_PROBE = function(p)
  for _, k in ipairs({ "VALUE", "value", "SELECTION", "ITEM", "ID" }) do
    if ProbePresetBy(p[k]) then SetProbePreset(p[k]); return end
  end
  for _, v in pairs(p) do
    if ProbePresetBy(v) then SetProbePreset(v); return end
  end
  SetError("Probe preset not understood - see Last Commands Received")
end

-- re-send everything in the (new) display scale
function RefreshScale()
  S.setpoint = Clamp(S.setpoint)
  SendAll()
  if S.lastP then ApplyStatus(S.lastP) end
end

local lastPress = {}
function ReceivedFromProxy(idBinding, strCommand, tParams)
  tParams = tParams or {}
  if idBinding == PAGE_PROXY then Dbg("Page tile", strCommand); return end
  LogCommand(idBinding .. ":" .. strCommand, tParams)
  if idBinding == PROXY then
    local fn = PROXY_CMDS[strCommand]
    if fn then
      local ok, err = pcall(fn, tParams)
      if not ok then SetError(strCommand .. ": " .. tostring(err)) end
    end
    return
  end
  if IsButton(idBinding) then
    if strCommand == "DO_PUSH" then
      local now = C4.GetTime and C4:GetTime() or os.time() * 1000   -- ms, so the 1 s window doesn't depend on second boundaries
      if lastPress[idBinding] and now - lastPress[idBinding] < 1000 then return end
      lastPress[idBinding] = now
      Feature(idBinding == BTN_SMOKE and "SMOKE" or "KEEPWARM", nil)
    elseif strCommand == "REQUEST_BUTTON_COLORS" then
      SendColors(idBinding); UpdateLeds()
    end
  end
end

function OnBindingChanged(idBinding, strClass, bIsBound)
  if bIsBound and IsButton(idBinding) then
    C4:SetTimer(500, function() SendColors(idBinding); UpdateLeds() end)
  elseif idBinding == PROXY and bIsBound then
    SendAll()
  end
end

local function OnOff(v)
  if v == "On" then return true elseif v == "Off" then return false end
  return nil
end

local USER_CMDS = {
  ["Set Grill Temperature"] = function(p)
    local f = tonumber(p["Temperature F"])
    if not f then return end
    if IsCooking() then SetSetpoint(f) else S.setpoint = Clamp(f, "Cook"); SendSetpoint(); StartCook("Cook") end
  end,
  ["Set Mode"] = function(p) SetMode(p["Mode"]) end,
  ["Set Hold"] = function(p) SetHold(p["Hold"], {}) end,
  ["Set Probe Target"] = function(p) SetProbeTarget(p["Temperature F"]) end,
  ["Set Probe Preset"] = function(p) SetProbePreset(p["Doneness"]) end,
  ["Set Timer"] = function(p) SetTimer(p["Minutes"]) end,
  ["Super Smoke"] = function(p) Feature("SMOKE", OnOff(p["State"])) end,
  ["Keep Warm"] = function(p) Feature("KEEPWARM", OnOff(p["State"])) end,
  ["Shut Down"] = function() Shutdown() end,
  ["Refresh Status"] = function() Send("REFRESH") end,
}

function ExecuteCommand(strCommand, tParams)
  tParams = tParams or {}
  if strCommand == "TR_STATUS" then
    if tParams.THING == S.grill then ApplyStatus(tParams) end
    return
  elseif strCommand == "TR_GRILL_LIST" then
    ReceiveList(tParams); return
  elseif strCommand == "TR_ERROR" then
    SetError(tParams.MESSAGE); Fire("Command Failed")
    -- the grill did not take it: show what the grill really reports again
    S.override, S.expect, S.holdExpect = {}, nil, nil
    if S.lastP then ApplyStatus(S.lastP) end
    return
  elseif strCommand == "PANEL" or strCommand == "GET_STATE" then
    if strCommand == "GET_STATE" then tParams.ACTION = "GET_STATE" end
    PageCommand(tParams)
    return
  end
  LogCommand(strCommand, tParams)
  if strCommand == "LUA_ACTION" then
    local a = tParams.ACTION
    if a == "Refresh" then S.agent = nil; Hello(); Send("REFRESH")
    elseif a == "PreviewBackground" then PreviewBackground()
    elseif a == "SmokeToggle" then Feature("SMOKE", nil)
    elseif a == "KeepWarmToggle" then Feature("KEEPWARM", nil)
    elseif a == "Shutdown" then Shutdown() end
    return
  end
  local fn = USER_CMDS[strCommand]
  if fn then fn(tParams) end
end

function UIRequest(strCommand, tParams)
  ExecuteCommand(strCommand, tParams or {})
  return ""
end

function OnPropertyChanged(strProperty)
  local v = Prop(strProperty)
  if strProperty == "Grill" then
    local key = S.items[v]
    if key and key ~= S.grill then
      S.grill = key
      C4:PersistSetValue("Grill", key)
      S.st, S.connected = {}, nil
      Hello()
    end
  elseif strProperty == "LED On Color" or strProperty == "LED Off Color" then
    for _, b in ipairs(BUTTONS) do SendColors(b) end
    UpdateLeds()
  elseif strProperty == "Temperature Scale" then
    RefreshScale()
  elseif strProperty == "Debug Mode" then
    SetDebug(v == "On")
  end
  PublishSoon()   -- e.g. Allow Remote Start changes what the page offers
end

function OnDriverInit()
  local vlist = {
    { "GRILL_STATE", "Offline", "STRING" }, { "IS_COOKING", "0", "BOOL" }, { "IS_ONLINE", "0", "BOOL" },
    { "GRILL_TEMP_F", "0", "NUMBER" }, { "TARGET_TEMP_F", "0", "NUMBER" },
    { "PROBE_CONNECTED", "0", "BOOL" }, { "PROBE_TEMP_F", "0", "NUMBER" }, { "PROBE_TARGET_F", "0", "NUMBER" },
    { "AMBIENT_TEMP_F", "0", "NUMBER" }, { "PELLET_LEVEL", "0", "NUMBER" },
    { "GRILL_MODE", "Off", "STRING" }, { "SUPER_SMOKE", "0", "BOOL" }, { "KEEP_WARM", "0", "BOOL" }, { "TIMER_REMAINING_MIN", "0", "NUMBER" },
    { "PANEL_STATE", "{}", "STRING" },
  }
  for _, v in ipairs(vlist) do C4:AddVariable(v[1], v[2], v[3], true, false) end
end

function OnDriverLateInit()
  SetDebug(Prop("Debug Mode") == "On")
  shown["Debug Mode"] = nil
  HubSetup()
  local g = C4:PersistGetValue("Grill")
  if type(g) == "string" then S.grill = g end
  S.probePreset = C4:PersistGetValue("ProbePreset")
  local sp = tonumber(C4:PersistGetValue("Setpoint") or "")
  if sp then S.setpoint = sp end
  S.connected = false
  SetProp("Status", "Looking for the Traeger Cloud Agent...")
  SetProp("Last Commands Received", "")
  SendAll()
  C4:SetTimer(3000, function() Hello() end)
  C4:SetTimer(10000, function() SendAll() end)
  S.pageReady = true
  C4:SetTimer(3500, function() C4:SendToProxy(PAGE_PROXY, "URL_CHANGED", { url = PAGE_URL }); PublishPage(true) end)
  C4:SetTimer(5000, function() ShowPage.firstInit() end)
  -- re-announce every 5 minutes (covers agent restarts)
  C4:SetTimer(300000, function() Hello() end, true)
end

---------------------------------------------------------------------------
-- Driver Hub reports and GitHub updates
---------------------------------------------------------------------------
function GrillReport()
  local p = S.lastP or {}
  local keys = {}
  for k in pairs(p) do if k ~= "THING" then keys[#keys + 1] = k end end
  table.sort(keys)
  local raw = {}
  for _, k in ipairs(keys) do raw[#raw + 1] = k .. "=" .. tostring(p[k]) end
  local lines = {
    "My Traeger " .. DRIVER_VERSION,
    "Status: " .. Prop("Status") .. "   Bridge: " .. Prop("Bridge"),
    "Mode: " .. tostring(S.mode) .. "   State: " .. tostring(S.hvacState) .. "   Scale: " .. Scale(),
    "Set Temperature: " .. Prop("Set Temperature") .. "   Grill Temperature: " .. Prop("Grill Temperature"),
    "Probe: " .. Prop("Probe") .. "   Timer: " .. Prop("Timer") .. "   Hold: " .. tostring(S.holdMode),
    "Super Smoke: " .. Prop("Super Smoke") .. "   Keep Warm: " .. Prop("Keep Warm"),
    "Pellet Level: " .. Prop("Pellet Level") .. "   Ambient: " .. Prop("Ambient Temperature"),
    "Allow Remote Start: " .. Prop("Allow Remote Start") .. "   When Timer Ends: " .. Prop("When Timer Ends"),
    "Live Updates: " .. Prop("Live Updates"),
    "Last Error: " .. Prop("Last Error"),
    "Last Commands Received: " .. Prop("Last Commands Received"),
    "My Traeger tile: " .. ShowPage.status .. "   Last page command: " .. tostring(S.pageSeen or "none"),
    "Page log: " .. ((S.pageLog and #S.pageLog > 0) and table.concat(S.pageLog, " | ") or "none"),
    "Raw status from agent: " .. (#raw > 0 and table.concat(raw, ", ") or "none yet"),
  }
  return table.concat(lines, "\n")
end

function HubSetup()
  HubReporter.Setup({
    name = "My Traeger",
    version = DRIVER_VERSION,
    actions = {
      { id = "grill_report", label = "Grill Report", readonly = true,
        description = "Mode, temperatures, probe, timer and hold, Super Smoke, Keep Warm, pellets, recent proxy commands and the raw status",
        run = function() return GrillReport() end },
      { id = "page_state", label = "My Traeger Page State", readonly = true,
        description = "The state the My Traeger page is showing (JSON) and its recent log",
        run = function() return "State: " .. tostring(S.pageJson or "not sent yet") .. "\nPage log: " .. ((S.pageLog and #S.pageLog > 0) and table.concat(S.pageLog, " | ") or "none") end },
    },
    state = function()
      return { mode = S.mode, state = S.hvacState, setpoint_f = S.setpoint, temperature_f = S.tempF,
        connected = S.connected == true, super_smoke = Prop("Super Smoke"), keep_warm = Prop("Keep Warm"),
        probe = Prop("Probe"), timer = Prop("Timer"), pellets = Prop("Pellet Level") }
    end,
  })
  TheoryUpdater.Setup({ repo = UPDATE_REPO, version = DRIVER_VERSION, log = function(m) Dbg("Updater:", m) end })
end

function OnDriverDestroyed()
  if S.agent then
    C4:SendToDevice(S.agent, "TR_BYE", { DEVICE = tostring(C4:GetDeviceID()) }, true)
  end
end
