-- Driver Edge SmartThings pour la vanne thermostatique SONOFF TRVZB
-- Auteur : Luis Baker (2026) - github.com/luisbaker/EdgeLinkyTIC
-- Base sur le driver officiel SmartThingsCommunity/SmartThingsEdgeDrivers
-- (drivers/SmartThings/zigbee-thermostat/src/sonoff) et Zigbee2MQTT (src/devices/sonoff.ts).
--
-- Clusters Zigbee utilises :
--   * Thermostat (0x0201) :
--       - 0x0000 LocalTemperature (int16, 0,01 C)
--       - 0x0010 LocalTemperatureCalibration (int8, 0,1 C, -7,0 a +7,0 C)
--       - 0x0012 OccupiedHeatingSetpoint (int16, 0,01 C, 4,0 a 35,0 C, pas 0,5 C)
--       - 0x0015 MinHeatSetpointLimit / 0x0016 MaxHeatSetpointLimit
--       - 0x001C SystemMode (enum8 : 0x00 = off, 0x01 = auto, 0x04 = heat)
--       - 0x0029 ThermostatRunningState (bitmap16 : bit 0 = heating, sinon idle)
--   * PowerConfiguration (0x0001) :
--       - 0x0021 BatteryPercentageRemaining (uint8, 0..200 -> 0..100 %)
--   * Cluster prive SONOFF / eWeLink (0xFC11, sans code fabricant) :
--       - 0x0000 child_lock (Boolean)
--       - 0x6000 open_window (Boolean)
--       - 0x6002 frost_protection_temperature (Int16, 0,01 C, 4,0 a 35,0 C)

local capabilities = require "st.capabilities"
local ZigbeeDriver = require "st.zigbee"
local defaults = require "st.zigbee.defaults"
local clusters = require "st.zigbee.zcl.clusters"
local cluster_base = require "st.zigbee.cluster_base"
local data_types = require "st.zigbee.data_types"
local utils = require "st.utils"
local log = require "log"

local Thermostat = clusters.Thermostat
local PowerConfiguration = clusters.PowerConfiguration

local TemperatureMeasurement = capabilities.temperatureMeasurement
local ThermostatHeatingSetpoint = capabilities.thermostatHeatingSetpoint
local ThermostatMode = capabilities.thermostatMode
local ThermostatOperatingState = capabilities.thermostatOperatingState
local Battery = capabilities.battery
local Refresh = capabilities.refresh

-- Cluster prive SONOFF (envoye sans manufacturerCode : le TRVZB rejette 0x1286)
local SONOFF_CLUSTER = 0xFC11
local ATTR_CHILD_LOCK = 0x0000
local ATTR_OPEN_WINDOW = 0x6000
local ATTR_FROST_TEMP = 0x6002

local DEFAULT_MIN_SETPOINT = 4.0
local DEFAULT_MAX_SETPOINT = 35.0
local SETPOINT_STEP = 0.5

local MIN_HEAT_SETPOINT_LIMIT_FIELD = "min_heat_setpoint_limit"
local MAX_HEAT_SETPOINT_LIMIT_FIELD = "max_heat_setpoint_limit"
local PENDING_CONFIG = "pending_config"
local PENDING_PREFS = "pending_prefs"

local SUPPORTED_MODES = {
  ThermostatMode.thermostatMode.off.NAME,
  ThermostatMode.thermostatMode.heat.NAME,
  ThermostatMode.thermostatMode.auto.NAME,
}

local MODE_TO_SYSTEM_MODE = {
  [ThermostatMode.thermostatMode.off.NAME]  = Thermostat.attributes.SystemMode.OFF,
  [ThermostatMode.thermostatMode.auto.NAME] = Thermostat.attributes.SystemMode.AUTO,
  [ThermostatMode.thermostatMode.heat.NAME] = Thermostat.attributes.SystemMode.HEAT,
}

