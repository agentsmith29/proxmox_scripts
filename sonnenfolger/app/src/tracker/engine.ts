import { EventEmitter } from 'node:events';
import type {
  AutomationConfig,
  BlindCalibration,
  ConfigStore,
  HouseSide,
  SeasonId,
  SideSeasonRule,
  SonnenfolgerConfig,
  WeatherCondition,
} from '../config.js';
import type { BlindStateEvent, DiscoveredBlind, FreeAtHomeBlindClient } from '../freeathome/client.js';
import type { StructuredLogger } from '../logger.js';
import {
  type FacadeIncidence,
  type SolarPosition,
  type SunDaySummary,
  computeFacadeIncidence,
  dateAtLocalMinute,
  evaluateCurve,
  getDateIsoInTz,
  getMinuteOfDayInTz,
  getSolarPosition,
  getSunDaySummary,
  normalizeDeg,
} from '../solar/sun.js';
import type { HourlyWeatherPoint, WeatherService, WeatherSnapshot } from '../weather/provider.js';

export type TestWeatherOverride = 'auto' | 'sunny' | 'partly_cloudy' | 'cloudy' | 'rainy';

export interface BlindDecision {
  channelKey: string;
  blindName: string;
  roomName: string;
  sideId: string;
  sideName: string;
  supportsSlatTilt: boolean;
  currentPositionPct: number;
  currentSlatPct: number;
  targetPositionPct: number;
  targetSlatPct: number | null;
  reason: string;
  action:
    | 'apply'
    | 'dry_run'
    | 'skip_deadband'
    | 'skip_cooldown'
    | 'skip_manual_override'
    | 'skip_disabled'
    | 'skip_offline'
    | 'safety_retract';
  manualOverrideUntil: string | null;
  nextUpdateAt: string | null;
}

export interface SideEvaluation {
  sideId: string;
  sideName: string;
  color: string;
  effectiveAzimuthDeg: number;
  enabled: boolean;
  season: SeasonId;
  mode: string;
  slatStrategy: string;
  incidence: FacadeIncidence;
  isSunnyEnough: boolean;
  weatherBlocked: boolean;
  targetPositionPct: number;
  targetSlatPct: number;
  nonSlatTargetPositionPct: number;
  reason: string;
  blinds: BlindDecision[];
}

export interface EvaluationSnapshot {
  evaluatedAt: string;
  dateIso: string;
  minuteOfDay: number;
  activeSeason: SeasonId;
  automationEnabled: boolean;
  dryRun: boolean;
  safetyAlert: {
    active: boolean;
    windAlarm: boolean;
    rainAlarm: boolean;
    frostAlarm: boolean;
    reason: string;
  };
  sun: SolarPosition;
  daySummary: SunDaySummary;
  weatherCondition: WeatherCondition;
  weatherLabel: string;
  sides: SideEvaluation[];
  appliedCount: number;
}

export interface DaySimulationPoint {
  minute: number;
  sunAzimuthDeg: number;
  sunElevationDeg: number;
  clearSkyGhiWm2: number;
  weatherCondition: WeatherCondition;
  cloudCoverPct: number;
  directWm2: number;
  dniWm2: number;
  diffuseWm2: number;
  sides: Record<
    string,
    {
      isSunOnFacade: boolean;
      incidenceAngleDeg: number;
      profileAngleDeg: number;
      effectiveIrradianceWm2: number;
      cutoffSlatPct: number;
      solarGainSlatPct: number;
      targetPositionPct: number;
      targetSlatPct: number;
      nonSlatTargetPositionPct: number;
    }
  >;
}

export interface DaySimulationResult {
  dateIso: string;
  timezone: string;
  season: SeasonId;
  daySummary: SunDaySummary;
  stepMinutes: number;
  points: DaySimulationPoint[];
}

export function resolveActiveSeason(auto: AutomationConfig, date: Date, timeZone: string): SeasonId {
  if (auto.seasonMode !== 'auto') return auto.seasonMode;
  const iso = getDateIsoInTz(date, timeZone);
  const month = Number(iso.slice(5, 7));
  if (auto.summerMonths.includes(month)) return 'summer';
  if (auto.winterMonths.includes(month)) return 'winter';
  return 'transition';
}

export class TrackingEngine extends EventEmitter {
  private configStore: ConfigStore;
  private freeAtHome: FreeAtHomeBlindClient;
  private weatherService: WeatherService;
  private logger: StructuredLogger;

