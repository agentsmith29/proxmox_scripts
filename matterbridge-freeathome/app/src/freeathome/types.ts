import type { MatterDeviceType } from '../config.js';

export interface RawDatapoint {
  pairingID: number;
  value?: string;
}

export interface RawChannel {
  displayName?: string;
  functionID?: string;
  selectedIcon?: string;
  floor?: string;
  room?: string;
  inputs?: Record<string, RawDatapoint>;
  outputs?: Record<string, RawDatapoint>;
  parameters?: Record<string, unknown>;
}

export interface RawDevice {
  displayName?: string;
  room?: string;
  floor?: string;
  interface?: string;
  nativeId?: string;
  unresponsive?: boolean;
  defect?: boolean;
  channels?: Record<string, RawChannel>;
}

export interface RawRoom {
  name?: string;
}

export interface RawFloor {
  name?: string;
  rooms?: Record<string, RawRoom>;
}

export interface RawSysApTree {
  sysapName?: string;
  floorplan?: {
    floors?: Record<string, RawFloor>;
  };
  devices?: Record<string, RawDevice>;
}

export type RawConfigurationResponse = Record<string, RawSysApTree>;

export interface RawWebSocketMessage {
  [sysapUuid: string]: {
    datapoints?: Record<string, string>;
    devices?: Record<string, unknown>;
    devicesAdded?: string[];
    devicesRemoved?: string[];
    scenesTriggered?: Record<string, unknown>;
    configDirty?: string | boolean;
  };
}

export interface DatapointInfo {
  id: string;
  direction: 'input' | 'output';
  pairingId: number;
  pairingName: string;
  value: string;
}

export interface ChannelDatapointBindings {
  switchInput?: string;
  switchOutput?: string;
  dimLevelInput?: string;
  dimLevelOutput?: string;
  colorTempInput?: string;
  colorTempOutput?: string;
  blindMoveInput?: string;
  blindStopInput?: string;
  blindPositionInput?: string;
  blindPositionOutput?: string;
  slatPositionInput?: string;
  slatPositionOutput?: string;
  thermostatMeasuredTempOutput?: string;
  thermostatSetpointInput?: string;
  thermostatSetpointOutput?: string;
  thermostatOnOffInput?: string;
  thermostatOnOffOutput?: string;
  thermostatHeatingDemandOutput?: string;
  valveInput?: string;
  valveOutput?: string;
  contactOutput?: string;
  motionOutput?: string;
  temperatureOutput?: string;
  illuminanceOutput?: string;
}

export interface DiscoveredChannel {
  /** Stable unique identifier: "<serial>/<channelId>" */
  key: string;
  serial: string;
  channelId: string;
  deviceInterface: string;
  deviceDisplayName: string;
  channelDisplayName: string;
  defaultName: string;
  floorName: string;
  roomName: string;
  functionId: string;
  functionName: string;
  selectedIcon: string;
  selectedIconLabel: string;
  category: 'actuator' | 'sensor' | 'controller' | 'non_actuator';
  detectedType: MatterDeviceType;
  allowedTypes: MatterDeviceType[];
  reason: string;
  unresponsive: boolean;
  defect: boolean;
  bindings: ChannelDatapointBindings;
  datapoints: DatapointInfo[];
}

export interface ChannelState {
  on?: boolean;
  brightness?: number; // 0..100
  position?: number; // 0..100 (0 = open/top, 100 = closed/bottom in free@home)
  slatPosition?: number; // 0..100
  measuredTemperature?: number; // °C
  targetTemperature?: number; // °C
  thermostatEnabled?: boolean;
  heatingDemand?: number; // 0..100
  contactOpen?: boolean;
  motionDetected?: boolean;
  illuminanceLux?: number;
  lastUpdated?: string;
}
