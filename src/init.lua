local capabilities = require "st.capabilities"
local ZigbeeDriver = require "st.zigbee"
local zb_messages = require "st.zigbee.messages"
local zcl_messages = require "st.zigbee.zcl"
local data_types = require "st.zigbee.data_types"
local zb_const = require "st.zigbee.constants"
local generic_body = require "st.zigbee.generic_body"

-- Tuya / HejHome TS0601 EF00 cluster
local TUYA_CLUSTER = 0xEF00
local TUYA_SET_DATA = 0x00

-- 1구 / 4구 공용 DP 매핑
-- 1구: main -> DP1
-- 4구: main -> DP1, switch2 -> DP2, switch3 -> DP3, switch4 -> DP4
local COMPONENT_TO_DP = {
  main = 0x01,
  switch2 = 0x02,
  switch3 = 0x03,
  switch4 = 0x04,
}

local DP_TO_COMPONENT = {
  [0x01] = "main",
  [0x02] = "switch2",
  [0x03] = "switch3",
  [0x04] = "switch4",
}

local tuya_seq = 0

local function next_tuya_seq()
  tuya_seq = (tuya_seq + 1) % 65536

  local hi = math.floor(tuya_seq / 256)
  local lo = tuya_seq % 256

  return string.char(hi, lo)
end

local function byte_to_hex(byte)
  if byte == nil then
    return "nil"
  end

  return string.format("%02X", byte)
end

local function bytes_to_hex(payload)
  if payload == nil then
    return "nil"
  end

  local result = {}

  for i = 1, #payload do
    table.insert(result, byte_to_hex(string.byte(payload, i)))
  end

  return table.concat(result, " ")
end

local function component_to_dp(component_id)
  return COMPONENT_TO_DP[component_id] or 0x01
end

local function dp_to_component(dp)
  return DP_TO_COMPONENT[dp] or "main"
end

local function component_exists(device, component_id)
  if device == nil or device.profile == nil or device.profile.components == nil then
    return false
  end

  return device.profile.components[component_id] ~= nil
end

-- 실제 Zigbee endpoint는 Tuya EF00 장치 대부분 1번을 사용함.
-- DP 번호로 구분하는 방식이라 endpoint는 전부 1로 둔다.
local function component_to_endpoint(device, component_id)
  return 0x01
end

local function endpoint_to_component(device, endpoint)
  return "main"
end

local function switch_event(value)
  if value == 1 then
    return capabilities.switch.switch.on()
  else
    return capabilities.switch.switch.off()
  end
end

local function emit_switch_event_by_component(device, component_id, value)
  if not component_exists(device, component_id) then
    print("### Component does not exist, skip event: " .. tostring(component_id))
    return
  end

  print("### Emit switch event ###")
  print("Component: " .. tostring(component_id) .. ", Value: " .. tostring(value))

  device:emit_component_event(
    device.profile.components[component_id],
    switch_event(value)
  )
end

local function emit_switch_event_by_dp(device, dp, value)
  local component_id = dp_to_component(dp)
  emit_switch_event_by_component(device, component_id, value)
end

local function initialize_switch_states(device)
  print("### Initialize switch states ###")

  emit_switch_event_by_component(device, "main", 0)
  emit_switch_event_by_component(device, "switch2", 0)
  emit_switch_event_by_component(device, "switch3", 0)
  emit_switch_event_by_component(device, "switch4", 0)
end

local function get_body_bytes(zb_rx)
  if zb_rx == nil then
    return nil
  end

  if zb_rx.body ~= nil and zb_rx.body.zcl_body ~= nil then
    local zcl_body = zb_rx.body.zcl_body

    if type(zcl_body.body_bytes) == "string" then
      return zcl_body.body_bytes
    end
  end

  if zb_rx.body ~= nil and type(zb_rx.body.body_bytes) == "string" then
    return zb_rx.body.body_bytes
  end

  return nil
end

local function parse_tuya_payload(device, payload)
  if payload == nil then
    print("### Tuya payload is nil ###")
    return
  end

  print("### Tuya EF00 payload ###")
  print("HEX: " .. bytes_to_hex(payload))

  -- Tuya payload 구조:
  -- byte 1~2 = sequence
  -- byte 3    = DP ID
  -- byte 4    = DP type
  -- byte 5~6 = data length
  -- byte 7~  = value
  --
  -- 예:
  -- 00 47 01 01 00 01 01
  -- seq  : 00 47
  -- dp   : 01
  -- type : 01 boolean
  -- len  : 00 01
  -- value: 01 ON

  local i = 3

  while i <= #payload do
    local dp = string.byte(payload, i)
    local dp_type = string.byte(payload, i + 1)
    local len_hi = string.byte(payload, i + 2)
    local len_lo = string.byte(payload, i + 3)

    if dp == nil or dp_type == nil or len_hi == nil or len_lo == nil then
      print("### Tuya payload parse stopped: not enough bytes ###")
      return
    end

    local len = len_hi * 256 + len_lo
    local value_index = i + 4
    local value = string.byte(payload, value_index)

    print(
      "DP=" .. tostring(dp) ..
      ", type=" .. tostring(dp_type) ..
      ", len=" .. tostring(len) ..
      ", value=" .. tostring(value)
    )

    if DP_TO_COMPONENT[dp] ~= nil and value ~= nil then
      emit_switch_event_by_dp(device, dp, value)
    else
      print("### Unknown DP or nil value ###")
    end

    i = value_index + len
  end
