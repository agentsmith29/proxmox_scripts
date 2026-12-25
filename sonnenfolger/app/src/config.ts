import fs from 'node:fs';
import path from 'node:path';
import type { LogLevel } from './logger.js';

export interface SysApConfig {
  host: string;
  protocol: 'http' | 'https';
  port: number;
  username: string;
  password: string;
  sysapUuid: string;
  rejectUnauthorized: boolean;
  pollFallbackSeconds: number;
}

export interface LatLng {
  lat: number;
  lng: number;
}

export type SeasonId = 'summer' | 'winter' | 'transition';
export type ActiveSeasonMode = 'auto' | SeasonId;
export type WeatherCondition =
  | 'sunny'
  | 'partly_cloudy'
  | 'cloudy'
  | 'foggy'
  | 'rainy'
  | 'snowy'
  | 'stormy';

export type BlindBehaviorMode =
  | 'fully_open'
  | 'fully_closed'
  | 'closed_slat_tracking'
  | 'custom_24h';

export type SlatTrackingStrategy = 'cutoff' | 'solar_gain' | 'linear' | 'custom_curve';
export type CurveInterpolation = 'linear' | 'step' | 'smooth';
export type NonSlatFallbackMode = 'fully_open' | 'fully_closed' | 'position_only';

export interface CurvePoint {
  /** Minutes since midnight in [0, 1440] */
  minute: number;
  /** Percentage in [0, 100]: Position (0=open, 100=closed) or Slat Tilt (0=open/horizontal, 100=closed) */
  value: number;
}

export interface TrackerCurve {
  interpolation: CurveInterpolation;
  points: CurvePoint[];
}

export interface SideSeasonRule {
  mode: BlindBehaviorMode;
  slatStrategy: SlatTrackingStrategy;
  /** Used when mode is closed_slat_tracking + slatStrategy is linear */
  linearMinSlat: number;
  linearMaxSlat: number;
  /** Used when slat-capable blind is lowered for tracking */
  closedPosition: number;
  /** Fallback for blinds on this side that do NOT support slat tilt (e.g. roof window / roller shutter) */
  nonSlatFallback: NonSlatFallbackMode;
  /** Whether live weather (cloudy/foggy/rainy/low irradiance) overrides tracking */
  respectWeather: boolean;
  /** Minimum direct/effective facade irradiance (W/m2) before sun shading triggers */
  minIrradianceWm2: number;
  /** Action when sun is NOT hitting this facade or weather is cloudy/foggy/rainy */
  cloudyAction: 'open' | 'horizontal_slats' | 'keep_curve';
  /** Freeform 0-24h curves for blind position and slat angle */
  positionCurve: TrackerCurve;
  slatCurve: TrackerCurve;
}

export interface HouseSide {
  id: string;
  edgeIndex: number;
  name: string;
  color: string;
  /** Outward-facing normal azimuth in degrees [0, 360), 0=N, 90=E, 180=S, 270=W */
  azimuthDeg: number;
  /** Length of edge in meters */
  lengthMeters: number;
  /** Half-angle field of view around azimuth where sun hits this facade (default 82 deg) */
  fovHalfDeg: number;
  /** Minimum sun elevation in degrees before tracking activates (horizon/neighbor trees) */
  minElevationDeg: number;
  /** Slat spacing / slat width ratio (d/w, typical Raffstore = 0.85) */
  slatRatio: number;
  /** Flip outward normal by 180 deg if needed */
  invertNormal: boolean;
  /** Enabled for automatic tracking */
  enabled: boolean;
  /** Assigned free@home blind channel keys (e.g. "ABB700000001/ch0002") */
  blindKeys: string[];
  /** Per-season behavior & 24h tracker rules */
  seasons: Record<SeasonId, SideSeasonRule>;
}

export interface BlindCalibration {
  invertPosition?: boolean;
  invertSlat?: boolean;
  slatMinPct?: number;
  slatMaxPct?: number;
  /** Optional override for roof window / sloped glass tilt angle in degrees (90 = vertical wall, 0 = flat roof) */
  surfaceTiltDeg?: number;
  disabled?: boolean;
  notes?: string;
}

export interface LocationConfig {
  address: string;
  lat: number;
  lng: number;
  timezone: string;
  mapZoom: number;
  googleMapsApiKey: string;
  bergfexUrl: string;
}

