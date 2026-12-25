import type { MatterDeviceType } from '../config.js';
import type {
  ChannelDatapointBindings,
  ChannelState,
  DatapointInfo,
  DiscoveredChannel,
  RawChannel,
  RawConfigurationResponse,
  RawDevice,
} from './types.js';

// Official ABB / Busch-Jaeger free@home Function IDs (hex, 4 uppercase digits)
export const FUNCTION_NAMES: Record<string, string> = {
  '0000': 'FID_SWITCH_SENSOR',
  '0001': 'FID_DIMMING_SENSOR',
  '0002': 'FID_SHUTTER_SENSOR',
  '0003': 'FID_BLIND_SENSOR',
  '0004': 'FID_STAIRCASE_LIGHT_SENSOR',
  '0005': 'FID_FORCE_ON_OFF_SENSOR',
  '0006': 'FID_SCENE_SENSOR',
  '0007': 'FID_SWITCH_ACTUATOR',
  '0008': 'FID_SHUTTER_ACTUATOR_SIMPLE',
  '0009': 'FID_SHUTTER_ACTUATOR',
  '000A': 'FID_ROOM_TEMPERATURE_CONTROLLER_MASTER_WITH_FAN',
  '000B': 'FID_ROOM_TEMPERATURE_CONTROLLER_SLAVE',
  '000C': 'FID_WIND_ALARM_SENSOR',
  '000D': 'FID_FROST_ALARM_SENSOR',
  '000E': 'FID_RAIN_ALARM_SENSOR',
  '000F': 'FID_WINDOW_DOOR_SENSOR',
  '0011': 'FID_MOVEMENT_DETECTOR',
  '0012': 'FID_DIMMING_ACTUATOR',
  '0014': 'FID_DIMMING_ACTUATOR_TYPE0',
  '001A': 'FID_DOOR_OPENER_ACTUATOR',
  '001B': 'FID_PROXY',
  '001C': 'FID_MOVEMENT_DETECTOR_TYPE2',
  '001E': 'FID_WINDOW_DOOR_POSITION_SENSOR',
  '0023': 'FID_ROOM_TEMPERATURE_CONTROLLER_MASTER_WITHOUT_FAN',
  '0027': 'FID_HEATING_ACTUATOR',
  '0028': 'FID_COOLING_ACTUATOR',
  '0029': 'FID_HEATING_COOLING_ACTUATOR',
  '002E': 'FID_RGB_W_ACTUATOR',
  '002F': 'FID_RGB_ACTUATOR',
  '003E': 'FID_RADIATOR_ACTUATOR_MASTER',
  '003F': 'FID_RADIATOR_ACTUATOR_SLAVE',
  '0040': 'FID_RGB_W_HUE_ACTUATOR',
  '0041': 'FID_BRIGHTNESS_SENSOR',
  '0042': 'FID_RAIN_SENSOR',
  '0043': 'FID_TEMPERATURE_SENSOR',
  '0044': 'FID_WIND_SENSOR',
  '0045': 'FID_TRIGGER',
  '0048': 'FID_SCENE_ACTUATOR',
  '005A': 'FID_MEDIA_PLAYER',
  '0061': 'FID_BLIND_ACTUATOR',
  '0062': 'FID_ATTIC_WINDOW_ACTUATOR',
  '0063': 'FID_AWNING_ACTUATOR',
  '0064': 'FID_WINDOW_DOOR_ACTUATOR',
  '0071': 'FID_SMOKE_DETECTOR',
  '0073': 'FID_CO_DETECTOR',
  '007D': 'FID_COLOR_TEMPERATURE_ACTUATOR',
  '007F': 'FID_WEATHER_TEMPERATURE_SENSOR',
  '0080': 'FID_WEATHER_BRIGHTNESS_SENSOR',
  '0082': 'FID_AIR_QUALITY_CO2_SENSOR',
  '0083': 'FID_AIR_QUALITY_HUMIDITY_SENSOR',
  '009A': 'FID_DES_DOOR_OPENER_ACTUATOR',
  '009B': 'FID_DES_AUTOMATIC_DOOR_OPENER_ACTUATOR',
  '009C': 'FID_DES_LIGHT_SWITCH_ACTUATOR',
  '00A4': 'FID_SOLAR_INVERTER',
  '00AD': 'FID_ENERGY_METER',
};

