-- Copyright 2022 SmartThings, Inc.
-- Licensed under the Apache License, Version 2.0
--
-- Modifie par Luis Baker (2026) a partir du driver officiel
-- SmartThingsCommunity/SmartThingsEdgeDrivers drivers/SmartThings/zigbee-humidity-sensor :
--   * seul le SONOFF SNZB-02P est pris en charge ;
--   * la configuration officielle (src/configurations.lua, EWELINK_HUMIDITY_TEMP_SENSOR :
--     temperature et humidite au plus toutes les 7200 s, seuil 0,5 C / 3 %) est remplacee
--     par un intervalle et un seuil reglables dans l'app ;
--   * le capteur dort : une configuration modifiee lui est envoyee au prochain message recu.

local capabilities = require "st.capabilities"
local ZigbeeDriver = require "st.zigbee"
local defaults = require "st.zigbee.defaults"
local clusters = require "st.zigbee.zcl.clusters"
local log = require "log"

local TemperatureMeasurement = clusters.TemperatureMeasurement
local RelativeHumidity = clusters.RelativeHumidity
local PowerConfiguration = clusters.PowerConfiguration

local PENDING_CONFIG = "pending_config"

local temperature_measurement_defaults = {
  MIN_TEMP = "MIN_TEMP",
  MAX_TEMP = "MAX_TEMP"
}

-- Repris tel quel du driver officiel
local temperature_measurement_min_max_attr_handler = function(minOrMax)
  return function(driver, device, value, zb_rx)
    local raw_temp = value.value
    local celc_temp = raw_temp / 100.0
    local temp_scale = "C"

    device:set_field(string.format("%s", minOrMax), celc_temp)

    local min = device:get_field(temperature_measurement_defaults.MIN_TEMP)
    local max = device:get_field(temperature_measurement_defaults.MAX_TEMP)

    if min ~= nil and max ~= nil then
      if min < max then
        device:emit_event_for_endpoint(zb_rx.address_header.src_endpoint.value, capabilities.temperatureMeasurement.temperatureRange({ value = { minimum = min, maximum = max }, unit = temp_scale }))
        device:set_field(temperature_measurement_defaults.MIN_TEMP, nil)
        device:set_field(temperature_measurement_defaults.MAX_TEMP, nil)
      else
        device.log.warn_with({hub_logs = true}, string.format("Device reported a min temperature %d that is not lower than the reported max temperature %d", min, max))
      end
    end
  end
end

-- Comme les gestionnaires par defaut du SDK (valeur en C, sans correction : la plateforme
-- applique tempOffset / humidityOffset), mais avec state_change : chaque releve apparait
-- dans l'historique, meme si la valeur n'a pas change.
local function temperature_handler(driver, device, value, zb_rx)
  if value.value == nil or value.value == -0x8000 then return end -- 0x8000 : mesure invalide
  device:emit_event_for_endpoint(zb_rx.address_header.src_endpoint.value,
    capabilities.temperatureMeasurement.temperature({ value = value.value / 100.0, unit = "C" }, { state_change = true }))
end

local function humidity_handler(driver, device, value, zb_rx)
  if value.value == nil or value.value == 0xFFFF then return end -- 0xFFFF : mesure invalide
  local pct = math.min(100, math.floor(value.value / 100.0 + 0.5))
  device:emit_event_for_endpoint(zb_rx.address_header.src_endpoint.value,
    capabilities.relativeHumidityMeasurement.humidity({ value = pct }, { state_change = true }))
end

local function pref_number(device, name, default)
  local v = device.preferences and tonumber(device.preferences[name])
  return v or default
end

-- Meme structure que configurations.lua du driver officiel, valeurs tirees des reglages
local function build_configuration(device)
  local max_interval = pref_number(device, "reportInterval", 10) * 60
  return {
    {
      cluster = TemperatureMeasurement.ID,
      attribute = TemperatureMeasurement.attributes.MeasuredValue.ID,
      minimum_interval = 10,
      maximum_interval = max_interval,
      data_type = TemperatureMeasurement.attributes.MeasuredValue.base_type,
      reportable_change = pref_number(device, "tempChange", 20)
    },
    {
      cluster = RelativeHumidity.ID,
      attribute = RelativeHumidity.attributes.MeasuredValue.ID,
      minimum_interval = 10,
      maximum_interval = max_interval,
      data_type = RelativeHumidity.attributes.MeasuredValue.base_type,
      reportable_change = 100 -- 1 %
    },
    {
      cluster = PowerConfiguration.ID,
      attribute = PowerConfiguration.attributes.BatteryPercentageRemaining.ID,
      minimum_interval = 3600,
      maximum_interval = 7200,
      data_type = PowerConfiguration.attributes.BatteryPercentageRemaining.base_type,
      reportable_change = 16
    }
  }