local function command_argument(command, name)
  if command.args ~= nil and command.args[name] ~= nil then
    return command.args[name]
  end
  return command.named_args and command.named_args[name]
end

local function pref_number(device, name, default)
  local v = device.preferences and tonumber(device.preferences[name])
  return v or default
end

local function pref_bool(device, name, default)
  if device.preferences and device.preferences[name] ~= nil then
    return device.preferences[name] == true
  end
  return default
end

local function get_setpoint_range(device)
  local reported_min = device:get_field(MIN_HEAT_SETPOINT_LIMIT_FIELD)
  local reported_max = device:get_field(MAX_HEAT_SETPOINT_LIMIT_FIELD)
  local min = reported_min and (reported_min / 100.0) or DEFAULT_MIN_SETPOINT
  local max = reported_max and (reported_max / 100.0) or DEFAULT_MAX_SETPOINT
  if min > max then
    min = DEFAULT_MIN_SETPOINT
    max = DEFAULT_MAX_SETPOINT
  end
  return min, max
end

local function emit_setpoint_range(device)
  local min, max = get_setpoint_range(device)
  device:emit_event(ThermostatHeatingSetpoint.heatingSetpointRange({
    value = {
      minimum = min,
      maximum = max,
      step = SETPOINT_STEP,
    },
    unit = "C",
  }, { visibility = { displayed = false } }))
end

local function emit_supported_modes(device)
  device:emit_event(ThermostatMode.supportedThermostatModes(
    SUPPORTED_MODES,
    { visibility = { displayed = false } }
  ))
end

local function emit_mode(device, mode)
  device:emit_event(ThermostatMode.thermostatMode[mode]())
end

local function write_sonoff_attr(device, attr_id, typed_value)
  device:send(cluster_base.write_attribute(
    device,
    data_types.ClusterId(SONOFF_CLUSTER),
    data_types.AttributeId(attr_id),
    typed_value
  ))
end

---------------------------------------------------------------------------
-- Gestionnaires d'attributs Zigbee
---------------------------------------------------------------------------
local function local_temperature_handler(driver, device, value, zb_rx)
  if value.value == nil or value.value == 0x8000 or value.value == -32768 then return end
  device:emit_event(TemperatureMeasurement.temperature(
    { value = value.value / 100.0, unit = "C" },
    { state_change = true }
  ))
end

local function heating_setpoint_handler(driver, device, value, zb_rx)
  if value.value == nil or value.value == 0x8000 or value.value == -32768 then return end
  device:emit_event(ThermostatHeatingSetpoint.heatingSetpoint({
    value = value.value / 100.0,
    unit = "C",
  }))
end

local function setpoint_limit_handler(field)
  return function(driver, device, value, zb_rx)
    if value.value ~= nil and value.value ~= 0x8000 and value.value ~= -32768 then
      device:set_field(field, value.value, { persist = true })
      emit_setpoint_range(device)
    end
  end
end

local function system_mode_handler(driver, device, value, zb_rx)
  if value.value == Thermostat.attributes.SystemMode.OFF then
    emit_mode(device, ThermostatMode.thermostatMode.off.NAME)
  elseif value.value == Thermostat.attributes.SystemMode.AUTO then
    emit_mode(device, ThermostatMode.thermostatMode.auto.NAME)
  elseif value.value == Thermostat.attributes.SystemMode.HEAT then
    emit_mode(device, ThermostatMode.thermostatMode.heat.NAME)
  else
    log.warn(string.format("%s : SystemMode inconnu 0x%02X", tostring(device.label), tonumber(value.value) or -1))
  end
end

local function running_state_handler(driver, device, value, zb_rx)
  local raw = value.value or 0
  if (raw & 0x0001) ~= 0 then
    device:emit_event(ThermostatOperatingState.thermostatOperatingState.heating())
  else
    device:emit_event(ThermostatOperatingState.thermostatOperatingState.idle())
  end
end

