import { Endpoint } from '@matter/main';
import {
  BridgedDeviceBasicInformationServer,
  FanControlServer,
  OccupancySensingServer,
  ThermostatServer,
  WindowCoveringServer,
  MovementDirection,
  MovementType,
} from '@matter/main/behaviors';
import { FanControl } from '@matter/main/clusters/fan-control';
import { OccupancySensing } from '@matter/main/clusters/occupancy-sensing';
import { Thermostat } from '@matter/main/clusters/thermostat';
import { WindowCovering } from '@matter/main/clusters/window-covering';
import {
  ContactSensorDevice,
  DimmableLightDevice,
  FanDevice,
  LightSensorDevice,
  OccupancySensorDevice,
  OnOffLightDevice,
  OnOffPlugInUnitDevice,
  TemperatureSensorDevice,
  ThermostatDevice,
  WindowCoveringDevice,
} from '@matter/main/devices';
import crypto from 'node:crypto';
import type { DeviceOverride, MatterDeviceType } from '../config.js';
import type { ChannelState, DiscoveredChannel } from '../freeathome/types.js';
import type { StructuredLogger } from '../logger.js';

export interface BridgeCommandDelegate {
  setOnOff(channelKey: string, on: boolean): Promise<void>;
  setBrightness(channelKey: string, percent: number): Promise<void>;
  setBlindPosition(channelKey: string, percent: number): Promise<void>;
  stopBlind(channelKey: string): Promise<void>;
  setSlatPosition(channelKey: string, percent: number): Promise<void>;
  setThermostatSetpoint(channelKey: string, celsius: number): Promise<void>;
  setThermostatEnabled(channelKey: string, enabled: boolean): Promise<void>;
}

export interface ManagedBridgedEndpoint {
  channelKey: string;
  endpointId: string;
  matterType: Exclude<MatterDeviceType, 'excluded'>;
  displayName: string;
  reachable: boolean;
  endpoint: Endpoint<any>;
  hasTilt: boolean;
  syncingDepth: number;
  pushQueue: Promise<void>;
}

export const PLUG_EQUIVALENT_TYPES: ReadonlyArray<Exclude<MatterDeviceType, 'excluded'>> = [
  'outlet',
  'switch',
  'pump',
];

const PLUG_EQUIVALENT_SET = new Set<string>(PLUG_EQUIVALENT_TYPES);

/**
 * Returns true if two MatterBridge types compile to the exact same Matter device type
 * and cluster structure (e.g., outlet/switch/pump all map to OnOffPlugInUnit 0x010A)
 * so switching between them does not require destroying/recreating the Matter endpoint.
 */
export function isSameMatterClusterType(
  a: Exclude<MatterDeviceType, 'excluded'>,
  b: Exclude<MatterDeviceType, 'excluded'>,
): boolean {
  return a === b || (PLUG_EQUIVALENT_SET.has(a) && PLUG_EQUIVALENT_SET.has(b));
}

const PRODUCT_NAMES: Record<Exclude<MatterDeviceType, 'excluded'>, string> = {
  light: 'free@home Light',
  dimmable_light: 'free@home Dimmable Light',
  outlet: 'free@home Outlet',
  switch: 'free@home Switch',
  pump: 'free@home Pump',
  fan: 'free@home Fan',
  window_covering: 'free@home Cover',
  thermostat: 'free@home Thermostat',
  contact_sensor: 'free@home Contact Sensor',
  temperature_sensor: 'free@home Temp Sensor',
  occupancy_sensor: 'free@home Motion Sensor',
  illuminance_sensor: 'free@home Light Sensor',
};

export function truncateMatterString(input: string, maxLen: number): string {
  const clean = input.trim().replace(/[\r\n\t]+/g, ' ');
  return clean.length <= maxLen ? clean : clean.slice(0, maxLen);
}

export function buildEndpointId(channelKey: string, matterType: MatterDeviceType): string {
  const safe = channelKey.replace(/[^a-zA-Z0-9_-]/g, '_');
  return `fah_${safe}_${matterType}`;
}

export function buildUniqueId(channelKey: string, matterType: MatterDeviceType): string {
  return crypto
    .createHash('sha256')
    .update(`${channelKey}:${matterType}`)
    .digest('hex')
    .slice(0, 24);
}

