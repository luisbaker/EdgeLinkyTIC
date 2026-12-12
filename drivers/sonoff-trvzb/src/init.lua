-- Driver Edge SmartThings pour la vanne thermostatique SONOFF TRVZB
-- Auteur : Luis Baker (2026) - github.com/luisbaker/EdgeLinkyTIC
--
-- Clusters Zigbee utilises (reference : Zigbee2MQTT zigbee-herdsman-converters src/devices/sonoff.ts) :
--   * Thermostat (0x0201) :
--       - 0x0000 LocalTemperature (int16, 0,01 C)
--       - 0x0010 LocalTemperatureCalibration (int8, 0,1 C, -7,0 a +7,0 C)
--       - 0x0012 OccupiedHeatingSetpoint (int16, 0,01 C, 4,0 a 35,0 C, pas 0,5 C)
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
local clusters = require "st.zigbee.zcl.clusters"
local cluster_base = require "st.zigbee.cluster_base"
local data_types = require "st.zigbee.data_types"
local device_management = require "st.zigbee.device_management"
local log = require "log"

local Thermostat = clusters.Thermostat
local PowerConfiguration = clusters.PowerConfiguration

-- Cluster prive SONOFF (envoye sans manufacturerCode : le TRVZB rejette 0x1286)
local SONOFF_CLUSTER = 0xFC11
local ATTR_CHILD_LOCK = 0x0000
local ATTR_OPEN_WINDOW = 0x6000
local ATTR_FROST_TEMP = 0x6002

local SETPOINT_MIN = 4.0
local SETPOINT_MAX = 35.0
local SUPPORTED_MODES = { "off", "heat", "auto" }

local MODE_FROM_ZCL = {
  [0x00] = "off",
  [0x01] = "auto",
  [0x04] = "heat",
}

local MODE_TO_ZCL = {
  off  = 0x00,
  auto = 0x01,
  heat = 0x04,
}

local PENDING_CONFIG = "pending_config"
local PENDING_PREFS = "pending_prefs"

local function clamp(v, lo, hi)
  return math.max(lo, math.min(hi, v))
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
  if value.value == nil or value.value == -0x8000 then return end
  local temp_c = value.value / 100.0
  device:emit_event(capabilities.temperatureMeasurement.temperature(
    { value = temp_c, unit = "C" },
    { state_change = true }
  ))
end

local function heating_setpoint_handler(driver, device, value, zb_rx)
  if value.value == nil or value.value == -0x8000 then return end
  local setpoint_c = value.value / 100.0
  device:emit_event(capabilities.thermostatHeatingSetpoint.heatingSetpoint({
    value = setpoint_c,
    unit = "C",
  }))
end

local function system_mode_handler(driver, device, value, zb_rx)
  local mode = MODE_FROM_ZCL[value.value]
  if mode ~= nil then
    device:emit_event(capabilities.thermostatMode.thermostatMode(mode))
  else
    log.warn(string.format("%s : SystemMode inconnu 0x%02X", tostring(device.label), tonumber(value.value) or -1))
  end
end

local function running_state_handler(driver, device, value, zb_rx)
  local raw = value.value or 0
  if (raw & 0x0001) ~= 0 then
    device:emit_event(capabilities.thermostatOperatingState.thermostatOperatingState.heating())
  else
    device:emit_event(capabilities.thermostatOperatingState.thermostatOperatingState.idle())
  end
end

local function battery_pct_handler(driver, device, value, zb_rx)
  if value.value == nil or value.value == 0xFF then return end
  local pct = clamp(math.floor(value.value / 2 + 0.5), 0, 100)
  device:emit_event(capabilities.battery.battery(pct))
end

---------------------------------------------------------------------------
-- Commandes SmartThings
---------------------------------------------------------------------------
local function set_heating_setpoint(driver, device, command)
  local setpoint = tonumber(command.args.setpoint)
  if setpoint == nil then return end
  -- Securite si une automatisation envoie une valeur en Fahrenheit
  if setpoint > 45 then
    setpoint = (setpoint - 32) * 5 / 9
  end
  -- Arrondi au 0,5 C le plus proche dans la plage du TRVZB (4 a 35 C)
  setpoint = clamp(math.floor(setpoint * 2 + 0.5) / 2, SETPOINT_MIN, SETPOINT_MAX)
  local raw = math.floor(setpoint * 100 + 0.5)

  device:send(Thermostat.attributes.OccupiedHeatingSetpoint:write(device, raw))
  device:emit_event(capabilities.thermostatHeatingSetpoint.heatingSetpoint({
    value = setpoint,
    unit = "C",
  }))
  device.thread:call_with_delay(2, function()
    device:send(Thermostat.attributes.OccupiedHeatingSetpoint:read(device))
    device:send(Thermostat.attributes.ThermostatRunningState:read(device))
  end)
end

local function set_mode(device, mode)
  local zcl_mode = MODE_TO_ZCL[mode]
  if zcl_mode == nil then
    log.warn(string.format("%s : mode non pris en charge '%s'", tostring(device.label), tostring(mode)))
    return
  end
  device:send(Thermostat.attributes.SystemMode:write(device, zcl_mode))
  device:emit_event(capabilities.thermostatMode.thermostatMode(mode))
  device.thread:call_with_delay(2, function()
    device:send(Thermostat.attributes.SystemMode:read(device))
    device:send(Thermostat.attributes.ThermostatRunningState:read(device))
  end)
end

local function set_thermostat_mode(driver, device, command)
  set_mode(device, command.args.mode)
end

local function mode_off(driver, device, command)
  set_mode(device, "off")
end

local function mode_heat(driver, device, command)
  set_mode(device, "heat")
end

local function mode_auto(driver, device, command)
  set_mode(device, "auto")