  private timer: NodeJS.Timeout | null = null;
  private lastEvaluation: EvaluationSnapshot | null = null;
  private manualOverrides = new Map<string, number>(); // channelKey -> epoch ms until override expires
  private lastAutoAppliedAt = new Map<string, number>(); // channelKey -> epoch ms of last automated blind movement
  private sideSunStateSince = new Map<string, { sunny: boolean; sinceMs: number }>();

  constructor(options: {
    configStore: ConfigStore;
    freeAtHome: FreeAtHomeBlindClient;
    weatherService: WeatherService;
    logger: StructuredLogger;
  }) {
    super();
    this.setMaxListeners(50);
    this.configStore = options.configStore;
    this.freeAtHome = options.freeAtHome;
    this.weatherService = options.weatherService;
    this.logger = options.logger;

    this.freeAtHome.on('blindChanged', (ev: BlindStateEvent) => {
      const auto = this.configStore.get().automation;
      if (ev.isLikelyManual && auto.manualOverrideMinutes > 0) {
        const untilMs = Date.now() + auto.manualOverrideMinutes * 60_000;
        this.manualOverrides.set(ev.channelKey, untilMs);
        const b = this.freeAtHome.getBlind(ev.channelKey);
        this.logger.info(
          'tracker',
          `Manual override detected on "${b?.name ?? ev.channelKey}" (pos=${ev.positionPct}%, slat=${ev.slatPct}%) — pausing auto-tracking for ${auto.manualOverrideMinutes} min`,
          { channelKey: ev.channelKey, positionPct: ev.positionPct, slatPct: ev.slatPct },
        );
        this.emit('manualOverrideChanged', this.getManualOverrides());
      }
    });
  }

  public getLastEvaluation(): EvaluationSnapshot | null {
    return this.lastEvaluation;
  }

  public getManualOverrides(): Record<string, string> {
    const now = Date.now();
    const out: Record<string, string> = {};
    for (const [k, until] of Array.from(this.manualOverrides.entries())) {
      if (until <= now) this.manualOverrides.delete(k);
      else out[k] = new Date(until).toISOString();
    }
    return out;
  }

  public clearManualOverride(channelKey?: string): void {
    if (channelKey) this.manualOverrides.delete(channelKey);
    else this.manualOverrides.clear();
    this.emit('manualOverrideChanged', this.getManualOverrides());
  }

  public clearUpdateCooldown(channelKey?: string): void {
    if (channelKey) this.lastAutoAppliedAt.delete(channelKey);
    else this.lastAutoAppliedAt.clear();
  }

  private resolveWeatherForEvaluation(params: {
    sun: SolarPosition;
    dateIso: string;
    todayIso: string;
    minuteOfDay: number;
    weatherOverride?: TestWeatherOverride;
    isSimulatedTime: boolean;
  }): {
    weatherCondition: WeatherCondition;
    weatherLabel: string;
    cloudCoverPct: number;
    dniWm2: number;
    diffuseWm2: number;
    directWm2: number;
  } {
    const { sun, dateIso, todayIso, minuteOfDay, weatherOverride, isSimulatedTime } = params;
    const clearDni = sun.clearSkyDniWm2;
    const clearGhi = sun.clearSkyGhiWm2;

    if (weatherOverride === 'sunny') {
      return {
        weatherCondition: 'sunny',
        weatherLabel: 'Test-Wetter: Sonnig (Klarer Himmel)',
        cloudCoverPct: 5,
        dniWm2: clearDni,
        diffuseWm2: Math.round(clearGhi * 0.16),
        directWm2: Math.round(clearGhi * 0.84),
      };
    }
    if (weatherOverride === 'partly_cloudy') {
      return {
        weatherCondition: 'partly_cloudy',
        weatherLabel: 'Test-Wetter: Teilweise bewölkt',
        cloudCoverPct: 50,
        dniWm2: Math.round(clearDni * 0.45),
        diffuseWm2: Math.round(clearGhi * 0.35),
        directWm2: Math.round(clearGhi * 0.4),
      };
    }
    if (weatherOverride === 'cloudy') {
      return {
        weatherCondition: 'cloudy',
        weatherLabel: 'Test-Wetter: Stark bewölkt',
        cloudCoverPct: 95,
        dniWm2: 0,
        diffuseWm2: Math.round(clearGhi * 0.25),
        directWm2: 0,
      };
    }
    if (weatherOverride === 'rainy') {
      return {
        weatherCondition: 'rainy',
        weatherLabel: 'Test-Wetter: Regen',
        cloudCoverPct: 100,
        dniWm2: 0,
        diffuseWm2: Math.round(clearGhi * 0.14),
        directWm2: 0,
      };
    }

    const weather = this.weatherService.getSnapshot();
    if (isSimulatedTime) {
      if (weather?.hourly?.length && dateIso === todayIso) {
        const hourIdx = Math.min(23, Math.floor(Math.max(0, Math.min(1439, minuteOfDay)) / 60));
        const h = weather.hourly[hourIdx];
        return {
          weatherCondition: h.condition,
          weatherLabel: h.conditionLabel,
          cloudCoverPct: h.cloudCoverPct,
          dniWm2: h.dniWm2,
          diffuseWm2: h.diffuseWm2,
          directWm2: h.directWm2,
        };
      }
      return {
        weatherCondition: 'sunny',
        weatherLabel: 'Klarer Himmel (Simuliert)',
        cloudCoverPct: 10,
        dniWm2: clearDni,
        diffuseWm2: Math.round(clearGhi * 0.18),
        directWm2: Math.round(clearGhi * 0.82),
      };
    }

    return {
      weatherCondition: weather?.current.condition ?? 'partly_cloudy',
      weatherLabel: weather?.current.conditionLabel ?? 'Wetterdaten ausstehend',
      cloudCoverPct: weather?.current.cloudCoverPct ?? 25,
      dniWm2: weather ? weather.current.dniWm2 : clearDni,
      diffuseWm2: weather ? weather.current.diffuseWm2 : Math.round(clearGhi * 0.18),
      directWm2: weather ? weather.current.directWm2 : Math.round(clearGhi * 0.82),
    };
  }