// Official ABB free@home Pairing IDs (decimal)
export const PAIRING = {
  AL_SWITCH_ON_OFF: 1,
  AL_TIMED_START_STOP: 2,
  AL_FORCED: 3,
  AL_SCENE_CONTROL: 4,
  AL_TIMED_MOVEMENT: 6,
  AL_TIMED_PRESENCE: 7,
  AL_RELATIVE_SET_VALUE_CONTROL: 16,
  AL_ABSOLUTE_SET_VALUE_CONTROL: 17,
  AL_NIGHT: 18,
  AL_COLOR_TEMPERATURE: 22,
  AL_MOVE_UP_DOWN: 32,
  AL_STOP_STEP_UP_DOWN: 33,
  AL_SET_ABSOLUTE_POSITION_BLINDS_PERCENTAGE: 35,
  AL_SET_ABSOLUTE_POSITION_SLATS_PERCENTAGE: 36,
  AL_WIND_ALARM: 37,
  AL_FROST_ALARM: 38,
  AL_RAIN_ALARM: 39,
  AL_ACTUATING_VALUE_HEATING: 48,
  AL_MEASURED_TEMPERATURE_IN: 49,
  AL_ACTUATING_VALUE_COOLING: 50,
  AL_SET_POINT_TEMPERATURE: 51,
  AL_WINDOW_DOOR: 53,
  AL_CONTROLLER_ON_OFF: 56,
  AL_ECO_ON_OFF: 58,
  AL_CONTROLLER_ON_OFF_REQUEST: 66,
  AL_ABSOLUTE_SET_POINT_REQUEST: 320,
  AL_INFO_ON_OFF: 256,
  AL_INFO_FORCE: 257,
  AL_INFO_ACTUAL_DIMMING_VALUE: 272,
  AL_INFO_ERROR: 273,
  AL_SYSAP_INFO_ACTUAL_DIMMING_VALUE: 277,
  AL_INFO_COLOR_TEMPERATURE: 280,
  AL_INFO_MOVE_UP_DOWN: 288,
  AL_INFO_ACTUAL_POSITION_BLINDS: 289,
  AL_INFO_ACTUAL_POSITION_SLATS: 292,
  AL_MEASURED_TEMPERATURE: 304,
  AL_INFO_VALUE_HEATING: 305,
  AL_INFO_VALUE_COOLING: 306,
  AL_INFO_CONTROLLER_ON_OFF: 308,
  AL_INFO_STATE_INDICATION: 309,
  AL_INFO_ABSOLUTE_SET_POINT: 320,
  AL_INFO_SET_POINT_TEMPERATURE: 51,
  AL_OUTDOOR_TEMPERATURE: 1018,
  AL_OUTDOOR_TEMPERATURE_ALT: 1017,
  AL_BRIGHTNESS_LEVEL: 1027,
  AL_BRIGHTNESS_ALARM: 1026,
  AL_WIND_SPEED: 1028,
} as const;