local function battery_pct_handler(driver, device, value, zb_rx)
  if value.value == nil or value.value == 0xFF then return end
  device:emit_event(Battery.battery(utils.clamp_value(utils.round(value.value / 2), 0, 100)))
end

---------------------------------------------------------------------------
-- Commandes SmartThings
---------------------------------------------------------------------------
local function set_heating_setpoint(driver, device, command)
  local setpoint = tonumber(command_argument(command, "setpoint"))
  if setpoint == nil then return end
  if setpoint >= 40 then
    setpoint = utils.f_to_c(setpoint)
  end

  local min, max = get_setpoint_range(device)
  setpoint = utils.clamp_value(setpoint, min, max)
  setpoint = math.floor((setpoint / SETPOINT_STEP) + 0.5) * SETPOINT_STEP

  device:send(Thermostat.attributes.OccupiedHeatingSetpoint:write(device, utils.round(setpoint * 100)))
  device:emit_event(ThermostatHeatingSetpoint.heatingSetpoint({
    value = setpoint,
    unit = "C",
  }))
  device.thread:call_with_delay(2, function()
    device:send(Thermostat.attributes.OccupiedHeatingSetpoint:read(device))
    device:send(Thermostat.attributes.ThermostatRunningState:read(device))
  end)
end

local function set_mode(driver, device, command)
  local mode = command_argument(command, "mode")
  local system_mode = MODE_TO_SYSTEM_MODE[mode]
  if system_mode == nil then
    log.warn(string.format("%s : mode non pris en charge '%s'", tostring(device.label), tostring(mode)))
    return
  end

  device:send(Thermostat.attributes.SystemMode:write(device, system_mode))
  emit_mode(device, mode)
  device.thread:call_with_delay(2, function()
    device:send(Thermostat.attributes.SystemMode:read(device))
    device:send(Thermostat.attributes.ThermostatRunningState:read(device))
  end)
end

local function mode_setter(mode)
  return function(driver, device, command)
    set_mode(driver, device, { args = { mode = mode } })
  end
end

local function refresh_handler(driver, device, command)
  device:send(Thermostat.attributes.LocalTemperature:read(device))
  device:send(Thermostat.attributes.OccupiedHeatingSetpoint:read(device))
  device:send(Thermostat.attributes.SystemMode:read(device))
  device:send(Thermostat.attributes.ThermostatRunningState:read(device))
  device:send(Thermostat.attributes.MinHeatSetpointLimit:read(device))
  device:send(Thermostat.attributes.MaxHeatSetpointLimit:read(device))
  device:send(PowerConfiguration.attributes.BatteryPercentageRemaining:read(device))
end

---------------------------------------------------------------------------
-- Configuration Zigbee (API officielle device:add_configured_attribute)
---------------------------------------------------------------------------
local function build_configuration(device)
  local max_interval = pref_number(device, "reportInterval", 10) * 60
  return {
    {
      cluster = Thermostat.ID,
      attribute = Thermostat.attributes.LocalTemperature.ID,
      minimum_interval = 10,
      maximum_interval = max_interval,
      data_type = Thermostat.attributes.LocalTemperature.base_type,
      reportable_change = 20,
    },
    {
      cluster = Thermostat.ID,
      attribute = Thermostat.attributes.OccupiedHeatingSetpoint.ID,
      minimum_interval = 1,
      maximum_interval = max_interval,
      data_type = Thermostat.attributes.OccupiedHeatingSetpoint.base_type,
      reportable_change = 50,
    },
    {
      cluster = Thermostat.ID,
      attribute = Thermostat.attributes.SystemMode.ID,
      minimum_interval = 1,
      maximum_interval = max_interval,
      data_type = Thermostat.attributes.SystemMode.base_type,
    },
    {
      cluster = Thermostat.ID,
      attribute = Thermostat.attributes.ThermostatRunningState.ID,
      minimum_interval = 1,
      maximum_interval = max_interval,
      data_type = Thermostat.attributes.ThermostatRunningState.base_type,
    },
    {
      cluster = PowerConfiguration.ID,
      attribute = PowerConfiguration.attributes.BatteryPercentageRemaining.ID,
      minimum_interval = 3600,
      maximum_interval = 21600,
      data_type = PowerConfiguration.attributes.BatteryPercentageRemaining.base_type,
      reportable_change = 2,
    },
  }