end

local function tuya_report_handler(driver, device, zb_rx)
  print("### Tuya EF00 report received ###")

  local payload = get_body_bytes(zb_rx)
  parse_tuya_payload(device, payload)
end

local function build_tuya_switch_payload(dp, value)
  -- value: 1 = ON, 0 = OFF
  --
  -- payload 구조:
  -- seq_hi seq_lo dp type len_hi len_lo value
  --
  -- DP1 ON:
  -- 00 01 01 01 00 01 01
  --
  -- DP2 ON:
  -- 00 02 02 01 00 01 01

  return next_tuya_seq() ..
    string.char(
      dp,
      0x01,       -- DP type: Boolean
      0x00, 0x01, -- length: 1
      value
    )
end

local function send_tuya_switch(device, dp, value)
  local payload = build_tuya_switch_payload(dp, value)

  print("### Sending Tuya EF00 command ###")
  print("DP: " .. tostring(dp))
  print("Value: " .. tostring(value))
  print("Payload HEX: " .. bytes_to_hex(payload))

  local zclh = zcl_messages.ZclHeader({
    cmd = data_types.ZCLCommandId(TUYA_SET_DATA)
  })

  zclh.frame_ctrl:set_cluster_specific()
  zclh.frame_ctrl:set_direction_server()
  zclh.frame_ctrl:set_disable_default_response()

  local addrh = zb_messages.AddressHeader(
    zb_const.HUB.ADDR,
    zb_const.HUB.ENDPOINT,
    device:get_short_address(),
    0x01,
    zb_const.HA_PROFILE_ID,
    TUYA_CLUSTER
  )

  local message_body = zcl_messages.ZclMessageBody({
    zcl_header = zclh,
    zcl_body = generic_body.GenericBody(payload)
  })

  local tx = zb_messages.ZigbeeMessageTx({
    address_header = addrh,
    body = message_body
  })

  device:send(tx)
end

local function device_added(driver, device)
  print("### HejHome device added ###")
  print("Device label: " .. tostring(device.label))
  print("Manufacturer: " .. tostring(device:get_manufacturer()))
  print("Model: " .. tostring(device:get_model()))

  device:set_component_to_endpoint_fn(component_to_endpoint)
  device:set_endpoint_to_component_fn(endpoint_to_component)

  initialize_switch_states(device)
end

local function device_init(driver, device)
  print("### HejHome device init ###")
  print("Device label: " .. tostring(device.label))

  device:set_component_to_endpoint_fn(component_to_endpoint)
  device:set_endpoint_to_component_fn(endpoint_to_component)

  initialize_switch_states(device)
end

local function on_handler(driver, device, command)
  local component_id = command.component or "main"
  local dp = component_to_dp(component_id)

  print("### ON command received ###")
  print("Component: " .. tostring(component_id))
  print("DP: " .. tostring(dp))

  send_tuya_switch(device, dp, 1)
  emit_switch_event_by_component(device, component_id, 1)
end

local function off_handler(driver, device, command)
  local component_id = command.component or "main"
  local dp = component_to_dp(component_id)

  print("### OFF command received ###")
  print("Component: " .. tostring(component_id))
  print("DP: " .. tostring(dp))

  send_tuya_switch(device, dp, 0)
  emit_switch_event_by_component(device, component_id, 0)
end

local driver_template = {
  supported_capabilities = {
    capabilities.switch,
  },

  lifecycle_handlers = {
    added = device_added,
    init = device_init,
  },

  capability_handlers = {
    [capabilities.switch.ID] = {
      [capabilities.switch.commands.on.NAME] = on_handler,
      [capabilities.switch.commands.off.NAME] = off_handler,
    },
  },

  zigbee_handlers = {
    cluster = {
      [TUYA_CLUSTER] = {
        [0x00] = tuya_report_handler,
        [0x01] = tuya_report_handler,
        [0x02] = tuya_report_handler,
      },
    },
  },
}

local driver = ZigbeeDriver("hejhome_tuya_switch", driver_template)
driver:run()