export const PAIRING_NAMES: Record<number, string> = {
  1: 'AL_SWITCH_ON_OFF',
  2: 'AL_TIMED_START_STOP',
  3: 'AL_FORCED',
  4: 'AL_SCENE_CONTROL',
  6: 'AL_TIMED_MOVEMENT',
  7: 'AL_TIMED_PRESENCE',
  16: 'AL_RELATIVE_SET_VALUE_CONTROL',
  17: 'AL_ABSOLUTE_SET_VALUE_CONTROL',
  18: 'AL_NIGHT',
  22: 'AL_COLOR_TEMPERATURE',
  32: 'AL_MOVE_UP_DOWN',
  33: 'AL_STOP_STEP_UP_DOWN',
  35: 'AL_SET_ABSOLUTE_POSITION_BLINDS_PERCENTAGE',
  36: 'AL_SET_ABSOLUTE_POSITION_SLATS_PERCENTAGE',
  37: 'AL_WIND_ALARM',
  38: 'AL_FROST_ALARM',
  39: 'AL_RAIN_ALARM',
  48: 'AL_ACTUATING_VALUE_HEATING',
  49: 'AL_MEASURED_TEMPERATURE',
  50: 'AL_ACTUATING_VALUE_COOLING',
  51: 'AL_SET_POINT_TEMPERATURE',
  52: 'AL_RELATIVE_SET_POINT_TEMPERATURE',
  53: 'AL_WINDOW_DOOR',
  54: 'AL_STATE_INDICATION',
  56: 'AL_CONTROLLER_ON_OFF',
  58: 'AL_ECO_ON_OFF',
  66: 'AL_CONTROLLER_ON_OFF_REQUEST',
  256: 'AL_INFO_ON_OFF',
  257: 'AL_INFO_FORCE',
  272: 'AL_INFO_ACTUAL_DIMMING_VALUE',
  273: 'AL_INFO_ERROR',
  277: 'AL_SYSAP_INFO_ACTUAL_DIMMING_VALUE',
  280: 'AL_INFO_COLOR_TEMPERATURE',
  288: 'AL_INFO_MOVE_UP_DOWN',
  289: 'AL_INFO_ACTUAL_POSITION_BLINDS',
  292: 'AL_INFO_ACTUAL_POSITION_SLATS',
  304: 'AL_MEASURED_TEMPERATURE',
  305: 'AL_INFO_VALUE_HEATING',
  306: 'AL_INFO_VALUE_COOLING',
  308: 'AL_INFO_CONTROLLER_ON_OFF',
  309: 'AL_INFO_STATE_INDICATION',
  320: 'AL_INFO_SET_POINT_TEMPERATURE',
  1017: 'AL_OUTDOOR_TEMPERATURE_ALT',
  1018: 'AL_OUTDOOR_TEMPERATURE',
  1026: 'AL_BRIGHTNESS_ALARM',
  1027: 'AL_BRIGHTNESS_LEVEL',
  1028: 'AL_WIND_SPEED',
};

const SWITCH_FIDS = new Set(['0007', '001A', '009A', '009B', '009C']);
const FAN_FIDS = new Set(['006E']);
const DIMMER_FIDS = new Set(['0012', '0014', '002E', '002F', '0040', '007D']);
const COVER_FIDS = new Set(['0008', '0009', '0061', '0062', '0063', '0064']);
const THERMOSTAT_FIDS = new Set(['000A', '0023', '003E']);
const VALVE_ACTUATOR_FIDS = new Set(['000B', '0027', '0028', '0029', '003F']);
const CONTACT_FIDS = new Set(['000F', '001E']);
const MOTION_FIDS = new Set(['0011', '001C']);
const TEMP_SENSOR_FIDS = new Set(['0043', '007F']);
const BRIGHTNESS_SENSOR_FIDS = new Set(['0041', '0080']);
const WALL_SENSOR_ONLY_FIDS = new Set(['0000', '0001', '0002', '0003', '0004', '0005', '0006', '0045', '0048']);

// free@home channel selectedIcon (normalized lowercase hex without leading zeros) -> label & Matter hint
export const ICON_CATALOG: Record<string, { label: string; matterHint?: MatterDeviceType }> = {
  '1': { label: 'Lamp / Light', matterHint: 'light' },
  '3': { label: 'Blind / Shutter' },
  '4': { label: 'Brightness Sensor' },
  '7': { label: 'Heating Valve' },
  a: { label: 'Socket / Outlet', matterHint: 'outlet' },
  b: { label: 'Switched Outlet / Appliance', matterHint: 'outlet' },
  '10': { label: 'Temperature Sensor' },
  '21': { label: 'Room Thermostat' },
  '32': { label: 'Wind Sensor' },
  '51': { label: 'Window / Door Contact' },
  '6a': { label: 'Hue / Color Light', matterHint: 'light' },
  '93': { label: 'Rain Sensor' },
  '105': { label: 'Roof Window / Skylight' },
  '148': { label: 'Pump', matterHint: 'pump' },
  f5: { label: 'Extractor Hood / Fan', matterHint: 'fan' },
};