export interface WeatherConfig {
  provider: 'open-meteo' | 'open-meteo-local' | 'geosphere-open-meteo';
  refreshMinutes: number;
  geosphereStationId: string;
  useLocalLux: boolean;
  localLuxSunnyThreshold: number;
  localLuxCloudyThreshold: number;
  cloudyCoverThresholdPct: number;
}

export interface AutomationConfig {
  /** Safe default: false until user completes setup and enables live control */
  enabled: boolean;
  dryRun: boolean;
  seasonMode: ActiveSeasonMode;
  summerMonths: number[];
  winterMonths: number[];
  evalIntervalSeconds: number;
  /** Minimum minutes between automated movements of the same blind (default 60 min; bypassed by wind/rain safety & manual forceApply) */
  minUpdateIntervalMinutes: number;
  minChangeDeltaPct: number;
  weatherHysteresisMinutes: number;
  manualOverrideMinutes: number;
  windProtectionEnabled: boolean;
  windSpeedLimitKmh: number;
  rainProtectionEnabled: boolean;
  frostProtectionEnabled: boolean;
  nightCloseEnabled: boolean;
}

export interface SonnenfolgerConfig {
  version: number;
  sysap: SysApConfig;
  location: LocationConfig;
  polygon: LatLng[];
  sides: HouseSide[];
  blindCalibration: Record<string, BlindCalibration>;
  weather: WeatherConfig;
  automation: AutomationConfig;
  web: {
    host: string;
    port: number;
  };
  logging: {
    level: LogLevel;
    maxMemoryEntries: number;
    logFilePath: string;
  };
}

export interface PublicSonnenfolgerConfig extends Omit<SonnenfolgerConfig, 'sysap' | 'location'> {
  sysap: Omit<SysApConfig, 'password'> & { hasPassword: boolean };
  location: Omit<LocationConfig, 'googleMapsApiKey'> & { hasGoogleMapsApiKey: boolean; googleMapsApiKey: string };
}

export const SIDE_COLORS = [
  '#38bdf8',
  '#f59e0b',
  '#22c55e',
  '#a78bfa',
  '#f43f5e',
  '#14b8a6',
  '#fb923c',
  '#ec4899',
];

export function createDefaultSeasonRule(season: SeasonId): SideSeasonRule {
  if (season === 'summer') {
    return {
      mode: 'closed_slat_tracking',
      slatStrategy: 'cutoff',
      linearMinSlat: 15,
      linearMaxSlat: 90,
      closedPosition: 100,
      nonSlatFallback: 'fully_closed',
      respectWeather: true,
      minIrradianceWm2: 220,
      cloudyAction: 'horizontal_slats',
      positionCurve: {
        interpolation: 'step',
        points: [
          { minute: 0, value: 100 },
          { minute: 420, value: 0 },
          { minute: 600, value: 100 },
          { minute: 1140, value: 0 },
          { minute: 1320, value: 100 },
          { minute: 1440, value: 100 },
        ],
      },
      slatCurve: {
        interpolation: 'linear',
        points: [
          { minute: 0, value: 100 },
          { minute: 420, value: 0 },
          { minute: 600, value: 65 },
          { minute: 840, value: 85 },
          { minute: 1080, value: 55 },
          { minute: 1140, value: 0 },
          { minute: 1320, value: 100 },
          { minute: 1440, value: 100 },
        ],
      },
    };
  }
  if (season === 'winter') {
    return {
      mode: 'closed_slat_tracking',
      slatStrategy: 'solar_gain',
      linearMinSlat: 0,
      linearMaxSlat: 70,
      closedPosition: 100,
      nonSlatFallback: 'fully_open',
      respectWeather: true,
      minIrradianceWm2: 120,
      cloudyAction: 'horizontal_slats',
      positionCurve: {
        interpolation: 'step',
        points: [
          { minute: 0, value: 100 },
          { minute: 480, value: 100 },
          { minute: 1020, value: 100 },
          { minute: 1440, value: 100 },
        ],
      },
      slatCurve: {
        interpolation: 'linear',
        points: [
          { minute: 0, value: 100 },
          { minute: 480, value: 50 },
          { minute: 720, value: 15 },
          { minute: 960, value: 55 },
          { minute: 1080, value: 100 },
          { minute: 1440, value: 100 },
        ],
      },
    };
  }
  return {
    mode: 'closed_slat_tracking',
    slatStrategy: 'linear',
    linearMinSlat: 10,
    linearMaxSlat: 75,
    closedPosition: 100,
    nonSlatFallback: 'fully_open',
    respectWeather: true,
    minIrradianceWm2: 180,
    cloudyAction: 'open',
    positionCurve: {
      interpolation: 'step',
      points: [
        { minute: 0, value: 100 },
        { minute: 450, value: 0 },
        { minute: 660, value: 100 },
        { minute: 1080, value: 0 },
        { minute: 1290, value: 100 },
        { minute: 1440, value: 100 },
      ],
    },
    slatCurve: {
      interpolation: 'linear',
      points: [
        { minute: 0, value: 100 },
        { minute: 450, value: 0 },
        { minute: 720, value: 50 },
        { minute: 1080, value: 30 },
        { minute: 1290, value: 100 },
        { minute: 1440, value: 100 },
      ],
    },
  };
}