export function resolveDisplayName(channel: DiscoveredChannel, override?: DeviceOverride): string {
  if (override?.customName && override.customName.trim()) {
    return truncateMatterString(override.customName, 32);
  }
  return truncateMatterString(channel.defaultName, 32);
}

export function resolveMatterType(channel: DiscoveredChannel, override?: DeviceOverride): MatterDeviceType {
  return override?.matterType ?? channel.detectedType;
}

export function percentToMatterLevel(percent: number): number {
  const clamped = Math.max(0, Math.min(100, percent));
  if (clamped <= 0) return 1;
  return Math.max(1, Math.min(254, Math.round((clamped / 100) * 254)));
}

export function matterLevelToPercent(level: number): number {
  const clamped = Math.max(0, Math.min(254, level));
  if (clamped <= 0) return 0;
  return Math.max(1, Math.min(100, Math.round((clamped / 254) * 100)));
}

export function luxToMatterIlluminance(lux: number): number {
  if (!Number.isFinite(lux) || lux <= 0) return 0;
  return Math.min(0xfffe, Math.max(1, Math.round(10000 * Math.log10(lux) + 1)));
}

export function celsiusToMatterTemp(celsius: number): number {
  return Math.round(celsius * 100);
}

export function matterTempToCelsius(matterTemp: number): number {
  return Math.round((matterTemp / 100) * 2) / 2;
}

export function mapCoverPercent(percent: number, invert?: boolean): number {
  const clamped = Math.max(0, Math.min(100, Math.round(percent)));
  return invert ? 100 - clamped : clamped;
}

function buildBasicInfo(
  channel: DiscoveredChannel,
  matterType: Exclude<MatterDeviceType, 'excluded'>,
  override?: DeviceOverride,
  uniqueIdSeedType?: Exclude<MatterDeviceType, 'excluded'>,
) {
  const displayName = resolveDisplayName(channel, override);
  const room = override?.customRoom || channel.roomName;
  const label = room ? `${channel.functionName} (${room})` : channel.functionName;
  return {
    nodeLabel: displayName,
    vendorName: 'ABB / Busch-Jaeger',
    productName: PRODUCT_NAMES[matterType],
    productLabel: truncateMatterString(label, 64),
    serialNumber: truncateMatterString(`${channel.serial}-${channel.channelId}`, 32),
    uniqueId: buildUniqueId(channel.key, uniqueIdSeedType ?? matterType),
    reachable: !channel.unresponsive && !channel.defect,
  };
}