export function normalizeSelectedIcon(raw?: string): string {
  if (!raw) return '';
  const cleaned = String(raw).trim().replace(/^0x/i, '').replace(/^0+/, '').toLowerCase();
  return cleaned || (raw.trim() ? '0' : '');
}

export function getSelectedIconLabel(icon: string): string {
  if (!icon) return '';
  return ICON_CATALOG[icon]?.label ?? `Icon 0x${icon.toUpperCase()}`;
}

export function normalizeFunctionId(raw?: string): string {
  if (!raw) return '0000';
  const cleaned = raw.trim().replace(/^0x/i, '').toUpperCase();
  return cleaned.padStart(4, '0');
}

function findDp(
  datapoints: Record<string, { pairingID: number; value?: string }> | undefined,
  candidatePairingIds: number[],
): string | undefined {
  if (!datapoints) return undefined;
  for (const targetPid of candidatePairingIds) {
    for (const [dpId, dp] of Object.entries(datapoints)) {
      if (Number(dp.pairingID) === targetPid) {
        return dpId;
      }
    }
  }
  return undefined;
}

export function extractBindings(channel: RawChannel): ChannelDatapointBindings {
  const ins = channel.inputs;
  const outs = channel.outputs;
  return {
    switchInput: findDp(ins, [PAIRING.AL_SWITCH_ON_OFF, PAIRING.AL_TIMED_START_STOP]),
    switchOutput: findDp(outs, [PAIRING.AL_INFO_ON_OFF, PAIRING.AL_SWITCH_ON_OFF]),
    dimLevelInput: findDp(ins, [PAIRING.AL_ABSOLUTE_SET_VALUE_CONTROL]),
    dimLevelOutput: findDp(outs, [PAIRING.AL_INFO_ACTUAL_DIMMING_VALUE, PAIRING.AL_SYSAP_INFO_ACTUAL_DIMMING_VALUE]),
    colorTempInput: findDp(ins, [PAIRING.AL_COLOR_TEMPERATURE]),
    colorTempOutput: findDp(outs, [PAIRING.AL_INFO_COLOR_TEMPERATURE]),
    blindMoveInput: findDp(ins, [PAIRING.AL_MOVE_UP_DOWN]),
    blindStopInput: findDp(ins, [PAIRING.AL_STOP_STEP_UP_DOWN]),
    blindPositionInput: findDp(ins, [PAIRING.AL_SET_ABSOLUTE_POSITION_BLINDS_PERCENTAGE]),
    blindPositionOutput: findDp(outs, [PAIRING.AL_INFO_ACTUAL_POSITION_BLINDS]),
    slatPositionInput: findDp(ins, [PAIRING.AL_SET_ABSOLUTE_POSITION_SLATS_PERCENTAGE]),
    slatPositionOutput: findDp(outs, [PAIRING.AL_INFO_ACTUAL_POSITION_SLATS]),
    thermostatMeasuredTempOutput: findDp(outs, [PAIRING.AL_MEASURED_TEMPERATURE, PAIRING.AL_MEASURED_TEMPERATURE_IN]),
    thermostatSetpointInput: findDp(ins, [PAIRING.AL_ABSOLUTE_SET_POINT_REQUEST, PAIRING.AL_SET_POINT_TEMPERATURE]),
    thermostatSetpointOutput: findDp(outs, [PAIRING.AL_INFO_ABSOLUTE_SET_POINT, PAIRING.AL_SET_POINT_TEMPERATURE]),
    thermostatOnOffInput: findDp(ins, [PAIRING.AL_CONTROLLER_ON_OFF_REQUEST, PAIRING.AL_CONTROLLER_ON_OFF]),
    thermostatOnOffOutput: findDp(outs, [PAIRING.AL_INFO_CONTROLLER_ON_OFF, PAIRING.AL_CONTROLLER_ON_OFF]),
    thermostatHeatingDemandOutput: findDp(outs, [PAIRING.AL_INFO_VALUE_HEATING]),
    valveInput: findDp(ins, [PAIRING.AL_ACTUATING_VALUE_HEATING, PAIRING.AL_ACTUATING_VALUE_COOLING]),
    valveOutput: findDp(outs, [PAIRING.AL_INFO_VALUE_HEATING, PAIRING.AL_INFO_VALUE_COOLING]),
    contactOutput: findDp(outs, [PAIRING.AL_WINDOW_DOOR]),
    motionOutput: findDp(outs, [PAIRING.AL_TIMED_MOVEMENT, PAIRING.AL_TIMED_PRESENCE]),
    temperatureOutput: findDp(outs, [
      PAIRING.AL_OUTDOOR_TEMPERATURE,
      PAIRING.AL_OUTDOOR_TEMPERATURE_ALT,
      PAIRING.AL_MEASURED_TEMPERATURE,
      PAIRING.AL_MEASURED_TEMPERATURE_IN,
    ]),
    illuminanceOutput: findDp(outs, [PAIRING.AL_BRIGHTNESS_LEVEL]),
  };
}