export function createDefaultSide(edgeIndex: number, azimuthDeg: number, lengthMeters: number, label?: string): HouseSide {
  return {
    id: `side_${edgeIndex + 1}`,
    edgeIndex,
    name: label ?? `Seite ${edgeIndex + 1} (${azimuthToCompass(azimuthDeg)})`,
    color: SIDE_COLORS[edgeIndex % SIDE_COLORS.length],
    azimuthDeg: Math.round(azimuthDeg * 10) / 10,
    lengthMeters: Math.round(lengthMeters * 10) / 10,
    fovHalfDeg: 82,
    minElevationDeg: 5,
    slatRatio: 0.85,
    invertNormal: false,
    enabled: true,
    blindKeys: [],
    seasons: {
      summer: createDefaultSeasonRule('summer'),
      winter: createDefaultSeasonRule('winter'),
      transition: createDefaultSeasonRule('transition'),
    },
  };
}

export function azimuthToCompass(deg: number): string {
  const dirs = ['N', 'NNO', 'NO', 'ONO', 'O', 'OSO', 'SO', 'SSO', 'S', 'SSW', 'SW', 'WSW', 'W', 'WNW', 'NW', 'NNW'];
  const norm = ((deg % 360) + 360) % 360;
  return dirs[Math.round(norm / 22.5) % 16];
}

export function normalizeCurve(curve: Partial<TrackerCurve> | undefined, fallback: TrackerCurve): TrackerCurve {
  const interp: CurveInterpolation =
    curve?.interpolation === 'step' || curve?.interpolation === 'smooth' || curve?.interpolation === 'linear'
      ? curve.interpolation
      : fallback.interpolation;
  const rawPts = Array.isArray(curve?.points) && curve!.points.length >= 2 ? curve!.points : fallback.points;
  const cleaned = rawPts
    .map((p) => ({
      minute: Math.max(0, Math.min(1440, Math.round(Number(p.minute) || 0))),
      value: Math.max(0, Math.min(100, Math.round(Number(p.value) || 0))),
    }))
    .sort((a, b) => a.minute - b.minute);

  // Deduplicate identical minutes (keep last)
  const dedup: CurvePoint[] = [];
  for (const pt of cleaned) {
    if (dedup.length > 0 && dedup[dedup.length - 1].minute === pt.minute) {
      dedup[dedup.length - 1] = pt;
    } else {
      dedup.push(pt);
    }
  }
  if (dedup.length === 0) return structuredClone(fallback);
  if (dedup[0].minute > 0) dedup.unshift({ minute: 0, value: dedup[0].value });
  if (dedup[dedup.length - 1].minute < 1440) dedup.push({ minute: 1440, value: dedup[dedup.length - 1].value });
  return { interpolation: interp, points: dedup };
}