end

local function apply_configuration(device)
  for _, attribute in ipairs(build_configuration(device)) do
    pcall(function() device:remove_configured_attribute(attribute.cluster, attribute.attribute) end)
    device:add_configured_attribute(attribute)
  end
end

local function send_configuration(device)
  apply_configuration(device)
  device:configure()
  log.info(string.format("%s : rapports configures (max %d min)", tostring(device.label), pref_number(device, "reportInterval", 10)))
end

local function apply_preferences(device)
  local cal = utils.clamp_value(pref_number(device, "tempCalibration", 0.0), -7.0, 7.0)
  device:send(Thermostat.attributes.LocalTemperatureCalibration:write(device, utils.round(cal * 10)))

  local child_lock = pref_bool(device, "childLock", false)
  write_sonoff_attr(device, ATTR_CHILD_LOCK, data_types.Boolean(child_lock))

  local open_window = pref_bool(device, "openWindow", false)
  write_sonoff_attr(device, ATTR_OPEN_WINDOW, data_types.Boolean(open_window))

  local frost = utils.clamp_value(pref_number(device, "frostProtectionTemp", 7.0), DEFAULT_MIN_SETPOINT, DEFAULT_MAX_SETPOINT)
  write_sonoff_attr(device, ATTR_FROST_TEMP, data_types.Int16(utils.round(frost * 100)))

  log.info(string.format(
    "%s : reglages appliques (cal=%.1f C, enfant=%s, fenetre=%s, hors-gel=%.1f C)",
    tostring(device.label), cal, tostring(child_lock), tostring(open_window), frost
  ))
end

---------------------------------------------------------------------------
-- Cycle de vie
---------------------------------------------------------------------------
local function device_init(driver, device)
  apply_configuration(device)
  emit_supported_modes(device)
  emit_setpoint_range(device)
end

local function device_added(driver, device)
  emit_supported_modes(device)
  emit_setpoint_range(device)
  refresh_handler(driver, device)
end

local function do_configure(driver, device)
  emit_supported_modes(device)
  emit_setpoint_range(device)
  send_configuration(device)
  apply_preferences(device)
  refresh_handler(driver, device)
  device:set_field(PENDING_CONFIG, true, { persist = true })
end

local function info_changed(driver, device, event, args)
  local old = (args and args.old_st_store and args.old_st_store.preferences) or {}
  local new = device.preferences or {}

  if old.reportInterval ~= new.reportInterval then
    send_configuration(device)
    device:set_field(PENDING_CONFIG, true, { persist = true })
  end

  if old.tempCalibration ~= new.tempCalibration
    or old.childLock ~= new.childLock
    or old.openWindow ~= new.openWindow
    or old.frostProtectionTemp ~= new.frostProtectionTemp then
    apply_preferences(device)
    device:set_field(PENDING_PREFS, true, { persist = true })
  end
end

local function driver_switched(driver, device, event, args)
  pcall(function() device:try_update_metadata({ profile = "sonoff-trvzb", provisioning_state = "PROVISIONED" }) end)
  do_configure(driver, device)
end

local function maybe_reconfigure(driver, device)
  if device:get_field(PENDING_CONFIG) then
    log.info(tostring(device.label) .. " : renvoi de la configuration Zigbee")
    send_configuration(device)
    device:set_field(PENDING_CONFIG, nil, { persist = true })
  end
  if device:get_field(PENDING_PREFS) then
    log.info(tostring(device.label) .. " : renvoi des reglages")
    apply_preferences(device)
    device:set_field(PENDING_PREFS, nil, { persist = true })
  end