export function classifyChannel(
  functionId: string,
  bindings: ChannelDatapointBindings,
  selectedIcon = '',
): {
  category: DiscoveredChannel['category'];
  detectedType: MatterDeviceType;
  allowedTypes: MatterDeviceType[];
  reason: string;
} {
  // 1. Explicit wall-switch / scene rocker sensors (not actuators)
  if (WALL_SENSOR_ONLY_FIDS.has(functionId) && !bindings.switchInput && !bindings.dimLevelInput && !bindings.blindMoveInput) {
    return {
      category: 'non_actuator',
      detectedType: 'excluded',
      allowedTypes: ['excluded'],
      reason: `Wall button / sensor channel (${FUNCTION_NAMES[functionId] ?? functionId}) — no controllable actuator`,
    };
  }

  // 1b. Heating/cooling PWM valve actuators & slave RTCs (driven by master RTC, not user-facing thermostats)
  if (VALVE_ACTUATOR_FIDS.has(functionId)) {
    const allowed: MatterDeviceType[] = ['excluded'];
    if (bindings.valveInput || bindings.switchInput) allowed.push('pump', 'switch', 'outlet');
    if (bindings.thermostatMeasuredTempOutput) allowed.push('temperature_sensor');
    return {
      category: 'non_actuator',
      detectedType: 'excluded',
      allowedTypes: allowed,
      reason: `Heating/cooling PWM valve actuator (${FUNCTION_NAMES[functionId] ?? functionId}) — driven by Room Temperature Controller (reassignable to pump/switch)`,
    };
  }

  // 2. Dimming actuators (by FID or by presence of dim level input/output)
  if (DIMMER_FIDS.has(functionId) || (bindings.dimLevelInput && bindings.switchInput)) {
    return {
      category: 'actuator',
      detectedType: 'dimmable_light',
      allowedTypes: ['dimmable_light', 'light', 'outlet', 'switch', 'pump', 'fan', 'excluded'],
      reason: `Dimming actuator (${FUNCTION_NAMES[functionId] ?? functionId})`,
    };
  }

  // 3. Blinds / shutters / awnings / attic windows
  if (COVER_FIDS.has(functionId) || bindings.blindPositionInput || bindings.blindMoveInput) {
    return {
      category: 'actuator',
      detectedType: 'window_covering',
      allowedTypes: ['window_covering', 'excluded'],
      reason: `Shading / cover actuator (${FUNCTION_NAMES[functionId] ?? functionId})`,
    };
  }

  // 4. Room temperature controllers / thermostats
  if (
    THERMOSTAT_FIDS.has(functionId) ||
    (bindings.thermostatMeasuredTempOutput && bindings.thermostatSetpointInput)
  ) {
    return {
      category: 'controller',
      detectedType: 'thermostat',
      allowedTypes: ['thermostat', 'temperature_sensor', 'excluded'],
      reason: `Climate / room temperature controller (${FUNCTION_NAMES[functionId] ?? functionId})`,
    };
  }

  // 5. Switch / fan / outlet / pump actuators (use free@home selectedIcon to infer outlet/pump/fan vs light!)
  if (FAN_FIDS.has(functionId) && (bindings.switchInput || bindings.dimLevelInput)) {
    return {
      category: 'actuator',
      detectedType: 'fan',
      allowedTypes: ['fan', 'switch', 'outlet', 'light', 'excluded'],
      reason: `Extractor hood / fan actuator (${FUNCTION_NAMES[functionId] ?? `FID 0x${functionId}`})`,
    };
  }

  if (SWITCH_FIDS.has(functionId) || (bindings.switchInput && bindings.switchOutput)) {
    const iconEntry = selectedIcon ? ICON_CATALOG[selectedIcon] : undefined;
    const inferred: MatterDeviceType =
      iconEntry?.matterHint && ['light', 'outlet', 'switch', 'pump', 'fan'].includes(iconEntry.matterHint)
        ? iconEntry.matterHint
        : 'light';
    const iconNote = iconEntry ? `, free@home icon: ${iconEntry.label}` : '';
    return {
      category: 'actuator',
      detectedType: inferred,
      allowedTypes: ['light', 'outlet', 'switch', 'pump', 'fan', 'excluded'],
      reason: `Binary switch actuator (${FUNCTION_NAMES[functionId] ?? functionId}${iconNote}) — reassignable`,
    };
  }

  // 6. Window / door contact sensors
  if (CONTACT_FIDS.has(functionId) || bindings.contactOutput) {
    return {
      category: 'sensor',
      detectedType: 'contact_sensor',
      allowedTypes: ['contact_sensor', 'excluded'],
      reason: `Window / door contact sensor (${FUNCTION_NAMES[functionId] ?? functionId})`,
    };
  }

  // 7. Movement / presence detectors
  if (MOTION_FIDS.has(functionId) || bindings.motionOutput) {
    return {
      category: 'sensor',
      detectedType: 'occupancy_sensor',
      allowedTypes: ['occupancy_sensor', 'excluded'],
      reason: `Movement / presence detector (${FUNCTION_NAMES[functionId] ?? functionId})`,
    };
  }

  // 8. Temperature sensors (weather station / standalone)
  if (TEMP_SENSOR_FIDS.has(functionId) || bindings.temperatureOutput) {
    return {
      category: 'sensor',
      detectedType: 'temperature_sensor',
      allowedTypes: ['temperature_sensor', 'excluded'],
      reason: `Temperature sensor (${FUNCTION_NAMES[functionId] ?? functionId})`,
    };
  }

  // 9. Brightness / illuminance sensors
  if (BRIGHTNESS_SENSOR_FIDS.has(functionId) || bindings.illuminanceOutput) {
    return {
      category: 'sensor',
      detectedType: 'illuminance_sensor',
      allowedTypes: ['illuminance_sensor', 'excluded'],
      reason: `Brightness / lux sensor (${FUNCTION_NAMES[functionId] ?? functionId})`,
    };
  }

  // 10. Fallback: any channel that still has a controllable switch input
  if (bindings.switchInput) {
    return {
      category: 'actuator',
      detectedType: 'switch',
      allowedTypes: ['switch', 'outlet', 'light', 'pump', 'fan', 'excluded'],
      reason: `Generic switchable channel (${FUNCTION_NAMES[functionId] ?? `FID 0x${functionId}`})`,
    };
  }

  return {
    category: 'non_actuator',
    detectedType: 'excluded',
    allowedTypes: ['excluded'],
    reason: `Unsupported / auxiliary channel (${FUNCTION_NAMES[functionId] ?? `FID 0x${functionId}`})`,
  };
}