export function createDefaultConfig(dataDir: string): SonnenfolgerConfig {
  return {
    version: 1,
    sysap: {
      host: process.env.SYSAP_HOST ?? '',
      protocol: process.env.SYSAP_PROTOCOL === 'https' ? 'https' : 'http',
      port: Number(process.env.SYSAP_PORT ?? (process.env.SYSAP_PROTOCOL === 'https' ? 443 : 80)),
      username: process.env.SYSAP_USERNAME ?? '',
      password: process.env.SYSAP_PASSWORD ?? '',
      sysapUuid: process.env.SYSAP_UUID ?? '00000000-0000-0000-0000-000000000000',
      rejectUnauthorized: false,
      pollFallbackSeconds: 300,
    },
    location: {
      address: 'Vienna, Austria',
      lat: 48.2082,
      lng: 16.3738,
      timezone: 'Europe/Vienna',
      mapZoom: 19,
      googleMapsApiKey: '',
      bergfexUrl: 'https://www.bergfex.at/sommer/wien/wetter/',
    },
    polygon: [],
    sides: [],
    blindCalibration: {},
    weather: {
      provider: 'open-meteo-local',
      refreshMinutes: 15,
      geosphereStationId: '11035',
      useLocalLux: true,
      localLuxSunnyThreshold: 25000,
      localLuxCloudyThreshold: 8000,
      cloudyCoverThresholdPct: 75,
    },
    automation: {
      enabled: false,
      dryRun: true,
      seasonMode: 'auto',
      summerMonths: [5, 6, 7, 8, 9],
      winterMonths: [11, 12, 1, 2],
      evalIntervalSeconds: 60,
      minUpdateIntervalMinutes: 60,
      minChangeDeltaPct: 5,
      weatherHysteresisMinutes: 10,
      manualOverrideMinutes: 45,
      windProtectionEnabled: true,
      windSpeedLimitKmh: 45,
      rainProtectionEnabled: false,
      frostProtectionEnabled: true,
      nightCloseEnabled: false,
    },
    web: {
      host: process.env.WEB_HOST ?? '0.0.0.0',
      port: Number(process.env.WEB_PORT ?? 8080),
    },
    logging: {
      level: (process.env.LOG_LEVEL as LogLevel) || 'info',
      maxMemoryEntries: 2000,
      logFilePath: process.env.LOG_FILE ?? path.join(dataDir, 'sonnenfolger.jsonl'),
    },
  };
}

export class ConfigStore {
  public readonly configPath: string;
  public readonly dataDir: string;
  private config: SonnenfolgerConfig;

  constructor(options?: { configPath?: string; dataDir?: string }) {
    this.dataDir = path.resolve(options?.dataDir ?? process.env.DATA_DIR ?? './data');
    this.configPath = path.resolve(options?.configPath ?? process.env.CONFIG_PATH ?? path.join(this.dataDir, 'config.json'));
    fs.mkdirSync(this.dataDir, { recursive: true, mode: 0o750 });
    fs.mkdirSync(path.dirname(this.configPath), { recursive: true, mode: 0o750 });
    this.config = this.loadOrInit();
  }

  private loadOrInit(): SonnenfolgerConfig {
    const defaults = createDefaultConfig(this.dataDir);
    if (!fs.existsSync(this.configPath)) {
      this.saveAtomic(defaults);
      return defaults;
    }
    try {
      const raw = JSON.parse(fs.readFileSync(this.configPath, 'utf-8')) as Partial<SonnenfolgerConfig>;
      const merged: SonnenfolgerConfig = {
        ...defaults,
        ...raw,
        sysap: { ...defaults.sysap, ...(raw.sysap ?? {}) },
        location: { ...defaults.location, ...(raw.location ?? {}) },
        weather: { ...defaults.weather, ...(raw.weather ?? {}) },
        automation: { ...defaults.automation, ...(raw.automation ?? {}) },
        web: { ...defaults.web, ...(raw.web ?? {}) },
        logging: { ...defaults.logging, ...(raw.logging ?? {}) },
        polygon: Array.isArray(raw.polygon) ? raw.polygon : [],
        sides: Array.isArray(raw.sides) ? raw.sides.map((s) => this.normalizeSide(s)) : [],
        blindCalibration: raw.blindCalibration ?? {},
      };
      return merged;
    } catch {
      this.saveAtomic(defaults);
      return defaults;
    }
  }

  private normalizeSide(raw: Partial<HouseSide>): HouseSide {
    const edgeIndex = Number(raw.edgeIndex ?? 0);
    const azimuthDeg = Number(raw.azimuthDeg ?? 180);
    const lengthMeters = Number(raw.lengthMeters ?? 5);
    const base = createDefaultSide(edgeIndex, azimuthDeg, lengthMeters, raw.name);
    const normSeason = (s: SeasonId): SideSeasonRule => {
      const def = createDefaultSeasonRule(s);
      const src = raw.seasons?.[s] ?? ({} as Partial<SideSeasonRule>);
      return {
        ...def,
        ...src,
        positionCurve: normalizeCurve(src.positionCurve, def.positionCurve),
        slatCurve: normalizeCurve(src.slatCurve, def.slatCurve),
      };
    };
    return {
      ...base,
      ...raw,
      id: raw.id || base.id,
      edgeIndex,
      azimuthDeg: Math.round((((azimuthDeg % 360) + 360) % 360) * 10) / 10,
      lengthMeters: Math.max(0.1, Math.round(lengthMeters * 10) / 10),
      fovHalfDeg: Math.max(15, Math.min(90, Number(raw.fovHalfDeg ?? base.fovHalfDeg))),
      minElevationDeg: Math.max(0, Math.min(60, Number(raw.minElevationDeg ?? base.minElevationDeg))),
      slatRatio: Math.max(0.4, Math.min(1.2, Number(raw.slatRatio ?? base.slatRatio))),
      blindKeys: Array.isArray(raw.blindKeys) ? Array.from(new Set(raw.blindKeys.map(String))) : [],
      seasons: {
        summer: normSeason('summer'),
        winter: normSeason('winter'),
        transition: normSeason('transition'),
      },
    };
  }