end

local function refresh_handler(driver, device, command)
  device:send(Thermostat.attributes.LocalTemperature:read(device))
  device:send(Thermostat.attributes.OccupiedHeatingSetpoint:read(device))
  device:send(Thermostat.attributes.SystemMode:read(device))
  device:send(Thermostat.attributes.ThermostatRunningState:read(device))
  device:send(PowerConfiguration.attributes.BatteryPercentageRemaining:read(device))
end

---------------------------------------------------------------------------
-- Reglages et configuration Zigbee
---------------------------------------------------------------------------
local function apply_preferences(device)
  local cal = clamp(pref_number(device, "tempCalibration", 0.0), -7.0, 7.0)
  local cal_raw = math.floor(cal * 10 + 0.5)
  device:send(Thermostat.attributes.LocalTemperatureCalibration:write(device, cal_raw))

  local child_lock = pref_bool(device, "childLock", false)
  write_sonoff_attr(device, ATTR_CHILD_LOCK, data_types.Boolean(child_lock))

  local open_window = pref_bool(device, "openWindow", false)
  write_sonoff_attr(device, ATTR_OPEN_WINDOW, data_types.Boolean(open_window))

  local frost = clamp(pref_number(device, "frostProtectionTemp", 7.0), SETPOINT_MIN, SETPOINT_MAX)
  local frost_raw = math.floor(frost * 100 + 0.5)
  write_sonoff_attr(device, ATTR_FROST_TEMP, data_types.Int16(frost_raw))

  log.info(string.format(
    "%s : reglages appliques (cal=%.1f C, enfant=%s, fenetre=%s, hors-gel=%.1f C)",
    tostring(device.label), cal, tostring(child_lock), tostring(open_window), frost
  ))
end

local function send_configuration(driver, device)
  local max_interval = pref_number(device, "reportInterval", 10) * 60
  local hub_eui = driver.environment_info.hub_zigbee_eui

  device:send(device_management.build_bind_request(device, Thermostat.ID, hub_eui))
  device:send(device_management.build_bind_request(device, PowerConfiguration.ID, hub_eui))

  device:send(Thermostat.attributes.LocalTemperature:configure_reporting(device, 10, max_interval, 20))
  device:send(Thermostat.attributes.OccupiedHeatingSetpoint:configure_reporting(device, 1, max_interval, 50))
  device:send(Thermostat.attributes.SystemMode:configure_reporting(device, 1, max_interval))
  device:send(Thermostat.attributes.ThermostatRunningState:configure_reporting(device, 1, max_interval))
  device:send(PowerConfiguration.attributes.BatteryPercentageRemaining:configure_reporting(device, 3600, 21600, 2))

  log.info(string.format("%s : rapports configures (max %d min)", tostring(device.label), pref_number(device, "reportInterval", 10)))
end

local function emit_static_metadata(device)
  device:emit_event(capabilities.thermostatMode.supportedThermostatModes(
    SUPPORTED_MODES,
    { visibility = { displayed = false } }
  ))
  device:emit_event(capabilities.thermostatHeatingSetpoint.heatingSetpointRange({
    value = { minimum = SETPOINT_MIN, maximum = SETPOINT_MAX, step = 0.5 },
    unit = "C",
  }))
end

---------------------------------------------------------------------------
-- Cycle de vie
---------------------------------------------------------------------------
local function device_init(driver, device)
  emit_static_metadata(device)
end

local function device_added(driver, device)
  emit_static_metadata(device)
  refresh_handler(driver, device)
end

local function do_configure(driver, device)
  emit_static_metadata(device)
  send_configuration(driver, device)
  apply_preferences(device)
  refresh_handler(driver, device)
  -- Si la vanne dormait au moment de la bascule, on renvoie au prochain message recu
  device:set_field(PENDING_CONFIG, true, { persist = true })
end

local function info_changed(driver, device, event, args)
  local old = (args and args.old_st_store and args.old_st_store.preferences) or {}
  local new = device.preferences or {}

  if old.reportInterval ~= new.reportInterval then
    send_configuration(driver, device)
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
  do_configure(driver, device)
  pcall(function() device:try_update_metadata({ provisioning_state = "PROVISIONED" }) end)
end

local function maybe_reconfigure(driver, device)
  if device:get_field(PENDING_CONFIG) then
    log.info(tostring(device.label) .. " : renvoi de la configuration Zigbee")
    send_configuration(driver, device)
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
    capabilities.temperatureMeasurement,
    capabilities.thermostatHeatingSetpoint,
    capabilities.thermostatMode,
    capabilities.thermostatOperatingState,
    capabilities.battery,
    capabilities.signalStrength,
    capabilities.refresh,
  },
  capability_handlers = {
    [capabilities.thermostatHeatingSetpoint.ID] = {
      [capabilities.thermostatHeatingSetpoint.commands.setHeatingSetpoint.NAME] = set_heating_setpoint,
    },
    [capabilities.thermostatMode.ID] = {
      [capabilities.thermostatMode.commands.setThermostatMode.NAME] = set_thermostat_mode,
      [capabilities.thermostatMode.commands.off.NAME] = mode_off,
      [capabilities.thermostatMode.commands.heat.NAME] = mode_heat,
      [capabilities.thermostatMode.commands.auto.NAME] = mode_auto,
    },
    [capabilities.refresh.ID] = {
      [capabilities.refresh.commands.refresh.NAME] = refresh_handler,
    },
  },
  zigbee_handlers = {
    attr = {
      [Thermostat.ID] = {
        [Thermostat.attributes.LocalTemperature.ID] = local_temperature_handler,
        [Thermostat.attributes.OccupiedHeatingSetpoint.ID] = heating_setpoint_handler,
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