end

local function apply_configuration(device)
  for _, attribute in ipairs(build_configuration(device)) do
    pcall(function() device:remove_configured_attribute(attribute.cluster, attribute.attribute) end)
    device:add_configured_attribute(attribute)
  end
end

-- Changer cette valeur force le renvoi de la configuration apres une mise a jour du driver
local CONFIG_VERSION = 2
local CONFIG_VERSION_FIELD = "config_version"

local function device_init(driver, device)
  apply_configuration(device)
  if device:get_field(CONFIG_VERSION_FIELD) ~= CONFIG_VERSION then
    device:set_field(PENDING_CONFIG, true, { persist = true })
    device:set_field(CONFIG_VERSION_FIELD, CONFIG_VERSION, { persist = true })
  end
end

local function added_handler(driver, device)
  device:send(TemperatureMeasurement.attributes.MaxMeasuredValue:read(device))
  device:send(TemperatureMeasurement.attributes.MinMeasuredValue:read(device))
end

local function send_configuration(device)
  apply_configuration(device)
  device:configure()
  log.info(string.format("%s : envoi au moins toutes les %d min", tostring(device.label), pref_number(device, "reportInterval", 10)))
end

-- A l'appairage ou a la bascule, le capteur dort souvent : on envoie quand meme,
-- et on garde la config en attente pour la renvoyer au prochain message recu.
local function do_configure(driver, device)
  send_configuration(device)
  device:set_field(PENDING_CONFIG, true, { persist = true })
end

local function info_changed(driver, device, event, args)
  local old = (args and args.old_st_store and args.old_st_store.preferences) or {}
  local new = device.preferences or {}
  if old.reportInterval ~= new.reportInterval or old.tempChange ~= new.tempChange then
    apply_configuration(device)
    -- Le capteur dort : la configuration partira au prochain message recu
    device:set_field(PENDING_CONFIG, true, { persist = true })
  end
end

local function driver_switched(driver, device, event, args)
  do_configure(driver, device)
  pcall(function() device:try_update_metadata({ provisioning_state = "PROVISIONED" }) end)
end

-- Appele a chaque message : le capteur est reveille a ce moment-la
local function maybe_reconfigure(driver, device)
  if device:get_field(PENDING_CONFIG) then
    log.info(tostring(device.label) .. " est reveille : envoi de la configuration")
    send_configuration(device)
    device:set_field(PENDING_CONFIG, nil, { persist = true })
  end
end

local zigbee_sonoff_driver = {
  supported_capabilities = {
    capabilities.battery,
    capabilities.relativeHumidityMeasurement,
    capabilities.temperatureMeasurement,
    capabilities.refresh
  },
  zigbee_handlers = {
    attr = {
      [TemperatureMeasurement.ID] = {
        [TemperatureMeasurement.attributes.MinMeasuredValue.ID] = temperature_measurement_min_max_attr_handler(temperature_measurement_defaults.MIN_TEMP),
        [TemperatureMeasurement.attributes.MaxMeasuredValue.ID] = temperature_measurement_min_max_attr_handler(temperature_measurement_defaults.MAX_TEMP),
        [TemperatureMeasurement.attributes.MeasuredValue.ID] = temperature_handler,
      },
      [RelativeHumidity.ID] = {
        [RelativeHumidity.attributes.MeasuredValue.ID] = humidity_handler,
      }
    }
  },
  lifecycle_handlers = {
    init = device_init,
    added = added_handler,
    doConfigure = do_configure,
    infoChanged = info_changed,
    driverSwitched = driver_switched,
  },
  health_check = false,
}

-- Pas de native_capability_attrs_enabled (contrairement au driver officiel) :
-- les mesures doivent passer par le Lua pour savoir quand le capteur est reveille.
defaults.register_for_default_handlers(zigbee_sonoff_driver, zigbee_sonoff_driver.supported_capabilities)

for _, cluster_handlers in pairs(zigbee_sonoff_driver.zigbee_handlers.attr) do
  for attribute, handler in pairs(cluster_handlers) do
    cluster_handlers[attribute] = function(driver, device, value, zb_rx)
      maybe_reconfigure(driver, device)
      handler(driver, device, value, zb_rx)
    end
  end
end

local driver = ZigbeeDriver("sonoff-snzb-luis", zigbee_sonoff_driver)
driver:run()