export function createBridgedEndpoint(
  channel: DiscoveredChannel,
  state: ChannelState | undefined,
  override: DeviceOverride | undefined,
  matterType: Exclude<MatterDeviceType, 'excluded'>,
  delegate: BridgeCommandDelegate,
  logger: StructuredLogger,
  explicitEndpointId?: string,
): ManagedBridgedEndpoint {
  const endpointId = explicitEndpointId ?? buildEndpointId(channel.key, matterType);
  const displayName = resolveDisplayName(channel, override);
  const seedMatch = explicitEndpointId?.match(/_(outlet|switch|pump)$/);
  const uniqueIdSeedType = (seedMatch?.[1] as Exclude<MatterDeviceType, 'excluded'> | undefined) ?? matterType;
  const basicInfo = buildBasicInfo(channel, matterType, override, uniqueIdSeedType);
  const hasTilt = Boolean(channel.bindings.slatPositionInput || channel.bindings.slatPositionOutput);

  const managed: ManagedBridgedEndpoint = {
    channelKey: channel.key,
    endpointId,
    matterType,
    displayName,
    reachable: basicInfo.reachable,
    endpoint: null as unknown as Endpoint<any>,
    hasTilt,
    syncingDepth: 0,
    pushQueue: Promise.resolve(),
  };

  const guardControllerCommand = (context: any): boolean => {
    if (managed.syncingDepth > 0) return false;
    if (context && context.offline === true) return false;
    return true;
  };

  switch (matterType) {
    case 'light':
    case 'outlet':
    case 'switch':
    case 'pump': {
      const endpoint =
        matterType === 'light'
          ? new Endpoint(OnOffLightDevice.with(BridgedDeviceBasicInformationServer), {
              id: endpointId,
              bridgedDeviceBasicInformation: basicInfo,
              onOff: {
                onOff: Boolean(state?.on),
              },
            })
          : new Endpoint(OnOffPlugInUnitDevice.with(BridgedDeviceBasicInformationServer), {
              id: endpointId,
              bridgedDeviceBasicInformation: basicInfo,
              onOff: {
                onOff: Boolean(state?.on),
              },
            });
      endpoint.events.onOff.onOff$Changed.on(async (value: boolean, oldValue: boolean, context: any) => {
        if (!guardControllerCommand(context) || value === oldValue) return;
        logger.info('matter.cmd', `Matter -> free@home [${displayName}] (${matterType}) onOff=${value}`, {
          channelKey: channel.key,
          matterType,
          value,
        });
        try {
          await delegate.setOnOff(channel.key, value);
        } catch (err) {
          logger.error('matter.cmd', `Failed onOff command for ${displayName}: ${err instanceof Error ? err.message : String(err)}`, {
            channelKey: channel.key,
          });
        }
      });
      managed.endpoint = endpoint;
      break;
    }

    case 'dimmable_light': {
      const initialLevel = percentToMatterLevel(state?.brightness ?? (state?.on ? 100 : 1));
      const endpoint = new Endpoint(DimmableLightDevice.with(BridgedDeviceBasicInformationServer), {
        id: endpointId,
        bridgedDeviceBasicInformation: basicInfo,
        onOff: {
          onOff: Boolean(state?.on),
        },
        levelControl: {
          currentLevel: initialLevel,
          minLevel: 1,
          maxLevel: 254,
        },
      });

      let lastLevelCmdAt = 0;

      endpoint.events.levelControl.currentLevel$Changed.on(
        async (value: number | null, oldValue: number | null, context: any) => {
          if (!guardControllerCommand(context) || value === null || value === oldValue) return;
          const pct = matterLevelToPercent(value);
          lastLevelCmdAt = Date.now();
          logger.info('matter.cmd', `Matter -> free@home [${displayName}] brightness=${pct}% (level=${value})`, {
            channelKey: channel.key,
            percent: pct,
            matterLevel: value,
          });
          try {
            await delegate.setBrightness(channel.key, pct);
          } catch (err) {
            logger.error('matter.cmd', `Failed brightness command for ${displayName}: ${err instanceof Error ? err.message : String(err)}`, {
              channelKey: channel.key,
            });
          }
        },
      );

      endpoint.events.onOff.onOff$Changed.on(async (value: boolean, oldValue: boolean, context: any) => {
        if (!guardControllerCommand(context) || value === oldValue) return;
        // If moveToLevelWithOnOff just fired brightness > 0 within 100ms, avoid duplicate turn-on call
        if (value && Date.now() - lastLevelCmdAt < 120) return;
        logger.info('matter.cmd', `Matter -> free@home [${displayName}] (dimmer) onOff=${value}`, {
          channelKey: channel.key,
          value,
        });
        try {
          await delegate.setOnOff(channel.key, value);
        } catch (err) {
          logger.error('matter.cmd', `Failed dimmer onOff for ${displayName}: ${err instanceof Error ? err.message : String(err)}`, {
            channelKey: channel.key,
          });
        }
      });

      managed.endpoint = endpoint;
      break;
    }

    case 'fan': {
      const isVariable = Boolean(channel.bindings.dimLevelInput);
      const initialPct = state?.brightness !== undefined ? state.brightness : state?.on ? 100 : 0;
      const initialMode = initialPct > 0 ? FanControl.FanMode.High : FanControl.FanMode.Off;

      const endpoint = new Endpoint(FanDevice.with(BridgedDeviceBasicInformationServer, FanControlServer), {
        id: endpointId,
        bridgedDeviceBasicInformation: basicInfo,
        fanControl: {
          fanMode: initialMode,
          fanModeSequence: isVariable
            ? FanControl.FanModeSequence.OffLowMedHigh
            : FanControl.FanModeSequence.OffHigh,
          percentSetting: initialPct,
          percentCurrent: initialPct,
        },
      });

      endpoint.events.fanControl.fanMode$Changed.on(async (value: number, oldValue: number, context: any) => {
        if (!guardControllerCommand(context) || value === oldValue) return;
        const on = value !== FanControl.FanMode.Off;
        logger.info('matter.cmd', `Matter -> free@home [${displayName}] (fan) fanMode=${value} (on=${on})`, {
          channelKey: channel.key,
          fanMode: value,
        });
        try {
          if (isVariable) {
            const pct =
              value === FanControl.FanMode.Off
                ? 0
                : value === FanControl.FanMode.Low
                  ? 33
                  : value === FanControl.FanMode.Medium
                    ? 66
                    : 100;
            await delegate.setBrightness(channel.key, pct);
          } else {
            await delegate.setOnOff(channel.key, on);
          }
        } catch (err) {
          logger.error('matter.cmd', `Failed fanMode command for ${displayName}: ${err instanceof Error ? err.message : String(err)}`, {
            channelKey: channel.key,
          });
        }
      });

      endpoint.events.fanControl.percentSetting$Changed.on(
        async (value: number | null, oldValue: number | null, context: any) => {
          if (!guardControllerCommand(context) || value === null || value === oldValue) return;
          logger.info('matter.cmd', `Matter -> free@home [${displayName}] (fan) percentSetting=${value}%`, {
            channelKey: channel.key,
            percent: value,
          });
          try {
            if (isVariable) {
              await delegate.setBrightness(channel.key, value);
            } else {
              await delegate.setOnOff(channel.key, value > 0);
            }
          } catch (err) {
            logger.error('matter.cmd', `Failed fan percentSetting for ${displayName}: ${err instanceof Error ? err.message : String(err)}`, {
              channelKey: channel.key,
            });
          }
        },
      );

      managed.endpoint = endpoint;
      break;
    }

    case 'window_covering': {
      const invert = Boolean(override?.invertPosition);
      const features = hasTilt
        ? ([
            WindowCovering.Feature.Lift,
            WindowCovering.Feature.PositionAwareLift,
            WindowCovering.Feature.Tilt,
            WindowCovering.Feature.PositionAwareTilt,
          ] as const)
        : ([WindowCovering.Feature.Lift, WindowCovering.Feature.PositionAwareLift] as const);

      const BaseWcServer = WindowCoveringServer.with(...features);

      class FreeAtHomeWindowCoveringServer extends BaseWcServer {
        override async handleMovement(
          type: MovementType,
          _reversed: boolean,
          direction: MovementDirection,
          targetPercent100ths?: number,
        ) {
          let targetPct: number;
          if (targetPercent100ths !== undefined) {
            targetPct = Math.round(targetPercent100ths / 100);
          } else if (direction === MovementDirection.Open) {
            targetPct = 0;
          } else {
            targetPct = 100;
          }

          const fahPct = mapCoverPercent(targetPct, invert);
          if (type === MovementType.Tilt && hasTilt) {
            logger.info('matter.cmd', `Matter -> free@home [${displayName}] tilt=${fahPct}% (matter=${targetPct}%)`, {
              channelKey: channel.key,
              fahPct,
              targetPct,
            });
            await delegate.setSlatPosition(channel.key, fahPct);
            const pos100 = Math.max(0, Math.min(10000, targetPct * 100));
            (this.state as any).currentPositionTiltPercent100ths = pos100;
            (this.state as any).targetPositionTiltPercent100ths = pos100;
          } else {
            logger.info('matter.cmd', `Matter -> free@home [${displayName}] lift=${fahPct}% (matter=${targetPct}%, invert=${invert})`, {
              channelKey: channel.key,
              fahPct,
              targetPct,
              invert,
            });
            await delegate.setBlindPosition(channel.key, fahPct);
            const pos100 = Math.max(0, Math.min(10000, targetPct * 100));
            (this.state as any).currentPositionLiftPercent100ths = pos100;
            (this.state as any).targetPositionLiftPercent100ths = pos100;
          }
        }

        override async handleStopMovement() {
          logger.info('matter.cmd', `Matter -> free@home [${displayName}] stopMotion`, {
            channelKey: channel.key,
          });
          await delegate.stopBlind(channel.key);
          await super.handleStopMovement();
        }
      }

      const initialLift = mapCoverPercent(state?.position ?? 0, invert) * 100;
      const initialTilt = mapCoverPercent(state?.slatPosition ?? 0, invert) * 100;
      const wcState: Record<string, unknown> = {
        type: hasTilt
          ? WindowCovering.WindowCoveringType.TiltBlindLift
          : WindowCovering.WindowCoveringType.Rollershade,
        endProductType: hasTilt
          ? WindowCovering.EndProductType.ExteriorVenetianBlind
          : WindowCovering.EndProductType.RollerShutter,
        currentPositionLiftPercent100ths: initialLift,
        targetPositionLiftPercent100ths: initialLift,
      };
      if (hasTilt) {
        wcState.currentPositionTiltPercent100ths = initialTilt;
        wcState.targetPositionTiltPercent100ths = initialTilt;
      }

      const endpoint = new Endpoint(
        WindowCoveringDevice.with(BridgedDeviceBasicInformationServer, FreeAtHomeWindowCoveringServer),
        {
          id: endpointId,
          bridgedDeviceBasicInformation: basicInfo,
          windowCovering: wcState as any,
        },
      );
      managed.endpoint = endpoint;
      break;
    }

    case 'thermostat': {
      const HeatingThermostatServer = ThermostatServer.with(Thermostat.Feature.Heating);
      const localTemp = state?.measuredTemperature !== undefined ? celsiusToMatterTemp(state.measuredTemperature) : 2100;
      const setpoint = state?.targetTemperature !== undefined
        ? Math.max(700, Math.min(3000, celsiusToMatterTemp(state.targetTemperature)))
        : 2100;
      const sysMode =
        state?.thermostatEnabled === false ? Thermostat.SystemMode.Off : Thermostat.SystemMode.Heat;

      const endpoint = new Endpoint(
        ThermostatDevice.with(BridgedDeviceBasicInformationServer, HeatingThermostatServer),
        {
          id: endpointId,
          bridgedDeviceBasicInformation: basicInfo,
          thermostat: {
            localTemperature: localTemp,
            occupiedHeatingSetpoint: setpoint,
            absMinHeatSetpointLimit: 500,
            absMaxHeatSetpointLimit: 3500,
            minHeatSetpointLimit: 700,
            maxHeatSetpointLimit: 3000,
            controlSequenceOfOperation: Thermostat.ControlSequenceOfOperation.HeatingOnly,
            systemMode: sysMode,
          },
        },
      );

      endpoint.events.thermostat.occupiedHeatingSetpoint$Changed.on(
        async (value: number, oldValue: number, context: any) => {
          if (!guardControllerCommand(context) || value === oldValue) return;
          const celsius = matterTempToCelsius(value);
          logger.info('matter.cmd', `Matter -> free@home [${displayName}] thermostat setpoint=${celsius}°C`, {
            channelKey: channel.key,
            celsius,
          });
          try {
            await delegate.setThermostatSetpoint(channel.key, celsius);
          } catch (err) {
            logger.error('matter.cmd', `Failed thermostat setpoint for ${displayName}: ${err instanceof Error ? err.message : String(err)}`, {
              channelKey: channel.key,
            });
          }
        },
      );

      endpoint.events.thermostat.systemMode$Changed.on(
        async (value: number, oldValue: number, context: any) => {
          if (!guardControllerCommand(context) || value === oldValue) return;
          const enabled = value !== Thermostat.SystemMode.Off;
          logger.info('matter.cmd', `Matter -> free@home [${displayName}] thermostat systemMode=${value} (enabled=${enabled})`, {
            channelKey: channel.key,
            systemMode: value,
            enabled,
          });
          try {
            await delegate.setThermostatEnabled(channel.key, enabled);
          } catch (err) {
            logger.error('matter.cmd', `Failed thermostat mode for ${displayName}: ${err instanceof Error ? err.message : String(err)}`, {
              channelKey: channel.key,
            });
          }
        },
      );

      managed.endpoint = endpoint;
      break;
    }

    case 'contact_sensor': {
      const open = Boolean(state?.contactOpen);
      const closed = override?.invertContact ? open : !open;
      const endpoint = new Endpoint(ContactSensorDevice.with(BridgedDeviceBasicInformationServer), {
        id: endpointId,
        bridgedDeviceBasicInformation: basicInfo,
        booleanState: {
          stateValue: closed, // Matter ContactSensor: true = closed, false = open
        },
      });
      managed.endpoint = endpoint;
      break;
    }

    case 'temperature_sensor': {
      const measured =
        state?.measuredTemperature !== undefined ? celsiusToMatterTemp(state.measuredTemperature) : null;
      const endpoint = new Endpoint(TemperatureSensorDevice.with(BridgedDeviceBasicInformationServer), {
        id: endpointId,
        bridgedDeviceBasicInformation: basicInfo,
        temperatureMeasurement: {
          measuredValue: measured,
          minMeasuredValue: -4000,
          maxMeasuredValue: 8500,
        },
      });
      managed.endpoint = endpoint;
      break;
    }

    case 'occupancy_sensor': {
      const PirOccupancyServer = OccupancySensingServer.with(OccupancySensing.Feature.PassiveInfrared);
      const endpoint = new Endpoint(
        OccupancySensorDevice.with(BridgedDeviceBasicInformationServer, PirOccupancyServer),
        {
          id: endpointId,
          bridgedDeviceBasicInformation: basicInfo,
          occupancySensing: {
            occupancy: { occupied: Boolean(state?.motionDetected) },
            occupancySensorType: OccupancySensing.OccupancySensorType.Pir,
            occupancySensorTypeBitmap: { pir: true },
          },
        },
      );
      managed.endpoint = endpoint;
      break;
    }

    case 'illuminance_sensor': {
      const measured =
        state?.illuminanceLux !== undefined ? luxToMatterIlluminance(state.illuminanceLux) : 0;
      const endpoint = new Endpoint(LightSensorDevice.with(BridgedDeviceBasicInformationServer), {
        id: endpointId,
        bridgedDeviceBasicInformation: basicInfo,
        illuminanceMeasurement: {
          measuredValue: measured,
          minMeasuredValue: 1,
          maxMeasuredValue: 0xfffe,
        },
      });
      managed.endpoint = endpoint;
      break;
    }
  }

  return managed;
}