  public start(): void {
    this.stop();
    const intervalSec = Math.max(15, this.configStore.get().automation.evalIntervalSeconds || 60);
    this.evaluate({ applyLive: false }).catch(() => {});
    this.timer = setInterval(() => {
      this.evaluate({ applyLive: true }).catch((err) => {
        this.logger.error('tracker', `Evaluation loop error: ${err instanceof Error ? err.message : String(err)}`);
      });
    }, intervalSec * 1000);
  }

  public stop(): void {
    if (this.timer) {
      clearInterval(this.timer);
      this.timer = null;
    }
  }

  public restartTimer(): void {
    if (this.timer) this.start();
  }

  private computeSideTargets(params: {
    side: HouseSide;
    rule: SideSeasonRule;
    sun: SolarPosition;
    incidence: FacadeIncidence;
    minuteOfDay: number;
    weatherCondition: WeatherCondition;
    cloudCoverPct: number;
    cloudyCoverThresholdPct: number;
    nightCloseEnabled: boolean;
    useHysteresis: boolean;
    hysteresisMs: number;
  }): {
    targetPositionPct: number;
    targetSlatPct: number;
    nonSlatTargetPositionPct: number;
    isSunnyEnough: boolean;
    weatherBlocked: boolean;
    reason: string;
  } {
    const {
      side,
      rule,
      sun,
      incidence,
      minuteOfDay,
      weatherCondition,
      cloudCoverPct,
      cloudyCoverThresholdPct,
      nightCloseEnabled,
      useHysteresis,
      hysteresisMs,
    } = params;

    const badWeather =
      weatherCondition === 'foggy' ||
      weatherCondition === 'rainy' ||
      weatherCondition === 'snowy' ||
      weatherCondition === 'stormy' ||
      (weatherCondition === 'cloudy' && cloudCoverPct >= cloudyCoverThresholdPct);

    const rawSunnyEnough =
      incidence.isSunOnFacade &&
      (!rule.respectWeather || (!badWeather && incidence.effectiveIrradianceWm2 >= rule.minIrradianceWm2));

    let isSunnyEnough = rawSunnyEnough;
    if (useHysteresis && hysteresisMs > 0 && rule.respectWeather && incidence.isSunOnFacade) {
      const nowMs = Date.now();
      const prev = this.sideSunStateSince.get(side.id);
      if (!prev) {
        this.sideSunStateSince.set(side.id, { sunny: rawSunnyEnough, sinceMs: nowMs });
      } else if (prev.sunny !== rawSunnyEnough) {
        // Require state stability for hysteresis window before flipping cloudy <-> sunny
        if (nowMs - prev.sinceMs >= hysteresisMs) {
          this.sideSunStateSince.set(side.id, { sunny: rawSunnyEnough, sinceMs: nowMs });
        } else {
          isSunnyEnough = prev.sunny;
        }
      }
    }

    const weatherBlocked = incidence.isSunOnFacade && rule.respectWeather && !isSunnyEnough;

    const applyNonSlatFallback = (pos: number): number => {
      if (rule.nonSlatFallback === 'fully_open') return 0;
      if (rule.nonSlatFallback === 'fully_closed') return 100;
      return pos;
    };

    // Custom 0-24h graph mode
    if (rule.mode === 'custom_24h') {
      let pos = evaluateCurve(rule.positionCurve, minuteOfDay);
      let slat = evaluateCurve(rule.slatCurve, minuteOfDay);
      let reason = `24h-Kurve (${formatMinute(minuteOfDay)} → Behang ${pos}%, Lamelle ${slat}%)`;

      if (rule.respectWeather && badWeather && sun.isDaylight) {
        if (rule.cloudyAction === 'open') {
          pos = 0;
          slat = 0;
          reason = `24h-Kurve + Wetter (${weatherCondition}) → geöffnet für Tageslicht`;
        } else if (rule.cloudyAction === 'horizontal_slats' && pos > 0) {
          slat = 0;
          reason = `24h-Kurve + Wetter (${weatherCondition}) → Lamellen waagrecht (0%)`;
        }
      }
      return {
        targetPositionPct: pos,
        targetSlatPct: slat,
        nonSlatTargetPositionPct: pos,
        isSunnyEnough,
        weatherBlocked,
        reason,
      };
    }

    // Nighttime check for automatic modes
    if (!sun.isDaylight) {
      if (nightCloseEnabled) {
        return {
          targetPositionPct: 100,
          targetSlatPct: 100,
          nonSlatTargetPositionPct: 100,
          isSunnyEnough: false,
          weatherBlocked: false,
          reason: 'Nachtschutz → geschlossen (100%)',
        };
      }
      if (rule.mode === 'closed_slat_tracking' && rule.slatStrategy === 'solar_gain') {
        return {
          targetPositionPct: rule.closedPosition,
          targetSlatPct: 100,
          nonSlatTargetPositionPct: applyNonSlatFallback(rule.closedPosition),
          isSunnyEnough: false,
          weatherBlocked: false,
          reason: 'Nacht (Winter-Modus) → Behang unten, Lamellen zu (100%)',
        };
      }
      return {
        targetPositionPct: 0,
        targetSlatPct: 0,
        nonSlatTargetPositionPct: 0,
        isSunnyEnough: false,
        weatherBlocked: false,
        reason: 'Kein direktes Sonnenlicht (Nacht)',
      };
    }

    if (rule.mode === 'fully_open') {
      return {
        targetPositionPct: 0,
        targetSlatPct: 0,
        nonSlatTargetPositionPct: 0,
        isSunnyEnough,
        weatherBlocked: false,
        reason: 'Modus: Vollständig geöffnet (0%)',
      };
    }

    if (rule.mode === 'fully_closed') {
      if (isSunnyEnough) {
        return {
          targetPositionPct: 100,
          targetSlatPct: 100,
          nonSlatTargetPositionPct: 100,
          isSunnyEnough: true,
          weatherBlocked: false,
          reason: `Sonne auf Fassade (${incidence.effectiveIrradianceWm2} W/m², θ=${incidence.incidenceAngleDeg}°) → geschlossen (100%)`,
        };
      }
      const openPos = rule.cloudyAction === 'keep_curve' ? 100 : 0;
      return {
        targetPositionPct: openPos,
        targetSlatPct: openPos,
        nonSlatTargetPositionPct: openPos,
        isSunnyEnough: false,
        weatherBlocked,
        reason: weatherBlocked
          ? `Wetter (${weatherCondition}, ${incidence.effectiveIrradianceWm2} W/m² < ${rule.minIrradianceWm2} W/m²) → ${openPos === 0 ? 'geöffnet' : 'geschlossen gehalten'}`
          : `Sonne nicht auf Fassade (Δα=${incidence.relativeAzimuthDeg}°) → geöffnet`,
      };
    }

    // Mode: closed_slat_tracking (keep blind lowered, track Anstellwinkel!)
    let slatPct = 0;
    let strategyLabel = '';

    if (rule.slatStrategy === 'cutoff') {
      slatPct = incidence.cutoffSlatPct;
      strategyLabel = `Cut-Off Blendschutz (Ω=${incidence.profileAngleDeg}° → Lamelle ${slatPct}%)`;
    } else if (rule.slatStrategy === 'solar_gain') {
      slatPct = incidence.solarGainSlatPct;
      strategyLabel = `Winter-Sonnennachführung (Ω=${incidence.profileAngleDeg}° → Lamelle ${slatPct}%)`;
    } else if (rule.slatStrategy === 'custom_curve') {
      slatPct = evaluateCurve(rule.slatCurve, minuteOfDay);
      strategyLabel = `Eigene Lamellen-Kurve (${slatPct}%)`;
    } else {
      // linear tracking between linearMinSlat & linearMaxSlat based on sun elevation (0..65 deg)
      const norm = Math.max(0, Math.min(1, sun.elevationDeg / 65));
      slatPct = Math.round(rule.linearMinSlat + norm * (rule.linearMaxSlat - rule.linearMinSlat));
      strategyLabel = `Lineare Nachführung (Höhe ${sun.elevationDeg}° → Lamelle ${slatPct}%)`;
    }

    if (isSunnyEnough) {
      return {
        targetPositionPct: rule.closedPosition,
        targetSlatPct: Math.max(0, Math.min(100, slatPct)),
        nonSlatTargetPositionPct: applyNonSlatFallback(rule.closedPosition),
        isSunnyEnough: true,
        weatherBlocked: false,
        reason: `Sonne aktiv (${incidence.effectiveIrradianceWm2} W/m², θ=${incidence.incidenceAngleDeg}°) · ${strategyLabel}`,
      };
    }

    // Sun not on facade or cloudy/foggy/rainy
    if (rule.cloudyAction === 'horizontal_slats') {
      return {
        targetPositionPct: rule.closedPosition,
        targetSlatPct: 0,
        nonSlatTargetPositionPct: applyNonSlatFallback(0),
        isSunnyEnough: false,
        weatherBlocked,
        reason: weatherBlocked
          ? `Wetter (${weatherCondition}, ${incidence.effectiveIrradianceWm2} W/m²) → Behang unten, Lamellen waagrecht (0%)`
          : `Keine direkte Sonne auf Fassade → Lamellen waagrecht (0%)`,
      };
    }

    if (rule.cloudyAction === 'keep_curve' && rule.slatStrategy === 'custom_curve') {
      return {
        targetPositionPct: rule.closedPosition,
        targetSlatPct: slatPct,
        nonSlatTargetPositionPct: applyNonSlatFallback(rule.closedPosition),
        isSunnyEnough: false,
        weatherBlocked,
        reason: `Kurve aktiv behalten → Behang ${rule.closedPosition}%, Lamelle ${slatPct}%`,
      };
    }

    return {
      targetPositionPct: 0,
      targetSlatPct: 0,
      nonSlatTargetPositionPct: 0,
      isSunnyEnough: false,
      weatherBlocked,
      reason: weatherBlocked
        ? `Wetter (${weatherCondition}, ${incidence.effectiveIrradianceWm2} W/m² < ${rule.minIrradianceWm2} W/m²) → geöffnet`
        : `Sonne nicht auf Fassade (Δα=${incidence.relativeAzimuthDeg}°) → geöffnet`,
    };
  }