export function buildDatapointInfoList(channel: RawChannel): DatapointInfo[] {
  const list: DatapointInfo[] = [];
  for (const [id, dp] of Object.entries(channel.inputs ?? {})) {
    const pid = Number(dp.pairingID);
    list.push({
      id,
      direction: 'input',
      pairingId: pid,
      pairingName: PAIRING_NAMES[pid] ?? `PID_${pid}`,
      value: dp.value ?? '',
    });
  }
  for (const [id, dp] of Object.entries(channel.outputs ?? {})) {
    const pid = Number(dp.pairingID);
    list.push({
      id,
      direction: 'output',
      pairingId: pid,
      pairingName: PAIRING_NAMES[pid] ?? `PID_${pid}`,
      value: dp.value ?? '',
    });
  }
  return list;
}

export function extractInitialState(channel: RawChannel, bindings: ChannelDatapointBindings): ChannelState {
  const outs = channel.outputs ?? {};
  const ins = channel.inputs ?? {};
  const readVal = (dpId?: string): string | undefined => {
    if (!dpId) return undefined;
    return outs[dpId]?.value ?? ins[dpId]?.value;
  };

  const state: ChannelState = {
    lastUpdated: new Date().toISOString(),
  };

  const sw = readVal(bindings.switchOutput) ?? readVal(bindings.switchInput);
  if (sw !== undefined && sw !== '') {
    state.on = sw === '1' || sw.toLowerCase() === 'true';
  } else if (bindings.valveOutput || bindings.valveInput) {
    const vRaw = readVal(bindings.valveOutput) ?? readVal(bindings.valveInput);
    if (vRaw !== undefined && vRaw !== '') {
      const n = Number.parseFloat(vRaw);
      if (Number.isFinite(n)) {
        state.on = n > 0;
        state.heatingDemand = Math.max(0, Math.min(100, Math.round(n)));
      }
    }
  }

  const dim = readVal(bindings.dimLevelOutput) ?? readVal(bindings.dimLevelInput);
  if (dim !== undefined && dim !== '') {
    const n = Number.parseFloat(dim);
    if (Number.isFinite(n)) state.brightness = Math.max(0, Math.min(100, Math.round(n)));
  }

  const pos = readVal(bindings.blindPositionOutput) ?? readVal(bindings.blindPositionInput);
  if (pos !== undefined && pos !== '') {
    const n = Number.parseFloat(pos);
    if (Number.isFinite(n)) state.position = Math.max(0, Math.min(100, Math.round(n)));
  }

  const slat = readVal(bindings.slatPositionOutput) ?? readVal(bindings.slatPositionInput);
  if (slat !== undefined && slat !== '') {
    const n = Number.parseFloat(slat);
    if (Number.isFinite(n)) state.slatPosition = Math.max(0, Math.min(100, Math.round(n)));
  }

  const temp = readVal(bindings.thermostatMeasuredTempOutput) ?? readVal(bindings.temperatureOutput);
  if (temp !== undefined && temp !== '') {
    const n = Number.parseFloat(temp);
    if (Number.isFinite(n)) state.measuredTemperature = n;
  }

  const sp = readVal(bindings.thermostatSetpointOutput) ?? readVal(bindings.thermostatSetpointInput);
  if (sp !== undefined && sp !== '') {
    const n = Number.parseFloat(sp);
    if (Number.isFinite(n)) state.targetTemperature = n;
  }

  const thOn = readVal(bindings.thermostatOnOffOutput) ?? readVal(bindings.thermostatOnOffInput);
  if (thOn !== undefined && thOn !== '') {
    state.thermostatEnabled = thOn === '1' || thOn.toLowerCase() === 'true';
  }

  const heat = readVal(bindings.thermostatHeatingDemandOutput);
  if (heat !== undefined && heat !== '') {
    const n = Number.parseFloat(heat);
    if (Number.isFinite(n)) state.heatingDemand = Math.max(0, Math.min(100, Math.round(n)));
  }

  const contact = readVal(bindings.contactOutput);
  if (contact !== undefined && contact !== '') {
    state.contactOpen = contact === '1' || contact.toLowerCase() === 'true';
  }

  const motion = readVal(bindings.motionOutput);
  if (motion !== undefined && motion !== '') {
    state.motionDetected = motion === '1' || motion.toLowerCase() === 'true';
  }

  const lux = readVal(bindings.illuminanceOutput);
  if (lux !== undefined && lux !== '') {
    const n = Number.parseFloat(lux);
    if (Number.isFinite(n)) state.illuminanceLux = Math.max(0, n);
  }

  return state;
}