  private saveAtomic(cfg: SonnenfolgerConfig): void {
    const tmp = `${this.configPath}.tmp.${process.pid}`;
    fs.writeFileSync(tmp, JSON.stringify(cfg, null, 2) + '\n', { mode: 0o600 });
    fs.renameSync(tmp, this.configPath);
  }

  public get(): SonnenfolgerConfig {
    return structuredClone(this.config);
  }

  public getPublic(): PublicSonnenfolgerConfig {
    const c = structuredClone(this.config);
    const { password, ...sysapPublic } = c.sysap;
    return {
      ...c,
      sysap: {
        ...sysapPublic,
        hasPassword: Boolean(password && password.length > 0),
      },
      location: {
        ...c.location,
        hasGoogleMapsApiKey: Boolean(c.location.googleMapsApiKey),
      },
    };
  }

  public updateSysAp(patch: Partial<SysApConfig>): SonnenfolgerConfig {
    const next = { ...this.config.sysap, ...patch };
    if (patch.password === '' || patch.password === undefined) {
      next.password = this.config.sysap.password;
    }
    this.config.sysap = next;
    this.saveAtomic(this.config);
    return this.get();
  }

  public updateLocation(patch: Partial<LocationConfig>): SonnenfolgerConfig {
    this.config.location = { ...this.config.location, ...patch };
    this.saveAtomic(this.config);
    return this.get();
  }

  public setHouseGeometry(polygon: LatLng[], sides: Partial<HouseSide>[]): SonnenfolgerConfig {
    this.config.polygon = polygon.map((p) => ({ lat: Number(p.lat), lng: Number(p.lng) }));
    this.config.sides = sides.map((s) => this.normalizeSide(s));
    this.saveAtomic(this.config);
    return this.get();
  }

  public updateSide(sideId: string, patch: Partial<HouseSide>): SonnenfolgerConfig {
    const idx = this.config.sides.findIndex((s) => s.id === sideId);
    if (idx === -1) throw new Error(`Unknown house side: ${sideId}`);
    const existing = this.config.sides[idx];
    const merged: Partial<HouseSide> = {
      ...existing,
      ...patch,
      seasons: patch.seasons
        ? {
            summer: { ...existing.seasons.summer, ...(patch.seasons.summer ?? {}) },
            winter: { ...existing.seasons.winter, ...(patch.seasons.winter ?? {}) },
            transition: { ...existing.seasons.transition, ...(patch.seasons.transition ?? {}) },
          }
        : existing.seasons,
    };
    this.config.sides[idx] = this.normalizeSide(merged);
    this.saveAtomic(this.config);
    return this.get();
  }

  public updateBlindCalibration(channelKey: string, cal: BlindCalibration | null): SonnenfolgerConfig {
    if (!cal || Object.keys(cal).length === 0) {
      delete this.config.blindCalibration[channelKey];
    } else {
      this.config.blindCalibration[channelKey] = { ...this.config.blindCalibration[channelKey], ...cal };
    }
    this.saveAtomic(this.config);
    return this.get();
  }

  public updateWeather(patch: Partial<WeatherConfig>): SonnenfolgerConfig {
    this.config.weather = { ...this.config.weather, ...patch };
    this.saveAtomic(this.config);
    return this.get();
  }

  public updateAutomation(patch: Partial<AutomationConfig>): SonnenfolgerConfig {
    const merged = { ...this.config.automation, ...patch };
    if (merged.minUpdateIntervalMinutes !== undefined) {
      merged.minUpdateIntervalMinutes = Math.max(0, Math.min(360, Math.round(Number(merged.minUpdateIntervalMinutes) || 0)));
    }
    this.config.automation = merged;
    this.saveAtomic(this.config);
    return this.get();
  }

  public updateLogLevel(level: LogLevel): SonnenfolgerConfig {
    this.config.logging.level = level;
    this.saveAtomic(this.config);
    return this.get();
  }
}