  public async evaluate(options?: {
    applyLive?: boolean;
    forceApply?: boolean;
    sideId?: string;
    atDate?: Date;
    weatherOverride?: TestWeatherOverride;
    seasonOverride?: SeasonId;
    ignoreSafetyAlarms?: boolean;
  }): Promise<EvaluationSnapshot> {
    const cfg = this.configStore.get();
    const isSimulatedTime = Boolean(options?.atDate);
    const now = options?.atDate ?? new Date();
    const tz = cfg.location.timezone || 'Europe/Vienna';
    const dateIso = getDateIsoInTz(now, tz);
    const todayIso = getDateIsoInTz(new Date(), tz);
    const minuteOfDay = getMinuteOfDayInTz(now, tz);
    const activeSeason = options?.seasonOverride ?? resolveActiveSeason(cfg.automation, now, tz);
    const sun = getSolarPosition(now, cfg.location.lat, cfg.location.lng, tz);
    const daySummary = getSunDaySummary(dateIso, cfg.location.lat, cfg.location.lng, tz);
    const weather = this.weatherService.getSnapshot();
    const localWeather = this.freeAtHome.getLocalWeather();

    const windAlarm =
      !options?.ignoreSafetyAlarms &&
      cfg.automation.windProtectionEnabled &&
      (Boolean(localWeather?.windAlarm) || (weather?.current.windSpeedKmh ?? 0) >= cfg.automation.windSpeedLimitKmh);
    const rainAlarm = !options?.ignoreSafetyAlarms && cfg.automation.rainProtectionEnabled && Boolean(localWeather?.rainAlarm);
    const frostAlarm = !options?.ignoreSafetyAlarms && cfg.automation.frostProtectionEnabled && Boolean(localWeather?.frostAlarm);
    const safetyActive = windAlarm || rainAlarm;
    const safetyReason = windAlarm
      ? `Windschutz aktiv (${weather?.current.windSpeedKmh ?? 0} km/h / SysAP Windalarm) → alle Behänge öffnen`
      : rainAlarm
        ? 'Regenschutz aktiv (SysAP Regenalarm) → alle Behänge öffnen'
        : frostAlarm
          ? 'Frostwarnung aktiv — Bewegungen blockiert'
          : '';

    const resolvedWeather = this.resolveWeatherForEvaluation({
      sun,
      dateIso,
      todayIso,
      minuteOfDay,
      weatherOverride: options?.weatherOverride,
      isSimulatedTime,
    });
    const { weatherCondition, weatherLabel, cloudCoverPct, dniWm2, diffuseWm2 } = resolvedWeather;

    const sideEvals: SideEvaluation[] = [];
    let appliedCount = 0;

    const shouldSendCommands = Boolean(
      options?.forceApply || (options?.applyLive && cfg.automation.enabled && !cfg.automation.dryRun),
    );

    const overrides = this.getManualOverrides();
    const hysteresisMs = (cfg.automation.weatherHysteresisMinutes || 0) * 60_000;
    const minUpdateMin = Math.max(0, cfg.automation.minUpdateIntervalMinutes ?? 60);
    const minUpdateMs = minUpdateMin * 60_000;
    const wallNowMs = Date.now();

    for (const side of cfg.sides) {
      if (options?.sideId && side.id !== options.sideId) continue;
      const effAz = side.invertNormal ? normalizeDeg(side.azimuthDeg + 180) : side.azimuthDeg;
      const rule = side.seasons[activeSeason];
      const incidence = computeFacadeIncidence({
        sun,
        facadeAzimuthDeg: effAz,
        fovHalfDeg: side.fovHalfDeg,
        minElevationDeg: side.minElevationDeg,
        slatRatio: side.slatRatio,
        directNormalIrradianceWm2: dniWm2,
        diffuseIrradianceWm2: diffuseWm2,
      });

      const computed = safetyActive
        ? {
            targetPositionPct: 0,
            targetSlatPct: 0,
            nonSlatTargetPositionPct: 0,
            isSunnyEnough: false,
            weatherBlocked: true,
            reason: safetyReason,
          }
        : this.computeSideTargets({
            side,
            rule,
            sun,
            incidence,
            minuteOfDay,
            weatherCondition,
            cloudCoverPct,
            cloudyCoverThresholdPct: cfg.weather.cloudyCoverThresholdPct,
            nightCloseEnabled: cfg.automation.nightCloseEnabled,
            useHysteresis: !options?.atDate,
            hysteresisMs,
          });

      const blindDecisions: BlindDecision[] = [];

      for (const chKey of side.blindKeys) {
        const blind = this.freeAtHome.getBlind(chKey);
        const cal: BlindCalibration = cfg.blindCalibration[chKey] ?? {};
        const blindName = blind?.name ?? chKey;
        const roomName = blind?.roomName ?? '';
        const supportsSlat = blind?.supportsSlatTilt ?? false;
        const curPos = blind?.positionPct ?? 0;
        const curSlat = blind?.slatPct ?? 0;

        // Optional roof window / sloped surface per-blind recalculation
        let targetPos = supportsSlat ? computed.targetPositionPct : computed.nonSlatTargetPositionPct;
        let targetSlat: number | null = supportsSlat ? computed.targetSlatPct : null;

        if (targetSlat !== null) {
          const minS = cal.slatMinPct ?? 0;
          const maxS = cal.slatMaxPct ?? 100;
          targetSlat = Math.max(minS, Math.min(maxS, targetSlat));
        }

        const overrideUntil = overrides[chKey] ?? null;
        const lastAppliedMs = this.lastAutoAppliedAt.get(chKey) ?? 0;
        const nextAllowedMs = lastAppliedMs > 0 && minUpdateMs > 0 ? lastAppliedMs + minUpdateMs : 0;
        const inCooldown = !options?.forceApply && !safetyActive && !isSimulatedTime && nextAllowedMs > wallNowMs;
        let nextUpdateAt: string | null = nextAllowedMs > wallNowMs ? new Date(nextAllowedMs).toISOString() : null;
        let action: BlindDecision['action'] = 'dry_run';
        let reason = computed.reason;

        if (!side.enabled || cal.disabled) {
          action = 'skip_disabled';
          reason = 'Seite oder Jalousie deaktiviert';
        } else if (!blind || blind.unresponsive || blind.defect) {
          action = 'skip_offline';
          reason = !blind ? 'Nicht im SysAP gefunden' : 'Gerät nicht erreichbar / defekt';
        } else if (frostAlarm && !windAlarm && !options?.forceApply) {
          action = 'skip_disabled';
          reason = 'Frostschutz aktiv — Motor geschützt';
        } else if (overrideUntil && !windAlarm && !options?.forceApply && !isSimulatedTime) {
          action = 'skip_manual_override';
          reason = `Manuelle Bedienung aktiv bis ${overrideUntil.slice(11, 16)}`;
        } else {
          const posDelta = Math.abs(curPos - targetPos);
          const slatDelta = targetSlat !== null ? Math.abs(curSlat - targetSlat) : 0;
          const minDelta = options?.forceApply || safetyActive ? 1 : cfg.automation.minChangeDeltaPct;

          if (posDelta < minDelta && slatDelta < minDelta) {
            action = 'skip_deadband';
          } else if (inCooldown) {
            action = 'skip_cooldown';
            const minsLeft = Math.max(1, Math.ceil((nextAllowedMs - wallNowMs) / 60_000));
            reason = `Update-Limit (${minUpdateMin} min) — nächstes Update in ${minsLeft} min · ${computed.reason}`;
          } else if (shouldSendCommands) {
            action = safetyActive ? 'safety_retract' : 'apply';
            try {
              await this.freeAtHome.setBlindTarget(chKey, targetPos, targetSlat ?? undefined, {
                isAuto: true,
                invertPosition: cal.invertPosition,
                invertSlat: cal.invertSlat,
              });
              appliedCount++;
              if (!isSimulatedTime) {
                const appliedAt = Date.now();
                this.lastAutoAppliedAt.set(chKey, appliedAt);
                nextUpdateAt = minUpdateMs > 0 ? new Date(appliedAt + minUpdateMs).toISOString() : null;
              }
              this.logger.info(
                'tracker',
                `Moved "${blindName}" (${side.name}) → pos=${targetPos}%${targetSlat !== null ? `, slat=${targetSlat}%` : ''} [${reason}]`,
                { channelKey: chKey, sideId: side.id, targetPos, targetSlat, action },
              );
            } catch (err) {
              this.logger.error(
                'tracker',
                `Failed moving "${blindName}": ${err instanceof Error ? err.message : String(err)}`,
                { channelKey: chKey },
              );
            }
          } else {
            action = 'dry_run';
          }
        }

        blindDecisions.push({
          channelKey: chKey,
          blindName,
          roomName,
          sideId: side.id,
          sideName: side.name,
          supportsSlatTilt: supportsSlat,
          currentPositionPct: curPos,
          currentSlatPct: curSlat,
          targetPositionPct: targetPos,
          targetSlatPct: targetSlat,
          reason,
          action,
          manualOverrideUntil: overrideUntil,
          nextUpdateAt,
        });
      }

      sideEvals.push({
        sideId: side.id,
        sideName: side.name,
        color: side.color,
        effectiveAzimuthDeg: effAz,
        enabled: side.enabled,
        season: activeSeason,
        mode: rule.mode,
        slatStrategy: rule.slatStrategy,
        incidence,
        isSunnyEnough: computed.isSunnyEnough,
        weatherBlocked: computed.weatherBlocked,
        targetPositionPct: computed.targetPositionPct,
        targetSlatPct: computed.targetSlatPct,
        nonSlatTargetPositionPct: computed.nonSlatTargetPositionPct,
        reason: computed.reason,
        blinds: blindDecisions,
      });
    }

    const snap: EvaluationSnapshot = {
      evaluatedAt: now.toISOString(),
      dateIso,
      minuteOfDay,
      activeSeason,
      automationEnabled: cfg.automation.enabled,
      dryRun: cfg.automation.dryRun,
      safetyAlert: {
        active: safetyActive || frostAlarm,
        windAlarm,
        rainAlarm,
        frostAlarm,
        reason: safetyReason,
      },
      sun,
      daySummary,
      weatherCondition,
      weatherLabel,
      sides: sideEvals,
      appliedCount,
    };

    if (!options?.sideId && !options?.atDate) {
      this.lastEvaluation = snap;
      this.emit('evaluated', snap);
    }
    return snap;
  }