end

---------------------------------------------------------------------------
-- Qualite du signal Zigbee (LQI / RSSI) toutes les 5 min max
---------------------------------------------------------------------------
local SIGNAL_INTERVAL_S = 300
local last_signal = {}
local function emit_signal(device, zb_rx)
  if zb_rx == nil or zb_rx.lqi == nil or zb_rx.rssi == nil then return end
  if not device:supports_capability_by_id(capabilities.signalStrength.ID) then return end
  local now = os.time()
  if last_signal[device.id] and now - last_signal[device.id] < SIGNAL_INTERVAL_S then return end
  last_signal[device.id] = now
  device:emit_event(capabilities.signalStrength.lqi(zb_rx.lqi.value))
  device:emit_event(capabilities.signalStrength.rssi({ value = zb_rx.rssi.value, unit = "dBm" }))
end

---------------------------------------------------------------------------
-- Driver
---------------------------------------------------------------------------
local sonoff_trvzb_driver = {
  health_check = false,
  supported_capabilities = {
    TemperatureMeasurement,
    ThermostatHeatingSetpoint,
    ThermostatMode,
    ThermostatOperatingState,
    Battery,
    capabilities.signalStrength,
    Refresh,
  },
  capability_handlers = {
    [ThermostatHeatingSetpoint.ID] = {
      [ThermostatHeatingSetpoint.commands.setHeatingSetpoint.NAME] = set_heating_setpoint,
    },
    [ThermostatMode.ID] = {
      [ThermostatMode.commands.setThermostatMode.NAME] = set_mode,
      [ThermostatMode.commands.off.NAME] = mode_setter(ThermostatMode.thermostatMode.off.NAME),
      [ThermostatMode.commands.heat.NAME] = mode_setter(ThermostatMode.thermostatMode.heat.NAME),
      [ThermostatMode.commands.auto.NAME] = mode_setter(ThermostatMode.thermostatMode.auto.NAME),
    },
    [Refresh.ID] = {
      [Refresh.commands.refresh.NAME] = refresh_handler,
    },
  },
  zigbee_handlers = {
    attr = {
      [Thermostat.ID] = {
        [Thermostat.attributes.LocalTemperature.ID] = local_temperature_handler,
        [Thermostat.attributes.OccupiedHeatingSetpoint.ID] = heating_setpoint_handler,
        [Thermostat.attributes.MinHeatSetpointLimit.ID] = setpoint_limit_handler(MIN_HEAT_SETPOINT_LIMIT_FIELD),
        [Thermostat.attributes.MaxHeatSetpointLimit.ID] = setpoint_limit_handler(MAX_HEAT_SETPOINT_LIMIT_FIELD),
        [Thermostat.attributes.SystemMode.ID] = system_mode_handler,
        [Thermostat.attributes.ThermostatRunningState.ID] = running_state_handler,
      },
      [PowerConfiguration.ID] = {
        [PowerConfiguration.attributes.BatteryPercentageRemaining.ID] = battery_pct_handler,
      },
    },
  },
  lifecycle_handlers = {
    init = device_init,
    added = device_added,
    doConfigure = do_configure,
    infoChanged = info_changed,
    driverSwitched = driver_switched,
  },
}

defaults.register_for_default_handlers(sonoff_trvzb_driver, sonoff_trvzb_driver.supported_capabilities)

for _, cluster_handlers in pairs(sonoff_trvzb_driver.zigbee_handlers.attr) do
  for attribute, handler in pairs(cluster_handlers) do
    cluster_handlers[attribute] = function(driver, device, value, zb_rx)
      emit_signal(device, zb_rx)
      maybe_reconfigure(driver, device)
      handler(driver, device, value, zb_rx)
    end
  end
end

local driver = ZigbeeDriver("sonoff-trvzb-luis", sonoff_trvzb_driver)
driver:run()