export function pushStateToEndpoint(
  managed: ManagedBridgedEndpoint,
  channel: DiscoveredChannel,
  state: ChannelState,
  override: DeviceOverride | undefined,
  logger: StructuredLogger,
): Promise<void> {
  // Serialize per-endpoint state pushes so rapid back-to-back WS frames (e.g. Hue onOff +
  // brightness 1ms apart) never contend on Matter transaction locks or prematurely clear
  // echo-suppression guards, and skip no-op writes to avoid redundant Matter reports.
  const run = async (): Promise<void> => {
    managed.syncingDepth++;
    try {
      const ep = managed.endpoint;
      const curState = (ep.state ?? {}) as Record<string, any>;
      switch (managed.matterType) {
        case 'light':
        case 'outlet':
        case 'switch':
        case 'pump': {
          if (state.on !== undefined && curState.onOff?.onOff !== state.on) {
            await ep.set({ onOff: { onOff: state.on } });
          }
          break;
        }
        case 'dimmable_light': {
          const patch: Record<string, any> = {};
          if (state.on !== undefined && curState.onOff?.onOff !== state.on) {
            patch.onOff = { onOff: state.on };
          }
          if (state.brightness !== undefined && state.brightness > 0) {
            const targetLevel = percentToMatterLevel(state.brightness);
            if (curState.levelControl?.currentLevel !== targetLevel) {
              patch.levelControl = { currentLevel: targetLevel };
            }
          }
          if (Object.keys(patch).length > 0) {
            await ep.set(patch);
          }
          break;
        }
        case 'fan': {
          if (state.brightness !== undefined || state.on !== undefined) {
            const pct = state.brightness !== undefined ? state.brightness : state.on ? 100 : 0;
            const mode =
              pct <= 0
                ? FanControl.FanMode.Off
                : pct <= 40
                  ? FanControl.FanMode.Low
                  : pct <= 75
                    ? FanControl.FanMode.Medium
                    : FanControl.FanMode.High;
            if (
              curState.fanControl?.fanMode !== mode ||
              curState.fanControl?.percentSetting !== pct ||
              curState.fanControl?.percentCurrent !== pct
            ) {
              await ep.set({
                fanControl: {
                  fanMode: mode,
                  percentSetting: pct,
                  percentCurrent: pct,
                },
              });
            }
          }
          break;
        }
        case 'window_covering': {
          const invert = Boolean(override?.invertPosition);
          const wcPatch: Record<string, number> = {};
          if (state.position !== undefined) {
            const lift100 = mapCoverPercent(state.position, invert) * 100;
            if (
              curState.windowCovering?.currentPositionLiftPercent100ths !== lift100 ||
              curState.windowCovering?.targetPositionLiftPercent100ths !== lift100
            ) {
              wcPatch.currentPositionLiftPercent100ths = lift100;
              wcPatch.targetPositionLiftPercent100ths = lift100;
            }
          }
          if (managed.hasTilt && state.slatPosition !== undefined) {
            const tilt100 = mapCoverPercent(state.slatPosition, invert) * 100;
            if (
              curState.windowCovering?.currentPositionTiltPercent100ths !== tilt100 ||
              curState.windowCovering?.targetPositionTiltPercent100ths !== tilt100
            ) {
              wcPatch.currentPositionTiltPercent100ths = tilt100;
              wcPatch.targetPositionTiltPercent100ths = tilt100;
            }
          }
          if (Object.keys(wcPatch).length > 0) {
            await ep.set({ windowCovering: wcPatch });
          }
          break;
        }
        case 'thermostat': {
          const thPatch: Record<string, number> = {};
          if (state.measuredTemperature !== undefined) {
            const tVal = celsiusToMatterTemp(state.measuredTemperature);
            if (curState.thermostat?.localTemperature !== tVal) {
              thPatch.localTemperature = tVal;
            }
          }
          if (state.targetTemperature !== undefined) {
            const spVal = Math.max(700, Math.min(3000, celsiusToMatterTemp(state.targetTemperature)));
            if (curState.thermostat?.occupiedHeatingSetpoint !== spVal) {
              thPatch.occupiedHeatingSetpoint = spVal;
            }
          }
          if (state.thermostatEnabled !== undefined) {
            const sysMode = state.thermostatEnabled
              ? Thermostat.SystemMode.Heat
              : Thermostat.SystemMode.Off;
            if (curState.thermostat?.systemMode !== sysMode) {
              thPatch.systemMode = sysMode;
            }
          }
          if (Object.keys(thPatch).length > 0) {
            await ep.set({ thermostat: thPatch });
          }
          break;
        }
        case 'contact_sensor': {
          if (state.contactOpen !== undefined) {
            const closed = override?.invertContact ? state.contactOpen : !state.contactOpen;
            if (curState.booleanState?.stateValue !== closed) {
              await ep.set({ booleanState: { stateValue: closed } });
            }
          }
          break;
        }
        case 'temperature_sensor': {
          if (state.measuredTemperature !== undefined) {
            const tVal = celsiusToMatterTemp(state.measuredTemperature);
            if (curState.temperatureMeasurement?.measuredValue !== tVal) {
              await ep.set({ temperatureMeasurement: { measuredValue: tVal } });
            }
          }
          break;
        }
        case 'occupancy_sensor': {
          if (state.motionDetected !== undefined) {
            if (Boolean(curState.occupancySensing?.occupancy?.occupied) !== state.motionDetected) {
              await ep.set({
                occupancySensing: {
                  occupancy: { occupied: state.motionDetected },
                },
              });
            }
          }
          break;
        }
        case 'illuminance_sensor': {
          if (state.illuminanceLux !== undefined) {
            const luxVal = luxToMatterIlluminance(state.illuminanceLux);
            if (curState.illuminanceMeasurement?.measuredValue !== luxVal) {
              await ep.set({ illuminanceMeasurement: { measuredValue: luxVal } });
            }
          }
          break;
        }
      }

      // Update reachability & label if changed
      const nextLabel = resolveDisplayName(channel, override);
      const nextReachable = !channel.unresponsive && !channel.defect;
      const basicPatch: Record<string, unknown> = {};
      if (managed.displayName !== nextLabel || curState.bridgedDeviceBasicInformation?.nodeLabel !== nextLabel) {
        basicPatch.nodeLabel = nextLabel;
        managed.displayName = nextLabel;
      }
      const curReachable = curState.bridgedDeviceBasicInformation?.reachable;
      if (curReachable !== nextReachable || managed.reachable !== nextReachable) {
        basicPatch.reachable = nextReachable;
        managed.reachable = nextReachable;
      }
      if (Object.keys(basicPatch).length > 0) {
        await ep.set({ bridgedDeviceBasicInformation: basicPatch });
        if ('reachable' in basicPatch) {
          logger.info(
            'matter.bridge',
            `Updated Matter endpoint #${ep.number} "${managed.displayName}" reachability -> ${nextReachable ? 'ONLINE (reachable)' : 'UNRESPONSIVE (not reachable)'}`,
            { channelKey: channel.key, endpointNumber: ep.number, reachable: nextReachable },
          );
        }
      }
    } catch (err) {
      logger.warn(
        'matter.bridge',
        `Failed pushing state to Matter endpoint ${managed.endpointId}: ${err instanceof Error ? err.message : String(err)}`,
        { channelKey: channel.key, matterType: managed.matterType },
      );
    } finally {
      managed.syncingDepth = Math.max(0, managed.syncingDepth - 1);
    }
  };

  managed.pushQueue = managed.pushQueue.then(run, run);
  return managed.pushQueue;
}