  /**
   * Simulates an entire 00:00-24:00 day in 15-minute steps (97 points) for the interactive
   * 0-24h graph tracker and house compass time scrubber.
   */
  public simulateDay(
    dateIsoParam?: string,
    seasonOverride?: SeasonId,
    ignoreWeather?: boolean,
    weatherOverride?: TestWeatherOverride,
  ): DaySimulationResult {
    const cfg = this.configStore.get();
    const tz = cfg.location.timezone || 'Europe/Vienna';
    const dateIso = dateIsoParam && /^\d{4}-\d{2}-\d{2}$/.test(dateIsoParam) ? dateIsoParam : getDateIsoInTz(new Date(), tz);
    const refDate = dateAtLocalMinute(dateIso, 720, tz);
    const season = seasonOverride ?? resolveActiveSeason(cfg.automation, refDate, tz);
    const daySummary = getSunDaySummary(dateIso, cfg.location.lat, cfg.location.lng, tz);
    const todayIso = getDateIsoInTz(new Date(), tz);

    const stepMinutes = 15;
    const points: DaySimulationPoint[] = [];

    for (let m = 0; m <= 1440; m += stepMinutes) {
      const evalMin = m === 1440 ? 1439 : m;
      const dt = dateAtLocalMinute(dateIso, evalMin, tz);
      const sun = getSolarPosition(dt, cfg.location.lat, cfg.location.lng, tz);
      const effOverride: TestWeatherOverride | undefined =
        weatherOverride && weatherOverride !== 'auto'
          ? weatherOverride
          : ignoreWeather
            ? 'sunny'
            : undefined;
      const rw = this.resolveWeatherForEvaluation({
        sun,
        dateIso,
        todayIso,
        minuteOfDay: evalMin,
        weatherOverride: effOverride,
        isSimulatedTime: true,
      });
      const { weatherCondition, cloudCoverPct, directWm2, dniWm2, diffuseWm2 } = rw;

      const sidesMap: DaySimulationPoint['sides'] = {};
      for (const side of cfg.sides) {
        const effAz = side.invertNormal ? normalizeDeg(side.azimuthDeg + 180) : side.azimuthDeg;
        const rule = side.seasons[season];
        const inc = computeFacadeIncidence({
          sun,
          facadeAzimuthDeg: effAz,
          fovHalfDeg: side.fovHalfDeg,
          minElevationDeg: side.minElevationDeg,
          slatRatio: side.slatRatio,
          directNormalIrradianceWm2: dniWm2,
          diffuseIrradianceWm2: diffuseWm2,
        });
        const comp = this.computeSideTargets({
          side,
          rule,
          sun,
          incidence: inc,
          minuteOfDay: m,
          weatherCondition,
          cloudCoverPct,
          cloudyCoverThresholdPct: cfg.weather.cloudyCoverThresholdPct,
          nightCloseEnabled: cfg.automation.nightCloseEnabled,
          useHysteresis: false,
          hysteresisMs: 0,
        });

        sidesMap[side.id] = {
          isSunOnFacade: inc.isSunOnFacade,
          incidenceAngleDeg: inc.incidenceAngleDeg,
          profileAngleDeg: inc.profileAngleDeg,
          effectiveIrradianceWm2: inc.effectiveIrradianceWm2,
          cutoffSlatPct: inc.cutoffSlatPct,
          solarGainSlatPct: inc.solarGainSlatPct,
          targetPositionPct: comp.targetPositionPct,
          targetSlatPct: comp.targetSlatPct,
          nonSlatTargetPositionPct: comp.nonSlatTargetPositionPct,
        };
      }

      points.push({
        minute: m,
        sunAzimuthDeg: sun.azimuthDeg,
        sunElevationDeg: sun.elevationDeg,
        clearSkyGhiWm2: sun.clearSkyGhiWm2,
        weatherCondition,
        cloudCoverPct,
        directWm2,
        dniWm2,
        diffuseWm2,
        sides: sidesMap,
      });
    }

    return { dateIso, timezone: tz, season, daySummary, stepMinutes, points };
  }
}

function formatMinute(m: number): string {
  const clamped = Math.max(0, Math.min(1440, Math.round(m)));
  const hh = String(Math.floor(clamped / 60)).padStart(2, '0');
  const mm = String(clamped % 60).padStart(2, '0');
  return `${hh}:${mm}`;
}