export function parseConfigurationTree(configJson: RawConfigurationResponse): {
  sysapUuid: string;
  sysapName: string;
  channels: DiscoveredChannel[];
  initialStates: Map<string, ChannelState>;
} {
  const entries = Object.entries(configJson);
  if (entries.length === 0) {
    return {
      sysapUuid: '00000000-0000-0000-0000-000000000000',
      sysapName: 'free@home SysAP',
      channels: [],
      initialStates: new Map(),
    };
  }

  const [sysapUuid, tree] = entries[0];
  const sysapName = tree.sysapName || 'free@home SysAP';

  // Map floorId -> floorName and "floorId:roomId" -> roomName
  const floorNames = new Map<string, string>();
  const roomNames = new Map<string, string>();
  for (const [floorId, floor] of Object.entries(tree.floorplan?.floors ?? {})) {
    if (floor.name) floorNames.set(floorId, floor.name);
    for (const [roomId, room] of Object.entries(floor.rooms ?? {})) {
      if (room.name) {
        roomNames.set(`${floorId}:${roomId}`, room.name);
        if (!roomNames.has(roomId)) roomNames.set(roomId, room.name);
      }
    }
  }

  const channels: DiscoveredChannel[] = [];
  const initialStates = new Map<string, ChannelState>();

  for (const [serial, rawDevice] of Object.entries(tree.devices ?? {})) {
    const device: RawDevice = rawDevice ?? {};
    const deviceDisplayName = (device.displayName ?? '').trim() || serial;

    for (const [channelId, rawChannel] of Object.entries(device.channels ?? {})) {
      if (!rawChannel) continue;
      const functionId = normalizeFunctionId(rawChannel.functionID);
      const functionName = FUNCTION_NAMES[functionId] ?? `FID_0x${functionId}`;
      const selectedIcon = normalizeSelectedIcon(rawChannel.selectedIcon);
      const selectedIconLabel = getSelectedIconLabel(selectedIcon);
      const bindings = extractBindings(rawChannel);
      const classification = classifyChannel(functionId, bindings, selectedIcon);

      const floorId = rawChannel.floor || device.floor || '';
      const roomId = rawChannel.room || device.room || '';
      const floorName = floorNames.get(floorId) ?? '';
      const roomName = roomNames.get(`${floorId}:${roomId}`) ?? roomNames.get(roomId) ?? '';

      const channelDisplayName = (rawChannel.displayName ?? '').trim();
      let defaultName = channelDisplayName || deviceDisplayName;
      if (roomName && !defaultName.toLowerCase().includes(roomName.toLowerCase())) {
        defaultName = `${roomName} ${defaultName}`;
      }

      const key = `${serial}/${channelId}`;
      channels.push({
        key,
        serial,
        channelId,
        deviceInterface: (device.interface ?? '').trim(),
        deviceDisplayName,
        channelDisplayName: channelDisplayName || deviceDisplayName,
        defaultName,
        floorName,
        roomName,
        functionId,
        functionName,
        selectedIcon,
        selectedIconLabel,
        category: classification.category,
        detectedType: classification.detectedType,
        allowedTypes: classification.allowedTypes,
        reason: classification.reason,
        unresponsive: Boolean(device.unresponsive),
        defect: Boolean(device.defect),
        bindings,
        datapoints: buildDatapointInfoList(rawChannel),
      });

      initialStates.set(key, extractInitialState(rawChannel, bindings));
    }
  }

  channels.sort((a, b) => {
    const roomCmp = (a.roomName || 'zzz').localeCompare(b.roomName || 'zzz');
    if (roomCmp !== 0) return roomCmp;
    return a.defaultName.localeCompare(b.defaultName);
  });

  return { sysapUuid, sysapName, channels, initialStates };
}
