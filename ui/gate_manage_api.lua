---@diagnostic disable-next-line: unresolved-require
local ffi = require("ffi")
local C = ffi.C

ffi.cdef [[
  typedef uint64_t UniverseID;

  typedef struct {
    float x;
    float y;
    float z;
    float yaw;
    float pitch;
    float roll;
  } UIPosRot;

  UniverseID  GetPlayerID(void);
	UIPosRot    GetPositionalOffset(UniverseID positionalid, UniverseID spaceid);
  void        SpawnObjectAtPos(const char* macroname, UniverseID sectorid, UIPosRot offset);
	UniverseID  SpawnObjectAtPos2(const char* macroname, UniverseID sectorid, UIPosRot offset, const char* ownerid);
	void        SetObjectSectorPos(UniverseID objectid, UniverseID sectorid, UIPosRot offset);
  void        SetObjectForcedRadarVisible(UniverseID objectid, bool value);
  void        SetKnownTo(UniverseID componentid, const char* factionid);
  bool        IsComponentClass(UniverseID componentid, const char* classname);
  void        AddGateConnection(UniverseID gateid, UniverseID othergateid);
  void        RemoveGateConnection(UniverseID gateid, UniverseID othergateid);
	void        SetFocusMapComponent(UniverseID holomapid, UniverseID componentid, bool resetplayerpan);
	void        SetSelectedMapComponent(UniverseID holomapid, UniverseID componentid);
	void        SetSelectedMapComponents(UniverseID holomapid, UniverseID* componentids, uint32_t numcomponentids);
	bool        SetSofttarget(UniverseID componentid, const char*const connectionname);
	bool        FindMacro(const char* macroname);
	uint32_t    GetNumMacrosStartingWith(const char* partialmacroname);
	uint32_t    GetMacrosStartingWith(const char** result, uint32_t resultlen, const char* partialmacroname);
]]

local GateManageAPI = {
  ---@type any
  playerId = 0,
  gatesTable = {},
  acceleratorsTable = {},
  configBlackboard = "$GateManageAPIConfig",
  debugLevel = "none",
}

local function logText(message)
  return "Gate Manage API: " .. message
end

local function Error(message) UIError(logText(message)) end
local function Debug(message) if GateManageAPI.debugLevel ~= "none" then UIDebug(logText(message)) end end
local function Trace(message) if GateManageAPI.debugLevel == "trace" then UITrace(logText(message)) end end

local function getPlayerId()
  local current = C.GetPlayerID()
  if current == nil or current == 0 then
    return
  end

  local converted = ConvertStringTo64Bit(tostring(current))
  if converted ~= 0 and converted ~= GateManageAPI.playerId then
    Trace("updating player_id to " .. tostring(converted))
    GateManageAPI.playerId = converted
  end
end

function GateManageAPI.ReadConfig()
  getPlayerId()
  if GateManageAPI.playerId == 0 then
    return
  end
  local cfg = GetNPCBlackboard(GateManageAPI.playerId, GateManageAPI.configBlackboard)
  GateManageAPI.debugLevel = tostring(type(cfg) == "table" and cfg.debugLevel or "none")
end

local function toUniverseId(value)
  if value == nil then
    return 0
  end

  if type(value) == "number" then
    return value
  end

  local idStr = tostring(value)
  if idStr == "" or idStr == "0" then
    return 0
  end

  return ConvertStringTo64Bit(idStr)
end

-- MD sends booleans across the blackboard as 0/1, and 0 is truthy in Lua.
local function toBool(value)
  return value == true or value == 1
end

local function RevertAndApplyMapRotation()
  local pi = math.pi
  local twoPi = 2 * pi
  local menu = Helper.getMenu("MapMenu")
  Trace("MapMenu is " .. tostring(menu))
  if menu and menu.holomap and (menu.holomap ~= 0) then
    local mapstate = ffi.new("HoloMapState")
    C.GetMapState(menu.holomap, mapstate)
    Trace(string.format("MapState: pitch %f, yaw %f, roll %f", mapstate.offset.pitch, mapstate.offset.yaw,
      mapstate.offset.roll))
    -- modulo in Lua can be tricky with negatives, so use this pattern
    local angle = (mapstate.offset.yaw + pi) % twoPi
    if angle > pi then
      angle = angle - twoPi
    end
    return angle
  else
    Trace("No MapMenu or holomap, returning pi" .. tostring(pi))
    return pi
  end
end

local function toPosRot(offset, rotation)
  local posRot = ffi.new("UIPosRot")
  if type(offset) == "table" then
    posRot.x = offset.x or 0.0
    posRot.y = offset.y or 0.0
    posRot.z = offset.z or 0.0
  end
  if type(rotation) == "table" then
    posRot.yaw = rotation.yaw or 0.0
    posRot.pitch = rotation.pitch or 0.0
    posRot.roll = rotation.roll or 0.0
  else
    posRot.yaw = RevertAndApplyMapRotation() * 180.0 / math.pi
    posRot.pitch = 0.0
    posRot.roll = 0.0
  end
  return posRot
end

-- Answers queue up until MD takes them, so several answers in one frame all arrive.
local function recordResult(data)
  Trace("recordResult called for command " .. tostring(data and data.command) .. " with result " .. tostring(data and data.result))
  if GateManageAPI.playerId ~= 0 then
    local list = GetNPCBlackboard(GateManageAPI.playerId, "$GateManageAPIResponses")
    if type(list) ~= "table" then
      list = {}
    end
    list[#list + 1] = data or {}
    SetNPCBlackboard(GateManageAPI.playerId, "$GateManageAPIResponses", list)
    AddUITriggeredEvent("Gate_Manage_API", "Response")
  end
end

local function reportError(data)
  data = data or {}
  data.result = "error"
  recordResult(data)

  local message = "request " .. tostring(data.command) .. " refused"
  if data.info then
    message = message .. ": " .. tostring(data.info)
  end
  if data.detail then
    message = message .. " (" .. tostring(data.detail) .. ")"
  end

  Debug(message)
end

local function reportSuccess(data)
  data = data or {}
  data.result = "success"
  recordResult(data)
end


-- Every request queued since the last call; one event per request, so later events of a frame find none.
local function getArgs()
  if GateManageAPI.playerId == 0 then
    Error("getArgs unable to resolve player id")
  else
    local list = GetNPCBlackboard(GateManageAPI.playerId, "$GateManageAPIRequest")
    if type(list) == "table" then
      Trace("getArgs retrieved " .. tostring(#list) .. " entries from blackboard")
      SetNPCBlackboard(GateManageAPI.playerId, "$GateManageAPIRequest", nil)
      return list
    elseif list ~= nil then
      Error("getArgs received non-table payload of type " .. type(list))
      SetNPCBlackboard(GateManageAPI.playerId, "$GateManageAPIRequest", nil)
    else
      Trace("getArgs found no queued requests")
    end
  end
  return {}
end

local function gate_destination_id(id)
  local destination = GetComponentData(id, "destination")
  if destination == nil then
    return 0
  end
  local destinationId = toUniverseId(destination)
  if destinationId == nil then
    return 0
  end
  return destinationId
end

local function gate_has_connection(id)
  return gate_destination_id(id) ~= 0
end

function GateManageAPI.CollectGateMacros()
  GateManageAPI.gatesTable = {}
  GateManageAPI.acceleratorsTable = {}
  local n = C.GetNumMacrosStartingWith("props_")
  if n > 0 then
    local buf = ffi.new("const char*[?]", n)
    n = C.GetMacrosStartingWith(buf, n, "props_")
    for i = 0, n - 1 do
      local macro = ffi.string(buf[i])
      if IsMacroClass(macro, "gate") then
        local name = GetMacroData(macro, "name")
        local icon = GetMacroData(macro, "icon")
        if (icon == "mapob_jumpgate" or icon == "mapob_transorbital_accelerator") then
          local macroEntry = { name = name, macroId = macro, icon = icon }
          if icon == "mapob_transorbital_accelerator" then
            macroEntry.isAccelerator = true
            table.insert(GateManageAPI.acceleratorsTable, macroEntry)
          else
            macroEntry.isAccelerator = false
            table.insert(GateManageAPI.gatesTable, macroEntry)
          end
          Trace("Found gate macro: " .. macro .. " (" .. name .. "), isAccelerator=" .. tostring(macroEntry.isAccelerator))
        end
      end
    end
  end
  Debug("Collected " .. tostring(#GateManageAPI.gatesTable) .. " gate macros and " .. tostring(#GateManageAPI.acceleratorsTable) .. " accelerator macros")
end

function GateManageAPI.CreateGate(args)
  local sector = toUniverseId(args.sector)
  local macroId = args.macroId
  if sector == 0 then
    args.info = "MissingSector"
    reportError(args)
    return
  end
  Trace("CreateGate called in sector " .. tostring(GetComponentData(sector, "macro")))
  if not macroId or macroId == "" then
    args.info = "MissingMacro"
    reportError(args)
    return
  end

  if not C.FindMacro(macroId) then
    args.info = "InvalidMacro"
    args.detail = string.format("Macro not found: %s", macroId)
    reportError(args)
    return
  end

  if not IsMacroClass(macroId, "gate") then
    args.info = "InvalidMacroClass"
    args.detail = string.format("Macro is not a gate: %s", macroId)
    reportError(args)
    return
  end

  local menu = Helper.getMenu("MapMenu")
  Trace("MapMenu is " .. tostring(menu))
  if menu and menu.holomap and (menu.holomap ~= 0) then
    local mapstate = ffi.new("HoloMapState")
    C.GetMapState(menu.holomap, mapstate)
    Trace(string.format("MapState: pitch %f, yaw %f, roll %f", mapstate.offset.pitch, mapstate.offset.yaw,
      mapstate.offset.roll))
  end

  local posRot = nil
  if toBool(args.getRotationFromMap) then
    posRot = toPosRot(args.offset, nil)
  else
    posRot = toPosRot(args.offset, args.rotation)
  end
  Trace(string.format("Spawning gate with macro %s at x=%f, y=%f, z=%f, yaw=%f, pitch=%f, roll=%f", macroId, posRot.x, posRot.y,
    posRot.z, posRot.yaw, posRot.pitch, posRot.roll))

  local ownerId = args.ownerId
  if not ownerId or ownerId == "" or ownerId == "null" then
    ownerId = "ownerless"
  end
  Trace("Using owner ID: " .. tostring(ownerId))

  local object = C.SpawnObjectAtPos2(macroId, sector, posRot, ownerId)

  if object == nil or object == 0 then
    Error("spawning " .. tostring(macroId) .. " failed")
    args.info = "SpawnFailed"
    reportError(args)
    return
  end
  C.SetKnownTo(object, "player")
  Debug("SpawnObjectAtPos returned object " .. GetComponentData(ConvertStringToLuaID(tostring(object)), "name"))

  args.info = "GateCreated"
  args.gate = ConvertStringToLuaID(tostring(object))
  reportSuccess(args)
end

function GateManageAPI.ConnectGates(args)
  local gateSource = toUniverseId(args.gateSource)
  local gateTarget = toUniverseId(args.gateTarget)

  if gateSource == 0 or gateTarget == 0 or gateSource == gateTarget then
    args.info = "InvalidGateIDs"
    reportError(args)
    return
  end

  if not C.IsComponentClass(gateSource, "gate") or not C.IsComponentClass(gateTarget, "gate") then
    args.info = "NotGate"
    reportError(args)
    return
  end

  if gate_has_connection(gateSource) or gate_has_connection(gateTarget) then
    args.info = "GateAlreadyConnected"
    reportError(args)
    return
  end

  local sectorSource = GetComponentData(gateSource, "sector")
  local sectorTarget = GetComponentData(gateTarget, "sector")

  C.AddGateConnection(gateSource, gateTarget)
  local menu = Helper.getMenu("MapMenu")
  Trace("MapMenu is " .. tostring(menu))
  if menu and menu.holomap and (menu.holomap ~= 0) then
    menu.selectedcomponents = {}
  end
  Debug(string.format("Connected gates %s (%s) <-> %s (%s)", tostring(gateSource), sectorSource,
    tostring(gateTarget),
    sectorTarget))
  args.info = "GatesConnected"
  reportSuccess(args)
end

function GateManageAPI.DisconnectGate(args)
  local gateSource = toUniverseId(args.gateSource)
  local gateTarget = toUniverseId(args.gateTarget)

  if gateSource == 0 then
    args.info = "InvalidGateID"
    reportError(args)
    return
  end

  if not C.IsComponentClass(gateSource, "gate") then
    args.info = "NotGate"
    reportError(args)
    return
  end

  if gateTarget == 0 then
    args.info = "NotConnected"
    reportError(args)
    return
  end

  local sectorSource = GetComponentData(gateSource, "sector")
  local sectorTarget = GetComponentData(gateTarget, "sector")

  C.RemoveGateConnection(gateSource, gateTarget)

  Debug(string.format("Disconnected gate %s (%s) from %s (%s)", tostring(gateSource), sectorSource,
    tostring(gateTarget), sectorTarget))

  args.info = "GateDisconnected"
  reportSuccess(args)
end

function GateManageAPI.MarkGateOnMap(args)
  if not args.gate then
    args.info = "InvalidGateID"
    reportError(args)
    return
  end
  local gate = tostring(args.gate)

  local menu = Helper.getMenu("MapMenu")
  Trace("MapMenu is " .. tostring(menu) .. " for gate " .. gate)
  if menu and menu.holomap and (menu.holomap ~= 0) then
    menu.selectedcomponents = {}
    if (args.command == "unmark_gate") then
      args.info = "GateUnmarked"
    else
      args.info = "GateMarked"
      menu.selectedcomponents[gate] = true
    end
    menu.refreshInfoFrame()
  else
    args.info = "NoMap"
    reportError(args)
    return
  end

  reportSuccess(args)
end

local function processOne(args)
  Trace("ProcessRequest received command: " .. tostring(args.command))
  if args.command == "build_gate" then
    GateManageAPI.CreateGate(args)
  elseif args.command == "connect_gates" then
    GateManageAPI.ConnectGates(args)
  elseif args.command == "disconnect_gates" then
    GateManageAPI.DisconnectGate(args)
  elseif args.command == "mark_gate" or args.command == "unmark_gate" then
    GateManageAPI.MarkGateOnMap(args)
  elseif args.command == "get_macro_tables" then
    args.gates = GateManageAPI.gatesTable
    args.accelerators = GateManageAPI.acceleratorsTable
    reportSuccess(args)
  else
    Debug("ProcessRequest received unknown command: " .. tostring(args.command))
    args.info = "UnknownCommand"
    reportError(args)
  end
end

function GateManageAPI.ProcessRequest(_, _)
  for _, args in ipairs(getArgs()) do
    if type(args) ~= "table" then
      Error("ProcessRequest skipped an entry of type " .. type(args))
    else
      local ok, err = pcall(processOne, args)
      if not ok then
        Error("request " .. tostring(args.command) .. " failed: " .. tostring(err))
        args.info = "LuaError"
        args.detail = tostring(err)
        reportError(args)
      end
    end
  end
end

function GateManageAPI.Init()
  GateManageAPI.ReadConfig()
  ---@diagnostic disable-next-line: undefined-global
  RegisterEvent("GateManageAPI.ConfigChanged", GateManageAPI.ReadConfig)
  ---@diagnostic disable-next-line: undefined-global
  RegisterEvent("GateManageAPI.Request", GateManageAPI.ProcessRequest)
  AddUITriggeredEvent("Gate_Manage_API", "Reloaded")
  GateManageAPI.CollectGateMacros()
  -- What a save or a UI reload left waiting: answers go out again, requests run now.
  if GateManageAPI.playerId ~= 0 then
    if type(GetNPCBlackboard(GateManageAPI.playerId, "$GateManageAPIResponses")) == "table" then
      AddUITriggeredEvent("Gate_Manage_API", "Response")
    end
    GateManageAPI.ProcessRequest()
  end
end

Register_Require_With_Init("extensions.gate_manage_api.ui.gate_manage_api", GateManageAPI, GateManageAPI.Init)

return GateManageAPI
