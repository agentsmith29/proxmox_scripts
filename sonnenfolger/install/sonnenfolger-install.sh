#!/usr/bin/env bash
# Copyright (c) 2026 agentsmith29
# License: MIT
# Description: Self-contained guest LXC installer for sonnenfolger

set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C.UTF-8
export LANG=C.UTF-8

APP_NAME="sonnenfolger"
APP_USER="sonnenfolger"
APP_DIR="/opt/sonnenfolger"
CONF_DIR="/etc/sonnenfolger"
DATA_DIR="/var/lib/sonnenfolger"
LOG_DIR="/var/log/sonnenfolger"
WEB_PORT="${WEB_PORT:-8080}"
TIMEZONE="${TIMEZONE:-Europe/Vienna}"
UPDATE_APP_ONLY="${UPDATE_APP_ONLY:-0}"
SYSAP_JSON_FILE="${SYSAP_JSON_FILE:-}"
SYSAP_ENV_FILE="${SYSAP_ENV_FILE:-}"

BL="\033[36m"
GN="\033[1;92m"
YW="\033[33m"
RD="\033[01;31m"
CL="\033[m"

msg_info()  { printf " %bℹ%b %s\n" "${BL}" "${CL}" "$1"; }
msg_ok()    { printf " %b✓%b %s\n" "${GN}" "${CL}" "$1"; }
msg_warn()  { printf " %b⚠%b %s\n" "${YW}" "${CL}" "$1" >&2; }
msg_error() { printf " %b✗%b %s\n" "${RD}" "${CL}" "$1" >&2; }
die()       { msg_error "$1"; exit 1; }

install_os_packages() {
  msg_info "Installing base OS packages..."
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends \
    ca-certificates \
    curl \
    gnupg \
    iproute2 \
    procps \
    tzdata

  if [[ -f "/usr/share/zoneinfo/${TIMEZONE}" ]]; then
    ln -snf "/usr/share/zoneinfo/${TIMEZONE}" /etc/localtime
    printf "%s\n" "${TIMEZONE}" >/etc/timezone
  fi

  local need_node="1"
  if command -v node >/dev/null 2>&1; then
    local major
    major="$(node -v | sed 's/^v//' | cut -d. -f1)"
    if [[ "${major}" =~ ^[0-9]+$ ]] && (( major >= 20 )); then
      need_node="0"
      msg_ok "Using existing Node.js $(node -v)."
    fi
  fi

  if [[ "${need_node}" == "1" ]]; then
    msg_info "Installing Node.js 22 LTS from NodeSource..."
    mkdir -p /etc/apt/keyrings
    curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
      | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg
    chmod 0644 /etc/apt/keyrings/nodesource.gpg
    echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_22.x nodistro main" \
      >/etc/apt/sources.list.d/nodesource.list
    apt-get update -qq
    apt-get install -y -qq nodejs
    msg_ok "Installed Node.js $(node -v) / npm $(npm -v)."
  fi
}

setup_user_and_dirs() {
  if ! id -u "${APP_USER}" >/dev/null 2>&1; then
    useradd --system --no-create-home --shell /usr/sbin/nologin "${APP_USER}"
  fi
  mkdir -p \
    "${APP_DIR}/src/freeathome" \
    "${APP_DIR}/src/solar" \
    "${APP_DIR}/src/weather" \
    "${APP_DIR}/src/tracker" \
    "${APP_DIR}/src/web" \
    "${APP_DIR}/public" \
    "${CONF_DIR}" \
    "${DATA_DIR}" \
    "${LOG_DIR}"
}

write_app_files() {
  msg_info "Writing ${APP_NAME} application files to ${APP_DIR}..."
  # === BEGIN EMBEDDED APP FILES ===
  cat <<'__SONNENFOLGER_EOF_PACKAGE_JSON__' >"${APP_DIR}/package.json"
{
  "name": "sonnenfolger",
  "version": "1.0.0",
  "description": "Solar Blind & Slat Tracker (Sonnenfolger) for ABB / Busch-Jaeger free@home with Satellite Map Polygon Setup, Weather Intensity & 0-24h Curve Editor",
  "type": "module",
  "main": "dist/index.js",
  "scripts": {
    "build": "tsc",
    "start": "node dist/index.js",
    "dev": "tsx src/index.ts",
    "test": "node --import tsx --test --test-force-exit tests/*.test.ts"
  },
  "engines": {
    "node": ">=20.0.0"
  },
  "dependencies": {
    "ws": "^8.18.0"
  },
  "devDependencies": {
    "@types/node": "^22.0.0",
    "@types/ws": "^8.18.1",
    "tsx": "^4.19.2",
    "typescript": "^5.8.2"
  }
}
__SONNENFOLGER_EOF_PACKAGE_JSON__
  cat <<'__SONNENFOLGER_EOF_TSCONFIG_JSON__' >"${APP_DIR}/tsconfig.json"
{
  "compilerOptions": {
    "target": "ES2022",
    "module": "NodeNext",
    "moduleResolution": "NodeNext",
    "outDir": "./dist",
    "rootDir": "./src",
    "strict": true,
    "esModuleInterop": true,
    "skipLibCheck": true,
    "resolveJsonModule": true,
    "declaration": false,
    "sourceMap": true
  },
  "include": ["src/**/*"],
  "exclude": ["node_modules", "dist", "tests"]
}
__SONNENFOLGER_EOF_TSCONFIG_JSON__
  cat <<'__SONNENFOLGER_EOF_SRC_INDEX_TS__' >"${APP_DIR}/src/index.ts"
import { ConfigStore } from './config.js';
import { FreeAtHomeBlindClient } from './freeathome/client.js';
import { StructuredLogger } from './logger.js';
import { TrackingEngine } from './tracker/engine.js';
import { WeatherService } from './weather/provider.js';
import { SonnenfolgerWebServer } from './web/server.js';

export interface SonnenfolgerApp {
  configStore: ConfigStore;
  logger: StructuredLogger;
  freeAtHome: FreeAtHomeBlindClient;
  weatherService: WeatherService;
  engine: TrackingEngine;
  webServer: SonnenfolgerWebServer;
  shutdown: () => Promise<void>;
}

export async function bootstrap(options?: {
  configPath?: string;
  dataDir?: string;
  publicDir?: string;
  skipInitialWeatherFetch?: boolean;
}): Promise<SonnenfolgerApp> {
  const configStore = new ConfigStore({
    configPath: options?.configPath,
    dataDir: options?.dataDir,
  });
  const cfg = configStore.get();

  const logger = new StructuredLogger({
    level: cfg.logging.level,
    maxEntries: cfg.logging.maxMemoryEntries,
    logFilePath: cfg.logging.logFilePath,
  });

  logger.info('boot', 'Starting Sonnenfolger (free@home Solar Blind Tracker)...', {
    version: '1.0.0',
    node: process.version,
    configPath: configStore.configPath,
    webPort: cfg.web.port,
  });

  const freeAtHome = new FreeAtHomeBlindClient(cfg.sysap, logger);
  const weatherService = new WeatherService({
    logger,
    getLocation: () => configStore.get().location,
    getWeatherCfg: () => configStore.get().weather,
    getLocalOverlay: () => freeAtHome.getLocalWeather(),
  });
  const engine = new TrackingEngine({
    configStore,
    freeAtHome,
    weatherService,
    logger,
  });
  const webServer = new SonnenfolgerWebServer({
    configStore,
    freeAtHome,
    weatherService,
    engine,
    logger,
    publicDir: options?.publicDir,
  });

  await webServer.start();
  await freeAtHome.start();
  if (!options?.skipInitialWeatherFetch) {
    weatherService.start();
  }
  engine.start();

  let shuttingDown = false;
  const shutdown = async () => {
    if (shuttingDown) return;
    shuttingDown = true;
    logger.info('boot', 'Shutting down Sonnenfolger...');
    engine.stop();
    weatherService.stop();
    freeAtHome.stop();
    await webServer.stop();
    logger.close();
  };

  return { configStore, logger, freeAtHome, weatherService, engine, webServer, shutdown };
}

const isMain = process.argv[1] && import.meta.url.endsWith(process.argv[1].replace(/^.*\//, ''));
if (isMain || process.argv[1]?.endsWith('index.ts') || process.argv[1]?.endsWith('index.js')) {
  bootstrap()
    .then((app) => {
      const handleSignal = (sig: string) => {
        app.logger.info('boot', `Received ${sig}`);
        app
          .shutdown()
          .then(() => process.exit(0))
          .catch(() => process.exit(1));
      };
      process.on('SIGINT', () => handleSignal('SIGINT'));
      process.on('SIGTERM', () => handleSignal('SIGTERM'));
    })
    .catch((err) => {
      console.error('Fatal Sonnenfolger startup error:', err);
      process.exit(1);
    });
}
__SONNENFOLGER_EOF_SRC_INDEX_TS__
  cat <<'__SONNENFOLGER_EOF_SRC_LOGGER_TS__' >"${APP_DIR}/src/logger.ts"
import { EventEmitter } from 'node:events';
import fs from 'node:fs';
import path from 'node:path';

export type LogLevel = 'debug' | 'info' | 'warn' | 'error';

export interface LogEntry {
  id: number;
  timestamp: string;
  level: LogLevel;
  component: string;
  message: string;
  meta?: Record<string, unknown>;
}

const LEVEL_WEIGHT: Record<LogLevel, number> = {
  debug: 10,
  info: 20,
  warn: 30,
  error: 40,
};

const SECRET_KEY_RE = /(pass(word)?|secret|token|authorization|apikey|api_key|cookie|credential)/i;

export function redactMeta(value: unknown, depth = 0): unknown {
  if (depth > 6 || value === null || value === undefined) return value;
  if (Array.isArray(value)) return value.map((item) => redactMeta(item, depth + 1));
  if (typeof value === 'object') {
    const out: Record<string, unknown> = {};
    for (const [k, v] of Object.entries(value as Record<string, unknown>)) {
      out[k] = SECRET_KEY_RE.test(k) ? '[REDACTED]' : redactMeta(v, depth + 1);
    }
    return out;
  }
  return value;
}

export class StructuredLogger extends EventEmitter {
  private level: LogLevel;
  private maxEntries: number;
  private entries: LogEntry[] = [];
  private nextId = 1;
  private fileStream: fs.WriteStream | null = null;

  constructor(options?: { level?: LogLevel; maxEntries?: number; logFilePath?: string }) {
    super();
    this.setMaxListeners(50);
    this.level = options?.level ?? 'info';
    this.maxEntries = options?.maxEntries ?? 2000;
    if (options?.logFilePath) {
      try {
        fs.mkdirSync(path.dirname(options.logFilePath), { recursive: true });
        this.fileStream = fs.createWriteStream(options.logFilePath, { flags: 'a', mode: 0o640 });
        this.fileStream.on('error', () => {
          this.fileStream = null;
        });
      } catch {
        this.fileStream = null;
      }
    }
  }

  public getLevel(): LogLevel {
    return this.level;
  }

  public setLevel(level: LogLevel): void {
    const prev = this.level;
    this.level = level;
    this.info('logger', `Log level changed from '${prev}' to '${level}'`, { previous: prev, current: level });
  }

  public log(level: LogLevel, component: string, message: string, meta?: Record<string, unknown>): LogEntry | null {
    if (LEVEL_WEIGHT[level] < LEVEL_WEIGHT[this.level]) return null;
    const entry: LogEntry = {
      id: this.nextId++,
      timestamp: new Date().toISOString(),
      level,
      component,
      message,
      ...(meta ? { meta: redactMeta(meta) as Record<string, unknown> } : {}),
    };
    this.entries.push(entry);
    if (this.entries.length > this.maxEntries) {
      this.entries.splice(0, this.entries.length - this.maxEntries);
    }
    const line = `[${entry.timestamp}] [${level.toUpperCase().padEnd(5)}] [${component}] ${message}${
      entry.meta ? ` ${JSON.stringify(entry.meta)}` : ''
    }`;
    if (level === 'error') console.error(line);
    else if (level === 'warn') console.warn(line);
    else console.log(line);

    if (this.fileStream) {
      try {
        this.fileStream.write(`${JSON.stringify(entry)}\n`);
      } catch {
        // ignore write errors
      }
    }
    this.emit('entry', entry);
    return entry;
  }

  public debug(component: string, message: string, meta?: Record<string, unknown>) {
    return this.log('debug', component, message, meta);
  }
  public info(component: string, message: string, meta?: Record<string, unknown>) {
    return this.log('info', component, message, meta);
  }
  public warn(component: string, message: string, meta?: Record<string, unknown>) {
    return this.log('warn', component, message, meta);
  }
  public error(component: string, message: string, meta?: Record<string, unknown>) {
    return this.log('error', component, message, meta);
  }

  public getEntries(filter?: { level?: LogLevel; component?: string; search?: string; limit?: number }): LogEntry[] {
    let list = this.entries;
    if (filter?.level) {
      const minW = LEVEL_WEIGHT[filter.level];
      list = list.filter((e) => LEVEL_WEIGHT[e.level] >= minW);
    }
    if (filter?.component) {
      const c = filter.component.toLowerCase();
      list = list.filter((e) => e.component.toLowerCase().includes(c));
    }
    if (filter?.search) {
      const q = filter.search.toLowerCase();
      list = list.filter(
        (e) =>
          e.message.toLowerCase().includes(q) ||
          e.component.toLowerCase().includes(q) ||
          (e.meta ? JSON.stringify(e.meta).toLowerCase().includes(q) : false),
      );
    }
    const limit = Math.max(1, Math.min(2000, filter?.limit ?? 500));
    return list.slice(-limit);
  }

  public clear(): void {
    this.entries = [];
  }

  public close(): void {
    if (this.fileStream) {
      this.fileStream.end();
      this.fileStream = null;
    }
  }
}
__SONNENFOLGER_EOF_SRC_LOGGER_TS__
  cat <<'__SONNENFOLGER_EOF_SRC_CONFIG_TS__' >"${APP_DIR}/src/config.ts"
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
__SONNENFOLGER_EOF_SRC_CONFIG_TS__
  cat <<'__SONNENFOLGER_EOF_SRC_SOLAR_SUN_TS__' >"${APP_DIR}/src/solar/sun.ts"
import type { CurvePoint, HouseSide, LatLng, TrackerCurve } from '../config.js';
import { azimuthToCompass } from '../config.js';

const DEG = Math.PI / 180;
const RAD = 180 / Math.PI;

export interface SolarPosition {
  timestamp: string;
  minuteOfDay: number;
  azimuthDeg: number;
  elevationDeg: number;
  zenithDeg: number;
  clearSkyGhiWm2: number;
  clearSkyDniWm2: number;
  isDaylight: boolean;
}

export interface SunDaySummary {
  dateIso: string;
  sunriseMinute: number | null;
  solarNoonMinute: number;
  sunsetMinute: number | null;
  maxElevationDeg: number;
  daylightMinutes: number;
}

export interface ComputedEdgeGeometry {
  edgeIndex: number;
  start: LatLng;
  end: LatLng;
  midpoint: LatLng;
  lengthMeters: number;
  /** Bearing along the wall from start to end [0, 360) */
  wallBearingDeg: number;
  /** Outward-facing normal azimuth [0, 360), 0=N, 90=E, 180=S, 270=W */
  outwardAzimuthDeg: number;
  compass: string;
}

export interface FacadeIncidence {
  facadeAzimuthDeg: number;
  relativeAzimuthDeg: number;
  isSunOnFacade: boolean;
  /** True 3D angle of incidence between sun ray and surface outward normal (0 = perpendicular/head-on, 90 = grazing) */
  incidenceAngleDeg: number;
  cosIncidence: number;
  /** Vertical profile angle Omega in degrees (projection onto vertical plane perpendicular to facade) */
  profileAngleDeg: number;
  /** Exact Raffstore slat tilt from horizontal (0=flat/open, 90=vertical/closed) that blocks 100% direct rays */
  cutoffSlatDeg: number;
  cutoffSlatPct: number;
  /** Slat tilt aligned parallel with sun rays so low winter sun enters room while blind stays down */
  solarGainSlatDeg: number;
  solarGainSlatPct: number;
  /** Effective irradiance on this facade surface in W/m2 */
  effectiveIrradianceWm2: number;
}

export function normalizeDeg(deg: number): number {
  return ((deg % 360) + 360) % 360;
}

export function wrap180(deg: number): number {
  let d = ((deg + 180) % 360 + 360) % 360 - 180;
  if (d === -180) d = 180;
  return d;
}

/**
 * Local minute of day [0, 1440) for a given Date in a named IANA timezone.
 */
export function getMinuteOfDayInTz(date: Date, timeZone: string): number {
  try {
    const parts = new Intl.DateTimeFormat('en-GB', {
      timeZone,
      hour12: false,
      hour: '2-digit',
      minute: '2-digit',
    }).formatToParts(date);
    const h = Number(parts.find((p) => p.type === 'hour')?.value ?? 0) % 24;
    const m = Number(parts.find((p) => p.type === 'minute')?.value ?? 0);
    return h * 60 + m;
  } catch {
    return date.getHours() * 60 + date.getMinutes();
  }
}

/**
 * Construct a Date corresponding to YYYY-MM-DD + local minuteOfDay in an IANA timezone.
 */
export function dateAtLocalMinute(dateIso: string, minuteOfDay: number, timeZone: string): Date {
  const [y, m, d] = dateIso.split('-').map(Number);
  const clampedMin = Math.max(0, Math.min(1439, Math.round(minuteOfDay)));
  const hh = Math.floor(clampedMin / 60);
  const mm = clampedMin % 60;
  // Iterative offset resolution (handles DST transitions accurately)
  let guessUtc = Date.UTC(y, m - 1, d, hh, mm, 0);
  for (let i = 0; i < 2; i++) {
    const actualMin = getMinuteOfDayInTz(new Date(guessUtc), timeZone);
    let diffMin = clampedMin - actualMin;
    if (diffMin > 720) diffMin -= 1440;
    if (diffMin < -720) diffMin += 1440;
    guessUtc += diffMin * 60_000;
  }
  return new Date(guessUtc);
}

export function getDateIsoInTz(date: Date, timeZone: string): string {
  try {
    const parts = new Intl.DateTimeFormat('en-CA', {
      timeZone,
      year: 'numeric',
      month: '2-digit',
      day: '2-digit',
    }).formatToParts(date);
    const y = parts.find((p) => p.type === 'year')?.value ?? '2026';
    const m = parts.find((p) => p.type === 'month')?.value ?? '01';
    const d = parts.find((p) => p.type === 'day')?.value ?? '01';
    return `${y}-${m}-${d}`;
  } catch {
    return date.toISOString().slice(0, 10);
  }
}

/**
 * High-accuracy NOAA / Jean Meeus solar position algorithm.
 * Accuracy: ~0.01–0.05 deg for azimuth & elevation.
 */
export function getSolarPosition(date: Date, latDeg: number, lngDeg: number, timeZone = 'Europe/Vienna'): SolarPosition {
  const julianDay = date.getTime() / 86400000 + 2440587.5;
  const jc = (julianDay - 2451545.0) / 36525.0;

  const geomMeanLongSun = normalizeDeg(280.46646 + jc * (36000.76983 + jc * 0.0003032));
  const geomMeanAnomSun = 357.52911 + jc * (35999.05029 - 0.0001537 * jc);
  const eccentEarthOrbit = 0.016708634 - jc * (0.000042037 + 0.0000001267 * jc);

  const sunEqOfCtr =
    Math.sin(geomMeanAnomSun * DEG) * (1.914602 - jc * (0.004817 + 0.000014 * jc)) +
    Math.sin(2 * geomMeanAnomSun * DEG) * (0.019993 - 0.000101 * jc) +
    Math.sin(3 * geomMeanAnomSun * DEG) * 0.000289;

  const sunTrueLong = geomMeanLongSun + sunEqOfCtr;
  const sunAppLong = sunTrueLong - 0.00569 - 0.00478 * Math.sin((125.04 - 1934.136 * jc) * DEG);

  const meanObliqEcliptic = 23 + (26 + (21.448 - jc * (46.815 + jc * (0.00059 - jc * 0.001813))) / 60) / 60;
  const obliqCorr = meanObliqEcliptic + 0.00256 * Math.cos((125.04 - 1934.136 * jc) * DEG);

  const sunDeclinRad = Math.asin(Math.sin(obliqCorr * DEG) * Math.sin(sunAppLong * DEG));
  const varY = Math.tan((obliqCorr / 2) * DEG) ** 2;

  const eqOfTimeMin =
    4 *
    RAD *
    (varY * Math.sin(2 * geomMeanLongSun * DEG) -
      2 * eccentEarthOrbit * Math.sin(geomMeanAnomSun * DEG) +
      4 * eccentEarthOrbit * varY * Math.sin(geomMeanAnomSun * DEG) * Math.cos(2 * geomMeanLongSun * DEG) -
      0.5 * varY * varY * Math.sin(4 * geomMeanLongSun * DEG) -
      1.25 * eccentEarthOrbit * eccentEarthOrbit * Math.sin(2 * geomMeanAnomSun * DEG));

  const utcMinutes =
    date.getUTCHours() * 60 + date.getUTCMinutes() + date.getUTCSeconds() / 60 + date.getUTCMilliseconds() / 60000;
  const trueSolarTimeMin = ((utcMinutes + eqOfTimeMin + 4 * lngDeg) % 1440 + 1440) % 1440;
  const hourAngleDeg = trueSolarTimeMin / 4 < 0 ? trueSolarTimeMin / 4 + 180 : trueSolarTimeMin / 4 - 180;

  const latRad = latDeg * DEG;
  const haRad = hourAngleDeg * DEG;

  const cosZenith = Math.max(
    -1,
    Math.min(1, Math.sin(latRad) * Math.sin(sunDeclinRad) + Math.cos(latRad) * Math.cos(sunDeclinRad) * Math.cos(haRad)),
  );
  const zenithDeg = Math.acos(cosZenith) * RAD;
  const rawElev = 90 - zenithDeg;

  // Approximate atmospheric refraction correction
  let refractionDeg = 0;
  if (rawElev > 85) refractionDeg = 0;
  else if (rawElev > 5) {
    const t = Math.tan(rawElev * DEG);
    refractionDeg = (58.1 / t - 0.07 / t ** 3 + 0.000086 / t ** 5) / 3600;
  } else if (rawElev > -0.575) {
    refractionDeg = (1735 + rawElev * (-518.2 + rawElev * (103.4 + rawElev * (-12.79 + rawElev * 0.711)))) / 3600;
  } else {
    refractionDeg = -20.772 / Math.tan(rawElev * DEG) / 3600;
  }
  const elevationDeg = rawElev + refractionDeg;

  const denom = Math.cos(latRad) * Math.sin(zenithDeg * DEG);
  let azimuthDeg = 180;
  if (Math.abs(denom) > 1e-9) {
    const cosAz = Math.max(
      -1,
      Math.min(1, (Math.sin(latRad) * cosZenith - Math.sin(sunDeclinRad)) / denom),
    );
    const ac = Math.acos(cosAz) * RAD;
    azimuthDeg = hourAngleDeg > 0 ? normalizeDeg(ac + 180) : normalizeDeg(540 - ac);
  }

  // Clear-sky solar irradiance estimate (Meinel / Haurwitz air-mass model)
  let clearSkyDniWm2 = 0;
  let clearSkyGhiWm2 = 0;
  if (elevationDeg > 0.5) {
    const sinE = Math.sin(elevationDeg * DEG);
    const airMass = 1 / (sinE + 0.50572 * Math.pow(elevationDeg + 6.07995, -1.6364));
    clearSkyDniWm2 = Math.round(1353 * Math.pow(0.7, Math.pow(airMass, 0.678)));
    clearSkyGhiWm2 = Math.round(clearSkyDniWm2 * sinE * 1.1);
  }

  return {
    timestamp: date.toISOString(),
    minuteOfDay: getMinuteOfDayInTz(date, timeZone),
    azimuthDeg: Math.round(azimuthDeg * 100) / 100,
    elevationDeg: Math.round(elevationDeg * 100) / 100,
    zenithDeg: Math.round(zenithDeg * 100) / 100,
    clearSkyGhiWm2,
    clearSkyDniWm2,
    isDaylight: elevationDeg > 0,
  };
}

export function getSunDaySummary(dateIso: string, latDeg: number, lngDeg: number, timeZone = 'Europe/Vienna'): SunDaySummary {
  let sunriseMinute: number | null = null;
  let sunsetMinute: number | null = null;
  let maxElevationDeg = -90;
  let solarNoonMinute = 720;
  let prevElev = -90;

  for (let m = 0; m < 1440; m += 5) {
    const pos = getSolarPosition(dateAtLocalMinute(dateIso, m, timeZone), latDeg, lngDeg, timeZone);
    if (pos.elevationDeg > maxElevationDeg) {
      maxElevationDeg = pos.elevationDeg;
      solarNoonMinute = m;
    }
    if (m > 0 && prevElev <= 0 && pos.elevationDeg > 0 && sunriseMinute === null) {
      sunriseMinute = m;
    }
    if (m > 0 && prevElev > 0 && pos.elevationDeg <= 0) {
      sunsetMinute = m;
    }
    prevElev = pos.elevationDeg;
  }

  const daylightMinutes =
    sunriseMinute !== null && sunsetMinute !== null ? Math.max(0, sunsetMinute - sunriseMinute) : 0;

  return {
    dateIso,
    sunriseMinute,
    solarNoonMinute,
    sunsetMinute,
    maxElevationDeg: Math.round(maxElevationDeg * 10) / 10,
    daylightMinutes,
  };
}

/**
 * Compute exact edge lengths & outward-facing normal azimuths for any arbitrary N-sided house polygon.
 * Uses local ENU tangent plane projection & signed shoelace area so outward normals ALWAYS point
 * outside the house regardless of clockwise or counter-clockwise drawing order.
 */
export function computePolygonSides(polygon: LatLng[]): ComputedEdgeGeometry[] {
  if (polygon.length < 3) return [];

  const refLat = polygon.reduce((s, p) => s + p.lat, 0) / polygon.length;
  const refLng = polygon.reduce((s, p) => s + p.lng, 0) / polygon.length;
  const metersPerDegLat = 111320;
  const metersPerDegLng = 111320 * Math.cos(refLat * DEG);

  const enu = polygon.map((p) => ({
    x: (p.lng - refLng) * metersPerDegLng, // East (+)
    y: (p.lat - refLat) * metersPerDegLat, // North (+)
  }));

  // Signed shoelace area: > 0 means CCW in ENU (interior is on the LEFT of each directed edge)
  let signedArea2 = 0;
  for (let i = 0; i < enu.length; i++) {
    const a = enu[i];
    const b = enu[(i + 1) % enu.length];
    signedArea2 += a.x * b.y - b.x * a.y;
  }
  const isCcw = signedArea2 >= 0;

  const sides: ComputedEdgeGeometry[] = [];
  for (let i = 0; i < polygon.length; i++) {
    const aGeo = polygon[i];
    const bGeo = polygon[(i + 1) % polygon.length];
    const a = enu[i];
    const b = enu[(i + 1) % enu.length];
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const lengthMeters = Math.hypot(dx, dy);

    // Compass bearing of edge vector (dx=East, dy=North): atan2(East, North)
    const wallBearingDeg = normalizeDeg(Math.atan2(dx, dy) * RAD);

    // If CCW (interior on left), outward normal is to the RIGHT (+90 deg clockwise in compass).
    // If CW (interior on right), outward normal is to the LEFT (-90 deg counter-clockwise in compass).
    const outwardAzimuthDeg = normalizeDeg(wallBearingDeg + (isCcw ? 90 : -90));

    sides.push({
      edgeIndex: i,
      start: aGeo,
      end: bGeo,
      midpoint: { lat: (aGeo.lat + bGeo.lat) / 2, lng: (aGeo.lng + bGeo.lng) / 2 },
      lengthMeters: Math.round(lengthMeters * 10) / 10,
      wallBearingDeg: Math.round(wallBearingDeg * 10) / 10,
      outwardAzimuthDeg: Math.round(outwardAzimuthDeg * 10) / 10,
      compass: azimuthToCompass(outwardAzimuthDeg),
    });
  }
  return sides;
}

/**
 * Exact 3D solar incidence & Venetian/Raffstore slat tilt geometry on a facade (or sloped roof window).
 * surfaceTiltDeg: 90 = vertical facade wall (default), 0 = flat horizontal skylight.
 */
export function computeFacadeIncidence(params: {
  sun: SolarPosition;
  facadeAzimuthDeg: number;
  fovHalfDeg?: number;
  minElevationDeg?: number;
  slatRatio?: number;
  surfaceTiltDeg?: number;
  directNormalIrradianceWm2?: number;
  diffuseIrradianceWm2?: number;
}): FacadeIncidence {
  const {
    sun,
    facadeAzimuthDeg,
    fovHalfDeg = 82,
    minElevationDeg = 5,
    slatRatio = 0.85,
    surfaceTiltDeg = 90,
    directNormalIrradianceWm2 = sun.clearSkyDniWm2,
    diffuseIrradianceWm2 = Math.round(sun.clearSkyGhiWm2 * 0.18),
  } = params;

  const relAz = wrap180(sun.azimuthDeg - facadeAzimuthDeg);
  const elevRad = sun.elevationDeg * DEG;
  const relAzRad = relAz * DEG;
  const tiltRad = surfaceTiltDeg * DEG;

  // General tilted-surface cos(theta_i) formula:
  // For vertical wall (tilt=90): cos(elev) * cos(relAz)
  // For flat roof (tilt=0): sin(elev)
  const cosIncidenceRaw =
    Math.sin(elevRad) * Math.cos(tiltRad) +
    Math.cos(elevRad) * Math.sin(tiltRad) * Math.cos(relAzRad);
  const cosIncidence = Math.max(0, cosIncidenceRaw);
  const incidenceAngleDeg = cosIncidence > 0 ? Math.acos(Math.min(1, cosIncidence)) * RAD : 90;

  const isSunOnFacade =
    sun.elevationDeg >= minElevationDeg &&
    cosIncidence > 0.01 &&
    (surfaceTiltDeg < 45 || Math.abs(relAz) <= fovHalfDeg);

  // Vertical profile angle Omega = atan(tan(elevation) / cos(relAz))
  let profileAngleDeg = 0;
  if (isSunOnFacade) {
    const cosRel = Math.max(0.08, Math.cos(relAzRad));
    profileAngleDeg = Math.atan(Math.tan(elevRad) / cosRel) * RAD;
  }

  // Exact Raffstore cut-off angle: blocks direct sun rays while keeping slats as open as possible!
  // sin(beta + Omega) = (d/w) * cos(Omega) => beta = asin(clamp((d/w)*cos(Omega))) - Omega
  let cutoffSlatDeg = 0;
  if (isSunOnFacade) {
    const omegaRad = profileAngleDeg * DEG;
    const rhs = Math.min(1, Math.max(-1, slatRatio * Math.cos(omegaRad)));
    cutoffSlatDeg = Math.max(0, Math.min(90, Math.asin(rhs) * RAD - profileAngleDeg));
  }
  const cutoffSlatPct = Math.round((cutoffSlatDeg / 90) * 100);

  // Winter solar-gain slat angle: slats tilt parallel to incoming sun rays (beta = 90 - Omega? No:
  // horizontal slat = 0 deg lets horizontal ray through; ray descending at angle Omega passes straight
  // between slats tilted UPWARD by Omega, or in standard outward-tilted Raffstore slats (0=horizontal,
  // 90=vertical), minimum angle 0% lets high sun in and tilting slightly tracks glare -> we map
  // 0 deg (horizontal) at low winter sun up to smooth proportional tracking as elevation rises).
  // Specifically, for passive solar gain without full glare: keep slats nearly aligned with profile angle
  // while staying open enough to admit warm winter sun:
  const solarGainSlatDeg = isSunOnFacade ? Math.max(0, Math.min(65, Math.round(90 - Math.min(90, profileAngleDeg + 25)))) : 0;
  const solarGainSlatPct = Math.round((solarGainSlatDeg / 90) * 100);

  // Effective irradiance hitting this surface (W/m2)
  const skyViewFactor = (1 + Math.cos(tiltRad)) / 2; // 0.5 for vertical wall, 1.0 for flat roof
  const directOnFacade = isSunOnFacade ? directNormalIrradianceWm2 * cosIncidence : 0;
  const effectiveIrradianceWm2 = Math.round(Math.max(0, directOnFacade + diffuseIrradianceWm2 * skyViewFactor));

  return {
    facadeAzimuthDeg: Math.round(facadeAzimuthDeg * 10) / 10,
    relativeAzimuthDeg: Math.round(relAz * 10) / 10,
    isSunOnFacade,
    incidenceAngleDeg: Math.round(incidenceAngleDeg * 10) / 10,
    cosIncidence: Math.round(cosIncidence * 1000) / 1000,
    profileAngleDeg: Math.round(profileAngleDeg * 10) / 10,
    cutoffSlatDeg: Math.round(cutoffSlatDeg * 10) / 10,
    cutoffSlatPct,
    solarGainSlatDeg,
    solarGainSlatPct,
    effectiveIrradianceWm2,
  };
}

/**
 * Evaluate a 0-24h TrackerCurve at any minute in [0, 1440].
 * Supports: 'linear', 'step', and 'smooth' (Fritsch-Carlson monotone cubic spline, zero overshoot).
 */
export function evaluateCurve(curve: TrackerCurve, minute: number): number {
  const pts = curve.points;
  if (!pts || pts.length === 0) return 0;
  const x = Math.max(0, Math.min(1440, minute));
  if (pts.length === 1 || x <= pts[0].minute) return pts[0].value;
  if (x >= pts[pts.length - 1].minute) return pts[pts.length - 1].value;

  // Locate segment i such that pts[i].minute <= x <= pts[i+1].minute
  let i = 0;
  while (i < pts.length - 2 && pts[i + 1].minute < x) i++;
  const p0 = pts[i];
  const p1 = pts[i + 1];
  const dx = p1.minute - p0.minute;
  if (dx <= 0) return p1.value;

  if (curve.interpolation === 'step') {
    return x >= p1.minute ? p1.value : p0.value;
  }

  const t = (x - p0.minute) / dx;
  if (curve.interpolation === 'linear' || pts.length < 3) {
    return Math.max(0, Math.min(100, Math.round(p0.value + t * (p1.value - p0.value))));
  }

  // Monotone Cubic Hermite interpolation (Fritsch-Carlson) — guarantees no overshoot outside [0, 100]
  const n = pts.length;
  const slopes: number[] = [];
  for (let k = 0; k < n - 1; k++) {
    const d = pts[k + 1].minute - pts[k].minute;
    slopes.push(d > 0 ? (pts[k + 1].value - pts[k].value) / d : 0);
  }
  const tangents: number[] = new Array(n).fill(0);
  tangents[0] = slopes[0];
  tangents[n - 1] = slopes[n - 2];
  for (let k = 1; k < n - 1; k++) {
    if (slopes[k - 1] * slopes[k] <= 0) {
      tangents[k] = 0;
    } else {
      tangents[k] = (slopes[k - 1] + slopes[k]) / 2;
    }
  }
  for (let k = 0; k < n - 1; k++) {
    if (Math.abs(slopes[k]) < 1e-9) {
      tangents[k] = 0;
      tangents[k + 1] = 0;
    } else {
      const a = tangents[k] / slopes[k];
      const b = tangents[k + 1] / slopes[k];
      const h = Math.hypot(a, b);
      if (h > 3) {
        const scale = 3 / h;
        tangents[k] = scale * a * slopes[k];
        tangents[k + 1] = scale * b * slopes[k];
      }
    }
  }

  const t2 = t * t;
  const t3 = t2 * t;
  const h00 = 2 * t3 - 3 * t2 + 1;
  const h10 = t3 - 2 * t2 + t;
  const h01 = -2 * t3 + 3 * t2;
  const h11 = t3 - t2;
  const y = h00 * p0.value + h10 * dx * tangents[i] + h01 * p1.value + h11 * dx * tangents[i + 1];
  return Math.max(0, Math.min(100, Math.round(y)));
}

export type CurvePresetName =
  | 'summer_cutoff'
  | 'summer_close'
  | 'winter_slat_track'
  | 'linear_sun_track'
  | 'daylight_open';

/**
 * Generates physics-based 0-24h position & slat curves tailored to a specific house side's
 * actual solar window on the chosen date.
 */
export function generatePresetCurves(
  preset: CurvePresetName,
  side: Pick<HouseSide, 'azimuthDeg' | 'fovHalfDeg' | 'minElevationDeg' | 'slatRatio'>,
  lat: number,
  lng: number,
  dateIso: string,
  timeZone = 'Europe/Vienna',
): { positionCurve: TrackerCurve; slatCurve: TrackerCurve } {
  const hits: Array<{ minute: number; inc: FacadeIncidence; sun: SolarPosition }> = [];
  const summary = getSunDaySummary(dateIso, lat, lng, timeZone);

  for (let m = 0; m < 1440; m += 30) {
    const sun = getSolarPosition(dateAtLocalMinute(dateIso, m, timeZone), lat, lng, timeZone);
    const inc = computeFacadeIncidence({
      sun,
      facadeAzimuthDeg: side.azimuthDeg,
      fovHalfDeg: side.fovHalfDeg,
      minElevationDeg: side.minElevationDeg,
      slatRatio: side.slatRatio,
    });
    if (inc.isSunOnFacade) {
      hits.push({ minute: m, inc, sun });
    }
  }

  const sunrise = summary.sunriseMinute ?? 420;
  const sunset = summary.sunsetMinute ?? 1140;
  const firstHit = hits.length > 0 ? hits[0].minute : Math.max(sunrise, 540);
  const lastHit = hits.length > 0 ? hits[hits.length - 1].minute + 30 : Math.min(sunset, 1020);

  if (preset === 'daylight_open') {
    return {
      positionCurve: {
        interpolation: 'step',
        points: [
          { minute: 0, value: 100 },
          { minute: Math.max(360, sunrise), value: 0 },
          { minute: Math.min(1380, sunset + 30), value: 100 },
          { minute: 1440, value: 100 },
        ],
      },
      slatCurve: {
        interpolation: 'step',
        points: [
          { minute: 0, value: 100 },
          { minute: Math.max(360, sunrise), value: 0 },
          { minute: Math.min(1380, sunset + 30), value: 100 },
          { minute: 1440, value: 100 },
        ],
      },
    };
  }

  if (preset === 'summer_close') {
    const posPts: CurvePoint[] = [
      { minute: 0, value: 100 },
      { minute: Math.max(360, sunrise), value: 0 },
      { minute: Math.max(sunrise + 15, firstHit), value: 100 },
      { minute: Math.min(sunset - 15, lastHit), value: 0 },
      { minute: Math.min(1380, sunset + 30), value: 100 },
      { minute: 1440, value: 100 },
    ];
    return {
      positionCurve: { interpolation: 'step', points: sortAndDedupPoints(posPts) },
      slatCurve: { interpolation: 'step', points: sortAndDedupPoints(posPts) },
    };
  }

  if (preset === 'winter_slat_track') {
    // Keep blinds lowered all day (100%) and track slats smoothly with the sun!
    const slatPts: CurvePoint[] = [
      { minute: 0, value: 100 },
      { minute: Math.max(390, sunrise), value: 40 },
    ];
    if (hits.length > 0) {
      const step = Math.max(1, Math.floor(hits.length / 6));
      for (let i = 0; i < hits.length; i += step) {
        slatPts.push({ minute: hits[i].minute, value: hits[i].inc.solarGainSlatPct });
      }
      const last = hits[hits.length - 1];
      slatPts.push({ minute: last.minute + 30, value: Math.max(20, last.inc.solarGainSlatPct) });
    } else {
      slatPts.push({ minute: 720, value: 15 });
    }
    slatPts.push({ minute: Math.min(1350, sunset + 15), value: 100 });
    slatPts.push({ minute: 1440, value: 100 });

    return {
      positionCurve: {
        interpolation: 'step',
        points: [
          { minute: 0, value: 100 },
          { minute: 1440, value: 100 },
        ],
      },
      slatCurve: { interpolation: 'linear', points: sortAndDedupPoints(slatPts) },
    };
  }

  if (preset === 'linear_sun_track') {
    // Pure linear ramp across the facade sun window
    const slatPts: CurvePoint[] = [
      { minute: 0, value: 100 },
      { minute: Math.max(360, sunrise), value: 0 },
      { minute: firstHit, value: 20 },
      { minute: Math.round((firstHit + lastHit) / 2), value: 75 },
      { minute: lastHit, value: 20 },
      { minute: Math.min(1380, sunset + 30), value: 100 },
      { minute: 1440, value: 100 },
    ];
    const posPts: CurvePoint[] = [
      { minute: 0, value: 100 },
      { minute: Math.max(360, sunrise), value: 0 },
      { minute: firstHit, value: 100 },
      { minute: lastHit, value: 0 },
      { minute: Math.min(1380, sunset + 30), value: 100 },
      { minute: 1440, value: 100 },
    ];
    return {
      positionCurve: { interpolation: 'step', points: sortAndDedupPoints(posPts) },
      slatCurve: { interpolation: 'linear', points: sortAndDedupPoints(slatPts) },
    };
  }

  // Default: 'summer_cutoff' — lowered during sun hit window, exact trigonometric cut-off slat curve
  const posPts: CurvePoint[] = [
    { minute: 0, value: 100 },
    { minute: Math.max(360, sunrise), value: 0 },
    { minute: firstHit, value: 100 },
    { minute: lastHit, value: 0 },
    { minute: Math.min(1380, sunset + 30), value: 100 },
    { minute: 1440, value: 100 },
  ];
  const slatPts: CurvePoint[] = [
    { minute: 0, value: 100 },
    { minute: Math.max(360, sunrise), value: 0 },
  ];
  if (hits.length > 0) {
    const step = Math.max(1, Math.floor(hits.length / 7));
    for (let i = 0; i < hits.length; i += step) {
      slatPts.push({ minute: hits[i].minute, value: hits[i].inc.cutoffSlatPct });
    }
    slatPts.push({ minute: lastHit, value: 0 });
  }
  slatPts.push({ minute: Math.min(1380, sunset + 30), value: 100 });
  slatPts.push({ minute: 1440, value: 100 });

  return {
    positionCurve: { interpolation: 'step', points: sortAndDedupPoints(posPts) },
    slatCurve: { interpolation: 'smooth', points: sortAndDedupPoints(slatPts) },
  };
}

function sortAndDedupPoints(pts: CurvePoint[]): CurvePoint[] {
  const sorted = pts
    .map((p) => ({
      minute: Math.max(0, Math.min(1440, Math.round(p.minute))),
      value: Math.max(0, Math.min(100, Math.round(p.value))),
    }))
    .sort((a, b) => a.minute - b.minute);
  const out: CurvePoint[] = [];
  for (const p of sorted) {
    if (out.length > 0 && out[out.length - 1].minute === p.minute) {
      out[out.length - 1] = p;
    } else {
      out.push(p);
    }
  }
  return out;
}
__SONNENFOLGER_EOF_SRC_SOLAR_SUN_TS__
  cat <<'__SONNENFOLGER_EOF_SRC_WEATHER_PROVIDER_TS__' >"${APP_DIR}/src/weather/provider.ts"
import type { LocationConfig, WeatherCondition, WeatherConfig } from '../config.js';
import type { StructuredLogger } from '../logger.js';

export interface HourlyWeatherPoint {
  hour: number;
  timeIso: string;
  weatherCode: number;
  condition: WeatherCondition;
  conditionLabel: string;
  temperatureC: number;
  cloudCoverPct: number;
  shortwaveWm2: number;
  directWm2: number;
  dniWm2: number;
  diffuseWm2: number;
  windSpeedKmh: number;
  precipitationMm: number;
}

export interface LocalWeatherOverlay {
  lux?: number;
  outdoorTempC?: number;
  windSpeedMs?: number;
  windAlarm?: boolean;
  rainAlarm?: boolean;
  frostAlarm?: boolean;
  updatedAt?: string;
}

export interface WeatherSnapshot {
  fetchedAt: string;
  providerUsed: string;
  latitude: number;
  longitude: number;
  timezone: string;
  current: {
    weatherCode: number;
    condition: WeatherCondition;
    conditionLabel: string;
    temperatureC: number;
    cloudCoverPct: number;
    shortwaveWm2: number;
    directWm2: number;
    dniWm2: number;
    diffuseWm2: number;
    windSpeedKmh: number;
    windGustsKmh: number;
    precipitationMm: number;
    visibilityM: number;
    isSunny: boolean;
    intensityFactor: number; // 0.0 (dark/storm) .. 1.0 (full clear sun)
  };
  geosphereStation?: {
    stationId: string;
    timestamp: string;
    temperatureC?: number;
    globalRadiationWm2?: number;
    windSpeedMs?: number;
    rainMm?: number;
  };
  localOverlay?: LocalWeatherOverlay;
  hourly: HourlyWeatherPoint[];
  lastError: string | null;
}

export interface GeocodeResult {
  displayName: string;
  lat: number;
  lng: number;
  source: 'google' | 'photon' | 'nominatim' | 'coordinates';
}

export function classifyWmoCode(
  wmoCode: number,
  cloudCoverPct: number,
  directWm2?: number,
  visibilityM?: number,
): { condition: WeatherCondition; label: string } {
  if (wmoCode >= 95) return { condition: 'stormy', label: 'Gewitter / Sturm' };
  if ((wmoCode >= 71 && wmoCode <= 77) || wmoCode === 85 || wmoCode === 86) {
    return { condition: 'snowy', label: 'Schnee' };
  }
  if ((wmoCode >= 51 && wmoCode <= 67) || (wmoCode >= 80 && wmoCode <= 82)) {
    return { condition: 'rainy', label: 'Regen' };
  }
  if (wmoCode === 45 || wmoCode === 48 || (visibilityM !== undefined && visibilityM > 0 && visibilityM < 1200)) {
    return { condition: 'foggy', label: 'Nebel' };
  }
  if (wmoCode === 0 || (wmoCode === 1 && cloudCoverPct < 30)) {
    return { condition: 'sunny', label: 'Sonnig / Klar' };
  }
  if (wmoCode === 1 || wmoCode === 2 || (cloudCoverPct >= 30 && cloudCoverPct < 75)) {
    if (directWm2 !== undefined && directWm2 >= 350 && cloudCoverPct < 45) {
      return { condition: 'sunny', label: 'Überwiegend sonnig' };
    }
    return { condition: 'partly_cloudy', label: 'Leicht bewölkt' };
  }
  return { condition: 'cloudy', label: 'Bewölkt / Bedeckt' };
}

export function parseGoogleMapsCoords(query: string): { lat: number; lng: number } | null {
  const q = query.trim();
  // Match "@48.2082,16.3738" in Google Maps URLs
  const atMatch = q.match(/@(-?\d+(?:\.\d+)?),\s*(-?\d+(?:\.\d+)?)/);
  if (atMatch) {
    const lat = Number(atMatch[1]);
    const lng = Number(atMatch[2]);
    if (Math.abs(lat) <= 90 && Math.abs(lng) <= 180) return { lat, lng };
  }
  // Match raw "48.2082, 16.3738"
  const rawMatch = q.match(/^(-?\d+(?:\.\d+)?)\s*[,;\s]\s*(-?\d+(?:\.\d+)?)$/);
  if (rawMatch) {
    const lat = Number(rawMatch[1]);
    const lng = Number(rawMatch[2]);
    if (Math.abs(lat) <= 90 && Math.abs(lng) <= 180) return { lat, lng };
  }
  return null;
}

export async function geocodeAddress(query: string, googleMapsApiKey?: string): Promise<GeocodeResult[]> {
  const trimmed = query.trim();
  if (!trimmed) return [];

  const direct = parseGoogleMapsCoords(trimmed);
  if (direct) {
    return [
      {
        displayName: `${direct.lat.toFixed(6)}, ${direct.lng.toFixed(6)}`,
        lat: direct.lat,
        lng: direct.lng,
        source: 'coordinates',
      },
    ];
  }

  // 1. If Google Maps API key is configured, use official Google Geocoding API
  if (googleMapsApiKey && googleMapsApiKey.trim()) {
    try {
      const url = `https://maps.googleapis.com/maps/api/geocode/json?address=${encodeURIComponent(trimmed)}&language=de&key=${encodeURIComponent(googleMapsApiKey.trim())}`;
      const res = await fetch(url, { signal: AbortSignal.timeout(7000) });
      if (res.ok) {
        const data = (await res.json()) as any;
        if (data.status === 'OK' && Array.isArray(data.results)) {
          return data.results.slice(0, 6).map((r: any) => ({
            displayName: String(r.formatted_address ?? trimmed),
            lat: Number(r.geometry?.location?.lat),
            lng: Number(r.geometry?.location?.lng),
            source: 'google' as const,
          }));
        }
      }
    } catch {
      // fall through to Photon / Nominatim
    }
  }

  // 2. Photon (Komoot / OpenStreetMap) — fast, free, no API key required
  try {
    const url = `https://photon.komoot.io/api/?q=${encodeURIComponent(trimmed)}&limit=6&lang=de`;
    const res = await fetch(url, {
      headers: { 'User-Agent': 'Sonnenfolger/1.0 (self-hosted smart home)' },
      signal: AbortSignal.timeout(7000),
    });
    if (res.ok) {
      const data = (await res.json()) as any;
      const features = Array.isArray(data?.features) ? data.features : [];
      const mapped: GeocodeResult[] = features
        .filter((f: any) => Array.isArray(f?.geometry?.coordinates))
        .map((f: any) => {
          const p = f.properties ?? {};
          const parts = [
            p.name,
            [p.street, p.housenumber].filter(Boolean).join(' '),
            [p.postcode, p.city || p.town || p.village].filter(Boolean).join(' '),
            p.state,
            p.country,
          ].filter(Boolean);
          const uniqueParts = Array.from(new Set(parts));
          return {
            displayName: uniqueParts.join(', ') || trimmed,
            lat: Number(f.geometry.coordinates[1]),
            lng: Number(f.geometry.coordinates[0]),
            source: 'photon' as const,
          };
        });
      if (mapped.length > 0) return mapped;
    }
  } catch {
    // fall through to Nominatim
  }

  // 3. Nominatim fallback
  const nomUrl = `https://nominatim.openstreetmap.org/search?format=jsonv2&limit=5&q=${encodeURIComponent(trimmed)}`;
  const nomRes = await fetch(nomUrl, {
    headers: { 'User-Agent': 'Sonnenfolger/1.0 (self-hosted smart home)' },
    signal: AbortSignal.timeout(7000),
  });
  if (!nomRes.ok) {
    throw new Error(`Geocoding failed (HTTP ${nomRes.status})`);
  }
  const nomData = (await nomRes.json()) as any[];
  return (Array.isArray(nomData) ? nomData : []).map((r) => ({
    displayName: String(r.display_name ?? trimmed),
    lat: Number(r.lat),
    lng: Number(r.lon),
    source: 'nominatim' as const,
  }));
}

export class WeatherService {
  private logger: StructuredLogger;
  private latest: WeatherSnapshot | null = null;
  private timer: NodeJS.Timeout | null = null;
  private getLocation: () => LocationConfig;
  private getWeatherCfg: () => WeatherConfig;
  private getLocalOverlay: () => LocalWeatherOverlay | undefined;

  constructor(options: {
    logger: StructuredLogger;
    getLocation: () => LocationConfig;
    getWeatherCfg: () => WeatherConfig;
    getLocalOverlay: () => LocalWeatherOverlay | undefined;
  }) {
    this.logger = options.logger;
    this.getLocation = options.getLocation;
    this.getWeatherCfg = options.getWeatherCfg;
    this.getLocalOverlay = options.getLocalOverlay;
  }

  public getSnapshot(): WeatherSnapshot | null {
    if (!this.latest) return null;
    const local = this.getLocalOverlay();
    return this.applyLocalFusion(structuredClone(this.latest), local);
  }

  public start(): void {
    this.stop();
    const refreshMs = Math.max(5, this.getWeatherCfg().refreshMinutes || 15) * 60_000;
    this.refresh().catch(() => {});
    this.timer = setInterval(() => {
      this.refresh().catch(() => {});
    }, refreshMs);
  }

  public stop(): void {
    if (this.timer) {
      clearInterval(this.timer);
      this.timer = null;
    }
  }

  public async refresh(): Promise<WeatherSnapshot> {
    const loc = this.getLocation();
    const wCfg = this.getWeatherCfg();
    const lat = Number(loc.lat) || 48.2082;
    const lng = Number(loc.lng) || 16.3738;

    const url =
      `https://api.open-meteo.com/v1/forecast?latitude=${lat.toFixed(5)}&longitude=${lng.toFixed(5)}` +
      `&current=temperature_2m,cloud_cover,weather_code,direct_radiation,diffuse_radiation,shortwave_radiation,direct_normal_irradiance,wind_speed_10m,wind_gusts_10m,precipitation,visibility` +
      `&hourly=temperature_2m,cloud_cover,weather_code,shortwave_radiation,direct_radiation,direct_normal_irradiance,diffuse_radiation,wind_speed_10m,precipitation` +
      `&forecast_days=1&timezone=${encodeURIComponent(loc.timezone || 'auto')}`;

    try {
      const res = await fetch(url, {
        headers: { 'User-Agent': 'Sonnenfolger/1.0' },
        signal: AbortSignal.timeout(9000),
      });
      if (!res.ok) {
        throw new Error(`Open-Meteo HTTP ${res.status}`);
      }
      const data = (await res.json()) as any;
      const cur = data.current ?? {};
      const wmo = Number(cur.weather_code ?? 0);
      const cloud = Number(cur.cloud_cover ?? 0);
      const direct = Number(cur.direct_radiation ?? 0);
      const dni = Number(cur.direct_normal_irradiance ?? 0);
      const diffuse = Number(cur.diffuse_radiation ?? 0);
      const shortwave = Number(cur.shortwave_radiation ?? 0);
      const vis = Number(cur.visibility ?? 20000);
      const cls = classifyWmoCode(wmo, cloud, direct, vis);

      const hourlyRaw = data.hourly ?? {};
      const times: string[] = Array.isArray(hourlyRaw.time) ? hourlyRaw.time : [];
      const hourly: HourlyWeatherPoint[] = times.slice(0, 24).map((t, idx) => {
        const hWmo = Number(hourlyRaw.weather_code?.[idx] ?? 0);
        const hCloud = Number(hourlyRaw.cloud_cover?.[idx] ?? 0);
        const hDirect = Number(hourlyRaw.direct_radiation?.[idx] ?? 0);
        const hCls = classifyWmoCode(hWmo, hCloud, hDirect);
        return {
          hour: idx,
          timeIso: t,
          weatherCode: hWmo,
          condition: hCls.condition,
          conditionLabel: hCls.label,
          temperatureC: Number(hourlyRaw.temperature_2m?.[idx] ?? 0),
          cloudCoverPct: hCloud,
          shortwaveWm2: Math.round(Number(hourlyRaw.shortwave_radiation?.[idx] ?? 0)),
          directWm2: Math.round(hDirect),
          dniWm2: Math.round(Number(hourlyRaw.direct_normal_irradiance?.[idx] ?? 0)),
          diffuseWm2: Math.round(Number(hourlyRaw.diffuse_radiation?.[idx] ?? 0)),
          windSpeedKmh: Math.round(Number(hourlyRaw.wind_speed_10m?.[idx] ?? 0) * 10) / 10,
          precipitationMm: Math.round(Number(hourlyRaw.precipitation?.[idx] ?? 0) * 10) / 10,
        };
      });

      const intensityFactor = Math.max(0, Math.min(1, Math.round((1 - cloud / 120) * 100) / 100));
      const snapshot: WeatherSnapshot = {
        fetchedAt: new Date().toISOString(),
        providerUsed:
          wCfg.provider === 'geosphere-open-meteo'
            ? 'GeoSphere Austria + Open-Meteo'
            : wCfg.provider === 'open-meteo-local'
              ? 'Open-Meteo (ICON/GeoSphere) + free@home Weather'
              : 'Open-Meteo (ICON/GeoSphere)',
        latitude: lat,
        longitude: lng,
        timezone: String(data.timezone ?? loc.timezone ?? 'Europe/Vienna'),
        current: {
          weatherCode: wmo,
          condition: cls.condition,
          conditionLabel: cls.label,
          temperatureC: Number(cur.temperature_2m ?? 0),
          cloudCoverPct: cloud,
          shortwaveWm2: Math.round(shortwave),
          directWm2: Math.round(direct),
          dniWm2: Math.round(dni),
          diffuseWm2: Math.round(diffuse),
          windSpeedKmh: Math.round(Number(cur.wind_speed_10m ?? 0) * 10) / 10,
          windGustsKmh: Math.round(Number(cur.wind_gusts_10m ?? 0) * 10) / 10,
          precipitationMm: Math.round(Number(cur.precipitation ?? 0) * 10) / 10,
          visibilityM: Math.round(vis),
          isSunny: cls.condition === 'sunny' || (cls.condition === 'partly_cloudy' && direct >= 200),
          intensityFactor,
        },
        hourly,
        lastError: null,
      };

      // Optional GeoSphere Austria TAWES 10-min station measurement overlay
      if (wCfg.provider === 'geosphere-open-meteo' && wCfg.geosphereStationId) {
        try {
          const gsUrl = `https://dataset.api.hub.geosphere.at/v1/station/current/tawes-v1-10min?parameters=TL,GLOW,FF,RR&station_ids=${encodeURIComponent(wCfg.geosphereStationId)}`;
          const gsRes = await fetch(gsUrl, { signal: AbortSignal.timeout(5000) });
          if (gsRes.ok) {
            const gs = (await gsRes.json()) as any;
            const feat = gs?.features?.[0];
            const p = feat?.properties?.parameters ?? {};
            const glow = p.GLOW?.data?.[0];
            const tl = p.TL?.data?.[0];
            const ff = p.FF?.data?.[0];
            const rr = p.RR?.data?.[0];
            snapshot.geosphereStation = {
              stationId: wCfg.geosphereStationId,
              timestamp: gs?.timestamps?.[0] ?? snapshot.fetchedAt,
              ...(typeof tl === 'number' ? { temperatureC: tl } : {}),
              ...(typeof glow === 'number' ? { globalRadiationWm2: Math.round(glow) } : {}),
              ...(typeof ff === 'number' ? { windSpeedMs: ff } : {}),
              ...(typeof rr === 'number' ? { rainMm: rr } : {}),
            };
            if (typeof glow === 'number' && glow >= 0) {
              snapshot.current.shortwaveWm2 = Math.round(glow);
            }
            if (typeof tl === 'number') {
              snapshot.current.temperatureC = tl;
            }
          }
        } catch (err) {
          this.logger.debug('weather', `GeoSphere Austria station overlay skipped: ${err instanceof Error ? err.message : String(err)}`);
        }
      }

      this.latest = snapshot;
      const fused = this.applyLocalFusion(structuredClone(snapshot), this.getLocalOverlay());
      this.logger.info(
        'weather',
        `Weather updated (${fused.providerUsed}): ${fused.current.conditionLabel}, ${fused.current.temperatureC}°C, clouds ${fused.current.cloudCoverPct}%, DNI ${fused.current.dniWm2} W/m²`,
        {
          condition: fused.current.condition,
          cloudCoverPct: fused.current.cloudCoverPct,
          directWm2: fused.current.directWm2,
          dniWm2: fused.current.dniWm2,
          windSpeedKmh: fused.current.windSpeedKmh,
        },
      );
      return fused;
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      this.logger.warn('weather', `Weather fetch failed: ${msg}`);
      if (this.latest) {
        this.latest.lastError = msg;
        return this.applyLocalFusion(structuredClone(this.latest), this.getLocalOverlay());
      }
      const fallback: WeatherSnapshot = {
        fetchedAt: new Date().toISOString(),
        providerUsed: 'Offline Fallback',
        latitude: lat,
        longitude: lng,
        timezone: loc.timezone || 'Europe/Vienna',
        current: {
          weatherCode: 0,
          condition: 'partly_cloudy',
          conditionLabel: 'Offline (Astronomie-Fallback)',
          temperatureC: 15,
          cloudCoverPct: 30,
          shortwaveWm2: 0,
          directWm2: 0,
          dniWm2: 0,
          diffuseWm2: 0,
          windSpeedKmh: 0,
          windGustsKmh: 0,
          precipitationMm: 0,
          visibilityM: 10000,
          isSunny: true,
          intensityFactor: 0.75,
        },
        hourly: [],
        lastError: msg,
      };
      this.latest = fallback;
      return this.applyLocalFusion(structuredClone(fallback), this.getLocalOverlay());
    }
  }

  private applyLocalFusion(snap: WeatherSnapshot, local?: LocalWeatherOverlay): WeatherSnapshot {
    if (!local) return snap;
    snap.localOverlay = local;
    const wCfg = this.getWeatherCfg();
    if (wCfg.provider !== 'open-meteo-local') return snap;

    if (local.rainAlarm) {
      snap.current.condition = 'rainy';
      snap.current.conditionLabel = 'Regen (SysAP Wettersensor)';
      snap.current.isSunny = false;
    } else if (wCfg.useLocalLux && typeof local.lux === 'number') {
      // Blend real roof lux sensor with internet forecast for instant cloud reaction!
      if (local.lux >= wCfg.localLuxSunnyThreshold) {
        snap.current.isSunny = true;
        if (snap.current.condition === 'cloudy' || snap.current.condition === 'foggy') {
          snap.current.condition = 'partly_cloudy';
          snap.current.conditionLabel = `Sonnig laut Dachsensor (${Math.round(local.lux)} lx)`;
        }
        // Approximate W/m2 from lux (~120 lux per W/m2) if internet reports stale low value
        const estWm2 = Math.round(local.lux / 120);
        if (estWm2 > snap.current.directWm2) {
          snap.current.directWm2 = estWm2;
          snap.current.dniWm2 = Math.max(snap.current.dniWm2, Math.round(estWm2 * 1.15));
        }
      } else if (local.lux <= wCfg.localLuxCloudyThreshold && snap.current.shortwaveWm2 > 80) {
        snap.current.isSunny = false;
        snap.current.directWm2 = Math.min(snap.current.directWm2, Math.round(local.lux / 140));
      }
    }

    if (typeof local.windSpeedMs === 'number') {
      const localKmh = Math.round(local.windSpeedMs * 3.6 * 10) / 10;
      snap.current.windSpeedKmh = Math.max(snap.current.windSpeedKmh, localKmh);
    }
    return snap;
  }
}
__SONNENFOLGER_EOF_SRC_WEATHER_PROVIDER_TS__
  cat <<'__SONNENFOLGER_EOF_SRC_FREEATHOME_CLIENT_TS__' >"${APP_DIR}/src/freeathome/client.ts"
import { EventEmitter } from 'node:events';
import http from 'node:http';
import https from 'node:https';
import WebSocket from 'ws';
import type { SysApConfig } from '../config.js';
import type { StructuredLogger } from '../logger.js';
import type { LocalWeatherOverlay } from '../weather/provider.js';

export const PAIRING = {
  AL_MOVE_UP_DOWN: 32,
  AL_STOP_STEP_UP_DOWN: 33,
  AL_SET_ABSOLUTE_POSITION_BLINDS_PERCENTAGE: 35,
  AL_SET_ABSOLUTE_POSITION_SLATS_PERCENTAGE: 36,
  AL_WIND_ALARM: 37,
  AL_FROST_ALARM: 38,
  AL_RAIN_ALARM: 39,
  AL_INFO_MOVE_UP_DOWN: 288,
  AL_INFO_ACTUAL_POSITION_BLINDS: 289,
  AL_INFO_ACTUAL_POSITION_SLATS_ALT: 290,
  AL_INFO_ACTUAL_POSITION_SLATS: 292,
  AL_OUTDOOR_TEMPERATURE_1024: 1024,
  AL_OUTDOOR_TEMPERATURE_1018: 1018,
  AL_BRIGHTNESS_ALARM: 1026,
  AL_BRIGHTNESS_LEVEL: 1027,
  AL_WIND_SPEED: 1028,
} as const;

export interface DiscoveredBlind {
  key: string;
  serial: string;
  channelId: string;
  functionId: string;
  name: string;
  deviceName: string;
  roomName: string;
  floorName: string;
  supportsSlatTilt: boolean;
  isRoofWindow: boolean;
  unresponsive: boolean;
  defect: boolean;
  bindings: {
    moveInput?: string;
    stopInput?: string;
    positionInput?: string;
    slatInput?: string;
    movingOutput?: string;
    positionOutput?: string;
    slatOutput?: string;
  };
  positionPct: number;
  slatPct: number;
  lastUpdated: string;
}

export interface BlindStateEvent {
  channelKey: string;
  positionPct: number;
  slatPct: number;
  isLikelyManual: boolean;
}

interface WeatherBindings {
  lux?: { serial: string; ch: string; dp: string };
  temp?: { serial: string; ch: string; dp: string };
  windSpeed?: { serial: string; ch: string; dp: string };
  windAlarm?: { serial: string; ch: string; dp: string };
  rainAlarm?: { serial: string; ch: string; dp: string };
  frostAlarm?: { serial: string; ch: string; dp: string };
}

export class FreeAtHomeBlindClient extends EventEmitter {
  private cfg: SysApConfig;
  private logger: StructuredLogger;
  private status: 'unconfigured' | 'connecting' | 'connected' | 'error' = 'unconfigured';
  private sysapName = '';
  private activeSysapUuid = '00000000-0000-0000-0000-000000000000';
  private lastError: string | null = null;
  private lastDiscoveryAt: string | null = null;
  private wsConnected = false;

  private blinds = new Map<string, DiscoveredBlind>();
  private weatherBindings: WeatherBindings = {};
  private localWeather: LocalWeatherOverlay = {};

  private ws: WebSocket | null = null;
  private reconnectTimer: NodeJS.Timeout | null = null;
  private pollTimer: NodeJS.Timeout | null = null;
  private reconnectAttempt = 0;
  private stopped = false;

  /** Tracks timestamps of our own automated blind commands so WS echoes aren't misread as manual overrides */
  private recentAutoCommands = new Map<string, number>();

  constructor(cfg: SysApConfig, logger: StructuredLogger) {
    super();
    this.setMaxListeners(50);
    this.cfg = structuredClone(cfg);
    this.logger = logger;
    if (this.isConfigured()) this.status = 'connecting';
  }

  public isConfigured(): boolean {
    return Boolean(this.cfg.host?.trim() && this.cfg.username?.trim() && this.cfg.password);
  }

  public getStatus() {
    return {
      status: this.status,
      wsConnected: this.wsConnected,
      sysapName: this.sysapName,
      sysapUuid: this.activeSysapUuid,
      host: this.cfg.host,
      protocol: this.cfg.protocol,
      port: this.cfg.port,
      blindCount: this.blinds.size,
      slatBlindCount: Array.from(this.blinds.values()).filter((b) => b.supportsSlatTilt).length,
      hasLocalWeatherStation: Boolean(this.weatherBindings.lux || this.weatherBindings.temp || this.weatherBindings.windAlarm),
      lastDiscoveryAt: this.lastDiscoveryAt,
      lastError: this.lastError,
    };
  }

  public getBlinds(): DiscoveredBlind[] {
    return Array.from(this.blinds.values()).sort((a, b) =>
      `${a.roomName} ${a.name}`.localeCompare(`${b.roomName} ${b.name}`, undefined, { numeric: true }),
    );
  }

  public getBlind(key: string): DiscoveredBlind | undefined {
    return this.blinds.get(key);
  }

  public getLocalWeather(): LocalWeatherOverlay | undefined {
    if (!this.localWeather.updatedAt) return undefined;
    return { ...this.localWeather };
  }

  public async updateConfig(next: SysApConfig): Promise<void> {
    this.stop();
    this.stopped = false;
    this.cfg = structuredClone(next);
    this.blinds.clear();
    this.weatherBindings = {};
    this.localWeather = {};
    this.lastError = null;
    if (!this.isConfigured()) {
      this.status = 'unconfigured';
      this.emit('statusChanged', this.getStatus());
      return;
    }
    await this.start();
  }

  public async start(): Promise<void> {
    this.stopped = false;
    if (!this.isConfigured()) {
      this.status = 'unconfigured';
      this.logger.info('freeathome', 'SysAP not configured yet — waiting for login in Settings');
      this.emit('statusChanged', this.getStatus());
      return;
    }

    this.status = 'connecting';
    this.emit('statusChanged', this.getStatus());

    try {
      await this.discover();
      this.connectWebSocket();
      this.schedulePollFallback();
    } catch (err) {
      this.lastError = err instanceof Error ? err.message : String(err);
      this.status = 'error';
      this.logger.error('freeathome', `Initial SysAP discovery failed: ${this.lastError}`);
      this.emit('statusChanged', this.getStatus());
      this.scheduleReconnect();
    }
  }

  public stop(): void {
    this.stopped = true;
    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
    if (this.pollTimer) {
      clearInterval(this.pollTimer);
      this.pollTimer = null;
    }
    if (this.ws) {
      try {
        this.ws.removeAllListeners();
        this.ws.close();
      } catch {
        // ignore
      }
      this.ws = null;
    }
    this.wsConnected = false;
  }

  public async testConnection(
    candidate: Partial<SysApConfig>,
  ): Promise<{ ok: boolean; sysapName?: string; blindCount?: number; slatBlindCount?: number; hasWeatherStation?: boolean; latencyMs: number; error?: string }> {
    const merged: SysApConfig = {
      ...this.cfg,
      ...candidate,
      password: candidate.password ? candidate.password : this.cfg.password,
    };
    if (!merged.host || !merged.username || !merged.password) {
      return { ok: false, latencyMs: 0, error: 'Host, username, and password are required' };
    }
    const t0 = Date.now();
    try {
      const json = await this.httpRequestJson<Record<string, any>>(merged, 'GET', '/fhapi/v1/api/rest/configuration');
      const parsed = this.parseConfiguration(json);
      return {
        ok: true,
        sysapName: parsed.sysapName,
        blindCount: parsed.blinds.length,
        slatBlindCount: parsed.blinds.filter((b) => b.supportsSlatTilt).length,
        hasWeatherStation: Boolean(parsed.weatherBindings.lux || parsed.weatherBindings.temp || parsed.weatherBindings.windAlarm),
        latencyMs: Date.now() - t0,
      };
    } catch (err) {
      return { ok: false, latencyMs: Date.now() - t0, error: err instanceof Error ? err.message : String(err) };
    }
  }

  public async discover(): Promise<DiscoveredBlind[]> {
    if (!this.isConfigured()) throw new Error('SysAP is not configured');
    const t0 = Date.now();
    const json = await this.httpRequestJson<Record<string, any>>(this.cfg, 'GET', '/fhapi/v1/api/rest/configuration');
    const parsed = this.parseConfiguration(json);

    this.sysapName = parsed.sysapName;
    if (parsed.sysapUuid) this.activeSysapUuid = parsed.sysapUuid;
    this.blinds.clear();
    for (const b of parsed.blinds) this.blinds.set(b.key, b);
    this.weatherBindings = parsed.weatherBindings;
    this.localWeather = { ...this.localWeather, ...parsed.localWeather };

    this.lastDiscoveryAt = new Date().toISOString();
    this.lastError = null;
    this.status = 'connected';

    const slatCount = parsed.blinds.filter((b) => b.supportsSlatTilt).length;
    this.logger.info(
      'freeathome.discovery',
      `Discovered ${parsed.blinds.length} blinds (${slatCount} with Anstellwinkel/slats) from "${this.sysapName}" in ${Date.now() - t0}ms`,
      { blindCount: parsed.blinds.length, slatCount, hasWeatherStation: Boolean(parsed.weatherBindings.lux || parsed.weatherBindings.temp) },
    );

    this.emit('discovered', this.getBlinds());
    this.emit('statusChanged', this.getStatus());
    return this.getBlinds();
  }

  public async setBlindTarget(
    channelKey: string,
    positionPct: number,
    slatPct?: number,
    options?: { isAuto?: boolean; invertPosition?: boolean; invertSlat?: boolean },
  ): Promise<void> {
    const blind = this.blinds.get(channelKey);
    if (!blind) throw new Error(`Unknown blind channel: ${channelKey}`);
    if (blind.unresponsive || blind.defect) {
      throw new Error(`Blind "${blind.name}" (${channelKey}) is currently unresponsive/defect`);
    }

    const posClamped = Math.max(0, Math.min(100, Math.round(positionPct)));
    const wirePos = options?.invertPosition ? 100 - posClamped : posClamped;

    if (options?.isAuto) {
      this.recentAutoCommands.set(channelKey, Date.now());
    }

    if (blind.bindings.positionInput) {
      await this.putDatapoint(blind.serial, blind.channelId, blind.bindings.positionInput, String(wirePos));
      blind.positionPct = posClamped;
    } else if (blind.bindings.moveInput) {
      await this.putDatapoint(blind.serial, blind.channelId, blind.bindings.moveInput, wirePos >= 50 ? '1' : '0');
      blind.positionPct = wirePos >= 50 ? 100 : 0;
    }

    if (slatPct !== undefined && blind.supportsSlatTilt && blind.bindings.slatInput) {
      const slatClamped = Math.max(0, Math.min(100, Math.round(slatPct)));
      const wireSlat = options?.invertSlat ? 100 - slatClamped : slatClamped;
      if (options?.isAuto) {
        this.recentAutoCommands.set(channelKey, Date.now());
      }
      await this.putDatapoint(blind.serial, blind.channelId, blind.bindings.slatInput, String(wireSlat));
      blind.slatPct = slatClamped;
    }

    blind.lastUpdated = new Date().toISOString();
    this.emit('blindChanged', {
      channelKey,
      positionPct: blind.positionPct,
      slatPct: blind.slatPct,
      isLikelyManual: false,
    } satisfies BlindStateEvent);
  }

  private async putDatapoint(serial: string, chId: string, dpId: string, value: string): Promise<void> {
    const uuid = this.cfg.sysapUuid || this.activeSysapUuid || '00000000-0000-0000-0000-000000000000';
    const urlPath = `/fhapi/v1/api/rest/datapoint/${encodeURIComponent(uuid)}/${encodeURIComponent(`${serial}.${chId}.${dpId}`)}`;
    const t0 = Date.now();
    await this.httpRequestRaw(this.cfg, 'PUT', urlPath, value, 'text/plain');
    const b = this.blinds.get(`${serial}/${chId}`);
    this.logger.info('freeathome.rest', `PUT ${serial}/${chId}/${dpId} = "${value}" (${b?.name ?? serial}) [${Date.now() - t0}ms]`, {
      serial,
      chId,
      dpId,
      value,
    });
  }

  private parseConfiguration(json: Record<string, any>) {
    const sysapUuid = Object.keys(json ?? {})[0] ?? '00000000-0000-0000-0000-000000000000';
    const root = json?.[sysapUuid] ?? {};
    const sysapName = String(root.sysapName ?? 'free@home SysAP');
    const floorLookup = new Map<string, string>();
    const roomLookup = new Map<string, string>();

    for (const [fid, fObj] of Object.entries<any>(root.floorplan?.floors ?? {})) {
      floorLookup.set(fid, String(fObj?.name ?? ''));
      for (const [rid, rObj] of Object.entries<any>(fObj?.rooms ?? {})) {
        roomLookup.set(`${fid}:${rid}`, String(rObj?.name ?? ''));
      }
    }

    const findDp = (dps: Record<string, any> | undefined, pids: number[]): string | undefined => {
      if (!dps) return undefined;
      for (const target of pids) {
        for (const [dpId, dp] of Object.entries(dps)) {
          if (Number(dp?.pairingID) === target) return dpId;
        }
      }
      return undefined;
    };

    const blinds: DiscoveredBlind[] = [];
    const weatherBindings: WeatherBindings = {};
    const localWeather: LocalWeatherOverlay = {};
    const now = new Date().toISOString();

    for (const [serial, dev] of Object.entries<any>(root.devices ?? {})) {
      if (!dev || typeof dev !== 'object') continue;
      const devFloor = dev.floor ? String(dev.floor) : '';
      const devRoom = dev.room ? String(dev.room) : '';
      const devName = String(dev.displayName ?? serial);

      for (const [chId, ch] of Object.entries<any>(dev.channels ?? {})) {
        if (!ch || typeof ch !== 'object') continue;
        const fid = String(ch.functionID ?? '0000').trim().replace(/^0x/i, '').toUpperCase().padStart(4, '0');
        const ins = ch.inputs as Record<string, any> | undefined;
        const outs = ch.outputs as Record<string, any> | undefined;

        // Detect blinds/shutters/roof-windows dynamically via pairing IDs
        const positionInput = findDp(ins, [PAIRING.AL_SET_ABSOLUTE_POSITION_BLINDS_PERCENTAGE]);
        const moveInput = findDp(ins, [PAIRING.AL_MOVE_UP_DOWN]);
        const stopInput = findDp(ins, [PAIRING.AL_STOP_STEP_UP_DOWN]);
        const slatInput = findDp(ins, [PAIRING.AL_SET_ABSOLUTE_POSITION_SLATS_PERCENTAGE]);
        const positionOutput = findDp(outs, [PAIRING.AL_INFO_ACTUAL_POSITION_BLINDS]);
        const slatOutput = findDp(outs, [PAIRING.AL_INFO_ACTUAL_POSITION_SLATS_ALT, PAIRING.AL_INFO_ACTUAL_POSITION_SLATS]);
        const movingOutput = findDp(outs, [PAIRING.AL_INFO_MOVE_UP_DOWN]);

        if (positionInput || moveInput) {
          const fl = ch.floor ? String(ch.floor) : devFloor;
          const rm = ch.room ? String(ch.room) : devRoom;
          const floorName = fl ? floorLookup.get(fl) ?? '' : '';
          const roomName = fl && rm ? roomLookup.get(`${fl}:${rm}`) ?? '' : '';
          const chName = String(ch.displayName || devName || `${serial}/${chId}`).trim();
          const posRaw = positionOutput ? Number.parseFloat(String(outs?.[positionOutput]?.value ?? '0')) : 0;
          const slatRaw = slatOutput ? Number.parseFloat(String(outs?.[slatOutput]?.value ?? '0')) : 0;

          blinds.push({
            key: `${serial}/${chId}`,
            serial,
            channelId: chId,
            functionId: fid,
            name: chName,
            deviceName: devName,
            roomName,
            floorName,
            supportsSlatTilt: Boolean(slatInput),
            isRoofWindow: fid === '0062' || fid === '0063' || chName.toLowerCase().includes('dach'),
            unresponsive: Boolean(dev.unresponsive),
            defect: Boolean(dev.defect),
            bindings: { moveInput, stopInput, positionInput, slatInput, movingOutput, positionOutput, slatOutput },
            positionPct: Number.isFinite(posRaw) ? Math.max(0, Math.min(100, Math.round(posRaw))) : 0,
            slatPct: Number.isFinite(slatRaw) ? Math.max(0, Math.min(100, Math.round(slatRaw))) : 0,
            lastUpdated: now,
          });
          continue;
        }

        // Auto-discover free@home Weather Station channels (brightness, rain, temp, wind)
        const luxDp = findDp(outs, [PAIRING.AL_BRIGHTNESS_LEVEL]);
        if (luxDp && !weatherBindings.lux) {
          weatherBindings.lux = { serial, ch: chId, dp: luxDp };
          const v = Number.parseFloat(String(outs?.[luxDp]?.value ?? ''));
          if (Number.isFinite(v)) {
            localWeather.lux = v;
            localWeather.updatedAt = now;
          }
        }
        const tempDp = findDp(outs, [PAIRING.AL_OUTDOOR_TEMPERATURE_1024, PAIRING.AL_OUTDOOR_TEMPERATURE_1018]);
        if (tempDp && !weatherBindings.temp && (fid === '0043' || fid === '007F')) {
          weatherBindings.temp = { serial, ch: chId, dp: tempDp };
          const v = Number.parseFloat(String(outs?.[tempDp]?.value ?? ''));
          if (Number.isFinite(v)) {
            localWeather.outdoorTempC = v;
            localWeather.updatedAt = now;
          }
        }
        const windSpeedDp = findDp(outs, [PAIRING.AL_WIND_SPEED]);
        if (windSpeedDp && !weatherBindings.windSpeed) {
          weatherBindings.windSpeed = { serial, ch: chId, dp: windSpeedDp };
          const v = Number.parseFloat(String(outs?.[windSpeedDp]?.value ?? ''));
          if (Number.isFinite(v)) {
            localWeather.windSpeedMs = v;
            localWeather.updatedAt = now;
          }
        }
        const windAlarmDp = findDp(outs, [PAIRING.AL_WIND_ALARM]);
        if (windAlarmDp && !weatherBindings.windAlarm) {
          weatherBindings.windAlarm = { serial, ch: chId, dp: windAlarmDp };
          localWeather.windAlarm = String(outs?.[windAlarmDp]?.value ?? '0') === '1';
          localWeather.updatedAt = now;
        }
        const rainAlarmDp = findDp(outs, [PAIRING.AL_RAIN_ALARM]);
        if (rainAlarmDp && !weatherBindings.rainAlarm) {
          weatherBindings.rainAlarm = { serial, ch: chId, dp: rainAlarmDp };
          localWeather.rainAlarm = String(outs?.[rainAlarmDp]?.value ?? '0') === '1';
          localWeather.updatedAt = now;
        }
        const frostAlarmDp = findDp(outs, [PAIRING.AL_FROST_ALARM]);
        if (frostAlarmDp && !weatherBindings.frostAlarm) {
          weatherBindings.frostAlarm = { serial, ch: chId, dp: frostAlarmDp };
          localWeather.frostAlarm = String(outs?.[frostAlarmDp]?.value ?? '0') === '1';
          localWeather.updatedAt = now;
        }
      }
    }

    return { sysapUuid, sysapName, blinds, weatherBindings, localWeather };
  }

  private connectWebSocket(): void {
    if (this.stopped || !this.isConfigured()) return;
    if (this.ws) {
      try {
        this.ws.removeAllListeners();
        this.ws.close();
      } catch {
        // ignore
      }
    }

    const wsProto = this.cfg.protocol === 'https' ? 'wss' : 'ws';
    const wsUrl = `${wsProto}://${this.cfg.host}:${this.cfg.port}/fhapi/v1/api/ws`;
    const auth = Buffer.from(`${this.cfg.username}:${this.cfg.password}`).toString('base64');

    const ws = new WebSocket(wsUrl, {
      headers: { Authorization: `Basic ${auth}` },
      rejectUnauthorized: this.cfg.rejectUnauthorized,
      handshakeTimeout: 10000,
    });
    this.ws = ws;

    ws.on('open', () => {
      this.wsConnected = true;
      this.reconnectAttempt = 0;
      this.status = 'connected';
      this.logger.info('freeathome.ws', 'SysAP WebSocket connected for live blind & weather events');
      this.emit('statusChanged', this.getStatus());
    });

    ws.on('message', (data) => {
      this.handleWsFrame(data.toString('utf-8'));
    });

    ws.on('close', (code) => {
      this.wsConnected = false;
      this.emit('statusChanged', this.getStatus());
      if (!this.stopped) {
        this.logger.warn('freeathome.ws', `SysAP WebSocket closed (code=${code}) — reconnecting...`);
        this.scheduleReconnect();
      }
    });

    ws.on('error', (err) => {
      this.logger.warn('freeathome.ws', `SysAP WebSocket error: ${err.message}`);
    });
  }

  public handleWsFrame(rawText: string): void {
    let payload: Record<string, any>;
    try {
      payload = JSON.parse(rawText);
    } catch {
      return;
    }

    const now = new Date().toISOString();
    let weatherChangedInFrame = false;
    for (const body of Object.values(payload ?? {})) {
      if (!body || typeof body !== 'object') continue;
      if (body.datapoints && typeof body.datapoints === 'object') {
        for (const [dpPath, rawVal] of Object.entries<any>(body.datapoints)) {
          const parts = dpPath.includes('/') ? dpPath.split('/') : dpPath.split('.');
          if (parts.length < 3) continue;
          const [serial, chId, dpId] = parts;
          const key = `${serial}/${chId}`;
          const valStr = String(rawVal);

          // Check blinds
          const blind = this.blinds.get(key);
          if (blind) {
            let changed = false;
            if (dpId === blind.bindings.positionOutput) {
              const n = Number.parseFloat(valStr);
              if (Number.isFinite(n)) {
                const pct = Math.max(0, Math.min(100, Math.round(n)));
                if (pct !== blind.positionPct) {
                  blind.positionPct = pct;
                  changed = true;
                }
              }
            } else if (dpId === blind.bindings.slatOutput) {
              const n = Number.parseFloat(valStr);
              if (Number.isFinite(n)) {
                const pct = Math.max(0, Math.min(100, Math.round(n)));
                if (pct !== blind.slatPct) {
                  blind.slatPct = pct;
                  changed = true;
                }
              }
            }
            if (changed) {
              blind.lastUpdated = now;
              const lastAuto = this.recentAutoCommands.get(key) ?? 0;
              // Allow 65s grace window while blind motor travels after our automated command
              const isLikelyManual = Date.now() - lastAuto > 65_000;
              this.emit('blindChanged', {
                channelKey: key,
                positionPct: blind.positionPct,
                slatPct: blind.slatPct,
                isLikelyManual,
              } satisfies BlindStateEvent);
            }
          }

          // Check weather station updates (only emit on meaningful deltas to avoid SSE floods)
          const matchW = (b?: { serial: string; ch: string; dp: string }) =>
            Boolean(b && b.serial === serial && b.ch === chId && b.dp === dpId);

          if (matchW(this.weatherBindings.lux)) {
            const n = Number.parseFloat(valStr);
            if (Number.isFinite(n)) {
              const prev = this.localWeather.lux;
              const diff = prev === undefined ? Infinity : Math.abs(n - prev);
              const pctDiff = prev && prev > 0 ? diff / prev : Infinity;
              this.localWeather.lux = n;
              if (prev === undefined || (diff >= 5 && pctDiff >= 0.05)) {
                weatherChangedInFrame = true;
              }
            }
          } else if (matchW(this.weatherBindings.temp)) {
            const n = Number.parseFloat(valStr);
            if (Number.isFinite(n)) {
              const prev = this.localWeather.outdoorTempC;
              this.localWeather.outdoorTempC = n;
              if (prev === undefined || Math.abs(n - prev) >= 0.15) {
                weatherChangedInFrame = true;
              }
            }
          } else if (matchW(this.weatherBindings.windSpeed)) {
            const n = Number.parseFloat(valStr);
            if (Number.isFinite(n)) {
              const prev = this.localWeather.windSpeedMs;
              this.localWeather.windSpeedMs = n;
              if (prev === undefined || Math.abs(n - prev) >= 0.25) {
                weatherChangedInFrame = true;
              }
            }
          } else if (matchW(this.weatherBindings.windAlarm)) {
            const bVal = valStr === '1';
            if (this.localWeather.windAlarm !== bVal) {
              this.localWeather.windAlarm = bVal;
              weatherChangedInFrame = true;
            }
          } else if (matchW(this.weatherBindings.rainAlarm)) {
            const bVal = valStr === '1';
            if (this.localWeather.rainAlarm !== bVal) {
              this.localWeather.rainAlarm = bVal;
              weatherChangedInFrame = true;
            }
          } else if (matchW(this.weatherBindings.frostAlarm)) {
            const bVal = valStr === '1';
            if (this.localWeather.frostAlarm !== bVal) {
              this.localWeather.frostAlarm = bVal;
              weatherChangedInFrame = true;
            }
          }
        }
      }
    }
    if (weatherChangedInFrame) {
      this.localWeather.updatedAt = now;
      this.emit('localWeatherChanged', this.getLocalWeather());
    }
  }

  private scheduleReconnect(): void {
    if (this.stopped || this.reconnectTimer) return;
    const delayMs = Math.min(30000, 2000 * Math.pow(1.6, this.reconnectAttempt++));
    this.reconnectTimer = setTimeout(async () => {
      this.reconnectTimer = null;
      if (this.stopped) return;
      try {
        if (this.blinds.size === 0) await this.discover();
        this.connectWebSocket();
      } catch (err) {
        this.lastError = err instanceof Error ? err.message : String(err);
        this.status = 'error';
        this.emit('statusChanged', this.getStatus());
        this.scheduleReconnect();
      }
    }, delayMs);
  }

  private schedulePollFallback(): void {
    if (this.pollTimer) clearInterval(this.pollTimer);
    const intervalMs = Math.max(30000, (this.cfg.pollFallbackSeconds || 300) * 1000);
    this.pollTimer = setInterval(() => {
      if (this.stopped || !this.isConfigured()) return;
      this.discover().catch(() => {});
    }, intervalMs);
  }

  private httpRequestRaw(
    cfg: SysApConfig,
    method: string,
    urlPath: string,
    body?: string,
    contentType?: string,
  ): Promise<string> {
    return new Promise((resolve, reject) => {
      const auth = Buffer.from(`${cfg.username}:${cfg.password}`).toString('base64');
      const isHttps = cfg.protocol === 'https';
      const mod = isHttps ? https : http;
      const headers: Record<string, string | number> = {
        Authorization: `Basic ${auth}`,
        Accept: 'application/json, text/plain',
      };
      if (body !== undefined) {
        headers['Content-Type'] = contentType ?? 'application/json';
        headers['Content-Length'] = Buffer.byteLength(body);
      }

      const req = mod.request(
        {
          hostname: cfg.host,
          port: cfg.port,
          path: urlPath,
          method,
          headers,
          timeout: 10000,
          ...(isHttps ? { rejectUnauthorized: cfg.rejectUnauthorized } : {}),
        },
        (res) => {
          const chunks: Buffer[] = [];
          res.on('data', (c: Buffer) => chunks.push(c));
          res.on('end', () => {
            const text = Buffer.concat(chunks).toString('utf-8');
            const code = res.statusCode ?? 0;
            if (code >= 200 && code < 300) resolve(text);
            else if (code === 401) reject(new Error('HTTP 401 Unauthorized — check SysAP Local API UUID/password'));
            else reject(new Error(`HTTP ${code}: ${text.slice(0, 200)}`));
          });
        },
      );
      req.on('timeout', () => req.destroy(new Error(`SysAP timeout (${cfg.host}:${cfg.port})`)));
      req.on('error', (err) => reject(err));
      if (body !== undefined) req.write(body);
      req.end();
    });
  }

  private async httpRequestJson<T>(cfg: SysApConfig, method: string, urlPath: string): Promise<T> {
    const raw = await this.httpRequestRaw(cfg, method, urlPath);
    return JSON.parse(raw) as T;
  }
}
__SONNENFOLGER_EOF_SRC_FREEATHOME_CLIENT_TS__
  cat <<'__SONNENFOLGER_EOF_SRC_TRACKER_ENGINE_TS__' >"${APP_DIR}/src/tracker/engine.ts"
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
__SONNENFOLGER_EOF_SRC_TRACKER_ENGINE_TS__
  cat <<'__SONNENFOLGER_EOF_SRC_WEB_SERVER_TS__' >"${APP_DIR}/src/web/server.ts"
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import type {
  AutomationConfig,
  BlindCalibration,
  ConfigStore,
  HouseSide,
  LatLng,
  LocationConfig,
  SeasonId,
  SysApConfig,
  WeatherConfig,
} from '../config.js';
import { createDefaultSide } from '../config.js';
import type { FreeAtHomeBlindClient } from '../freeathome/client.js';
import type { LogLevel, StructuredLogger } from '../logger.js';
import {
  type CurvePresetName,
  computePolygonSides,
  dateAtLocalMinute,
  generatePresetCurves,
  getDateIsoInTz,
} from '../solar/sun.js';
import type { TestWeatherOverride, TrackingEngine } from '../tracker/engine.js';
import { type WeatherService, geocodeAddress } from '../weather/provider.js';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

const MIME_TYPES: Record<string, string> = {
  '.html': 'text/html; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.js': 'application/javascript; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.ico': 'image/x-icon',
};

export class SonnenfolgerWebServer {
  private configStore: ConfigStore;
  private freeAtHome: FreeAtHomeBlindClient;
  private weatherService: WeatherService;
  private engine: TrackingEngine;
  private logger: StructuredLogger;
  private publicDir: string;

  public server: http.Server | null = null;
  private sseClients = new Set<http.ServerResponse>();
  private heartbeat: NodeJS.Timeout | null = null;
  private stateBroadcastTimer: NodeJS.Timeout | null = null;
  private startedAt = Date.now();

  constructor(options: {
    configStore: ConfigStore;
    freeAtHome: FreeAtHomeBlindClient;
    weatherService: WeatherService;
    engine: TrackingEngine;
    logger: StructuredLogger;
    publicDir?: string;
  }) {
    this.configStore = options.configStore;
    this.freeAtHome = options.freeAtHome;
    this.weatherService = options.weatherService;
    this.engine = options.engine;
    this.logger = options.logger;
    this.publicDir = options.publicDir ?? path.resolve(__dirname, '../../public');
  }

  public async start(): Promise<{ host: string; port: number }> {
    const cfg = this.configStore.get().web;

    this.logger.on('entry', this.onLogEntry);
    this.freeAtHome.on('statusChanged', this.onStateBroadcast);
    this.freeAtHome.on('discovered', this.onStateBroadcast);
    this.freeAtHome.on('blindChanged', this.onStateBroadcast);
    this.freeAtHome.on('localWeatherChanged', this.onStateBroadcast);
    this.engine.on('evaluated', this.onStateBroadcast);
    this.engine.on('manualOverrideChanged', this.onStateBroadcast);

    this.server = http.createServer((req, res) => {
      this.handleRequest(req, res).catch((err) => {
        const msg = err instanceof Error ? err.message : String(err);
        this.logger.error('web.http', `Request error: ${msg}`, { method: req.method, url: req.url });
        if (!res.headersSent) this.sendJson(res, 500, { error: msg });
      });
    });

    await new Promise<void>((resolve, reject) => {
      this.server!.once('error', reject);
      this.server!.listen(cfg.port, cfg.host, () => resolve());
    });

    this.heartbeat = setInterval(() => {
      for (const c of this.sseClients) {
        try {
          c.write(': keepalive\n\n');
        } catch {
          this.sseClients.delete(c);
        }
      }
    }, 20_000);

    const addr = this.server.address();
    const port = typeof addr === 'object' && addr ? addr.port : cfg.port;
    this.logger.info('web.http', `Sonnenfolger Web UI listening on http://${cfg.host}:${port}`, { host: cfg.host, port });
    return { host: cfg.host, port };
  }

  public async stop(): Promise<void> {
    this.logger.off('entry', this.onLogEntry);
    this.freeAtHome.off('statusChanged', this.onStateBroadcast);
    this.freeAtHome.off('discovered', this.onStateBroadcast);
    this.freeAtHome.off('blindChanged', this.onStateBroadcast);
    this.freeAtHome.off('localWeatherChanged', this.onStateBroadcast);
    this.engine.off('evaluated', this.onStateBroadcast);
    this.engine.off('manualOverrideChanged', this.onStateBroadcast);

    if (this.heartbeat) {
      clearInterval(this.heartbeat);
      this.heartbeat = null;
    }
    if (this.stateBroadcastTimer) {
      clearTimeout(this.stateBroadcastTimer);
      this.stateBroadcastTimer = null;
    }
    for (const c of this.sseClients) {
      try {
        c.end();
      } catch {
        // ignore
      }
    }
    this.sseClients.clear();
    if (this.server) {
      await new Promise<void>((resolve) => {
        this.server!.close(() => resolve());
        this.server!.closeAllConnections?.();
      });
      this.server = null;
    }
  }

  private onLogEntry = (entry: unknown) => {
    this.broadcastSse('log', entry);
  };

  private onStateBroadcast = () => {
    if (this.sseClients.size === 0) return;
    if (this.stateBroadcastTimer) return;
    this.stateBroadcastTimer = setTimeout(() => {
      this.stateBroadcastTimer = null;
      this.broadcastSse('state', this.buildFullState());
    }, 300);
  };

  private broadcastSse(eventName: string, data: unknown): void {
    if (this.sseClients.size === 0) return;
    const payload = `event: ${eventName}\ndata: ${JSON.stringify(data)}\n\n`;
    for (const c of this.sseClients) {
      try {
        c.write(payload);
      } catch {
        this.sseClients.delete(c);
      }
    }
  }

  private getNetworkIpv4(): string[] {
    const out: string[] = [];
    for (const [name, list] of Object.entries(os.networkInterfaces())) {
      for (const info of list ?? []) {
        if (!info.internal && info.family === 'IPv4') out.push(`${info.address} (${name})`);
      }
    }
    return out;
  }

  private buildFullState() {
    return {
      ok: true,
      uptimeSec: Math.floor((Date.now() - this.startedAt) / 1000),
      nodeVersion: process.version,
      logLevel: this.logger.getLevel(),
      networkIpv4: this.getNetworkIpv4(),
      config: this.configStore.getPublic(),
      sysap: this.freeAtHome.getStatus(),
      blinds: this.freeAtHome.getBlinds(),
      localWeather: this.freeAtHome.getLocalWeather() ?? null,
      weather: this.weatherService.getSnapshot(),
      evaluation: this.engine.getLastEvaluation(),
      manualOverrides: this.engine.getManualOverrides(),
    };
  }

  private async handleRequest(req: http.IncomingMessage, res: http.ServerResponse): Promise<void> {
    const method = (req.method ?? 'GET').toUpperCase();
    const url = new URL(req.url ?? '/', `http://${req.headers.host ?? 'localhost'}`);
    const p = url.pathname;

    res.setHeader('X-Content-Type-Options', 'nosniff');
    res.setHeader('Referrer-Policy', 'same-origin');

    if (method === 'GET' && p === '/healthz') {
      const s = this.freeAtHome.getStatus();
      this.sendJson(res, 200, {
        ok: true,
        uptimeSec: Math.floor((Date.now() - this.startedAt) / 1000),
        sysapStatus: s.status,
        blindCount: s.blindCount,
        sideCount: this.configStore.get().sides.length,
      });
      return;
    }

    if (method === 'GET' && p === '/api/events') {
      res.writeHead(200, {
        'Content-Type': 'text/event-stream; charset=utf-8',
        'Cache-Control': 'no-cache, no-transform',
        Connection: 'keep-alive',
      });
      res.write(`event: state\ndata: ${JSON.stringify(this.buildFullState())}\n\n`);
      this.sseClients.add(res);
      req.on('close', () => this.sseClients.delete(res));
      return;
    }

    if (method === 'GET' && p === '/api/state') {
      this.sendJson(res, 200, this.buildFullState());
      return;
    }

    if (method === 'GET' && p === '/api/simulate') {
      const dateIso = url.searchParams.get('date') ?? undefined;
      const seasonParam = url.searchParams.get('season') as SeasonId | null;
      const weatherParam = url.searchParams.get('weather') as TestWeatherOverride | null;
      const ignoreWeather = url.searchParams.get('ignoreWeather') === '1';
      const validSeason =
        seasonParam === 'summer' || seasonParam === 'winter' || seasonParam === 'transition' ? seasonParam : undefined;
      const validWeather: TestWeatherOverride | undefined =
        weatherParam && ['auto', 'sunny', 'partly_cloudy', 'cloudy', 'rainy'].includes(weatherParam)
          ? weatherParam
          : undefined;
      const sim = this.engine.simulateDay(dateIso, validSeason, ignoreWeather, validWeather);
      this.sendJson(res, 200, sim);
      return;
    }

    if (method === 'POST' && p === '/api/test/evaluate') {
      const body = await this.readJsonBody<{
        dateIso?: string;
        minuteOfDay?: number;
        weatherOverride?: TestWeatherOverride;
        seasonOverride?: SeasonId;
        sideId?: string;
        applyToBlinds?: boolean;
      }>(req);
      const cfg = this.configStore.get();
      const tz = cfg.location.timezone || 'Europe/Vienna';
      const dateIso =
        body.dateIso && /^\d{4}-\d{2}-\d{2}$/.test(body.dateIso) ? body.dateIso : getDateIsoInTz(new Date(), tz);
      const minuteOfDay = Math.max(0, Math.min(1439, Math.round(Number(body.minuteOfDay ?? 720))));
      const atDate = dateAtLocalMinute(dateIso, minuteOfDay, tz);
      const validSeason =
        body.seasonOverride === 'summer' || body.seasonOverride === 'winter' || body.seasonOverride === 'transition'
          ? body.seasonOverride
          : undefined;
      const validWeather: TestWeatherOverride | undefined =
        body.weatherOverride && ['auto', 'sunny', 'partly_cloudy', 'cloudy', 'rainy'].includes(body.weatherOverride)
          ? body.weatherOverride
          : 'auto';
      const evaluation = await this.engine.evaluate({
        atDate,
        applyLive: false,
        forceApply: Boolean(body.applyToBlinds),
        sideId: body.sideId,
        weatherOverride: validWeather,
        seasonOverride: validSeason,
        ignoreSafetyAlarms: true,
      });
      if (body.applyToBlinds) {
        this.broadcastSse('state', this.buildFullState());
      }
      this.sendJson(res, 200, { ok: true, evaluation, state: body.applyToBlinds ? this.buildFullState() : undefined });
      return;
    }

    if (method === 'GET' && p === '/api/geocode') {
      const q = (url.searchParams.get('q') ?? '').trim();
      if (!q) {
        this.sendJson(res, 400, { error: 'Missing query parameter q' });
        return;
      }
      const key = this.configStore.get().location.googleMapsApiKey;
      const results = await geocodeAddress(q, key);
      this.sendJson(res, 200, { ok: true, results });
      return;
    }

    if (method === 'PUT' && p === '/api/location') {
      const body = await this.readJsonBody<Partial<LocationConfig>>(req);
      this.configStore.updateLocation(body);
      await this.weatherService.refresh();
      await this.engine.evaluate({ applyLive: false });
      this.broadcastSse('state', this.buildFullState());
      this.sendJson(res, 200, this.buildFullState());
      return;
    }

    if (method === 'PUT' && p === '/api/house/geometry') {
      const body = await this.readJsonBody<{ polygon: LatLng[]; preserveExistingSides?: boolean }>(req);
      if (!Array.isArray(body.polygon) || body.polygon.length < 3) {
        this.sendJson(res, 400, { error: 'House polygon must have at least 3 vertices' });
        return;
      }
      const edges = computePolygonSides(body.polygon);
      const prevSides = this.configStore.get().sides;
      const nextSides: HouseSide[] = edges.map((e, idx) => {
        // Match existing side by edgeIndex or closest azimuth when preserving assignments
        const prev = body.preserveExistingSides !== false ? prevSides[idx] : undefined;
        const base = createDefaultSide(e.edgeIndex, e.outwardAzimuthDeg, e.lengthMeters);
        if (prev) {
          return {
            ...prev,
            edgeIndex: e.edgeIndex,
            azimuthDeg: e.outwardAzimuthDeg,
            lengthMeters: e.lengthMeters,
          };
        }
        return base;
      });
      this.configStore.setHouseGeometry(body.polygon, nextSides);
      this.logger.info('house', `Saved house outline (${body.polygon.length} vertices, ${nextSides.length} facade sides)`, {
        sides: nextSides.map((s) => ({ name: s.name, azimuthDeg: s.azimuthDeg, lengthMeters: s.lengthMeters })),
      });
      await this.engine.evaluate({ applyLive: false });
      this.broadcastSse('state', this.buildFullState());
      this.sendJson(res, 200, this.buildFullState());
      return;
    }

    // PUT /api/sides/:id
    if (method === 'PUT' && p.startsWith('/api/sides/') && !p.endsWith('/preset')) {
      const sideId = decodeURIComponent(p.slice('/api/sides/'.length));
      const patch = await this.readJsonBody<Partial<HouseSide>>(req);
      this.configStore.updateSide(sideId, patch);
      this.logger.info('house', `Updated facade side "${sideId}"`, { sideId, blindCount: patch.blindKeys?.length });
      await this.engine.evaluate({ applyLive: false });
      this.broadcastSse('state', this.buildFullState());
      this.sendJson(res, 200, this.buildFullState());
      return;
    }

    // POST /api/sides/:id/preset
    if (method === 'POST' && p.startsWith('/api/sides/') && p.endsWith('/preset')) {
      const sideId = decodeURIComponent(p.slice('/api/sides/'.length, -'/preset'.length));
      const body = await this.readJsonBody<{ preset: CurvePresetName; season: SeasonId; dateIso?: string }>(req);
      const cfg = this.configStore.get();
      const side = cfg.sides.find((s) => s.id === sideId);
      if (!side) {
        this.sendJson(res, 404, { error: `Unknown side: ${sideId}` });
        return;
      }
      const season: SeasonId = body.season === 'winter' || body.season === 'transition' ? body.season : 'summer';
      const tz = cfg.location.timezone || 'Europe/Vienna';
      const defaultDate =
        season === 'summer' ? '2026-06-21' : season === 'winter' ? '2026-12-21' : getDateIsoInTz(new Date(), tz);
      const curves = generatePresetCurves(
        body.preset,
        side,
        cfg.location.lat,
        cfg.location.lng,
        body.dateIso || defaultDate,
        tz,
      );
      const updatedRule = { ...side.seasons[season], positionCurve: curves.positionCurve, slatCurve: curves.slatCurve };
      if (body.preset === 'winter_slat_track') {
        updatedRule.mode = 'custom_24h';
        updatedRule.slatStrategy = 'custom_curve';
      } else if (body.preset === 'linear_sun_track' || body.preset === 'summer_cutoff' || body.preset === 'summer_close' || body.preset === 'daylight_open') {
        updatedRule.mode = 'custom_24h';
      }
      this.configStore.updateSide(sideId, {
        seasons: { ...side.seasons, [season]: updatedRule },
      });
      await this.engine.evaluate({ applyLive: false });
      this.broadcastSse('state', this.buildFullState());
      this.sendJson(res, 200, this.buildFullState());
      return;
    }

    if (method === 'PUT' && p === '/api/blinds/calibration') {
      const body = await this.readJsonBody<{ channelKey: string; calibration: BlindCalibration | null }>(req);
      if (!body.channelKey) {
        this.sendJson(res, 400, { error: 'Missing channelKey' });
        return;
      }
      this.configStore.updateBlindCalibration(body.channelKey, body.calibration);
      await this.engine.evaluate({ applyLive: false });
      this.broadcastSse('state', this.buildFullState());
      this.sendJson(res, 200, this.buildFullState());
      return;
    }

    if (method === 'POST' && p === '/api/blinds/command') {
      const body = await this.readJsonBody<{ channelKey: string; positionPct: number; slatPct?: number }>(req);
      if (!body.channelKey) {
        this.sendJson(res, 400, { error: 'Missing channelKey' });
        return;
      }
      const cal = this.configStore.get().blindCalibration[body.channelKey];
      await this.freeAtHome.setBlindTarget(body.channelKey, body.positionPct, body.slatPct, {
        isAuto: false,
        invertPosition: cal?.invertPosition,
        invertSlat: cal?.invertSlat,
      });
      await this.engine.evaluate({ applyLive: false });
      this.sendJson(res, 200, { ok: true, state: this.buildFullState() });
      return;
    }

    if (method === 'POST' && p === '/api/blinds/clear-override') {
      const body = await this.readJsonBody<{ channelKey?: string }>(req);
      this.engine.clearManualOverride(body.channelKey);
      await this.engine.evaluate({ applyLive: false });
      this.sendJson(res, 200, this.buildFullState());
      return;
    }

    if (method === 'PUT' && p === '/api/weather/config') {
      const patch = await this.readJsonBody<Partial<WeatherConfig>>(req);
      this.configStore.updateWeather(patch);
      this.weatherService.start();
      await this.weatherService.refresh();
      await this.engine.evaluate({ applyLive: false });
      this.broadcastSse('state', this.buildFullState());
      this.sendJson(res, 200, this.buildFullState());
      return;
    }

    if (method === 'POST' && p === '/api/weather/refresh') {
      await this.weatherService.refresh();
      await this.engine.evaluate({ applyLive: false });
      this.broadcastSse('state', this.buildFullState());
      this.sendJson(res, 200, this.buildFullState());
      return;
    }

    if (method === 'PUT' && p === '/api/automation/config') {
      const patch = await this.readJsonBody<Partial<AutomationConfig>>(req);
      this.configStore.updateAutomation(patch);
      this.engine.restartTimer();
      await this.engine.evaluate({ applyLive: false });
      this.broadcastSse('state', this.buildFullState());
      this.sendJson(res, 200, this.buildFullState());
      return;
    }

    if (method === 'POST' && p === '/api/automation/evaluate') {
      const body = await this.readJsonBody<{ forceApply?: boolean; sideId?: string }>(req);
      const evaluation = await this.engine.evaluate({
        applyLive: true,
        forceApply: Boolean(body.forceApply),
        sideId: body.sideId,
      });
      this.broadcastSse('state', this.buildFullState());
      this.sendJson(res, 200, { ok: true, evaluation, state: this.buildFullState() });
      return;
    }

    if (method === 'POST' && p === '/api/sysap/test') {
      const body = await this.readJsonBody<Partial<SysApConfig>>(req);
      const result = await this.freeAtHome.testConnection(body);
      this.sendJson(res, result.ok ? 200 : 502, result);
      return;
    }

    if (method === 'PUT' && p === '/api/sysap/config') {
      const body = await this.readJsonBody<Partial<SysApConfig>>(req);
      const next = this.configStore.updateSysAp(body);
      await this.freeAtHome.updateConfig(next.sysap);
      await this.engine.evaluate({ applyLive: false });
      this.broadcastSse('state', this.buildFullState());
      this.sendJson(res, 200, this.buildFullState());
      return;
    }

    if (method === 'POST' && p === '/api/sysap/rediscover') {
      const blinds = await this.freeAtHome.discover();
      await this.engine.evaluate({ applyLive: false });
      this.broadcastSse('state', this.buildFullState());
      this.sendJson(res, 200, { ok: true, blindCount: blinds.length, state: this.buildFullState() });
      return;
    }

    if (method === 'GET' && p === '/api/logs') {
      const level = url.searchParams.get('level') as LogLevel | null;
      const component = url.searchParams.get('component') ?? undefined;
      const search = url.searchParams.get('search') ?? undefined;
      const limit = Number(url.searchParams.get('limit') ?? 500);
      const entries = this.logger.getEntries({
        ...(level ? { level } : {}),
        component,
        search,
        limit: Number.isFinite(limit) ? limit : 500,
      });
      this.sendJson(res, 200, { entries, level: this.logger.getLevel() });
      return;
    }

    if (method === 'PUT' && p === '/api/logs/level') {
      const body = await this.readJsonBody<{ level: LogLevel }>(req);
      if (!['debug', 'info', 'warn', 'error'].includes(body.level)) {
        this.sendJson(res, 400, { error: 'Invalid log level' });
        return;
      }
      this.logger.setLevel(body.level);
      this.configStore.updateLogLevel(body.level);
      this.sendJson(res, 200, { ok: true, level: body.level });
      return;
    }

    if (method === 'DELETE' && p === '/api/logs') {
      this.logger.clear();
      this.sendJson(res, 200, { ok: true });
      return;
    }

    // Serve static SPA assets
    if (method === 'GET' || method === 'HEAD') {
      this.serveStatic(p, res, method === 'HEAD');
      return;
    }

    this.sendJson(res, 404, { error: `Not found: ${method} ${p}` });
  }

  private serveStatic(pathname: string, res: http.ServerResponse, headOnly: boolean): void {
    let rel = pathname === '/' ? 'index.html' : pathname.replace(/^\/+/, '');
    rel = path.normalize(rel).replace(/^(\.\.(\/|\\|$))+/, '');
    let full = path.join(this.publicDir, rel);
    if (!full.startsWith(this.publicDir) || !fs.existsSync(full) || fs.statSync(full).isDirectory()) {
      full = path.join(this.publicDir, 'index.html');
    }
    const ext = path.extname(full).toLowerCase();
    res.writeHead(200, {
      'Content-Type': MIME_TYPES[ext] ?? 'application/octet-stream',
      'Cache-Control': 'no-cache',
    });
    if (headOnly) {
      res.end();
      return;
    }
    fs.createReadStream(full).pipe(res);
  }

  private async readJsonBody<T>(req: http.IncomingMessage): Promise<T> {
    const chunks: Buffer[] = [];
    let total = 0;
    for await (const c of req) {
      const buf = Buffer.isBuffer(c) ? c : Buffer.from(c);
      total += buf.length;
      if (total > 2_000_000) throw new Error('Request body too large');
      chunks.push(buf);
    }
    const text = Buffer.concat(chunks).toString('utf-8').trim();
    if (!text) return {} as T;
    return JSON.parse(text) as T;
  }

  private sendJson(res: http.ServerResponse, status: number, payload: unknown): void {
    const body = JSON.stringify(payload);
    res.writeHead(status, {
      'Content-Type': 'application/json; charset=utf-8',
      'Content-Length': Buffer.byteLength(body),
      'Cache-Control': 'no-store',
    });
    res.end(body);
  }
}
__SONNENFOLGER_EOF_SRC_WEB_SERVER_TS__
  cat <<'__SONNENFOLGER_EOF_PUBLIC_INDEX_HTML__' >"${APP_DIR}/public/index.html"
<!DOCTYPE html>
<html lang="de" data-theme="dark">
<head>
  <meta charset="UTF-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
  <title>Sonnenfolger — free@home Solar Jalousie-Tracker</title>
  <link rel="stylesheet" href="https://unpkg.com/leaflet@1.9.4/dist/leaflet.css" crossorigin="" />
  <link rel="stylesheet" href="/styles.css" />
</head>
<body>
  <div class="app-shell">
    <!-- Top Bar -->
    <header class="topbar">
      <div class="brand">
        <div class="brand-logo" aria-hidden="true">
          <svg viewBox="0 0 32 32" width="26" height="26" fill="none">
            <circle cx="16" cy="16" r="6.5" fill="currentColor" opacity="0.95" />
            <path d="M16 2.5v4M16 25.5v4M2.5 16h4M25.5 16h4M6.4 6.4l2.8 2.8M22.8 22.8l2.8 2.8M25.6 6.4l-2.8 2.8M9.2 22.8l-2.8 2.8" stroke="currentColor" stroke-width="2.4" stroke-linecap="round"/>
          </svg>
        </div>
        <div>
          <h1 id="hero-title">Sonnenfolger</h1>
          <p id="hero-subtitle" class="muted">free@home Solar Jalousie- &amp; Lamellen-Tracker</p>
        </div>
      </div>

      <div class="topbar-status">
        <span class="chip" id="chip-sysap">SysAP: —</span>
        <span class="chip" id="chip-weather">Wetter: —</span>
        <span class="chip" id="chip-auto">Automatik: AUS</span>
        <button class="btn btn-sm btn-secondary" id="btn-theme" title="Hell / Dunkel wechseln">◐</button>
      </div>
    </header>

    <!-- Primary Navigation -->
    <nav class="tabs" role="tablist">
      <button class="tab active" data-tab="live" role="tab" aria-selected="true">
        ☀️ Live &amp; Kompass
      </button>
      <button class="tab" data-tab="map" role="tab" aria-selected="false">
        🗺️ 1. Karte &amp; Jalousien <span class="tab-badge" id="badge-sides">0</span>
      </button>
      <button class="tab" data-tab="tracker" role="tab" aria-selected="false">
        📈 2. 24h Tracker &amp; Regeln
      </button>
      <button class="tab" data-tab="settings" role="tab" aria-selected="false">
        ⚙️ Einstellungen &amp; Logs <span class="tab-badge" id="badge-logs">0</span>
      </button>
    </nav>

    <!-- Safety Alert Banner -->
    <div id="safety-banner" class="alert-banner hidden" role="alert"></div>

    <!-- Setup Callout Banner -->
    <div id="setup-banner" class="setup-banner hidden">
      <div>
        <strong>Noch kein Haus-Umriss gezeichnet!</strong>
        <span>Suche deine Adresse im Tab <b>1. Karte &amp; Jalousien</b>, zeichne dein Haus ein und ordne deine free@home Jalousien den Fassadenseiten zu.</span>
      </div>
      <button class="btn btn-sm btn-primary" data-jump="map">Jetzt einrichten →</button>
    </div>

    <!-- ========================================================= -->
    <!-- TAB 1: LIVE DASHBOARD & SOLAR COMPASS                     -->
    <!-- ========================================================= -->
    <main class="tab-panel active" id="panel-live">
      <!-- Master Control Strip -->
      <section class="card control-strip">
        <div class="control-strip-left">
          <label class="switch-pill">
            <input type="checkbox" id="toggle-auto-enabled" />
            <span class="switch-track"></span>
            <span class="switch-label">Automatik aktiv</span>
          </label>
          <label class="switch-pill" title="Dry-Run berechnet alle Ziele ohne Befehle an den SysAP zu senden">
            <input type="checkbox" id="toggle-dry-run" checked />
            <span class="switch-track"></span>
            <span class="switch-label">Dry-Run (Vorschau)</span>
          </label>
          <label class="switch-pill switch-pill-test" title="Simuliert beliebige Daten, Uhrzeiten und Wetterbedingungen live im Dashboard">
            <input type="checkbox" id="toggle-test-mode" />
            <span class="switch-track"></span>
            <span class="switch-label">🧪 Test-Modus</span>
          </label>
          <div class="inline-field">
            <span>Saison:</span>
            <select id="select-season-mode">
              <option value="auto">Auto (Monat)</option>
              <option value="summer">☀️ Sommer</option>
              <option value="winter">❄️ Winter</option>
              <option value="transition">🌤️ Übergang</option>
            </select>
          </div>
          <span class="chip" id="chip-update-limit" title="Mindest-Abstand zwischen automatischen Fahrten pro Jalousie (in Einstellungen anpassbar)">⏱ Limit: 60 min</span>
        </div>
        <div class="control-strip-right">
          <button class="btn btn-sm btn-secondary" id="btn-refresh-weather">Wetter aktualisieren</button>
          <button class="btn btn-sm btn-secondary" id="btn-eval-preview">Neu berechnen</button>
          <button class="btn btn-sm btn-primary" id="btn-apply-now" title="Sendet die berechneten Zielwerte jetzt an alle aktiven Jalousien">Jetzt anwenden</button>
        </div>
      </section>

      <!-- Interactive Test Mode Panel (Date + Time Slider + Weather Simulation) -->
      <section class="card test-mode-panel hidden" id="test-mode-panel">
        <div class="test-mode-head">
          <div class="test-mode-title-row">
            <span class="badge badge-test">🧪 TEST-MODUS AKTIV</span>
            <strong id="test-mode-badge">—</strong>
          </div>
          <div class="test-mode-head-actions">
            <button class="btn btn-sm btn-primary" id="btn-test-apply-real" title="Fährt die echten SysAP-Jalousien einmalig auf die simulierten Test-Zielwerte">▶ Test-Zielwerte an Jalousien fahren</button>
            <button class="btn btn-sm btn-secondary" id="btn-test-exit">✕ Live-Modus</button>
          </div>
        </div>

        <div class="test-mode-controls">
          <label class="inline-field">
            <span>Datum:</span>
            <input type="date" id="test-date-input" />
          </label>
          <div class="seg-group" id="test-date-presets">
            <button type="button" class="seg-btn" data-test-date="today">Heute</button>
            <button type="button" class="seg-btn" data-test-date="spring">21. Mär</button>
            <button type="button" class="seg-btn" data-test-date="summer">21. Jun</button>
            <button type="button" class="seg-btn" data-test-date="autumn">21. Sep</button>
            <button type="button" class="seg-btn" data-test-date="winter">21. Dez</button>
          </div>
          <label class="inline-field">
            <span>Wetter:</span>
            <select id="test-weather-select">
              <option value="sunny">☀️ Sonnig (Klarer Himmel)</option>
              <option value="partly_cloudy">⛅ Teilweise bewölkt</option>
              <option value="cloudy">☁️ Stark bewölkt</option>
              <option value="rainy">🌧️ Regen</option>
              <option value="auto">🔄 Auto (Echtzeit / Prognose)</option>
            </select>
          </label>
        </div>

        <div class="test-slider-row">
          <button type="button" class="btn btn-xs btn-secondary" id="btn-test-play" title="Tagesverlauf automatisch abspielen">▶ Play</button>
          <button type="button" class="btn btn-xs btn-secondary" id="btn-test-minus15" title="15 Minuten zurück">-15m</button>
          <input type="range" id="test-time-slider" min="0" max="1435" step="5" value="720" />
          <button type="button" class="btn btn-xs btn-secondary" id="btn-test-plus15" title="15 Minuten vor">+15m</button>
          <span class="test-time-readout" id="test-time-readout">12:00</span>
        </div>

        <div class="muted small">
          Sonnenkompass, KPIs, Fassaden-Status und alle Jalousie-Zielwerte unten zeigen live den gewählten Test-Zeitpunkt. Echte Jalousien bleiben unberührt, bis du oben auf „an Jalousien fahren“ klickst.
        </div>
      </section>

      <!-- KPI Cards -->
      <section class="kpi-grid">
        <div class="kpi-card">
          <div class="kpi-label">Sonnenstand (Azimut / Höhe)</div>
          <div class="kpi-value" id="kpi-sun-pos">—</div>
          <div class="kpi-sub" id="kpi-sun-times">Aufgang — · Untergang —</div>
        </div>
        <div class="kpi-card">
          <div class="kpi-label">Wetter &amp; Sonnenintensität</div>
          <div class="kpi-value" id="kpi-weather-cond">—</div>
          <div class="kpi-sub" id="kpi-weather-rad">DNI — W/m² · Wolken —%</div>
        </div>
        <div class="kpi-card">
          <div class="kpi-label">free@home Wetterstation</div>
          <div class="kpi-value" id="kpi-local-lux">—</div>
          <div class="kpi-sub" id="kpi-local-meta">Kein lokaler Sensor</div>
        </div>
        <div class="kpi-card">
          <div class="kpi-label">Aktive Saison &amp; Jalousien</div>
          <div class="kpi-value" id="kpi-active-blinds">—</div>
          <div class="kpi-sub" id="kpi-active-season">Saison: —</div>
        </div>
      </section>

      <!-- Main Live Grid: Solar Compass + Weather Details -->
      <div class="live-grid">
        <section class="card compass-card">
          <div class="card-head">
            <div>
              <h2>Sonnenkompass &amp; Fassaden-Einstrahlung</h2>
              <p class="muted" id="compass-subtitle">Ziehe den Zeitregler, um den gesamten Tagesverlauf live zu simulieren.</p>
            </div>
            <div class="seg-group" id="compass-date-presets">
              <button class="seg-btn active" data-sim-date="today">Heute</button>
              <button class="seg-btn" data-sim-date="summer">21. Jun</button>
              <button class="seg-btn" data-sim-date="winter">21. Dez</button>
            </div>
          </div>

          <div class="compass-stage">
            <svg id="solar-compass-svg" viewBox="-190 -190 380 380" class="compass-svg" aria-label="Sonnenkompass"></svg>
          </div>

          <div class="scrubber-bar">
            <button class="btn btn-sm btn-secondary" id="btn-scrub-now">Live</button>
            <input type="range" id="live-time-scrubber" min="0" max="1435" step="5" value="720" />
            <span class="scrubber-time" id="live-time-label">12:00</span>
          </div>
        </section>

        <section class="card">
          <div class="card-head">
            <div>
              <h2>Wetter- &amp; Strahlungsdaten (24h)</h2>
              <p class="muted" id="weather-provider-label">—</p>
            </div>
            <a id="link-bergfex" class="btn btn-sm btn-secondary" href="https://www.bergfex.at/" target="_blank" rel="noopener">Bergfex ↗</a>
          </div>

          <div id="weather-hourly-strip" class="weather-hourly-strip"></div>

          <div class="divider"></div>
          <h3 class="sub-h3">Fassaden-Status (Live / Simulation)</h3>
          <div id="live-sides-summary" class="sides-summary-list"></div>
        </section>
      </div>

      <!-- Assigned Blinds Live Table -->
      <section class="card">
        <div class="card-head">
          <div>
            <h2>Zugeordnete Jalousien &amp; Lamellen-Status</h2>
            <p class="muted">Vergleich zwischen aktuellem SysAP-Istwert und berechnetem Zielwert (inkl. Anstellwinkel).</p>
          </div>
          <button class="btn btn-sm btn-secondary hidden" id="btn-clear-all-overrides">Alle manuellen Pausen löschen</button>
        </div>
        <div id="live-blinds-container" class="blinds-live-grid"></div>
      </section>
    </main>

    <!-- ========================================================= -->
    <!-- TAB 2: SETUP STEP 1 & 2 — MAP POLYGON & BLIND ASSIGNMENT  -->
    <!-- ========================================================= -->
    <main class="tab-panel" id="panel-map">
      <div class="wizard-steps-bar">
        <div class="wiz-step active"><span class="wiz-num">1</span> Adresse suchen &amp; Haus-Umriss frei auf der Karte zeichnen</div>
        <div class="wiz-step active"><span class="wiz-num">2</span> Fassadenseite anklicken &amp; Jalousien zuordnen</div>
        <div class="wiz-step"><span class="wiz-num">3</span> Im Tab <b>24h Tracker &amp; Regeln</b> Verhalten &amp; Kurven festlegen</div>
      </div>

      <!-- Address Search Bar -->
      <section class="card map-search-card">
        <form id="form-geocode" class="search-row">
          <input type="text" id="input-address-search" placeholder="Adresse suchen (z.B. Stephansplatz 1, Wien) oder Google Maps Link / Koordinaten einfügen..." autocomplete="off" />
          <button type="submit" class="btn btn-primary">Suchen</button>
          <select id="select-map-layer" title="Kartenansicht">
            <option value="google_hybrid">Satellit + Straßen (Google)</option>
            <option value="google_sat">Satellit (Google)</option>
            <option value="esri_sat">Satellit (Esri World)</option>
            <option value="osm">Straßenkarte (OSM)</option>
          </select>
        </form>
        <div id="geocode-results" class="geocode-results hidden"></div>
      </section>

      <div class="map-workspace">
        <!-- Interactive Map -->
        <section class="card map-card">
          <div class="map-toolbar">
            <div class="map-toolbar-left">
              <button class="btn btn-sm btn-primary" id="btn-draw-start">✏️ Haus-Umriss zeichnen</button>
              <button class="btn btn-sm btn-secondary hidden" id="btn-draw-finish">✓ Umriss fertigstellen</button>
              <button class="btn btn-sm btn-secondary hidden" id="btn-draw-undo">↩ Letzter Punkt</button>
              <button class="btn btn-sm btn-danger-outline" id="btn-draw-clear">Umriss löschen</button>
            </div>
            <div class="map-toolbar-right">
              <span class="muted small" id="map-draw-hint">Klicke auf "Haus-Umriss zeichnen" und markiere alle Ecken deines Hauses.</span>
              <button class="btn btn-sm btn-success" id="btn-save-geometry">💾 Umriss speichern</button>
            </div>
          </div>
          <div id="house-map" class="house-map"></div>
        </section>

        <!-- Side Inspector & Blind Assignment -->
        <section class="card side-inspector-card">
          <div class="card-head">
            <div>
              <h2 id="map-side-title">Fassadenseiten &amp; Jalousien</h2>
              <p class="muted" id="map-side-sub">Wähle eine farbige Hausseite auf der Karte oder in der Liste.</p>
            </div>
            <button class="btn btn-sm btn-secondary" id="btn-map-rediscover" title="Jalousien neu vom SysAP laden">↻ SysAP</button>
          </div>

          <div id="map-sides-pills" class="sides-pill-list"></div>

          <div id="map-side-editor" class="side-editor hidden">
            <div class="form-grid-2">
              <label>
                <span>Seitenname</span>
                <input type="text" id="side-edit-name" maxlength="64" />
              </label>
              <label>
                <span>Ausrichtung (Normalenvektor)</span>
                <div class="inline-readonly">
                  <strong id="side-edit-azimuth">—</strong>
                  <button type="button" class="btn btn-xs btn-secondary" id="btn-side-flip-normal" title="Falls der Pfeil ins Haus statt nach außen zeigt">⇄ Pfeil umdrehen</button>
                </div>
              </label>
              <label>
                <span>Einfall-Sichtfeld (±°)</span>
                <input type="number" id="side-edit-fov" min="20" max="90" step="1" />
              </label>
              <label>
                <span>Min. Sonnenhöhe (°)</span>
                <input type="number" id="side-edit-minelev" min="0" max="50" step="1" />
              </label>
              <label>
                <span>Lamellen-Verhältnis (d/w)</span>
                <input type="number" id="side-edit-slatratio" min="0.4" max="1.2" step="0.05" />
              </label>
              <label class="checkbox-inline">
                <input type="checkbox" id="side-edit-enabled" checked />
                <span>Seite aktiv verfolgen</span>
              </label>
            </div>

            <div class="divider"></div>
            <div class="blind-assign-head">
              <strong>Zugeordnete free@home Jalousien (Mehrfachauswahl)</strong>
              <span class="muted small" id="side-blind-count">0 ausgewählt</span>
            </div>
            <div id="side-blinds-checklist" class="blinds-checklist"></div>

            <div class="form-actions">
              <button type="button" class="btn btn-sm btn-secondary" id="btn-open-side-in-tracker">📈 24h Tracker öffnen →</button>
              <button type="button" class="btn btn-sm btn-primary" id="btn-save-side-assign">💾 Seite &amp; Jalousien speichern</button>
            </div>
          </div>

          <div id="map-side-empty" class="empty-inline">
            Zeichne zuerst den Umriss deines Hauses auf der Karte (mind. 3 Punkte) und klicke auf <b>Umriss speichern</b>. Danach kannst du jeder Seite beliebig viele Jalousien zuweisen.
          </div>
        </section>
      </div>
    </main>

    <!-- ========================================================= -->
    <!-- TAB 3: STEP 3 — SEASON RULES & 0-24h INTERACTIVE TRACKER  -->
    <!-- ========================================================= -->
    <main class="tab-panel" id="panel-tracker">
      <section class="card tracker-header-bar">
        <div class="tracker-selectors">
          <label class="inline-field">
            <span>Fassadenseite:</span>
            <select id="tracker-side-select"></select>
          </label>
          <div class="seg-group" id="tracker-season-tabs">
            <button class="seg-btn active" data-tr-season="summer">☀️ Sommer</button>
            <button class="seg-btn" data-tr-season="winter">❄️ Winter</button>
            <button class="seg-btn" data-tr-season="transition">🌤️ Übergang</button>
          </div>
          <div class="seg-group" id="tracker-date-tabs">
            <button class="seg-btn active" data-tr-date="today">Heute</button>
            <button class="seg-btn" data-tr-date="summer">21. Jun</button>
            <button class="seg-btn" data-tr-date="winter">21. Dez</button>
          </div>
        </div>
        <div class="tracker-actions">
          <button class="btn btn-sm btn-secondary" id="btn-tracker-test-side">▶ Diese Seite jetzt testen</button>
          <button class="btn btn-sm btn-primary" id="btn-tracker-save">💾 Regeln &amp; 24h-Kurve speichern</button>
        </div>
      </section>

      <div id="tracker-empty-notice" class="card empty-state hidden">
        <h3>Noch keine Fassadenseiten definiert</h3>
        <p class="muted">Zeichne zuerst im Tab <b>1. Karte &amp; Jalousien</b> den Umriss deines Hauses ein.</p>
        <button class="btn btn-primary" data-jump="map">Zur Karte wechseln →</button>
      </div>

      <div id="tracker-workspace" class="tracker-workspace">
        <!-- Interactive 0-24h Graph Editor -->
        <section class="card graph-card">
          <div class="graph-toolbar">
            <div class="graph-toolbar-left">
              <div class="seg-group" id="curve-channel-tabs">
                <button class="seg-btn active" data-curve-ch="slat">📐 Anstellwinkel (Lamelle %)</button>
                <button class="seg-btn" data-curve-ch="position">🪟 Behanghöhe (Position %)</button>
              </div>
              <div class="seg-group" id="curve-tool-tabs">
                <button class="seg-btn active" data-curve-tool="points" title="Klicken = Punkt hinzufügen, Ziehen = verschieben, Doppelklick = löschen">● Punkte bearbeiten</button>
                <button class="seg-btn" data-curve-tool="freehand" title="Gedrückt halten und Kurve über 0–24h frei zeichnen">✏️ Freihand zeichnen</button>
              </div>
              <label class="inline-field">
                <span>Kurve:</span>
                <select id="curve-interp-select">
                  <option value="linear">Linear (Linear Tracking)</option>
                  <option value="smooth">Weich (Smooth)</option>
                  <option value="step">Stufen (Step)</option>
                </select>
              </label>
            </div>
            <div class="graph-toolbar-right">
              <span class="muted small" id="graph-hover-readout">00:00 – 24:00 · Klicke/ziehe auf dem Graphen</span>
            </div>
          </div>

          <div class="preset-strip">
            <span class="muted small">Vorlagen (auf diese Fassade berechnet):</span>
            <button class="btn btn-xs btn-secondary" data-preset="summer_cutoff">☀️ Sommer Cut-Off</button>
            <button class="btn btn-xs btn-secondary" data-preset="summer_close">🔒 Sommer Voll-Zu</button>
            <button class="btn btn-xs btn-secondary" data-preset="winter_slat_track">❄️ Winter Anstellwinkel-Tracking</button>
            <button class="btn btn-xs btn-secondary" data-preset="linear_sun_track">📐 Linear Tracking</button>
            <button class="btn btn-xs btn-secondary" data-preset="daylight_open">🌤️ Tag offen / Nacht zu</button>
          </div>

          <div class="graph-canvas-wrap">
            <canvas id="tracker-canvas" width="1100" height="380"></canvas>
          </div>

          <div class="graph-legend">
            <span><i class="dot dot-pos"></i> Behanghöhe (0% offen → 100% geschlossen)</span>
            <span><i class="dot dot-slat"></i> Anstellwinkel / Lamelle (0% waagrecht → 100% zu)</span>
            <span><i class="dot dot-sun"></i> Fassaden-Sonnenintensität (W/m²)</span>
            <span><i class="dot dot-sim"></i> Effektives berechnetes Ergebnis (inkl. Modus &amp; Wetter)</span>
          </div>
        </section>

        <!-- Behavior Mode & Weather Intensity Rules -->
        <div class="rules-grid">
          <section class="card">
            <h2>Verhaltensmodus für diese Saison</h2>
            <p class="muted" id="tracker-side-caps">—</p>

            <div class="mode-cards" id="tracker-mode-cards">
              <label class="mode-card">
                <input type="radio" name="rule-mode" value="fully_open" />
                <div>
                  <strong>🌤️ Vollständig öffnen</strong>
                  <span>Behänge bleiben offen (0%), kein Schließen bei Sonne.</span>
                </div>
              </label>
              <label class="mode-card">
                <input type="radio" name="rule-mode" value="closed_slat_tracking" />
                <div>
                  <strong>📐 Geschlossen lassen &amp; Anstellwinkel nachführen</strong>
                  <span>Behang unten, nur Lamellenwinkel folgt der Sonne (ideal für Winter &amp; Blendschutz).</span>
                </div>
              </label>
              <label class="mode-card">
                <input type="radio" name="rule-mode" value="fully_closed" />
                <div>
                  <strong>🔒 Bei Sonne vollständig schließen</strong>
                  <span>Maximaler Hitzeschutz im Sommer (Behang 100% + Lamellen 100% zu).</span>
                </div>
              </label>
              <label class="mode-card">
                <input type="radio" name="rule-mode" value="custom_24h" />
                <div>
                  <strong>📈 Freier 0–24h Graph-Tracker</strong>
                  <span>Folgt direkt deiner oben gezeichneten 24h-Behang- und Lamellenkurve.</span>
                </div>
              </label>
            </div>

            <div id="slat-strategy-box" class="sub-box">
              <label>
                <span>Anstellwinkel-Strategie (für Jalousien mit Lamellen)</span>
                <select id="rule-slat-strategy">
                  <option value="cutoff">Cut-Off Blendschutz (exakter Einfallswinkel — blockt Sonne, max. Ausblick)</option>
                  <option value="solar_gain">Winter-Sonnennachführung (Behang bleibt zu, Lamellen folgen dem Sonnenstrahl)</option>
                  <option value="linear">Lineare Nachführung (linear mit Sonnenhöhe zwischen Min &amp; Max %)</option>
                  <option value="custom_curve">Eigene gezeichnete 24h-Lamellenkurve</option>
                </select>
              </label>

              <div class="form-grid-3" id="slat-params-row">
                <label>
                  <span>Behanghöhe (%)</span>
                  <input type="number" id="rule-closed-pos" min="0" max="100" step="5" value="100" />
                </label>
                <label>
                  <span>Linear Min Lamelle (%)</span>
                  <input type="number" id="rule-linear-min" min="0" max="100" step="5" value="10" />
                </label>
                <label>
                  <span>Linear Max Lamelle (%)</span>
                  <input type="number" id="rule-linear-max" min="0" max="100" step="5" value="85" />
                </label>
              </div>

              <label>
                <span>Verhalten für Behänge OHNE Anstellwinkel (z.B. Dachfenster / Rollladen)</span>
                <select id="rule-nonslat-fallback">
                  <option value="fully_open">Vollständig geöffnet lassen (0%)</option>
                  <option value="fully_closed">Vollständig schließen (100%)</option>
                  <option value="position_only">Nur Behanghöhe aus Kurve übernehmen</option>
                </select>
              </label>
            </div>
          </section>

          <section class="card">
            <h2>Wetter- &amp; Intensitätsregeln</h2>
            <p class="muted">Steuert, wie Wolken, Nebel, Regen und Strahlungsintensität (W/m²) diese Seite beeinflussen.</p>

            <div class="form-stack">
              <label class="checkbox-field">
                <input type="checkbox" id="rule-respect-weather" checked />
                <span>Wetter &amp; Sonnenintensität berücksichtigen (bei Nebel/Regen/Wolken anpassen)</span>
              </label>

              <label>
                <span>Mindest-Einstrahlung auf diese Fassade (W/m²)</span>
                <input type="number" id="rule-min-irradiance" min="0" max="1000" step="20" value="200" />
              </label>

              <label>
                <span>Verhalten bei Bewölkung / Nebel / Regen oder wenn Sonne nicht auf Fassade trifft</span>
                <select id="rule-cloudy-action">
                  <option value="open">Behänge vollständig öffnen (0% — max. Tageslicht)</option>
                  <option value="horizontal_slats">Behang unten lassen, Lamellen waagrecht stellen (0%)</option>
                  <option value="keep_curve">24h-Kurve / Zustand unverändert beibehalten</option>
                </select>
              </label>

              <div class="divider"></div>
              <h3>Slat Cross-Section Vorschau (Anstellwinkel)</h3>
              <div class="slat-preview-box">
                <svg id="slat-preview-svg" viewBox="0 0 220 120" width="220" height="120"></svg>
                <div class="slat-preview-meta" id="slat-preview-meta">
                  <div><strong>Behang:</strong> <span id="prev-pos-val">—</span></div>
                  <div><strong>Anstellwinkel:</strong> <span id="prev-slat-val">—</span></div>
                  <div><strong>Einfallswinkel θ:</strong> <span id="prev-inc-val">—</span></div>
                  <div><strong>Profilwinkel Ω:</strong> <span id="prev-prof-val">—</span></div>
                </div>
              </div>
            </div>
          </section>
        </div>
      </div>
    </main>

    <!-- ========================================================= -->
    <!-- TAB 4: SETTINGS, SYSAP LOGIN & LIVE LOGS                  -->
    <!-- ========================================================= -->
    <main class="tab-panel" id="panel-settings">
      <div class="settings-grid">
        <!-- SysAP Login -->
        <section class="card">
          <div class="card-head">
            <div>
              <h2>free@home SysAP 2.0 Login</h2>
              <p class="muted">Direkt übernommen aus Matterbridge — Local API v1 REST + WebSocket.</p>
            </div>
            <span class="chip" id="settings-sysap-chip">—</span>
          </div>
          <form id="form-sysap" class="form-grid-2">
            <label>
              <span>SysAP IP / Host</span>
              <input type="text" id="input-sysap-host" required />
            </label>
            <label>
              <span>Protokoll</span>
              <select id="input-sysap-protocol">
                <option value="http">HTTP</option>
                <option value="https">HTTPS</option>
              </select>
            </label>
            <label>
              <span>Port</span>
              <input type="number" id="input-sysap-port" min="1" max="65535" value="80" />
            </label>
            <label>
              <span>Fallback Poll (Sek.)</span>
              <input type="number" id="input-sysap-poll" min="30" max="3600" value="300" />
            </label>
            <label class="form-full">
              <span>Local API Benutzername (UUID)</span>
              <input type="text" id="input-sysap-user" required />
            </label>
            <label class="form-full">
              <span>Passwort (leer lassen um bestehendes zu behalten)</span>
              <input type="password" id="input-sysap-pass" placeholder="••••••••" />
            </label>
            <div class="form-actions form-full">
              <button type="button" class="btn btn-sm btn-secondary" id="btn-test-sysap">Verbindung testen</button>
              <button type="button" class="btn btn-sm btn-secondary" id="btn-rediscover-sysap">Jalousien neu einlesen</button>
              <button type="submit" class="btn btn-sm btn-primary">Speichern &amp; verbinden</button>
            </div>
          </form>
          <div id="sysap-test-result" class="test-result hidden"></div>
        </section>

        <!-- Weather & Google Maps Settings -->
        <section class="card">
          <div class="card-head">
            <div>
              <h2>Wetterquelle &amp; Google Maps</h2>
              <p class="muted">Internet-Sonneneinstrahlung (Open-Meteo / GeoSphere Austria) + lokaler Dachsensor.</p>
            </div>
          </div>
          <form id="form-weather" class="form-grid-2">
            <label class="form-full">
              <span>Wetter- &amp; Strahlungsquelle</span>
              <select id="input-weather-provider">
                <option value="open-meteo-local">Open-Meteo (ICON/GeoSphere) + free@home Dachsensor (Empfohlen)</option>
                <option value="open-meteo">Nur Open-Meteo (GeoSphere / ICON-D2 / ECMWF)</option>
                <option value="geosphere-open-meteo">GeoSphere Austria TAWES Station + Open-Meteo Prognose</option>
              </select>
            </label>
            <label>
              <span>Aktualisierung (Min.)</span>
              <input type="number" id="input-weather-refresh" min="5" max="120" value="15" />
            </label>
            <label>
              <span>GeoSphere Station ID</span>
              <input type="text" id="input-geosphere-station" placeholder="11035 (Wien Hohe Warte)" />
            </label>
            <label>
              <span>Bewölkungsgrenze (%)</span>
              <input type="number" id="input-cloudy-pct" min="20" max="100" value="75" />
            </label>
            <label>
              <span>Dachsensor Sonnig ab (lx)</span>
              <input type="number" id="input-lux-sunny" min="1000" max="100000" step="1000" value="25000" />
            </label>
            <label class="checkbox-field form-full">
              <input type="checkbox" id="input-use-local-lux" checked />
              <span>Lokalen free@home Helligkeitssensor (Lux) für sofortige Wolkenreaktion einmischen</span>
            </label>
            <label class="form-full">
              <span>Bergfex Wetter-URL (Direktlink für deinen Ort)</span>
              <input type="url" id="input-bergfex-url" placeholder="https://www.bergfex.at/sommer/wien/wetter/" />
            </label>
            <label class="form-full">
              <span>Optionaler Google Maps API Key (leer = kostenlose Satellitenkarte + Suche)</span>
              <input type="password" id="input-gmaps-key" placeholder="Optional — AIza..." />
            </label>
            <div class="form-actions form-full">
              <button type="submit" class="btn btn-sm btn-primary">Wetter &amp; Karte speichern</button>
            </div>
          </form>
        </section>

        <!-- Safety & Automation Settings -->
        <section class="card">
          <div class="card-head">
            <div>
              <h2>Schutzfunktionen &amp; Automatik-Parameter</h2>
              <p class="muted">Windschutz, Frostschutz, Hysterese und manuelle Pause.</p>
            </div>
          </div>
          <form id="form-automation" class="form-grid-2">
            <label>
              <span>Min. Jalousie-Update-Intervall (Min.)</span>
              <input type="number" id="input-min-update-min" min="0" max="360" value="60" title="Begrenzt automatische Fahrten pro Jalousie (z.B. 60 Min. verhindert häufiges Nachregeln). Wind-/Regenschutz und manuelle Buttons umgehen das Limit." />
            </label>
            <label>
              <span>Prüfintervall / Sensor-Check (Sek.)</span>
              <input type="number" id="input-eval-sec" min="15" max="600" value="60" />
            </label>
            <label>
              <span>Min. Änderung / Deadband (%)</span>
              <input type="number" id="input-deadband" min="1" max="30" value="5" />
            </label>
            <label>
              <span>Wolken-Hysterese (Min.)</span>
              <input type="number" id="input-hysteresis" min="0" max="60" value="10" />
            </label>
            <label>
              <span>Pause nach manueller Bedienung (Min.)</span>
              <input type="number" id="input-manual-pause" min="0" max="480" value="45" />
            </label>
            <label>
              <span>Windschutz-Limit (km/h)</span>
              <input type="number" id="input-wind-limit" min="15" max="120" value="45" />
            </label>
            <label class="checkbox-inline">
              <input type="checkbox" id="input-wind-protect" checked />
              <span>Windschutz (bei Sturm öffnen)</span>
            </label>
            <label class="checkbox-inline">
              <input type="checkbox" id="input-rain-protect" />
              <span>Regenschutz (bei Regen öffnen)</span>
            </label>
            <label class="checkbox-inline">
              <input type="checkbox" id="input-frost-protect" checked />
              <span>Frostschutz (Motor blockieren)</span>
            </label>
            <label class="checkbox-inline form-full">
              <input type="checkbox" id="input-night-close" />
              <span>Nachts automatisch schließen (in Automatik-Modi)</span>
            </label>
            <div class="form-actions form-full">
              <button type="submit" class="btn btn-sm btn-primary">Automatik-Parameter speichern</button>
            </div>
          </form>
        </section>

        <!-- Per-Blind Calibration -->
        <section class="card">
          <div class="card-head">
            <div>
              <h2>Jalousien-Kalibrierung &amp; Schutz</h2>
              <p class="muted">Deaktiviere defekte Behänge oder invertiere Position/Lamellen pro Kanal.</p>
            </div>
          </div>
          <div class="table-scroll">
            <table class="cal-table">
              <thead>
                <tr>
                  <th>Jalousie</th>
                  <th>Lamelle</th>
                  <th>Deaktiviert</th>
                  <th>Inv. Höhe</th>
                  <th>Inv. Lamelle</th>
                </tr>
              </thead>
              <tbody id="calibration-tbody"></tbody>
            </table>
          </div>
        </section>
      </div>

      <!-- Live Logs -->
      <section class="card logs-card">
        <div class="logs-toolbar">
          <div class="logs-toolbar-left">
            <label class="inline-field">
              <span>Level:</span>
              <select id="log-level-select">
                <option value="debug">DEBUG</option>
                <option value="info" selected>INFO</option>
                <option value="warn">WARN</option>
                <option value="error">ERROR</option>
              </select>
            </label>
            <input type="search" id="log-search" placeholder="Logs durchsuchen..." />
          </div>
          <div class="logs-toolbar-right">
            <label class="checkbox-inline">
              <input type="checkbox" id="log-autoscroll" checked />
              <span>Auto-Scroll</span>
            </label>
            <button class="btn btn-sm btn-danger-outline" id="btn-clear-logs">Leeren</button>
          </div>
        </div>
        <div id="logs-viewport" class="logs-viewport"></div>
      </section>
    </main>
  </div>

  <div id="toast-container" class="toast-container" aria-live="polite"></div>

  <script src="https://unpkg.com/leaflet@1.9.4/dist/leaflet.js" crossorigin=""></script>
  <script type="module" src="/app.js"></script>
</body>
</html>
__SONNENFOLGER_EOF_PUBLIC_INDEX_HTML__
  cat <<'__SONNENFOLGER_EOF_PUBLIC_STYLES_CSS__' >"${APP_DIR}/public/styles.css"
:root {
  --bg: #0b1120;
  --bg-card: #111827;
  --bg-elev: #172033;
  --border: rgba(148, 163, 184, 0.16);
  --border-strong: rgba(148, 163, 184, 0.34);
  --text: #f1f5f9;
  --text-dim: #94a3b8;
  --accent: #f59e0b;
  --accent-soft: rgba(245, 158, 11, 0.16);
  --sky: #38bdf8;
  --sky-soft: rgba(56, 189, 248, 0.16);
  --ok: #22c55e;
  --ok-bg: rgba(34, 197, 94, 0.16);
  --warn: #f59e0b;
  --warn-bg: rgba(245, 158, 11, 0.16);
  --danger: #ef4444;
  --danger-bg: rgba(239, 68, 68, 0.16);
  --radius: 14px;
  --shadow: 0 8px 28px rgba(0, 0, 0, 0.28);
}

[data-theme="light"] {
  --bg: #f1f5f9;
  --bg-card: #ffffff;
  --bg-elev: #f8fafc;
  --border: rgba(15, 23, 42, 0.12);
  --border-strong: rgba(15, 23, 42, 0.25);
  --text: #0f172a;
  --text-dim: #475569;
  --shadow: 0 6px 22px rgba(15, 23, 42, 0.08);
}

* { box-sizing: border-box; }
html, body {
  margin: 0;
  padding: 0;
  background: var(--bg);
  color: var(--text);
  font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Inter, sans-serif;
  font-size: 14px;
  line-height: 1.45;
}

.app-shell {
  max-width: 1480px;
  margin: 0 auto;
  padding: 16px 20px 44px;
  display: flex;
  flex-direction: column;
  gap: 14px;
}

.topbar {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
}

.brand {
  display: flex;
  align-items: center;
  gap: 12px;
}
.brand-logo {
  width: 44px;
  height: 44px;
  border-radius: 12px;
  background: linear-gradient(135deg, #f59e0b, #ea580c);
  color: #fff;
  display: grid;
  place-items: center;
  box-shadow: 0 6px 18px rgba(245, 158, 11, 0.35);
}
.brand h1 { margin: 0; font-size: 1.25rem; font-weight: 800; letter-spacing: -0.02em; }
.brand p { margin: 0; font-size: 0.84rem; }
.muted { color: var(--text-dim); }
.small { font-size: 12px; }
.hidden { display: none !important; }

.topbar-status { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; }

.chip {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  padding: 5px 11px;
  border-radius: 999px;
  font-size: 12px;
  font-weight: 600;
  background: var(--bg-elev);
  border: 1px solid var(--border);
}
.chip-ok { background: var(--ok-bg); color: var(--ok); border-color: rgba(34, 197, 94, 0.35); }
.chip-warn { background: var(--warn-bg); color: var(--warn); border-color: rgba(245, 158, 11, 0.35); }
.chip-danger { background: var(--danger-bg); color: var(--danger); border-color: rgba(239, 68, 68, 0.35); }
.chip-sky { background: var(--sky-soft); color: var(--sky); border-color: rgba(56, 189, 248, 0.35); }

.tabs {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
  background: var(--bg-card);
  padding: 6px;
  border-radius: var(--radius);
  border: 1px solid var(--border);
}
.tab {
  border: none;
  background: transparent;
  color: var(--text-dim);
  padding: 9px 15px;
  border-radius: 10px;
  font-weight: 600;
  font-size: 13.5px;
  cursor: pointer;
  display: inline-flex;
  align-items: center;
  gap: 7px;
  transition: background 0.15s, color 0.15s;
}
.tab:hover { color: var(--text); background: var(--bg-elev); }
.tab.active {
  background: linear-gradient(135deg, rgba(245, 158, 11, 0.22), rgba(56, 189, 248, 0.16));
  color: var(--text);
  box-shadow: inset 0 0 0 1px rgba(245, 158, 11, 0.4);
}
.tab-badge {
  background: rgba(148, 163, 184, 0.2);
  color: var(--text);
  font-size: 11px;
  padding: 1px 7px;
  border-radius: 999px;
}
.tab-panel { display: none; flex-direction: column; gap: 14px; }
.tab-panel.active { display: flex; }

.card {
  background: var(--bg-card);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 16px;
  box-shadow: var(--shadow);
}
.card-head {
  display: flex;
  flex-wrap: wrap;
  align-items: flex-start;
  justify-content: space-between;
  gap: 10px;
  margin-bottom: 12px;
}
.card-head h2 { margin: 0; font-size: 1.04rem; font-weight: 700; }
.card-head p { margin: 2px 0 0; font-size: 12.5px; }
.sub-h3 { margin: 0 0 8px; font-size: 0.92rem; font-weight: 700; }
.divider { height: 1px; background: var(--border); margin: 14px 0; }

.alert-banner {
  background: var(--danger-bg);
  border: 1px solid rgba(239, 68, 68, 0.45);
  color: var(--danger);
  padding: 11px 16px;
  border-radius: var(--radius);
  font-weight: 700;
}
.setup-banner {
  background: var(--accent-soft);
  border: 1px solid rgba(245, 158, 11, 0.4);
  padding: 12px 16px;
  border-radius: var(--radius);
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
}
.setup-banner > div { display: flex; flex-direction: column; gap: 2px; }

/* Buttons & Inputs */
.btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 6px;
  border: 1px solid var(--border-strong);
  background: var(--bg-elev);
  color: var(--text);
  font-family: inherit;
  font-weight: 600;
  font-size: 13px;
  padding: 8px 14px;
  border-radius: 10px;
  cursor: pointer;
  text-decoration: none;
  transition: transform 0.1s, border-color 0.15s, background 0.15s;
}
.btn:hover { border-color: var(--accent); }
.btn:active { transform: translateY(1px); }
.btn:disabled { opacity: 0.45; cursor: not-allowed; }
.btn-sm { padding: 6px 11px; font-size: 12.5px; border-radius: 8px; }
.btn-xs { padding: 4px 8px; font-size: 11.5px; border-radius: 7px; }
.btn-primary {
  background: linear-gradient(135deg, #f59e0b, #ea580c);
  border-color: transparent;
  color: #fff;
}
.btn-primary:hover { filter: brightness(1.07); }
.btn-success {
  background: linear-gradient(135deg, #16a34a, #22c55e);
  border-color: transparent;
  color: #fff;
}
.btn-secondary { background: var(--bg-elev); }
.btn-danger-outline {
  background: transparent;
  color: var(--danger);
  border-color: rgba(239, 68, 68, 0.45);
}
.btn-danger-outline:hover { background: var(--danger-bg); }

input[type="text"],
input[type="number"],
input[type="password"],
input[type="search"],
input[type="url"],
input[type="date"],
select {
  background: var(--bg-elev);
  color: var(--text);
  border: 1px solid var(--border-strong);
  border-radius: 9px;
  padding: 7px 10px;
  font-family: inherit;
  font-size: 13px;
  width: 100%;
}
input:focus, select:focus {
  outline: none;
  border-color: var(--accent);
}
label { display: flex; flex-direction: column; gap: 5px; font-size: 12.5px; color: var(--text-dim); }
label > span:first-child { font-weight: 600; }

.inline-field {
  flex-direction: row;
  align-items: center;
  gap: 7px;
  white-space: nowrap;
}
.inline-field select, .inline-field input { width: auto; }
.checkbox-inline, .checkbox-field {
  flex-direction: row;
  align-items: center;
  gap: 8px;
  color: var(--text);
  cursor: pointer;
}
.checkbox-inline input, .checkbox-field input { width: 16px; height: 16px; accent-color: var(--accent); }

.seg-group {
  display: inline-flex;
  background: var(--bg-elev);
  border: 1px solid var(--border);
  border-radius: 9px;
  padding: 3px;
  gap: 2px;
}
.seg-btn {
  border: none;
  background: transparent;
  color: var(--text-dim);
  padding: 5px 10px;
  border-radius: 7px;
  font-size: 12px;
  font-weight: 600;
  cursor: pointer;
}
.seg-btn.active { background: var(--accent-soft); color: var(--accent); }

/* Switch Pill */
.switch-pill {
  flex-direction: row;
  align-items: center;
  gap: 8px;
  cursor: pointer;
  color: var(--text);
  background: var(--bg-elev);
  padding: 6px 12px;
  border-radius: 999px;
  border: 1px solid var(--border);
}
.switch-pill input { display: none; }
.switch-track {
  width: 34px;
  height: 19px;
  border-radius: 999px;
  background: rgba(148, 163, 184, 0.3);
  position: relative;
  transition: background 0.18s;
}
.switch-track::after {
  content: "";
  position: absolute;
  width: 15px;
  height: 15px;
  border-radius: 50%;
  background: #fff;
  top: 2px;
  left: 2px;
  transition: transform 0.18s;
}
.switch-pill input:checked + .switch-track { background: var(--ok); }
.switch-pill input:checked + .switch-track::after { transform: translateX(15px); }
.switch-pill-test input:checked + .switch-track { background: #a78bfa; }
.switch-label { font-weight: 700; font-size: 12.5px; }

/* Test Mode Panel */
.test-mode-panel {
  border-color: rgba(167, 139, 250, 0.55);
  background: linear-gradient(135deg, rgba(167, 139, 250, 0.1), rgba(56, 189, 248, 0.06));
  display: flex;
  flex-direction: column;
  gap: 10px;
}
.test-mode-head {
  display: flex;
  flex-wrap: wrap;
  justify-content: space-between;
  align-items: center;
  gap: 10px;
}
.test-mode-title-row {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 10px;
}
.test-mode-head-actions {
  display: flex;
  flex-wrap: wrap;
  gap: 8px;
}
.test-mode-controls {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 10px;
}
.test-slider-row {
  display: flex;
  align-items: center;
  gap: 8px;
}
.test-slider-row input[type="range"] {
  flex: 1;
  accent-color: #a78bfa;
  height: 6px;
}
.test-time-readout {
  font-variant-numeric: tabular-nums;
  font-weight: 800;
  font-size: 1.15rem;
  min-width: 58px;
  text-align: right;
  color: #c4b5fd;
}
.badge-test {
  background: rgba(167, 139, 250, 0.2);
  color: #c4b5fd;
  border: 1px solid rgba(167, 139, 250, 0.45);
}

/* Control Strip & KPIs */
.control-strip {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  padding: 12px 16px;
}
.control-strip-left, .control-strip-right { display: flex; flex-wrap: wrap; align-items: center; gap: 10px; }

.kpi-grid {
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(220px, 1fr));
  gap: 12px;
}
.kpi-card {
  background: var(--bg-card);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 14px 16px;
}
.kpi-label { font-size: 11.5px; font-weight: 700; text-transform: uppercase; letter-spacing: 0.04em; color: var(--text-dim); }
.kpi-value { font-size: 1.25rem; font-weight: 800; margin-top: 4px; }
.kpi-sub { font-size: 12px; color: var(--text-dim); margin-top: 3px; }

/* Live Grid & Solar Compass */
.live-grid {
  display: grid;
  grid-template-columns: 1.05fr 1fr;
  gap: 14px;
}
@media (max-width: 980px) {
  .live-grid { grid-template-columns: 1fr; }
}
.compass-stage {
  display: grid;
  place-items: center;
  padding: 4px 0 8px;
}
.compass-svg {
  width: 100%;
  max-width: 390px;
  height: auto;
}
.scrubber-bar {
  display: flex;
  align-items: center;
  gap: 10px;
  padding-top: 8px;
  border-top: 1px solid var(--border);
}
.scrubber-bar input[type="range"] { flex: 1; accent-color: var(--accent); }
.scrubber-time {
  font-variant-numeric: tabular-nums;
  font-weight: 800;
  font-size: 14px;
  min-width: 48px;
  text-align: right;
  color: var(--accent);
}

/* Weather Hourly Strip */
.weather-hourly-strip {
  display: flex;
  gap: 6px;
  overflow-x: auto;
  padding-bottom: 6px;
}
.wh-cell {
  flex: 0 0 58px;
  background: var(--bg-elev);
  border: 1px solid var(--border);
  border-radius: 10px;
  padding: 6px 4px;
  text-align: center;
  font-size: 11px;
  display: flex;
  flex-direction: column;
  gap: 2px;
}
.wh-cell.is-now { border-color: var(--accent); background: var(--accent-soft); }
.wh-icon { font-size: 16px; }
.wh-rad { color: var(--accent); font-weight: 700; }

.sides-summary-list { display: flex; flex-direction: column; gap: 8px; }
.side-sum-row {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  background: var(--bg-elev);
  border: 1px solid var(--border);
  border-left: 4px solid var(--sky);
  border-radius: 10px;
  padding: 9px 12px;
}
.side-sum-title { font-weight: 700; }
.side-sum-meta { font-size: 12px; color: var(--text-dim); }
.side-sum-targets { display: flex; flex-wrap: wrap; gap: 6px; align-items: center; }

.badge {
  display: inline-flex;
  align-items: center;
  padding: 2px 8px;
  border-radius: 999px;
  font-size: 11px;
  font-weight: 700;
  background: rgba(148, 163, 184, 0.16);
  color: var(--text);
}
.badge-sun { background: var(--accent-soft); color: var(--accent); }
.badge-sky { background: var(--sky-soft); color: var(--sky); }
.badge-ok { background: var(--ok-bg); color: var(--ok); }
.badge-danger { background: var(--danger-bg); color: var(--danger); }

.blinds-live-grid {
  display: grid;
  grid-template-columns: repeat(auto-fill, minmax(310px, 1fr));
  gap: 10px;
}
.blind-live-card {
  background: var(--bg-elev);
  border: 1px solid var(--border);
  border-radius: 12px;
  padding: 12px;
  display: flex;
  flex-direction: column;
  gap: 8px;
}
.blind-live-top { display: flex; justify-content: space-between; align-items: flex-start; gap: 8px; }
.blind-live-name { font-weight: 700; font-size: 13.5px; }
.blind-bars { display: flex; flex-direction: column; gap: 5px; font-size: 12px; }
.bar-row { display: grid; grid-template-columns: 78px 1fr 78px; align-items: center; gap: 8px; }
.bar-track {
  height: 8px;
  border-radius: 999px;
  background: rgba(148, 163, 184, 0.2);
  position: relative;
  overflow: hidden;
}
.bar-fill { height: 100%; border-radius: 999px; background: var(--sky); }
.bar-fill.is-slat { background: var(--accent); }
.bar-target-pin {
  position: absolute;
  top: -1px;
  width: 3px;
  height: 10px;
  background: #fff;
  border-radius: 2px;
  transform: translateX(-1.5px);
}
.blind-live-foot {
  display: flex;
  flex-wrap: wrap;
  justify-content: space-between;
  align-items: center;
  gap: 6px;
  padding-top: 6px;
  border-top: 1px solid var(--border);
}

/* Map Setup Tab */
.wizard-steps-bar {
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(260px, 1fr));
  gap: 10px;
}
.wiz-step {
  display: flex;
  align-items: center;
  gap: 10px;
  background: var(--bg-card);
  border: 1px solid var(--border);
  border-radius: 12px;
  padding: 10px 14px;
  font-size: 13px;
}
.wiz-step.active { border-color: rgba(245, 158, 11, 0.45); }
.wiz-num {
  width: 24px;
  height: 24px;
  border-radius: 50%;
  background: var(--accent-soft);
  color: var(--accent);
  font-weight: 800;
  display: grid;
  place-items: center;
  flex-shrink: 0;
}

.map-search-card { padding: 12px 14px; position: relative; }
.search-row { display: grid; grid-template-columns: 1fr auto 220px; gap: 8px; }
@media (max-width: 760px) { .search-row { grid-template-columns: 1fr; } }
.geocode-results {
  margin-top: 8px;
  display: flex;
  flex-direction: column;
  gap: 4px;
  max-height: 220px;
  overflow-y: auto;
}
.geo-item {
  text-align: left;
  background: var(--bg-elev);
  border: 1px solid var(--border);
  color: var(--text);
  padding: 8px 10px;
  border-radius: 8px;
  cursor: pointer;
  font-size: 12.5px;
  display: flex;
  justify-content: space-between;
  gap: 8px;
}
.geo-item:hover { border-color: var(--accent); }

.map-workspace {
  display: grid;
  grid-template-columns: 1.45fr 1fr;
  gap: 14px;
}
@media (max-width: 1024px) { .map-workspace { grid-template-columns: 1fr; } }
.map-card { padding: 12px; display: flex; flex-direction: column; gap: 10px; }
.map-toolbar {
  display: flex;
  flex-wrap: wrap;
  justify-content: space-between;
  align-items: center;
  gap: 8px;
}
.map-toolbar-left, .map-toolbar-right { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; }
.house-map {
  width: 100%;
  height: 540px;
  border-radius: 12px;
  border: 1px solid var(--border);
  z-index: 1;
}

.sides-pill-list { display: flex; flex-wrap: wrap; gap: 6px; margin-bottom: 12px; }
.side-pill {
  border: 1px solid var(--border-strong);
  background: var(--bg-elev);
  color: var(--text);
  padding: 6px 10px;
  border-radius: 9px;
  font-size: 12px;
  font-weight: 700;
  cursor: pointer;
  display: inline-flex;
  align-items: center;
  gap: 6px;
}
.side-pill.active { border-color: var(--accent); background: var(--accent-soft); }
.side-dot { width: 10px; height: 10px; border-radius: 50%; display: inline-block; }

.form-grid-2 { display: grid; grid-template-columns: 1fr 1fr; gap: 10px; }
.form-grid-3 { display: grid; grid-template-columns: repeat(3, 1fr); gap: 10px; }
.form-full { grid-column: 1 / -1; }
.form-stack { display: flex; flex-direction: column; gap: 12px; }
.form-actions { display: flex; flex-wrap: wrap; justify-content: flex-end; gap: 8px; margin-top: 10px; }
.inline-readonly {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  background: var(--bg-elev);
  border: 1px solid var(--border);
  border-radius: 9px;
  padding: 6px 10px;
  color: var(--text);
}

.blind-assign-head { display: flex; justify-content: space-between; align-items: center; margin-bottom: 8px; }
.blinds-checklist {
  display: flex;
  flex-direction: column;
  gap: 6px;
  max-height: 380px;
  overflow-y: auto;
  padding-right: 4px;
}
.blind-check-row {
  display: flex;
  flex-direction: row;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  background: var(--bg-elev);
  border: 1px solid var(--border);
  border-radius: 9px;
  padding: 7px 10px;
  cursor: pointer;
  color: var(--text);
}
.blind-check-row:hover { border-color: var(--border-strong); }
.blind-check-row.is-checked { border-color: var(--accent); background: var(--accent-soft); }
.blind-check-left { display: flex; align-items: center; gap: 8px; min-width: 0; }
.blind-check-left input { width: 16px; height: 16px; accent-color: var(--accent); flex-shrink: 0; }
.blind-check-name { font-weight: 600; font-size: 12.5px; }
.blind-check-sub { font-size: 11px; color: var(--text-dim); }
.empty-inline {
  background: var(--bg-elev);
  border: 1px dashed var(--border-strong);
  border-radius: 10px;
  padding: 16px;
  color: var(--text-dim);
  font-size: 13px;
}

/* Tracker Tab */
.tracker-header-bar {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 10px;
  padding: 12px 16px;
}
.tracker-selectors, .tracker-actions { display: flex; flex-wrap: wrap; align-items: center; gap: 10px; }
.tracker-workspace { display: flex; flex-direction: column; gap: 14px; }

.graph-card { display: flex; flex-direction: column; gap: 10px; }
.graph-toolbar {
  display: flex;
  flex-wrap: wrap;
  justify-content: space-between;
  align-items: center;
  gap: 8px;
}
.graph-toolbar-left, .graph-toolbar-right { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; }
.preset-strip {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 6px;
}
.graph-canvas-wrap {
  width: 100%;
  background: var(--bg-elev);
  border: 1px solid var(--border);
  border-radius: 12px;
  overflow: hidden;
  touch-action: none;
}
#tracker-canvas {
  display: block;
  width: 100%;
  height: 380px;
  cursor: crosshair;
}
.graph-legend {
  display: flex;
  flex-wrap: wrap;
  gap: 14px;
  font-size: 12px;
  color: var(--text-dim);
}
.dot { display: inline-block; width: 10px; height: 10px; border-radius: 50%; margin-right: 4px; vertical-align: middle; }
.dot-pos { background: #38bdf8; }
.dot-slat { background: #f59e0b; }
.dot-sun { background: rgba(251, 191, 36, 0.45); border: 1px solid #fbbf24; }
.dot-sim { background: #22c55e; }

.rules-grid {
  display: grid;
  grid-template-columns: 1.15fr 1fr;
  gap: 14px;
}
@media (max-width: 960px) { .rules-grid { grid-template-columns: 1fr; } }

.mode-cards { display: grid; grid-template-columns: 1fr 1fr; gap: 8px; margin-top: 10px; }
@media (max-width: 680px) { .mode-cards { grid-template-columns: 1fr; } }
.mode-card {
  flex-direction: row;
  align-items: flex-start;
  gap: 9px;
  background: var(--bg-elev);
  border: 1px solid var(--border);
  border-radius: 11px;
  padding: 10px 12px;
  cursor: pointer;
  color: var(--text);
}
.mode-card input { margin-top: 3px; accent-color: var(--accent); width: 16px; height: 16px; }
.mode-card strong { display: block; font-size: 13px; margin-bottom: 2px; }
.mode-card span { font-size: 11.5px; color: var(--text-dim); }
.mode-card:has(input:checked) { border-color: var(--accent); background: var(--accent-soft); }

.sub-box {
  margin-top: 12px;
  background: var(--bg-elev);
  border: 1px solid var(--border);
  border-radius: 11px;
  padding: 12px;
  display: flex;
  flex-direction: column;
  gap: 10px;
}

.slat-preview-box {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 14px;
  background: var(--bg-elev);
  border: 1px solid var(--border);
  border-radius: 11px;
  padding: 10px 14px;
}
.slat-preview-meta { display: flex; flex-direction: column; gap: 5px; font-size: 12.5px; }

/* Settings & Logs */
.settings-grid {
  display: grid;
  grid-template-columns: 1fr 1fr;
  gap: 14px;
}
@media (max-width: 960px) { .settings-grid { grid-template-columns: 1fr; } }

.table-scroll { overflow-x: auto; max-height: 300px; }
.cal-table { width: 100%; border-collapse: collapse; font-size: 12.5px; }
.cal-table th, .cal-table td {
  padding: 7px 8px;
  border-bottom: 1px solid var(--border);
  text-align: left;
}
.cal-table th { color: var(--text-dim); font-weight: 700; font-size: 11.5px; }

.test-result {
  margin-top: 10px;
  padding: 9px 12px;
  border-radius: 9px;
  font-size: 12.5px;
}
.test-result.ok { background: var(--ok-bg); color: var(--ok); }
.test-result.err { background: var(--danger-bg); color: var(--danger); }

.logs-card { display: flex; flex-direction: column; gap: 10px; }
.logs-toolbar { display: flex; flex-wrap: wrap; justify-content: space-between; gap: 10px; }
.logs-toolbar-left, .logs-toolbar-right { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; }
.logs-viewport {
  height: 300px;
  overflow-y: auto;
  background: #070b14;
  color: #cbd5e1;
  border-radius: 10px;
  padding: 10px;
  font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
  font-size: 11.5px;
  border: 1px solid var(--border);
}
.log-line { padding: 2px 0; white-space: pre-wrap; word-break: break-word; }
.log-ts { color: #64748b; }
.log-lvl-info { color: #38bdf8; font-weight: 700; }
.log-lvl-warn { color: #f59e0b; font-weight: 700; }
.log-lvl-error { color: #ef4444; font-weight: 700; }
.log-lvl-debug { color: #94a3b8; }
.log-comp { color: #a78bfa; }

.empty-state { text-align: center; padding: 36px 20px; }

.toast-container {
  position: fixed;
  bottom: 18px;
  right: 18px;
  z-index: 9999;
  display: flex;
  flex-direction: column;
  gap: 8px;
}
.toast {
  background: var(--bg-elev);
  color: var(--text);
  border: 1px solid var(--border-strong);
  border-radius: 10px;
  padding: 10px 14px;
  font-weight: 600;
  font-size: 13px;
  box-shadow: var(--shadow);
  max-width: 380px;
}
.toast.ok { border-color: var(--ok); }
.toast.err { border-color: var(--danger); color: var(--danger); }

/* Leaflet edge labels */
.side-edge-label {
  background: rgba(15, 23, 42, 0.88);
  color: #f8fafc;
  border: 2px solid #38bdf8;
  border-radius: 999px;
  padding: 2px 8px;
  font-size: 11px;
  font-weight: 800;
  white-space: nowrap;
  box-shadow: 0 3px 10px rgba(0, 0, 0, 0.4);
  cursor: pointer;
}
.side-edge-label.is-selected {
  transform: scale(1.12);
  box-shadow: 0 0 0 3px rgba(245, 158, 11, 0.55);
}
__SONNENFOLGER_EOF_PUBLIC_STYLES_CSS__
  cat <<'__SONNENFOLGER_EOF_PUBLIC_APP_JS__' >"${APP_DIR}/public/app.js"
// Sonnenfolger SPA Controller
import { createHouseMapController } from './map.js';
import { createCurveEditor, formatMinute, renderSlatCrossSectionSvg } from './tracker.js';

const WEATHER_ICONS = {
  sunny: '☀️',
  partly_cloudy: '⛅',
  cloudy: '☁️',
  foggy: '🌫️',
  rainy: '🌧️',
  snowy: '❄️',
  stormy: '⛈️',
};

const SEASON_LABELS = {
  summer: '☀️ Sommer',
  winter: '❄️ Winter',
  transition: '🌤️ Übergang',
};

const MODE_LABELS = {
  fully_open: 'Vollständig öffnen',
  fully_closed: 'Vollständig schließen',
  closed_slat_tracking: 'Geschlossen + Anstellwinkel',
  custom_24h: 'Freier 0–24h Graph',
};

const $ = (id) => document.getElementById(id);

const app = {
  state: null,
  simulation: null,
  trackerSimulation: null,
  activeTab: 'live',
  selectedMapSideId: null,
  trackerSideId: null,
  trackerSeason: 'summer',
  trackerDateMode: 'today', // 'today' | 'summer' | 'winter'
  compassDateMode: 'today',
  scrubMinute: null, // null = live
  testMode: {
    active: false,
    dateIso: '',
    minuteOfDay: 720,
    weatherOverride: 'sunny',
    evaluation: null,
    playTimer: null,
    fetchTimer: null,
  },
  settingsHydrated: false,
  mapSideDirty: false,
  blindSaveInFlight: false,
  blindSavePendingSideId: null,
  lastCalibrationSig: '',
  logs: [],
};

let mapCtrl = null;
let curveEditor = null;

function escapeHtml(s) {
  return String(s ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function toast(msg, type = 'info') {
  const el = document.createElement('div');
  el.className = `toast ${type}`;
  el.textContent = msg;
  $('toast-container').appendChild(el);
  setTimeout(() => el.remove(), 4200);
}

async function api(url, opts = {}) {
  const res = await fetch(url, {
    headers: { 'Content-Type': 'application/json', ...(opts.headers || {}) },
    ...opts,
  });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(data.error || `HTTP ${res.status}`);
  return data;
}

function dateIsoForMode(mode) {
  const year = new Date().getFullYear();
  if (mode === 'spring') return `${year}-03-21`;
  if (mode === 'summer') return `${year}-06-21`;
  if (mode === 'autumn') return `${year}-09-21`;
  if (mode === 'winter') return `${year}-12-21`;
  return app.state?.evaluation?.dateIso || new Date().toISOString().slice(0, 10);
}

function getActiveEval() {
  if (app.testMode.active && app.testMode.evaluation) return app.testMode.evaluation;
  return app.state?.evaluation || null;
}

// Theme & Tabs
function initTheme() {
  const saved = localStorage.getItem('sf-theme') || 'dark';
  document.documentElement.setAttribute('data-theme', saved);
  $('btn-theme').addEventListener('click', () => {
    const next = document.documentElement.getAttribute('data-theme') === 'dark' ? 'light' : 'dark';
    document.documentElement.setAttribute('data-theme', next);
    localStorage.setItem('sf-theme', next);
    curveEditor?.redraw();
  });
}

function switchTab(name) {
  app.activeTab = name;
  document.querySelectorAll('.tab').forEach((b) => {
    const on = b.dataset.tab === name;
    b.classList.toggle('active', on);
    b.setAttribute('aria-selected', String(on));
  });
  document.querySelectorAll('.tab-panel').forEach((p) => {
    p.classList.toggle('active', p.id === `panel-${name}`);
  });
  if (name === 'map') {
    mapCtrl?.syncData({
      location: app.state?.config?.location,
      polygon: app.state?.config?.polygon,
      sides: app.state?.config?.sides,
      activeSideId: app.selectedMapSideId,
    });
    mapCtrl?.invalidate();
  } else if (name === 'tracker') {
    refreshTrackerView();
  } else if (name === 'live') {
    renderLive();
  }
}

function initTabs() {
  document.querySelectorAll('[data-tab]').forEach((b) => b.addEventListener('click', () => switchTab(b.dataset.tab)));
  document.querySelectorAll('[data-jump]').forEach((b) => b.addEventListener('click', () => switchTab(b.dataset.jump)));
}

// ===========================================================
// SOLAR COMPASS SVG (House Outline + Live Sun Ray + Facade Glow)
// ===========================================================
function renderSolarCompass() {
  const svg = $('solar-compass-svg');
  if (!svg || !app.state) return;

  const cfg = app.state.config;
  const sim = app.simulation;
  const liveEval = getActiveEval();
  const activeMinute = app.testMode.active
    ? app.testMode.minuteOfDay
    : app.scrubMinute !== null
      ? app.scrubMinute
      : liveEval?.minuteOfDay ?? 720;

  $('live-time-scrubber').value = String(Math.min(1440, Math.round(activeMinute / 5) * 5));
  $('live-time-label').textContent = app.testMode.active
    ? `🧪 ${formatMinute(activeMinute)}`
    : app.scrubMinute === null
      ? `Live (${formatMinute(activeMinute)})`
      : formatMinute(activeMinute);

  const simPt =
    sim?.points?.reduce((best, p) =>
      Math.abs(p.minute - activeMinute) < Math.abs(best.minute - activeMinute) ? p : best,
    ) || null;

  const useExactTestEval = app.testMode.active && app.testMode.evaluation;
  const sunAz = useExactTestEval ? app.testMode.evaluation.sun.azimuthDeg : simPt ? simPt.sunAzimuthDeg : liveEval?.sun?.azimuthDeg ?? 180;
  const sunEl = useExactTestEval ? app.testMode.evaluation.sun.elevationDeg : simPt ? simPt.sunElevationDeg : liveEval?.sun?.elevationDeg ?? 0;
  const isDay = sunEl > 0;

  const R = 152;
  const azToXY = (azDeg, radius) => {
    const rad = ((azDeg - 90) * Math.PI) / 180;
    return [Math.cos(rad) * radius, Math.sin(rad) * radius];
  };

  // Build sun arc path across daylight points
  const arcPts = (sim?.points || [])
    .filter((p) => p.sunElevationDeg > 0)
    .map((p) => {
      const r = R * (1 - Math.min(75, p.sunElevationDeg) / 105);
      const [x, y] = azToXY(p.sunAzimuthDeg, r);
      return `${x.toFixed(1)},${y.toFixed(1)}`;
    });

  // Project house polygon to center SVG coordinates
  let houseSvg = '';
  const poly = cfg.polygon || [];
  if (poly.length >= 3) {
    const refLat = poly.reduce((s, p) => s + p.lat, 0) / poly.length;
    const refLng = poly.reduce((s, p) => s + p.lng, 0) / poly.length;
    const mLat = 111320;
    const mLng = 111320 * Math.cos((refLat * Math.PI) / 180);
    const enu = poly.map((p) => ({ x: (p.lng - refLng) * mLng, y: -(p.lat - refLat) * mLat })); // SVG y down = South
    const maxAbs = Math.max(1, ...enu.map((p) => Math.max(Math.abs(p.x), Math.abs(p.y))));
    const scale = 68 / maxAbs;
    const ptsStr = enu.map((p) => `${(p.x * scale).toFixed(1)},${(p.y * scale).toFixed(1)}`).join(' ');
    houseSvg += `<polygon points="${ptsStr}" fill="rgba(56,189,248,0.14)" stroke="rgba(148,163,184,0.35)" stroke-width="1.5" />`;

    cfg.sides.forEach((side, idx) => {
      const a = enu[idx % enu.length];
      const b = enu[(idx + 1) % enu.length];
      const evalSide = useExactTestEval ? app.testMode.evaluation.sides?.find((x) => x.sideId === side.id) : null;
      const sSim = simPt?.sides?.[side.id];
      const hit = Boolean(evalSide ? evalSide.incidence?.isSunOnFacade : sSim?.isSunOnFacade);
      const x1 = a.x * scale;
      const y1 = a.y * scale;
      const x2 = b.x * scale;
      const y2 = b.y * scale;
      const mx = (x1 + x2) / 2;
      const my = (y1 + y2) / 2;
      const effAz = side.invertNormal ? (side.azimuthDeg + 180) % 360 : side.azimuthDeg;
      const [nx, ny] = azToXY(effAz, 16);
      houseSvg += `
        <line x1="${x1.toFixed(1)}" y1="${y1.toFixed(1)}" x2="${x2.toFixed(1)}" y2="${y2.toFixed(1)}"
              stroke="${side.color}" stroke-width="${hit ? 6 : 3.5}" stroke-linecap="round"
              opacity="${hit ? 1 : 0.65}" />
        <line x1="${mx.toFixed(1)}" y1="${my.toFixed(1)}" x2="${(mx + nx).toFixed(1)}" y2="${(my + ny).toFixed(1)}"
              stroke="${side.color}" stroke-width="1.8" stroke-dasharray="2 2" />
      `;
    });
  } else {
    houseSvg = `<rect x="-32" y="-24" width="64" height="48" rx="6" fill="rgba(148,163,184,0.12)" stroke="rgba(148,163,184,0.35)" stroke-dasharray="4 3" />
                <text x="0" y="4" text-anchor="middle" font-size="10" fill="#94a3b8">Kein Umriss</text>`;
  }

  const sunRadius = isDay ? R * (1 - Math.min(75, sunEl) / 105) : R + 8;
  const [sx, sy] = azToXY(sunAz, sunRadius);

  svg.innerHTML = `
    <circle cx="0" cy="0" r="${R}" fill="rgba(15,23,42,0.35)" stroke="rgba(148,163,184,0.22)" stroke-width="1.5" />
    <circle cx="0" cy="0" r="${Math.round(R * 0.66)}" fill="none" stroke="rgba(148,163,184,0.12)" stroke-dasharray="3 3" />
    <circle cx="0" cy="0" r="${Math.round(R * 0.33)}" fill="none" stroke="rgba(148,163,184,0.12)" stroke-dasharray="3 3" />
    <line x1="0" y1="-${R}" x2="0" y2="${R}" stroke="rgba(148,163,184,0.12)" />
    <line x1="-${R}" y1="0" x2="${R}" y2="0" stroke="rgba(148,163,184,0.12)" />
    <text x="0" y="-${R + 10}" text-anchor="middle" font-size="12" font-weight="800" fill="#f1f5f9">N</text>
    <text x="${R + 14}" y="4" text-anchor="middle" font-size="12" font-weight="800" fill="#94a3b8">O</text>
    <text x="0" y="${R + 18}" text-anchor="middle" font-size="12" font-weight="800" fill="#f59e0b">S</text>
    <text x="-${R + 14}" y="4" text-anchor="middle" font-size="12" font-weight="800" fill="#94a3b8">W</text>
    ${arcPts.length > 1 ? `<polyline points="${arcPts.join(' ')}" fill="none" stroke="#f59e0b" stroke-width="2.2" stroke-dasharray="5 3" opacity="0.65" />` : ''}
    ${isDay ? `<line x1="${sx.toFixed(1)}" y1="${sy.toFixed(1)}" x2="0" y2="0" stroke="#fbbf24" stroke-width="2" stroke-dasharray="4 3" opacity="0.7" />` : ''}
    ${houseSvg}
    <circle cx="${sx.toFixed(1)}" cy="${sy.toFixed(1)}" r="${isDay ? 11 : 7}" fill="${isDay ? '#f59e0b' : '#475569'}" stroke="#fff" stroke-width="2" />
    <text x="0" y="${R - 14}" text-anchor="middle" font-size="11" fill="#94a3b8">
      Az ${sunAz.toFixed(0)}° · Höhe ${sunEl.toFixed(1)}° ${simPt ? `· ${simPt.directWm2} W/m²` : ''}
    </text>
  `;

  renderLiveSidesSummary(simPt);
}

function renderLiveSidesSummary(simPt) {
  const wrap = $('live-sides-summary');
  const cfg = app.state?.config;
  const activeEval = getActiveEval();
  const evalSides = activeEval?.sides || [];
  if (!cfg?.sides?.length) {
    wrap.innerHTML = '<div class="empty-inline">Noch keine Fassadenseiten vorhanden.</div>';
    return;
  }

  wrap.innerHTML = cfg.sides
    .map((side) => {
      const liveS = evalSides.find((x) => x.sideId === side.id);
      const sSim = !app.testMode.active && app.scrubMinute !== null ? simPt?.sides?.[side.id] : null;
      const isHit = sSim ? sSim.isSunOnFacade : liveS?.incidence?.isSunOnFacade;
      const incDeg = sSim ? sSim.incidenceAngleDeg : liveS?.incidence?.incidenceAngleDeg ?? 90;
      const wm2 = sSim ? sSim.effectiveIrradianceWm2 : liveS?.incidence?.effectiveIrradianceWm2 ?? 0;
      const pos = sSim ? sSim.targetPositionPct : liveS?.targetPositionPct ?? 0;
      const slat = sSim ? sSim.targetSlatPct : liveS?.targetSlatPct ?? 0;
      const effAz = side.invertNormal ? (side.azimuthDeg + 180) % 360 : side.azimuthDeg;

      return `
        <div class="side-sum-row" style="border-left-color:${side.color}">
          <div>
            <div class="side-sum-title">${escapeHtml(side.name)} <span class="muted small">(${Math.round(effAz)}°)</span></div>
            <div class="side-sum-meta">
              ${isHit ? `☀️ Sonne aktiv · θ=${incDeg}° · ${wm2} W/m²` : `Schatten / kein direkter Einfall · ${wm2} W/m²`}
              · ${side.blindKeys.length} Jalousie${side.blindKeys.length === 1 ? '' : 'n'}
            </div>
          </div>
          <div class="side-sum-targets">
            <span class="badge badge-sky">Behang ${pos}%</span>
            <span class="badge badge-sun">Lamelle ${slat}%</span>
          </div>
        </div>
      `;
    })
    .join('');
}

// ===========================================================
// RENDER GLOBAL + TAB 1 LIVE
// ===========================================================
function renderGlobalHeader() {
  const s = app.state;
  if (!s) return;

  const sys = s.sysap;
  const sysChip = $('chip-sysap');
  if (sys.status === 'connected') {
    sysChip.textContent = `SysAP: ${sys.blindCount} Jalousien${sys.wsConnected ? ' · WS' : ''}`;
    sysChip.className = 'chip chip-ok';
  } else if (sys.status === 'unconfigured') {
    sysChip.textContent = 'SysAP: Nicht konfiguriert';
    sysChip.className = 'chip chip-warn';
  } else {
    sysChip.textContent = `SysAP: ${sys.status}`;
    sysChip.className = 'chip chip-danger';
  }

  const w = s.weather?.current;
  const wChip = $('chip-weather');
  if (w) {
    wChip.textContent = `${WEATHER_ICONS[w.condition] || '🌤️'} ${w.temperatureC}°C · ${w.directWm2} W/m²`;
    wChip.className = w.isSunny ? 'chip chip-warn' : 'chip chip-sky';
  }

  const auto = s.config.automation;
  const aChip = $('chip-auto');
  if (!auto.enabled) {
    aChip.textContent = 'Automatik: AUS';
    aChip.className = 'chip';
  } else if (auto.dryRun) {
    aChip.textContent = 'Automatik: Dry-Run';
    aChip.className = 'chip chip-warn';
  } else {
    aChip.textContent = 'Automatik: LIVE';
    aChip.className = 'chip chip-ok';
  }

  $('badge-sides').textContent = String(s.config.sides?.length || 0);
  $('setup-banner').classList.toggle('hidden', (s.config.sides?.length || 0) > 0);

  const safety = s.evaluation?.safetyAlert;
  const sb = $('safety-banner');
  if (safety?.active) {
    sb.textContent = `⚠️ ${safety.reason}`;
    sb.classList.remove('hidden');
  } else {
    sb.classList.add('hidden');
  }
}

function renderLive() {
  const s = app.state;
  if (!s) return;
  const cfg = s.config;
  const ev = getActiveEval();
  const w = s.weather;

  $('toggle-auto-enabled').checked = Boolean(cfg.automation.enabled);
  $('toggle-dry-run').checked = Boolean(cfg.automation.dryRun);
  $('toggle-test-mode').checked = Boolean(app.testMode.active);
  $('test-mode-panel').classList.toggle('hidden', !app.testMode.active);
  $('select-season-mode').value = cfg.automation.seasonMode;
  const minUpd = cfg.automation.minUpdateIntervalMinutes ?? 60;
  $('chip-update-limit').textContent = minUpd > 0 ? `⏱ Limit: ${minUpd} min` : '⏱ Limit: aus';

  if (app.testMode.active && ev) {
    $('test-mode-badge').textContent = `${ev.dateIso} · ${formatMinute(ev.minuteOfDay)} · ${SEASON_LABELS[ev.activeSeason] || ev.activeSeason}`;
    $('test-time-readout').textContent = formatMinute(app.testMode.minuteOfDay);
    $('test-time-slider').value = String(app.testMode.minuteOfDay);
  }

  if (ev) {
    $('kpi-sun-pos').textContent = `${app.testMode.active ? '🧪 ' : ''}${ev.sun.azimuthDeg.toFixed(1)}° / ${ev.sun.elevationDeg.toFixed(1)}°`;
    const sr = ev.daySummary.sunriseMinute !== null ? formatMinute(ev.daySummary.sunriseMinute) : '—';
    const ss = ev.daySummary.sunsetMinute !== null ? formatMinute(ev.daySummary.sunsetMinute) : '—';
    $('kpi-sun-times').textContent = `Aufgang ${sr} · Mittag ${formatMinute(ev.daySummary.solarNoonMinute)} · Untergang ${ss}`;
    $('kpi-active-season').textContent = `${app.testMode.active ? 'Test-Saison' : 'Aktive Saison'}: ${SEASON_LABELS[ev.activeSeason] || ev.activeSeason}`;
  }

  if (app.testMode.active && ev) {
    $('kpi-weather-cond').textContent = `${WEATHER_ICONS[ev.weatherCondition] || '🌤️'} ${ev.weatherLabel}`;
    $('kpi-weather-rad').textContent = `Klarhimmel DNI ${ev.sun.clearSkyDniWm2} W/m² · GHI ${ev.sun.clearSkyGhiWm2} W/m² (Simuliert)`;
  } else if (w) {
    const c = w.current;
    $('kpi-weather-cond').textContent = `${WEATHER_ICONS[c.condition] || '🌤️'} ${c.conditionLabel}`;
    $('kpi-weather-rad').textContent = `Direkt ${c.directWm2} W/m² · DNI ${c.dniWm2} W/m² · Wolken ${c.cloudCoverPct}% · Wind ${c.windSpeedKmh} km/h`;
  }

  if (w) {
    $('weather-provider-label').textContent = `${w.providerUsed} · Aktualisiert ${new Date(w.fetchedAt).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' })}`;

    const curHr = ev ? Math.floor(ev.minuteOfDay / 60) : new Date().getHours();
    $('weather-hourly-strip').innerHTML = (w.hourly || [])
      .map(
        (h) => `
        <div class="wh-cell ${h.hour === curHr ? 'is-now' : ''}" title="${escapeHtml(h.conditionLabel)} · Wolken ${h.cloudCoverPct}% · Wind ${h.windSpeedKmh} km/h">
          <span>${String(h.hour).padStart(2, '0')}h</span>
          <span class="wh-icon">${WEATHER_ICONS[h.condition] || '🌤️'}</span>
          <span>${Math.round(h.temperatureC)}°</span>
          <span class="wh-rad">${h.directWm2}W</span>
        </div>`,
      )
      .join('');
  }

  const lw = s.localWeather;
  if (lw) {
    $('kpi-local-lux').textContent = lw.lux !== undefined ? `${Math.round(lw.lux).toLocaleString()} lx` : 'Verbunden';
    const parts = [];
    if (lw.outdoorTempC !== undefined) parts.push(`${lw.outdoorTempC.toFixed(1)} °C`);
    if (lw.windSpeedMs !== undefined) parts.push(`Wind ${(lw.windSpeedMs * 3.6).toFixed(0)} km/h`);
    if (lw.windAlarm) parts.push('⚠️ WINDALARM');
    if (lw.rainAlarm) parts.push('🌧️ REGEN');
    if (lw.frostAlarm) parts.push('❄️ FROST');
    $('kpi-local-meta').textContent = parts.join(' · ') || 'SysAP Wetterstation aktiv';
  } else {
    $('kpi-local-lux').textContent = '—';
    $('kpi-local-meta').textContent = 'Nur Internet-Wetter aktiv';
  }

  if (cfg.location.bergfexUrl) {
    $('link-bergfex').href = cfg.location.bergfexUrl;
  }

  const assignedKeys = new Set(cfg.sides.flatMap((side) => side.blindKeys));
  $('kpi-active-blinds').textContent = `${assignedKeys.size} / ${s.blinds.length} zugeordnet`;

  renderSolarCompass();
  renderLiveBlinds();
}

function renderLiveBlinds() {
  const wrap = $('live-blinds-container');
  const activeEval = getActiveEval();
  const sides = activeEval?.sides || [];
  const allDecisions = sides.flatMap((s) => s.blinds);
  const overrideCount = Object.keys(app.state?.manualOverrides || {}).length;
  $('btn-clear-all-overrides').classList.toggle('hidden', overrideCount === 0);

  if (!allDecisions.length) {
    wrap.innerHTML =
      '<div class="empty-inline">Noch keine Jalousien einer Fassadenseite zugeordnet. Öffne <b>1. Karte &amp; Jalousien</b>, um Jalousien zuzuweisen.</div>';
    return;
  }

  wrap.innerHTML = allDecisions
    .map((d) => {
      const cooldownMins =
        d.nextUpdateAt ? Math.max(1, Math.ceil((new Date(d.nextUpdateAt).getTime() - Date.now()) / 60000)) : 0;
      const actionBadge = app.testMode.active
        ? '<span class="badge badge-test">🧪 Test-Ziel</span>'
        : d.action === 'apply'
          ? '<span class="badge badge-ok">Gesendet</span>'
          : d.action === 'safety_retract'
            ? '<span class="badge badge-danger">Schutzfahrt</span>'
            : d.action === 'skip_cooldown'
              ? `<span class="badge badge-sun" title="Update-Limit aktiv">⏳ Intervall (${cooldownMins} min)</span>`
              : d.action === 'skip_manual_override'
                ? '<span class="badge badge-sun">Manuell pausiert</span>'
                : d.action === 'skip_offline'
                  ? '<span class="badge badge-danger">Offline</span>'
                  : d.action === 'skip_disabled'
                    ? '<span class="badge">Deaktiviert</span>'
                    : d.action === 'dry_run'
                      ? '<span class="badge badge-sky">Vorschau</span>'
                      : '<span class="badge badge-ok">Im Ziel</span>';

      return `
        <div class="blind-live-card">
          <div class="blind-live-top">
            <div>
              <div class="blind-live-name">${escapeHtml(d.blindName)}</div>
              <div class="muted small">${escapeHtml(d.sideName)}${d.roomName ? ` · ${escapeHtml(d.roomName)}` : ''}</div>
            </div>
            <div style="display:flex;gap:4px;flex-wrap:wrap;justify-content:flex-end">
              ${d.supportsSlatTilt ? '<span class="badge badge-sun">Anstellwinkel ✓</span>' : '<span class="badge">Nur Höhe</span>'}
              ${actionBadge}
            </div>
          </div>

          <div class="blind-bars">
            <div class="bar-row">
              <span>Behang</span>
              <div class="bar-track">
                <div class="bar-fill" style="width:${d.currentPositionPct}%"></div>
                <div class="bar-target-pin" style="left:${d.targetPositionPct}%" title="Ziel: ${d.targetPositionPct}%"></div>
              </div>
              <span style="text-align:right">${d.currentPositionPct}% → <b>${d.targetPositionPct}%</b></span>
            </div>
            ${
              d.supportsSlatTilt
                ? `
              <div class="bar-row">
                <span>Lamelle</span>
                <div class="bar-track">
                  <div class="bar-fill is-slat" style="width:${d.currentSlatPct}%"></div>
                  <div class="bar-target-pin" style="left:${d.targetSlatPct ?? 0}%" title="Ziel: ${d.targetSlatPct ?? 0}%"></div>
                </div>
                <span style="text-align:right">${d.currentSlatPct}% → <b>${d.targetSlatPct ?? 0}%</b></span>
              </div>`
                : ''
            }
          </div>

          <div class="muted small">${escapeHtml(d.reason)}</div>

          <div class="blind-live-foot">
            <div style="display:flex;gap:5px">
              <button class="btn btn-xs btn-secondary" data-blind-cmd="open" data-key="${escapeHtml(d.channelKey)}">Auf</button>
              <button class="btn btn-xs btn-secondary" data-blind-cmd="close" data-key="${escapeHtml(d.channelKey)}">Zu</button>
              <button class="btn btn-xs btn-primary" data-blind-cmd="apply-target" data-key="${escapeHtml(d.channelKey)}" data-pos="${d.targetPositionPct}" data-slat="${d.targetSlatPct ?? ''}">Ziel fahren</button>
            </div>
            ${
              d.manualOverrideUntil
                ? `<button class="btn btn-xs btn-secondary" data-clear-override="${escapeHtml(d.channelKey)}">Pause aufheben</button>`
                : ''
            }
          </div>
        </div>
      `;
    })
    .join('');
}

// ===========================================================
// TAB 2: MAP & SIDE-TO-BLIND ASSIGNMENT
// ===========================================================
function renderMapSidebar() {
  const sides = app.state?.config?.sides || [];
  const blinds = app.state?.blinds || [];
  const pillsWrap = $('map-sides-pills');
  const editor = $('map-side-editor');
  const empty = $('map-side-empty');

  if (!sides.length) {
    pillsWrap.innerHTML = '';
    editor.classList.add('hidden');
    empty.classList.remove('hidden');
    return;
  }

  empty.classList.add('hidden');
  editor.classList.remove('hidden');

  if (!app.selectedMapSideId || !sides.some((s) => s.id === app.selectedMapSideId)) {
    app.selectedMapSideId = sides[0].id;
  }

  pillsWrap.innerHTML = sides
    .map(
      (side) => `
      <button class="side-pill ${side.id === app.selectedMapSideId ? 'active' : ''}" data-pick-map-side="${escapeHtml(side.id)}">
        <span class="side-dot" style="background:${side.color}"></span>
        <span>${escapeHtml(side.name)}</span>
        <span class="muted">(${side.blindKeys.length})</span>
      </button>`,
    )
    .join('');

  const active = sides.find((s) => s.id === app.selectedMapSideId);
  if (!active) return;

  const effAz = active.invertNormal ? (active.azimuthDeg + 180) % 360 : active.azimuthDeg;
  $('side-edit-name').value = active.name;
  $('side-edit-azimuth').textContent = `${effAz.toFixed(1)}° (${active.lengthMeters} m)`;
  $('side-edit-fov').value = String(active.fovHalfDeg);
  $('side-edit-minelev').value = String(active.minElevationDeg);
  $('side-edit-slatratio').value = String(active.slatRatio);
  $('side-edit-enabled').checked = Boolean(active.enabled);

  const selectedSet = new Set(active.blindKeys);
  const assignedElsewhere = new Map();
  sides.forEach((s) => {
    if (s.id === active.id) return;
    s.blindKeys.forEach((k) => assignedElsewhere.set(k, s.name));
  });

  $('side-blind-count').textContent = `${selectedSet.size} ausgewählt`;
  if (!blinds.length) {
    $('side-blinds-checklist').innerHTML =
      '<div class="empty-inline">Keine Jalousien vom SysAP geladen. Prüfe das SysAP Login unter Einstellungen.</div>';
  } else {
    $('side-blinds-checklist').innerHTML = blinds
      .map((b) => {
        const checked = selectedSet.has(b.key);
        const other = assignedElsewhere.get(b.key);
        return `
          <label class="blind-check-row ${checked ? 'is-checked' : ''}">
            <div class="blind-check-left">
              <input type="checkbox" class="side-blind-cb" value="${escapeHtml(b.key)}" ${checked ? 'checked' : ''} />
              <div>
                <div class="blind-check-name">${escapeHtml(b.name)}</div>
                <div class="blind-check-sub">
                  ${escapeHtml(b.roomName || 'Ohne Raum')} · ${escapeHtml(b.serial)}/${escapeHtml(b.channelId)}
                  ${other ? ` · auch auf "${escapeHtml(other)}"` : ''}
                </div>
              </div>
            </div>
            <div style="display:flex;gap:4px">
              ${b.supportsSlatTilt ? '<span class="badge badge-sun">Anstellwinkel ✓</span>' : '<span class="badge">Nur Höhe</span>'}
            </div>
          </label>`;
      })
      .join('');
  }
}

// ===========================================================
// TAB 3: 24h TRACKER & SEASON RULES
// ===========================================================
async function refreshTrackerView() {
  const sides = app.state?.config?.sides || [];
  const hasSides = sides.length > 0;
  $('tracker-empty-notice').classList.toggle('hidden', hasSides);
  $('tracker-workspace').classList.toggle('hidden', !hasSides);
  if (!hasSides) return;

  if (!app.trackerSideId || !sides.some((s) => s.id === app.trackerSideId)) {
    app.trackerSideId = app.selectedMapSideId || sides[0].id;
  }

  const sel = $('tracker-side-select');
  sel.innerHTML = sides
    .map((s) => `<option value="${escapeHtml(s.id)}" ${s.id === app.trackerSideId ? 'selected' : ''}>${escapeHtml(s.name)} (${Math.round(s.invertNormal ? (s.azimuthDeg + 180) % 360 : s.azimuthDeg)}°)</option>`)
    .join('');

  const side = sides.find((s) => s.id === app.trackerSideId);
  if (!side) return;
  const rule = side.seasons[app.trackerSeason];

  // Capability hint for blinds on this side
  const blinds = side.blindKeys.map((k) => app.state.blinds.find((b) => b.key === k)).filter(Boolean);
  const slatBlinds = blinds.filter((b) => b.supportsSlatTilt).length;
  const nonSlatBlinds = blinds.length - slatBlinds;
  $('tracker-side-caps').textContent =
    blinds.length === 0
      ? 'Hinweis: Dieser Seite sind noch keine Jalousien zugeordnet.'
      : `${blinds.length} Jalousie(n) zugeordnet: ${slatBlinds}× mit Anstellwinkel (Lamellen), ${nonSlatBlinds}× nur Behanghöhe.`;

  // Hydrate rule form inputs
  document.querySelectorAll('input[name="rule-mode"]').forEach((r) => {
    r.checked = r.value === rule.mode;
  });
  $('rule-slat-strategy').value = rule.slatStrategy;
  $('rule-closed-pos').value = String(rule.closedPosition);
  $('rule-linear-min').value = String(rule.linearMinSlat);
  $('rule-linear-max').value = String(rule.linearMaxSlat);
  $('rule-nonslat-fallback').value = rule.nonSlatFallback;
  $('rule-respect-weather').checked = Boolean(rule.respectWeather);
  $('rule-min-irradiance').value = String(rule.minIrradianceWm2);
  $('rule-cloudy-action').value = rule.cloudyAction;
  $('slat-strategy-box').classList.toggle('hidden', rule.mode !== 'closed_slat_tracking');

  // Fetch 24h simulation for the selected date & season
  try {
    const dateIso = dateIsoForMode(app.trackerDateMode);
    app.trackerSimulation = await api(`/api/simulate?date=${encodeURIComponent(dateIso)}&season=${app.trackerSeason}`);
  } catch {
    app.trackerSimulation = app.simulation;
  }

  curveEditor.setData({
    posCurve: rule.positionCurve,
    slCurve: rule.slatCurve,
    simulation: app.trackerSimulation,
    activeSideId: side.id,
    currentMinute: app.state.evaluation?.minuteOfDay ?? null,
  });
  $('curve-interp-select').value = curveEditor.getActiveInterpolation();

  // Default slat cross-section preview at solar noon or current minute
  const refMin = app.state.evaluation?.minuteOfDay ?? 720;
  const simPt = app.trackerSimulation?.points?.find((p) => p.minute === Math.round(refMin / 15) * 15)?.sides?.[side.id];
  updateSlatPreview(simPt?.targetPositionPct ?? 100, simPt?.targetSlatPct ?? 45, simPt);
}

function updateSlatPreview(posPct, slatPct, simPt) {
  renderSlatCrossSectionSvg($('slat-preview-svg'), {
    positionPct: posPct,
    slatPct,
    profileAngleDeg: simPt?.profileAngleDeg ?? 35,
    isSunOnFacade: simPt ? simPt.isSunOnFacade : true,
  });
  $('prev-pos-val').textContent = `${posPct}%`;
  $('prev-slat-val').textContent = `${slatPct}% (${Math.round((slatPct / 100) * 86)}°)`;
  $('prev-inc-val').textContent = simPt ? `${simPt.incidenceAngleDeg}°` : '—';
  $('prev-prof-val').textContent = simPt ? `${simPt.profileAngleDeg}°` : '—';
}

function collectTrackerRulePatch() {
  const mode = document.querySelector('input[name="rule-mode"]:checked')?.value || 'closed_slat_tracking';
  const curves = curveEditor.getCurves();
  return {
    mode,
    slatStrategy: $('rule-slat-strategy').value,
    closedPosition: Number($('rule-closed-pos').value) || 100,
    linearMinSlat: Number($('rule-linear-min').value) || 0,
    linearMaxSlat: Number($('rule-linear-max').value) || 90,
    nonSlatFallback: $('rule-nonslat-fallback').value,
    respectWeather: $('rule-respect-weather').checked,
    minIrradianceWm2: Number($('rule-min-irradiance').value) || 0,
    cloudyAction: $('rule-cloudy-action').value,
    positionCurve: curves.positionCurve,
    slatCurve: curves.slatCurve,
  };
}

// ===========================================================
// TAB 4: SETTINGS & LOGS
// ===========================================================
function renderSettings() {
  const s = app.state;
  if (!s) return;
  const cfg = s.config;

  const chip = $('settings-sysap-chip');
  chip.textContent = s.sysap.status === 'connected' ? `Verbunden (${s.sysap.sysapName})` : s.sysap.status;
  chip.className = s.sysap.status === 'connected' ? 'chip chip-ok' : 'chip chip-warn';

  if (!app.settingsHydrated) {
    app.settingsHydrated = true;
    $('input-sysap-host').value = cfg.sysap.host || '';
    $('input-sysap-protocol').value = cfg.sysap.protocol || 'http';
    $('input-sysap-port').value = String(cfg.sysap.port || 80);
    $('input-sysap-poll').value = String(cfg.sysap.pollFallbackSeconds || 300);
    $('input-sysap-user').value = cfg.sysap.username || '';

    $('input-weather-provider').value = cfg.weather.provider;
    $('input-weather-refresh').value = String(cfg.weather.refreshMinutes);
    $('input-geosphere-station').value = cfg.weather.geosphereStationId || '11035';
    $('input-cloudy-pct').value = String(cfg.weather.cloudyCoverThresholdPct);
    $('input-lux-sunny').value = String(cfg.weather.localLuxSunnyThreshold);
    $('input-use-local-lux').checked = Boolean(cfg.weather.useLocalLux);
    $('input-bergfex-url').value = cfg.location.bergfexUrl || '';
    $('input-gmaps-key').value = cfg.location.googleMapsApiKey || '';

    $('input-min-update-min').value = String(cfg.automation.minUpdateIntervalMinutes ?? 60);
    $('input-eval-sec').value = String(cfg.automation.evalIntervalSeconds);
    $('input-deadband').value = String(cfg.automation.minChangeDeltaPct);
    $('input-hysteresis').value = String(cfg.automation.weatherHysteresisMinutes);
    $('input-manual-pause').value = String(cfg.automation.manualOverrideMinutes);
    $('input-wind-limit').value = String(cfg.automation.windSpeedLimitKmh);
    $('input-wind-protect').checked = Boolean(cfg.automation.windProtectionEnabled);
    $('input-rain-protect').checked = Boolean(cfg.automation.rainProtectionEnabled);
    $('input-frost-protect').checked = Boolean(cfg.automation.frostProtectionEnabled);
    $('input-night-close').checked = Boolean(cfg.automation.nightCloseEnabled);
    $('log-level-select').value = s.logLevel || 'info';
  }

  // Calibration table (only rebuild when blinds/calibration actually changed)
  const calSig = JSON.stringify((s.blinds || []).map((b) => [b.key, b.name, b.supportsSlatTilt, cfg.blindCalibration?.[b.key] || null]));
  if (calSig !== app.lastCalibrationSig) {
    app.lastCalibrationSig = calSig;
    const tbody = $('calibration-tbody');
    tbody.innerHTML = (s.blinds || [])
      .map((b) => {
        const cal = cfg.blindCalibration?.[b.key] || {};
        return `
          <tr>
            <td>
              <strong>${escapeHtml(b.name)}</strong>
              <div class="muted small">${escapeHtml(b.roomName || '—')} · ${escapeHtml(b.key)}</div>
            </td>
            <td>${b.supportsSlatTilt ? '<span class="badge badge-sun">Ja</span>' : '<span class="badge">Nein</span>'}</td>
            <td><input type="checkbox" data-cal-key="${escapeHtml(b.key)}" data-cal-field="disabled" ${cal.disabled ? 'checked' : ''} /></td>
            <td><input type="checkbox" data-cal-key="${escapeHtml(b.key)}" data-cal-field="invertPosition" ${cal.invertPosition ? 'checked' : ''} /></td>
            <td><input type="checkbox" data-cal-key="${escapeHtml(b.key)}" data-cal-field="invertSlat" ${cal.invertSlat ? 'checked' : ''} ${b.supportsSlatTilt ? '' : 'disabled'} /></td>
          </tr>`;
      })
      .join('');
  }
}

function renderLogs() {
  const q = $('log-search').value.trim().toLowerCase();
  const vp = $('logs-viewport');
  const filtered = q
    ? app.logs.filter((e) => `${e.component} ${e.message} ${JSON.stringify(e.meta || '')}`.toLowerCase().includes(q))
    : app.logs;
  vp.innerHTML = filtered
    .slice(-500)
    .map(
      (e) =>
        `<div class="log-line"><span class="log-ts">${escapeHtml(e.timestamp.slice(11, 23))}</span> <span class="log-lvl-${escapeHtml(e.level)}">[${escapeHtml(e.level.toUpperCase())}]</span> <span class="log-comp">[${escapeHtml(e.component)}]</span> ${escapeHtml(e.message)}</div>`,
    )
    .join('');
  $('badge-logs').textContent = String(app.logs.length);
  if ($('log-autoscroll').checked) vp.scrollTop = vp.scrollHeight;
}

// ===========================================================
// WIRE EVENTS & LIVE SSE
// ===========================================================
async function loadSimulationForCompass() {
  const dateIso = app.testMode.active && app.testMode.dateIso ? app.testMode.dateIso : dateIsoForMode(app.compassDateMode);
  const weatherParam = app.testMode.active ? `&weather=${encodeURIComponent(app.testMode.weatherOverride)}` : '';
  app.simulation = await api(`/api/simulate?date=${encodeURIComponent(dateIso)}${weatherParam}`);
  renderSolarCompass();
}

function stopTestPlayback() {
  if (app.testMode.playTimer) {
    clearInterval(app.testMode.playTimer);
    app.testMode.playTimer = null;
  }
  const btn = $('btn-test-play');
  if (btn) btn.textContent = '▶ Play';
}

async function runTestEvaluation(applyToBlinds = false) {
  if (!app.testMode.active) return;
  const dateIso = app.testMode.dateIso || dateIsoForMode('today');
  try {
    const res = await api('/api/test/evaluate', {
      method: 'POST',
      body: JSON.stringify({
        dateIso,
        minuteOfDay: app.testMode.minuteOfDay,
        weatherOverride: app.testMode.weatherOverride,
        applyToBlinds,
      }),
    });
    app.testMode.evaluation = res.evaluation;
    if (res.state) {
      app.state = res.state;
      renderGlobalHeader();
    }
    renderLive();
    if (applyToBlinds) {
      toast(
        `Test-Stand (${dateIso} ${formatMinute(app.testMode.minuteOfDay)}) an ${res.evaluation.appliedCount} Jalousie(n) gesendet!`,
        'ok',
      );
    }
  } catch (err) {
    toast(`Test-Auswertung fehlgeschlagen: ${err.message}`, 'err');
  }
}

function scheduleTestEval() {
  $('test-time-readout').textContent = formatMinute(app.testMode.minuteOfDay);
  renderSolarCompass();
  if (app.testMode.fetchTimer) clearTimeout(app.testMode.fetchTimer);
  app.testMode.fetchTimer = setTimeout(() => {
    app.testMode.fetchTimer = null;
    runTestEvaluation(false);
  }, 55);
}

async function setTestModeActive(active) {
  app.testMode.active = Boolean(active);
  if (!app.testMode.active) {
    stopTestPlayback();
    app.testMode.evaluation = null;
    app.scrubMinute = null;
    await loadSimulationForCompass();
    renderLive();
    return;
  }
  if (!app.testMode.dateIso) {
    app.testMode.dateIso = dateIsoForMode('today');
    app.testMode.minuteOfDay = app.state?.evaluation?.minuteOfDay ?? 720;
  }
  $('test-date-input').value = app.testMode.dateIso;
  $('test-time-slider').value = String(app.testMode.minuteOfDay);
  $('test-time-readout').textContent = formatMinute(app.testMode.minuteOfDay);
  $('test-weather-select').value = app.testMode.weatherOverride;
  await Promise.all([loadSimulationForCompass(), runTestEvaluation(false)]);
}

function applyNewState(nextState, opts = {}) {
  const fromSse = Boolean(opts.fromSse);
  const prevBlindCount = app.state?.blinds?.length ?? -1;
  const prevSideCount = app.state?.config?.sides?.length ?? -1;
  app.state = nextState;
  renderGlobalHeader();
  renderLive();
  renderSettings();

  // Never clobber in-progress blind checkboxes, form edits, or map drawing on background SSE ticks!
  const editingMapForm =
    app.mapSideDirty ||
    app.blindSaveInFlight ||
    Boolean(document.activeElement && $('map-side-editor')?.contains(document.activeElement));

  const structureChanged =
    (nextState.blinds?.length ?? 0) !== prevBlindCount || (nextState.config?.sides?.length ?? 0) !== prevSideCount;

  if (!fromSse || (!editingMapForm && (app.activeTab !== 'map' || structureChanged))) {
    renderMapSidebar();
  }

  if (!fromSse && app.activeTab === 'map') {
    mapCtrl?.syncData({
      location: nextState.config.location,
      polygon: nextState.config.polygon,
      sides: nextState.config.sides,
      activeSideId: app.selectedMapSideId,
    });
  }
}

function initEvents() {
  // Live control strip
  $('toggle-auto-enabled').addEventListener('change', async (e) => {
    try {
      const next = await api('/api/automation/config', { method: 'PUT', body: JSON.stringify({ enabled: e.target.checked }) });
      applyNewState(next);
      toast(`Automatik ${e.target.checked ? 'aktiviert' : 'deaktiviert'}`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('toggle-dry-run').addEventListener('change', async (e) => {
    try {
      const next = await api('/api/automation/config', { method: 'PUT', body: JSON.stringify({ dryRun: e.target.checked }) });
      applyNewState(next);
      toast(e.target.checked ? 'Dry-Run Vorschau aktiv (keine Befehle gesendet)' : 'LIVE-Modus aktiv!', 'info');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  // Test Mode Controls (Date picker + Time slider + Weather simulation + Timelapse + Apply)
  $('toggle-test-mode').addEventListener('change', (e) => {
    setTestModeActive(e.target.checked);
  });

  $('btn-test-exit').addEventListener('click', () => {
    setTestModeActive(false);
  });

  $('test-date-input').addEventListener('change', async (e) => {
    if (!e.target.value) return;
    app.testMode.dateIso = e.target.value;
    document.querySelectorAll('#test-date-presets .seg-btn').forEach((b) => b.classList.remove('active'));
    await Promise.all([loadSimulationForCompass(), runTestEvaluation(false)]);
  });

  $('test-date-presets').addEventListener('click', async (e) => {
    const btn = e.target.closest('[data-test-date]');
    if (!btn) return;
    app.testMode.dateIso = dateIsoForMode(btn.dataset.testDate);
    $('test-date-input').value = app.testMode.dateIso;
    document.querySelectorAll('#test-date-presets .seg-btn').forEach((b) => b.classList.toggle('active', b === btn));
    await Promise.all([loadSimulationForCompass(), runTestEvaluation(false)]);
  });

  $('test-weather-select').addEventListener('change', async (e) => {
    app.testMode.weatherOverride = e.target.value;
    await Promise.all([loadSimulationForCompass(), runTestEvaluation(false)]);
  });

  $('test-time-slider').addEventListener('input', (e) => {
    stopTestPlayback();
    app.testMode.minuteOfDay = Number(e.target.value);
    scheduleTestEval();
  });

  $('btn-test-minus15').addEventListener('click', () => {
    stopTestPlayback();
    app.testMode.minuteOfDay = Math.max(0, app.testMode.minuteOfDay - 15);
    $('test-time-slider').value = String(app.testMode.minuteOfDay);
    scheduleTestEval();
  });

  $('btn-test-plus15').addEventListener('click', () => {
    stopTestPlayback();
    app.testMode.minuteOfDay = Math.min(1435, app.testMode.minuteOfDay + 15);
    $('test-time-slider').value = String(app.testMode.minuteOfDay);
    scheduleTestEval();
  });

  $('btn-test-play').addEventListener('click', () => {
    if (app.testMode.playTimer) {
      stopTestPlayback();
      return;
    }
    if (app.testMode.minuteOfDay < 300 || app.testMode.minuteOfDay >= 1320) {
      app.testMode.minuteOfDay = 300;
    }
    $('btn-test-play').textContent = '⏸ Pause';
    app.testMode.playTimer = setInterval(() => {
      app.testMode.minuteOfDay += 15;
      if (app.testMode.minuteOfDay > 1320) {
        app.testMode.minuteOfDay = 300;
      }
      $('test-time-slider').value = String(app.testMode.minuteOfDay);
      $('test-time-readout').textContent = formatMinute(app.testMode.minuteOfDay);
      runTestEvaluation(false);
    }, 650);
  });

  $('btn-test-apply-real').addEventListener('click', () => {
    runTestEvaluation(true);
  });

  $('select-season-mode').addEventListener('change', async (e) => {
    try {
      const next = await api('/api/automation/config', { method: 'PUT', body: JSON.stringify({ seasonMode: e.target.value }) });
      applyNewState(next);
      await loadSimulationForCompass();
      toast('Saison-Modus aktualisiert', 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-refresh-weather').addEventListener('click', async () => {
    try {
      const next = await api('/api/weather/refresh', { method: 'POST' });
      applyNewState(next);
      await loadSimulationForCompass();
      toast('Wetter & Sonneneinstrahlung aktualisiert', 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-eval-preview').addEventListener('click', async () => {
    try {
      const res = await api('/api/automation/evaluate', { method: 'POST', body: JSON.stringify({ forceApply: false }) });
      applyNewState(res.state);
      toast('Sonnenstand & Zielwerte neu berechnet', 'info');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-apply-now').addEventListener('click', async () => {
    try {
      const res = await api('/api/automation/evaluate', { method: 'POST', body: JSON.stringify({ forceApply: true }) });
      applyNewState(res.state);
      toast(`Zielwerte angewendet (${res.evaluation.appliedCount} Jalousie(n) bewegt)`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-clear-all-overrides').addEventListener('click', async () => {
    const next = await api('/api/blinds/clear-override', { method: 'POST', body: JSON.stringify({}) });
    applyNewState(next);
    toast('Alle manuellen Pausen gelöscht', 'info');
  });

  // Compass time scrubber & date presets (seamlessly synced with Test Mode)
  $('live-time-scrubber').addEventListener('input', (e) => {
    const val = Number(e.target.value);
    if (app.testMode.active) {
      stopTestPlayback();
      app.testMode.minuteOfDay = Math.min(1435, val);
      $('test-time-slider').value = String(app.testMode.minuteOfDay);
      scheduleTestEval();
    } else {
      app.scrubMinute = val;
      renderSolarCompass();
    }
  });
  $('btn-scrub-now').addEventListener('click', () => {
    if (app.testMode.active) {
      setTestModeActive(false);
    } else {
      app.scrubMinute = null;
      renderSolarCompass();
    }
  });
  $('compass-date-presets').addEventListener('click', async (e) => {
    const btn = e.target.closest('[data-sim-date]');
    if (!btn) return;
    app.compassDateMode = btn.dataset.simDate;
    document.querySelectorAll('#compass-date-presets .seg-btn').forEach((b) => b.classList.toggle('active', b === btn));
    if (app.testMode.active) {
      app.testMode.dateIso = dateIsoForMode(btn.dataset.simDate);
      $('test-date-input').value = app.testMode.dateIso;
      await Promise.all([loadSimulationForCompass(), runTestEvaluation(false)]);
    } else {
      await loadSimulationForCompass();
    }
  });

  // Live blinds direct manual actions
  $('live-blinds-container').addEventListener('click', async (e) => {
    const clearBtn = e.target.closest('[data-clear-override]');
    if (clearBtn) {
      const next = await api('/api/blinds/clear-override', {
        method: 'POST',
        body: JSON.stringify({ channelKey: clearBtn.dataset.clearOverride }),
      });
      applyNewState(next);
      toast('Manuelle Pause aufgehoben', 'info');
      return;
    }
    const cmdBtn = e.target.closest('[data-blind-cmd]');
    if (!cmdBtn) return;
    const key = cmdBtn.dataset.key;
    const cmd = cmdBtn.dataset.blindCmd;
    try {
      let pos = 0;
      let slat = 0;
      if (cmd === 'close') {
        pos = 100;
        slat = 100;
      } else if (cmd === 'apply-target') {
        pos = Number(cmdBtn.dataset.pos);
        slat = cmdBtn.dataset.slat !== '' ? Number(cmdBtn.dataset.slat) : undefined;
      }
      const res = await api('/api/blinds/command', {
        method: 'POST',
        body: JSON.stringify({ channelKey: key, positionPct: pos, ...(slat !== undefined ? { slatPct: slat } : {}) }),
      });
      applyNewState(res.state);
      toast(`Befehl gesendet (Behang ${pos}%${slat !== undefined ? `, Lamelle ${slat}%` : ''})`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  // Map Tab — Address search & polygon drawing
  $('form-geocode').addEventListener('submit', async (e) => {
    e.preventDefault();
    const q = $('input-address-search').value.trim();
    if (!q) return;
    try {
      const res = await api(`/api/geocode?q=${encodeURIComponent(q)}`);
      const list = $('geocode-results');
      if (!res.results?.length) {
        list.innerHTML = '<div class="muted small">Keine Treffer gefunden — versuche z.B. "Straße Nr, Ort" oder füge einen Google Maps Link ein.</div>';
        list.classList.remove('hidden');
        return;
      }
      list.innerHTML = res.results
        .map(
          (r) => `
          <button type="button" class="geo-item" data-geo-lat="${r.lat}" data-geo-lng="${r.lng}" data-geo-name="${escapeHtml(r.displayName)}">
            <span>${escapeHtml(r.displayName)}</span>
            <span class="muted">${r.lat.toFixed(5)}, ${r.lng.toFixed(5)} (${r.source})</span>
          </button>`,
        )
        .join('');
      list.classList.remove('hidden');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('geocode-results').addEventListener('click', async (e) => {
    const item = e.target.closest('[data-geo-lat]');
    if (!item) return;
    const lat = Number(item.dataset.geoLat);
    const lng = Number(item.dataset.geoLng);
    const address = item.dataset.geoName;
    $('geocode-results').classList.add('hidden');
    $('input-address-search').value = address;
    mapCtrl.flyTo(lat, lng, 20);
    try {
      const next = await api('/api/location', { method: 'PUT', body: JSON.stringify({ address, lat, lng }) });
      applyNewState(next);
      await loadSimulationForCompass();
      toast(`Standort gesetzt: ${address}`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('select-map-layer').addEventListener('change', (e) => mapCtrl.setLayer(e.target.value));

  const syncDrawButtons = (drawing) => {
    $('btn-draw-start').classList.toggle('hidden', drawing);
    $('btn-draw-finish').classList.toggle('hidden', !drawing);
    $('btn-draw-undo').classList.toggle('hidden', !drawing);
    $('map-draw-hint').textContent = drawing
      ? 'Klicke alle Hausecken der Reihe nach an — dann auf "Umriss fertigstellen" und "Umriss speichern".'
      : 'Ziehe orange Eckpunkte zum Feinjustieren, klicke "+" zum Einfügen, oder klicke eine farbige Hausseite an.';
  };

  $('btn-draw-start').addEventListener('click', () => {
    mapCtrl.startDrawing();
    syncDrawButtons(true);
  });
  $('btn-draw-finish').addEventListener('click', () => {
    if (mapCtrl.finishDrawing()) syncDrawButtons(false);
  });
  $('btn-draw-undo').addEventListener('click', () => mapCtrl.undoPoint());
  $('btn-draw-clear').addEventListener('click', () => {
    mapCtrl.clearPolygon();
    syncDrawButtons(false);
  });

  $('btn-save-geometry').addEventListener('click', async () => {
    if (mapCtrl.isDrawing()) mapCtrl.finishDrawing();
    syncDrawButtons(false);
    const poly = mapCtrl.getPolygon();
    if (poly.length < 3) {
      toast('Bitte zuerst mindestens 3 Eckpunkte auf der Karte zeichnen.', 'err');
      return;
    }
    try {
      const next = await api('/api/house/geometry', { method: 'PUT', body: JSON.stringify({ polygon: poly }) });
      applyNewState(next);
      await loadSimulationForCompass();
      toast(`Haus-Umriss gespeichert (${next.config.sides.length} Fassadenseiten berechnet)!`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-map-rediscover').addEventListener('click', async () => {
    try {
      const res = await api('/api/sysap/rediscover', { method: 'POST' });
      applyNewState(res.state);
      toast(`${res.blindCount} Jalousien vom SysAP aktualisiert`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('map-sides-pills').addEventListener('click', (e) => {
    const pill = e.target.closest('[data-pick-map-side]');
    if (!pill) return;
    app.selectedMapSideId = pill.dataset.pickMapSide;
    app.mapSideDirty = false;
    mapCtrl.setSelectedSide(app.selectedMapSideId);
    renderMapSidebar();
  });

  ['side-edit-name', 'side-edit-fov', 'side-edit-minelev', 'side-edit-slatratio', 'side-edit-enabled'].forEach((id) => {
    $(id).addEventListener('input', () => {
      app.mapSideDirty = true;
    });
    $(id).addEventListener('change', () => {
      app.mapSideDirty = true;
    });
  });

  async function flushBlindSelectionSave(sideId) {
    if (app.blindSaveInFlight) {
      app.blindSavePendingSideId = sideId;
      return;
    }
    app.blindSaveInFlight = true;
    try {
      const targetSideId = sideId;
      const blindKeys = Array.from(document.querySelectorAll('#side-blinds-checklist .side-blind-cb:checked')).map((el) => el.value);
      // Optimistically update local state & map badges immediately
      const localSide = app.state?.config?.sides?.find((s) => s.id === targetSideId);
      if (localSide) {
        localSide.blindKeys = blindKeys;
        const activePill = document.querySelector(`[data-pick-map-side="${CSS.escape(targetSideId)}"] .muted`);
        if (activePill) activePill.textContent = `(${blindKeys.length})`;
        mapCtrl?.setSides(app.state.config.sides, app.selectedMapSideId);
      }
      const next = await api(`/api/sides/${encodeURIComponent(targetSideId)}`, {
        method: 'PUT',
        body: JSON.stringify({ blindKeys }),
      });
      app.state = next;
      renderGlobalHeader();
      renderLive();
      $('side-blind-count').textContent = `${blindKeys.length} ausgewählt · ✓ gespeichert`;
      loadSimulationForCompass().catch(() => {});
    } catch (err) {
      toast(`Jalousie-Auswahl konnte nicht gespeichert werden: ${err.message}`, 'err');
    } finally {
      app.blindSaveInFlight = false;
      const queued = app.blindSavePendingSideId;
      app.blindSavePendingSideId = null;
      if (queued && queued === app.selectedMapSideId) {
        flushBlindSelectionSave(queued);
      }
    }
  }

  $('side-blinds-checklist').addEventListener('change', () => {
    const cbs = document.querySelectorAll('#side-blinds-checklist .side-blind-cb');
    let count = 0;
    cbs.forEach((cb) => {
      cb.closest('.blind-check-row')?.classList.toggle('is-checked', cb.checked);
      if (cb.checked) count++;
    });
    $('side-blind-count').textContent = `${count} ausgewählt · speichere...`;
    if (app.selectedMapSideId) {
      flushBlindSelectionSave(app.selectedMapSideId);
    }
  });

  $('btn-side-flip-normal').addEventListener('click', async () => {
    const side = app.state?.config?.sides?.find((s) => s.id === app.selectedMapSideId);
    if (!side) return;
    const next = await api(`/api/sides/${encodeURIComponent(side.id)}`, {
      method: 'PUT',
      body: JSON.stringify({ invertNormal: !side.invertNormal }),
    });
    app.mapSideDirty = false;
    applyNewState(next);
    await loadSimulationForCompass();
    toast('Normalenrichtung umgedreht', 'info');
  });

  $('btn-save-side-assign').addEventListener('click', async () => {
    const sideId = app.selectedMapSideId;
    if (!sideId) return;
    const blindKeys = Array.from(document.querySelectorAll('#side-blinds-checklist .side-blind-cb:checked')).map((el) => el.value);
    try {
      const next = await api(`/api/sides/${encodeURIComponent(sideId)}`, {
        method: 'PUT',
        body: JSON.stringify({
          name: $('side-edit-name').value.trim(),
          fovHalfDeg: Number($('side-edit-fov').value) || 82,
          minElevationDeg: Number($('side-edit-minelev').value) || 5,
          slatRatio: Number($('side-edit-slatratio').value) || 0.85,
          enabled: $('side-edit-enabled').checked,
          blindKeys,
        }),
      });
      app.mapSideDirty = false;
      applyNewState(next);
      await loadSimulationForCompass();
      toast(`Fassadenseite & ${blindKeys.length} Jalousie(n) gespeichert!`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-open-side-in-tracker').addEventListener('click', () => {
    app.trackerSideId = app.selectedMapSideId;
    switchTab('tracker');
  });

  // Tracker Tab events
  $('tracker-side-select').addEventListener('change', (e) => {
    app.trackerSideId = e.target.value;
    refreshTrackerView();
  });

  $('tracker-season-tabs').addEventListener('click', (e) => {
    const btn = e.target.closest('[data-tr-season]');
    if (!btn) return;
    app.trackerSeason = btn.dataset.trSeason;
    document.querySelectorAll('#tracker-season-tabs .seg-btn').forEach((b) => b.classList.toggle('active', b === btn));
    refreshTrackerView();
  });

  $('tracker-date-tabs').addEventListener('click', (e) => {
    const btn = e.target.closest('[data-tr-date]');
    if (!btn) return;
    app.trackerDateMode = btn.dataset.trDate;
    document.querySelectorAll('#tracker-date-tabs .seg-btn').forEach((b) => b.classList.toggle('active', b === btn));
    refreshTrackerView();
  });

  $('curve-channel-tabs').addEventListener('click', (e) => {
    const btn = e.target.closest('[data-curve-ch]');
    if (!btn) return;
    document.querySelectorAll('#curve-channel-tabs .seg-btn').forEach((b) => b.classList.toggle('active', b === btn));
    curveEditor.setActiveChannel(btn.dataset.curveCh);
    $('curve-interp-select').value = curveEditor.getActiveInterpolation();
  });

  $('curve-tool-tabs').addEventListener('click', (e) => {
    const btn = e.target.closest('[data-curve-tool]');
    if (!btn) return;
    document.querySelectorAll('#curve-tool-tabs .seg-btn').forEach((b) => b.classList.toggle('active', b === btn));
    curveEditor.setTool(btn.dataset.curveTool);
  });

  $('curve-interp-select').addEventListener('change', (e) => {
    curveEditor.setInterpolation(e.target.value);
  });

  $('tracker-mode-cards').addEventListener('change', () => {
    const mode = document.querySelector('input[name="rule-mode"]:checked')?.value;
    $('slat-strategy-box').classList.toggle('hidden', mode !== 'closed_slat_tracking');
  });

  document.querySelectorAll('[data-preset]').forEach((btn) => {
    btn.addEventListener('click', async () => {
      if (!app.trackerSideId) return;
      try {
        const next = await api(`/api/sides/${encodeURIComponent(app.trackerSideId)}/preset`, {
          method: 'POST',
          body: JSON.stringify({
            preset: btn.dataset.preset,
            season: app.trackerSeason,
            dateIso: dateIsoForMode(app.trackerDateMode),
          }),
        });
        applyNewState(next);
        await refreshTrackerView();
        await loadSimulationForCompass();
        toast('Physik-Vorlage auf diese Fassade berechnet — du kannst sie jetzt frei weiterbearbeiten!', 'ok');
      } catch (err) {
        toast(err.message, 'err');
      }
    });
  });

  $('btn-tracker-save').addEventListener('click', async () => {
    const side = app.state?.config?.sides?.find((s) => s.id === app.trackerSideId);
    if (!side) return;
    try {
      const rulePatch = collectTrackerRulePatch();
      const next = await api(`/api/sides/${encodeURIComponent(side.id)}`, {
        method: 'PUT',
        body: JSON.stringify({
          seasons: { ...side.seasons, [app.trackerSeason]: rulePatch },
        }),
      });
      applyNewState(next);
      await refreshTrackerView();
      await loadSimulationForCompass();
      toast(`Regeln & 24h-Kurve für "${side.name}" (${app.trackerSeason}) gespeichert!`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-tracker-test-side').addEventListener('click', async () => {
    if (!app.trackerSideId) return;
    try {
      const res = await api('/api/automation/evaluate', {
        method: 'POST',
        body: JSON.stringify({ forceApply: true, sideId: app.trackerSideId }),
      });
      applyNewState(res.state);
      toast(`Seite getestet (${res.evaluation.appliedCount} Jalousie(n) bewegt)`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  // Settings Tab Forms
  const readSysApForm = () => ({
    host: $('input-sysap-host').value.trim(),
    protocol: $('input-sysap-protocol').value,
    port: Number($('input-sysap-port').value) || 80,
    pollFallbackSeconds: Number($('input-sysap-poll').value) || 300,
    username: $('input-sysap-user').value.trim(),
    password: $('input-sysap-pass').value,
  });

  $('btn-test-sysap').addEventListener('click', async () => {
    const box = $('sysap-test-result');
    box.className = 'test-result';
    box.textContent = 'Teste Verbindung...';
    try {
      const res = await api('/api/sysap/test', { method: 'POST', body: JSON.stringify(readSysApForm()) });
      box.className = 'test-result ok';
      box.textContent = `Verbunden mit "${res.sysapName}" — ${res.blindCount} Jalousien (${res.slatBlindCount} mit Anstellwinkel)${res.hasWeatherStation ? ' + Wetterstation' : ''} in ${res.latencyMs}ms.`;
    } catch (err) {
      box.className = 'test-result err';
      box.textContent = `Fehler: ${err.message}`;
    }
  });

  $('btn-rediscover-sysap').addEventListener('click', async () => {
    try {
      const res = await api('/api/sysap/rediscover', { method: 'POST' });
      applyNewState(res.state);
      toast(`${res.blindCount} Jalousien neu eingelesen`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('form-sysap').addEventListener('submit', async (e) => {
    e.preventDefault();
    try {
      const next = await api('/api/sysap/config', { method: 'PUT', body: JSON.stringify(readSysApForm()) });
      $('input-sysap-pass').value = '';
      applyNewState(next);
      toast('SysAP Login gespeichert & verbunden!', 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('form-weather').addEventListener('submit', async (e) => {
    e.preventDefault();
    try {
      await api('/api/location', {
        method: 'PUT',
        body: JSON.stringify({
          bergfexUrl: $('input-bergfex-url').value.trim(),
          googleMapsApiKey: $('input-gmaps-key').value.trim(),
        }),
      });
      const next = await api('/api/weather/config', {
        method: 'PUT',
        body: JSON.stringify({
          provider: $('input-weather-provider').value,
          refreshMinutes: Number($('input-weather-refresh').value) || 15,
          geosphereStationId: $('input-geosphere-station').value.trim(),
          cloudyCoverThresholdPct: Number($('input-cloudy-pct').value) || 75,
          localLuxSunnyThreshold: Number($('input-lux-sunny').value) || 25000,
          useLocalLux: $('input-use-local-lux').checked,
        }),
      });
      applyNewState(next);
      await loadSimulationForCompass();
      toast('Wetter- & Karten-Einstellungen gespeichert!', 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('form-automation').addEventListener('submit', async (e) => {
    e.preventDefault();
    try {
      const minUpdRaw = $('input-min-update-min').value;
      const minUpdateIntervalMinutes = minUpdRaw === '' ? 60 : Math.max(0, Math.min(360, Number(minUpdRaw)));
      const next = await api('/api/automation/config', {
        method: 'PUT',
        body: JSON.stringify({
          minUpdateIntervalMinutes,
          evalIntervalSeconds: Number($('input-eval-sec').value) || 60,
          minChangeDeltaPct: Number($('input-deadband').value) || 5,
          weatherHysteresisMinutes: Number($('input-hysteresis').value) || 10,
          manualOverrideMinutes: Number($('input-manual-pause').value) || 45,
          windSpeedLimitKmh: Number($('input-wind-limit').value) || 45,
          windProtectionEnabled: $('input-wind-protect').checked,
          rainProtectionEnabled: $('input-rain-protect').checked,
          frostProtectionEnabled: $('input-frost-protect').checked,
          nightCloseEnabled: $('input-night-close').checked,
        }),
      });
      applyNewState(next);
      toast('Automatik- & Schutzparameter gespeichert!', 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('calibration-tbody').addEventListener('change', async (e) => {
    const cb = e.target.closest('[data-cal-key]');
    if (!cb) return;
    const key = cb.dataset.calKey;
    const field = cb.dataset.calField;
    const cur = app.state?.config?.blindCalibration?.[key] || {};
    const next = await api('/api/blinds/calibration', {
      method: 'PUT',
      body: JSON.stringify({ channelKey: key, calibration: { ...cur, [field]: cb.checked } }),
    });
    applyNewState(next);
    toast('Kalibrierung gespeichert', 'info');
  });

  // Logs
  $('log-level-select').addEventListener('change', async (e) => {
    await api('/api/logs/level', { method: 'PUT', body: JSON.stringify({ level: e.target.value }) });
    toast(`Log-Level: ${e.target.value.toUpperCase()}`, 'info');
  });
  $('log-search').addEventListener('input', renderLogs);
  $('btn-clear-logs').addEventListener('click', async () => {
    await api('/api/logs', { method: 'DELETE' });
    app.logs = [];
    renderLogs();
  });
}

function connectSse() {
  const es = new EventSource('/api/events');
  es.addEventListener('state', (ev) => {
    try {
      applyNewState(JSON.parse(ev.data), { fromSse: true });
    } catch {}
  });
  es.addEventListener('log', (ev) => {
    try {
      app.logs.push(JSON.parse(ev.data));
      if (app.logs.length > 1500) app.logs.shift();
      renderLogs();
    } catch {}
  });
}

async function main() {
  initTheme();
  initTabs();

  mapCtrl = createHouseMapController({
    toast,
    onSelectSide(sideId) {
      app.selectedMapSideId = sideId;
      app.mapSideDirty = false;
      renderMapSidebar();
    },
    onPolygonChanged() {},
  });

  curveEditor = createCurveEditor({
    canvas: $('tracker-canvas'),
    onCurveChanged() {
      // Auto-switch radio to custom_24h if user edits curve directly and is in open/closed mode
      const checked = document.querySelector('input[name="rule-mode"]:checked')?.value;
      if (checked === 'fully_open' || checked === 'fully_closed') {
        const customRadio = document.querySelector('input[name="rule-mode"][value="custom_24h"]');
        if (customRadio) {
          customRadio.checked = true;
          $('slat-strategy-box').classList.add('hidden');
        }
      }
    },
    onHover({ minute, posVal, slatVal, simPt }) {
      $('graph-hover-readout').textContent = `${formatMinute(minute)} · Kurve Behang ${posVal}% · Lamelle ${slatVal}%${
        simPt ? ` · Sonne ${simPt.effectiveIrradianceWm2} W/m² (θ=${simPt.incidenceAngleDeg}°)` : ''
      }`;
      updateSlatPreview(posVal, slatVal, simPt);
    },
  });

  initEvents();

  const [stateData, logsData] = await Promise.all([api('/api/state'), api('/api/logs?limit=400')]);
  app.logs = logsData.entries || [];
  applyNewState(stateData);
  renderLogs();
  await loadSimulationForCompass();
  connectSse();
}

main().catch((err) => {
  console.error(err);
  toast(`Startfehler: ${err.message}`, 'err');
});
__SONNENFOLGER_EOF_PUBLIC_APP_JS__
  cat <<'__SONNENFOLGER_EOF_PUBLIC_MAP_JS__' >"${APP_DIR}/public/map.js"
// Interactive Satellite Map + Arbitrary House Polygon Editor & Side Picker (Leaflet)

const TILE_LAYERS = {
  google_hybrid: {
    url: 'https://mt1.google.com/vt/lyrs=y&x={x}&y={y}&z={z}',
    options: { maxZoom: 22, maxNativeZoom: 20, attribution: '© Google Maps' },
  },
  google_sat: {
    url: 'https://mt1.google.com/vt/lyrs=s&x={x}&y={y}&z={z}',
    options: { maxZoom: 22, maxNativeZoom: 20, attribution: '© Google Maps' },
  },
  esri_sat: {
    url: 'https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}',
    options: { maxZoom: 21, maxNativeZoom: 19, attribution: '© Esri World Imagery' },
  },
  osm: {
    url: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
    options: { maxZoom: 21, maxNativeZoom: 19, attribution: '© OpenStreetMap' },
  },
};

const SIDE_COLORS = ['#38bdf8', '#f59e0b', '#22c55e', '#a78bfa', '#f43f5e', '#14b8a6', '#fb923c', '#ec4899'];
const DEG = Math.PI / 180;
const RAD = 180 / Math.PI;

function normalizeDeg(d) {
  return ((d % 360) + 360) % 360;
}

function azimuthToCompass(deg) {
  const dirs = ['N', 'NNO', 'NO', 'ONO', 'O', 'OSO', 'SO', 'SSO', 'S', 'SSW', 'SW', 'WSW', 'W', 'WNW', 'NW', 'NNW'];
  return dirs[Math.round(normalizeDeg(deg) / 22.5) % 16];
}

function computeClientEdges(polygon) {
  if (!polygon || polygon.length < 3) return [];
  const refLat = polygon.reduce((s, p) => s + p.lat, 0) / polygon.length;
  const refLng = polygon.reduce((s, p) => s + p.lng, 0) / polygon.length;
  const mLat = 111320;
  const mLng = 111320 * Math.cos(refLat * DEG);
  const enu = polygon.map((p) => ({ x: (p.lng - refLng) * mLng, y: (p.lat - refLat) * mLat }));
  let area2 = 0;
  for (let i = 0; i < enu.length; i++) {
    const a = enu[i];
    const b = enu[(i + 1) % enu.length];
    area2 += a.x * b.y - b.x * a.y;
  }
  const isCcw = area2 >= 0;

  return polygon.map((aGeo, i) => {
    const bGeo = polygon[(i + 1) % polygon.length];
    const a = enu[i];
    const b = enu[(i + 1) % enu.length];
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const lengthMeters = Math.hypot(dx, dy);
    const bearing = normalizeDeg(Math.atan2(dx, dy) * RAD);
    const outwardAz = normalizeDeg(bearing + (isCcw ? 90 : -90));
    const midLat = (aGeo.lat + bGeo.lat) / 2;
    const midLng = (aGeo.lng + bGeo.lng) / 2;
    return { edgeIndex: i, aGeo, bGeo, midLat, midLng, lengthMeters, outwardAz, compass: azimuthToCompass(outwardAz) };
  });
}

function offsetLatLngMeters(lat, lng, azimuthDeg, meters) {
  const rad = azimuthDeg * DEG;
  const dNorth = Math.cos(rad) * meters;
  const dEast = Math.sin(rad) * meters;
  return [lat + dNorth / 111320, lng + dEast / (111320 * Math.cos(lat * DEG))];
}

export function createHouseMapController({ onSelectSide, onPolygonChanged, toast }) {
  let map = null;
  let currentTile = null;
  let overlayGroup = null;
  let drawing = false;
  let draftPolygon = []; // [{ lat, lng }]
  let savedSides = [];
  let selectedSideId = null;
  let initialized = false;

  function ensureInit(lat, lng, zoom) {
    if (initialized || !window.L) return;
    const el = document.getElementById('house-map');
    if (!el) return;

    map = window.L.map(el, {
      center: [lat || 48.2082, lng || 16.3738],
      zoom: zoom || 19,
      maxZoom: 22,
      zoomControl: true,
    });
    setLayer('google_hybrid');
    overlayGroup = window.L.layerGroup().addTo(map);

    map.on('click', (e) => {
      if (!drawing) return;
      draftPolygon.push({ lat: Number(e.latlng.lat.toFixed(7)), lng: Number(e.latlng.lng.toFixed(7)) });
      renderOverlays();
      onPolygonChanged?.(draftPolygon, true);
    });

    initialized = true;
  }

  function setLayer(layerId) {
    if (!map || !window.L) return;
    const def = TILE_LAYERS[layerId] || TILE_LAYERS.google_hybrid;
    if (currentTile) map.removeLayer(currentTile);
    currentTile = window.L.tileLayer(def.url, def.options).addTo(map);
  }

  function invalidate() {
    if (map) {
      setTimeout(() => map.invalidateSize(), 60);
    }
  }

  function flyTo(lat, lng, zoom = 20) {
    ensureInit(lat, lng, zoom);
    if (map) map.setView([lat, lng], zoom);
  }

  function syncData({ location, polygon, sides, activeSideId }) {
    ensureInit(location?.lat, location?.lng, location?.mapZoom || 19);
    savedSides = sides || [];
    selectedSideId = activeSideId || (savedSides[0]?.id ?? null);
    if (!drawing) {
      draftPolygon = (polygon || []).map((p) => ({ lat: p.lat, lng: p.lng }));
    }
    renderOverlays();
  }

  function startDrawing() {
    drawing = true;
    draftPolygon = [];
    renderOverlays();
    toast('Klicke jede Ecke deines Hauses auf der Karte an — dann "Umriss fertigstellen".', 'info');
  }

  function finishDrawing() {
    if (draftPolygon.length < 3) {
      toast('Mindestens 3 Eckpunkte für einen Haus-Umriss erforderlich.', 'err');
      return false;
    }
    drawing = false;
    renderOverlays();
    onPolygonChanged?.(draftPolygon, false);
    return true;
  }

  function undoPoint() {
    if (draftPolygon.length > 0) {
      draftPolygon.pop();
      renderOverlays();
      onPolygonChanged?.(draftPolygon, drawing);
    }
  }

  function clearPolygon() {
    drawing = false;
    draftPolygon = [];
    renderOverlays();
    onPolygonChanged?.(draftPolygon, false);
  }

  function getPolygon() {
    return draftPolygon.map((p) => ({ lat: p.lat, lng: p.lng }));
  }

  function isDrawing() {
    return drawing;
  }

  function setSelectedSide(sideId) {
    selectedSideId = sideId;
    renderOverlays();
  }

  function setSides(sides, activeSideId) {
    savedSides = sides || [];
    if (activeSideId !== undefined) selectedSideId = activeSideId;
    renderOverlays();
  }

  function renderOverlays() {
    if (!map || !overlayGroup || !window.L) return;
    overlayGroup.clearLayers();
    const L = window.L;

    if (draftPolygon.length === 0) return;

    // Filled house footprint polygon
    if (draftPolygon.length >= 3) {
      L.polygon(
        draftPolygon.map((p) => [p.lat, p.lng]),
        {
          color: 'rgba(255,255,255,0.25)',
          weight: 1,
          fillColor: '#f59e0b',
          fillOpacity: drawing ? 0.16 : 0.14,
          interactive: false,
        },
      ).addTo(overlayGroup);
    } else if (draftPolygon.length === 2) {
      L.polyline(
        draftPolygon.map((p) => [p.lat, p.lng]),
        { color: '#f59e0b', weight: 3, dashArray: '6 4' },
      ).addTo(overlayGroup);
    }

    // Draw individual clickable colored facade edges + outward normal arrows
    if (draftPolygon.length >= 3) {
      const edges = computeClientEdges(draftPolygon);
      edges.forEach((edge, idx) => {
        const side = savedSides[idx];
        const color = side?.color || SIDE_COLORS[idx % SIDE_COLORS.length];
        const sideId = side?.id || `side_${idx + 1}`;
        const isSel = !drawing && sideId === selectedSideId;
        const effAz = side?.invertNormal ? normalizeDeg(edge.outwardAz + 180) : edge.outwardAz;
        const blindCount = side?.blindKeys?.length || 0;

        // Thick clickable edge segment (+ wide invisible hit target for easy selection)
        const line = L.polyline(
          [
            [edge.aGeo.lat, edge.aGeo.lng],
            [edge.bGeo.lat, edge.bGeo.lng],
          ],
          {
            color,
            weight: isSel ? 7 : 4.5,
            opacity: isSel ? 1 : 0.88,
          },
        ).addTo(overlayGroup);

        if (!drawing && side) {
          const hitLine = L.polyline(
            [
              [edge.aGeo.lat, edge.aGeo.lng],
              [edge.bGeo.lat, edge.bGeo.lng],
            ],
            { color, weight: 18, opacity: 0 },
          ).addTo(overlayGroup);
          const handleClick = (ev) => {
            L.DomEvent.stopPropagation(ev);
            selectedSideId = side.id;
            renderOverlays();
            onSelectSide?.(side.id);
          };
          line.on('click', handleClick);
          hitLine.on('click', handleClick);
        }

        // Outward normal arrow showing direction the windows/blinds face
        const arrowLen = Math.max(2.2, Math.min(5.5, edge.lengthMeters * 0.35));
        const tip = offsetLatLngMeters(edge.midLat, edge.midLng, effAz, arrowLen);
        L.polyline(
          [
            [edge.midLat, edge.midLng],
            tip,
          ],
          { color, weight: isSel ? 3 : 2, dashArray: '4 3', interactive: false },
        ).addTo(overlayGroup);

        // Arrowhead marker & clickable pill badge
        const labelPos = offsetLatLngMeters(edge.midLat, edge.midLng, effAz, arrowLen + 1.1);
        const labelText = `${idx + 1}. ${azimuthToCompass(effAz)} ${Math.round(effAz)}°${blindCount ? ` · ${blindCount}🪟` : ''}`;
        const icon = L.divIcon({
          className: '',
          html: `<div class="side-edge-label ${isSel ? 'is-selected' : ''}" style="border-color:${color}">${labelText}</div>`,
          iconSize: [0, 0],
          iconAnchor: [42, 12],
        });
        const badgeMarker = L.marker(labelPos, { icon, interactive: !drawing && Boolean(side) }).addTo(overlayGroup);
        if (!drawing && side) {
          badgeMarker.on('click', (ev) => {
            L.DomEvent.stopPropagation(ev);
            selectedSideId = side.id;
            renderOverlays();
            onSelectSide?.(side.id);
          });
        }

        // Midpoint "+" handle to insert an extra corner for arbitrary shapes (L-shape, bay windows)
        if (!drawing) {
          const midIcon = L.divIcon({
            className: '',
            html: `<div style="width:14px;height:14px;border-radius:50%;background:rgba(15,23,42,0.85);border:1.5px solid ${color};color:#fff;font-size:10px;line-height:11px;text-align:center;cursor:copy" title="Ecke auf dieser Seite einfügen">+</div>`,
            iconSize: [14, 14],
            iconAnchor: [7, 7],
          });
          const midMarker = L.marker([edge.midLat, edge.midLng], { icon: midIcon }).addTo(overlayGroup);
          midMarker.on('click', (ev) => {
            L.DomEvent.stopPropagation(ev);
            draftPolygon.splice(idx + 1, 0, {
              lat: Number(edge.midLat.toFixed(7)),
              lng: Number(edge.midLng.toFixed(7)),
            });
            renderOverlays();
            onPolygonChanged?.(draftPolygon, false);
            toast('Neuer Eckpunkt eingefügt — ziehe ihn an die gewünschte Stelle und klicke "Umriss speichern".', 'info');
          });
        }
      });
    }

    // Draggable vertex corner handles
    draftPolygon.forEach((pt, idx) => {
      const vIcon = L.divIcon({
        className: '',
        html: `<div style="width:16px;height:16px;border-radius:50%;background:#f59e0b;border:2.5px solid #fff;box-shadow:0 2px 6px rgba(0,0,0,0.5);cursor:move" title="Ecke ${idx + 1} ziehen (Rechtsklick = löschen)"></div>`,
        iconSize: [16, 16],
        iconAnchor: [8, 8],
      });
      const marker = L.marker([pt.lat, pt.lng], { icon: vIcon, draggable: true }).addTo(overlayGroup);
      marker.on('drag', (ev) => {
        const ll = ev.target.getLatLng();
        draftPolygon[idx] = { lat: Number(ll.lat.toFixed(7)), lng: Number(ll.lng.toFixed(7)) };
      });
      marker.on('dragend', (ev) => {
        const ll = ev.target.getLatLng();
        draftPolygon[idx] = { lat: Number(ll.lat.toFixed(7)), lng: Number(ll.lng.toFixed(7)) };
        renderOverlays();
        onPolygonChanged?.(draftPolygon, drawing);
      });
      marker.on('contextmenu', (ev) => {
        L.DomEvent.stopPropagation(ev);
        if (draftPolygon.length <= 3) {
          toast('Ein Haus-Umriss benötigt mindestens 3 Eckpunkte.', 'err');
          return;
        }
        draftPolygon.splice(idx, 1);
        renderOverlays();
        onPolygonChanged?.(draftPolygon, drawing);
      });
    });
  }

  return {
    ensureInit,
    setLayer,
    invalidate,
    flyTo,
    syncData,
    startDrawing,
    finishDrawing,
    undoPoint,
    clearPolygon,
    getPolygon,
    isDrawing,
    setSelectedSide,
    setSides,
  };
}
__SONNENFOLGER_EOF_PUBLIC_MAP_JS__
  cat <<'__SONNENFOLGER_EOF_PUBLIC_TRACKER_JS__' >"${APP_DIR}/public/tracker.js"
// Interactive 0-24h Canvas Curve Editor (Points + Freehand Paint + Linear/Step/Smooth + Live Solar Overlay)

const PAD = { left: 50, right: 24, top: 38, bottom: 32 };

const WEATHER_EMOJI = {
  sunny: '☀️',
  partly_cloudy: '⛅',
  cloudy: '☁️',
  foggy: '🌫️',
  rainy: '🌧️',
  snowy: '❄️',
  stormy: '⛈️',
};

export function formatMinute(min) {
  const m = Math.max(0, Math.min(1440, Math.round(min)));
  const hh = String(Math.floor(m / 60)).padStart(2, '0');
  const mm = String(m % 60).padStart(2, '0');
  return `${hh}:${mm}`;
}

export function evalCurveClient(curve, minute) {
  const pts = curve?.points || [];
  if (!pts.length) return 0;
  const x = Math.max(0, Math.min(1440, minute));
  if (pts.length === 1 || x <= pts[0].minute) return pts[0].value;
  if (x >= pts[pts.length - 1].minute) return pts[pts.length - 1].value;

  let i = 0;
  while (i < pts.length - 2 && pts[i + 1].minute < x) i++;
  const p0 = pts[i];
  const p1 = pts[i + 1];
  const dx = p1.minute - p0.minute;
  if (dx <= 0) return p1.value;
  if (curve.interpolation === 'step') return x >= p1.minute ? p1.value : p0.value;

  const t = (x - p0.minute) / dx;
  if (curve.interpolation === 'linear' || pts.length < 3) {
    return Math.max(0, Math.min(100, Math.round(p0.value + t * (p1.value - p0.value))));
  }

  // Monotone Cubic Hermite (Fritsch-Carlson)
  const n = pts.length;
  const slopes = [];
  for (let k = 0; k < n - 1; k++) {
    const d = pts[k + 1].minute - pts[k].minute;
    slopes.push(d > 0 ? (pts[k + 1].value - pts[k].value) / d : 0);
  }
  const tangents = new Array(n).fill(0);
  tangents[0] = slopes[0];
  tangents[n - 1] = slopes[n - 2];
  for (let k = 1; k < n - 1; k++) {
    tangents[k] = slopes[k - 1] * slopes[k] <= 0 ? 0 : (slopes[k - 1] + slopes[k]) / 2;
  }
  for (let k = 0; k < n - 1; k++) {
    if (Math.abs(slopes[k]) < 1e-9) {
      tangents[k] = 0;
      tangents[k + 1] = 0;
    } else {
      const a = tangents[k] / slopes[k];
      const b = tangents[k + 1] / slopes[k];
      const h = Math.hypot(a, b);
      if (h > 3) {
        const s = 3 / h;
        tangents[k] = s * a * slopes[k];
        tangents[k + 1] = s * b * slopes[k];
      }
    }
  }
  const t2 = t * t;
  const t3 = t2 * t;
  const y =
    (2 * t3 - 3 * t2 + 1) * p0.value +
    (t3 - 2 * t2 + t) * dx * tangents[i] +
    (-2 * t3 + 3 * t2) * p1.value +
    (t3 - t2) * dx * tangents[i + 1];
  return Math.max(0, Math.min(100, Math.round(y)));
}

export function renderSlatCrossSectionSvg(svgEl, { positionPct, slatPct, profileAngleDeg, isSunOnFacade }) {
  if (!svgEl) return;
  const pos = Math.max(0, Math.min(100, positionPct ?? 0));
  const slat = Math.max(0, Math.min(100, slatPct ?? 0));
  // 0% slat = horizontal (0 deg), 100% slat = vertical closed (86 deg)
  const slatDeg = (slat / 100) * 86;
  const windowTop = 14;
  const windowH = 92;
  const loweredH = Math.round((pos / 100) * windowH);
  const slatCount = Math.max(0, Math.round((pos / 100) * 7));

  const slatsSvg = [];
  for (let i = 0; i < slatCount; i++) {
    const cy = windowTop + 8 + i * 12.5;
    slatsSvg.push(
      `<line x1="-10" y1="0" x2="10" y2="0" transform="translate(110, ${cy}) rotate(${slatDeg.toFixed(1)})" stroke="#f59e0b" stroke-width="3.2" stroke-linecap="round" />`,
    );
  }

  // Incoming sun rays from left at profileAngleDeg
  const raysSvg = [];
  if (isSunOnFacade && profileAngleDeg > 0) {
    const rad = (Math.min(75, Math.max(5, profileAngleDeg)) * Math.PI) / 180;
    for (let r = 0; r < 3; r++) {
      const y1 = 18 + r * 26;
      const dx = 68;
      const dy = Math.tan(rad) * dx;
      raysSvg.push(
        `<line x1="16" y1="${y1}" x2="${16 + dx}" y2="${Math.min(110, y1 + dy)}" stroke="#fbbf24" stroke-width="2" stroke-dasharray="4 3" opacity="0.85" />`,
      );
    }
  }

  svgEl.innerHTML = `
    <rect x="0" y="0" width="220" height="120" rx="8" fill="rgba(15,23,42,0.45)" />
    <text x="12" y="12" font-size="9.5" fill="#94a3b8" font-weight="700">AUSSEN (SONNE)</text>
    <text x="148" y="12" font-size="9.5" fill="#94a3b8" font-weight="700">RAUM</text>
    ${raysSvg.join('')}
    <!-- Window glass -->
    <rect x="126" y="${windowTop}" width="6" height="${windowH}" rx="2" fill="#38bdf8" opacity="0.45" />
    <line x1="126" y1="${windowTop}" x2="126" y2="${windowTop + windowH}" stroke="#38bdf8" stroke-width="1.5" />
    <!-- Blind guide track -->
    <line x1="110" y1="${windowTop}" x2="110" y2="${windowTop + loweredH}" stroke="rgba(148,163,184,0.45)" stroke-width="1.2" stroke-dasharray="2 2" />
    ${slatsSvg.join('')}
    <!-- Top box -->
    <rect x="100" y="4" width="36" height="10" rx="3" fill="#475569" />
  `;
}

export function createCurveEditor({ canvas, onCurveChanged, onHover }) {
  let activeChannel = 'slat'; // 'slat' | 'position'
  let tool = 'points'; // 'points' | 'freehand'
  let positionCurve = { interpolation: 'step', points: [{ minute: 0, value: 0 }, { minute: 1440, value: 0 }] };
  let slatCurve = { interpolation: 'linear', points: [{ minute: 0, value: 0 }, { minute: 1440, value: 0 }] };
  let simData = null; // DaySimulationResult
  let sideId = null;
  let nowMinute = null;

  let draggingIdx = -1;
  let painting = false;
  let paintSamples = new Map();
  let hoverMinute = null;

  function getActiveCurve() {
    return activeChannel === 'position' ? positionCurve : slatCurve;
  }

  function resizeCanvas() {
    if (!canvas) return;
    const rect = canvas.getBoundingClientRect();
    const dpr = window.devicePixelRatio || 1;
    const w = Math.max(320, Math.round(rect.width || 900));
    const h = 380;
    if (canvas.width !== Math.round(w * dpr) || canvas.height !== Math.round(h * dpr)) {
      canvas.width = Math.round(w * dpr);
      canvas.height = Math.round(h * dpr);
    }
  }

  function getPlotBox() {
    const dpr = window.devicePixelRatio || 1;
    const w = canvas.width / dpr;
    const h = canvas.height / dpr;
    return {
      w,
      h,
      x0: PAD.left,
      y0: PAD.top,
      pw: w - PAD.left - PAD.right,
      ph: h - PAD.top - PAD.bottom,
    };
  }

  function minToX(m, box) {
    return box.x0 + (m / 1440) * box.pw;
  }
  function pctToY(pct, box) {
    return box.y0 + (1 - pct / 100) * box.ph;
  }
  function clientToCoord(ev) {
    const rect = canvas.getBoundingClientRect();
    const cx = ev.clientX - rect.left;
    const cy = ev.clientY - rect.top;
    const box = getPlotBox();
    const rawMin = ((cx - box.x0) / box.pw) * 1440;
    const rawPct = (1 - (cy - box.y0) / box.ph) * 100;
    return {
      cx,
      cy,
      minute: Math.max(0, Math.min(1440, Math.round(rawMin / 15) * 15)),
      value: Math.max(0, Math.min(100, Math.round(rawPct))),
      box,
    };
  }

  function findHitPoint(cx, cy, box) {
    const pts = getActiveCurve().points;
    let best = -1;
    let bestDist = 15;
    pts.forEach((p, idx) => {
      const px = minToX(p.minute, box);
      const py = pctToY(p.value, box);
      const d = Math.hypot(cx - px, cy - py);
      if (d < bestDist) {
        bestDist = d;
        best = idx;
      }
    });
    return best;
  }

  function normalizePts(pts) {
    const sorted = pts
      .map((p) => ({
        minute: Math.max(0, Math.min(1440, Math.round(p.minute))),
        value: Math.max(0, Math.min(100, Math.round(p.value))),
      }))
      .sort((a, b) => a.minute - b.minute);
    const out = [];
    for (const p of sorted) {
      if (out.length && out[out.length - 1].minute === p.minute) out[out.length - 1] = p;
      else out.push(p);
    }
    if (!out.length) return [{ minute: 0, value: 0 }, { minute: 1440, value: 0 }];
    if (out[0].minute > 0) out.unshift({ minute: 0, value: out[0].value });
    if (out[out.length - 1].minute < 1440) out.push({ minute: 1440, value: out[out.length - 1].value });
    return out;
  }

  function applyFreehandSamples() {
    if (paintSamples.size === 0) return;
    const curve = getActiveCurve();
    const minPaint = Math.min(...paintSamples.keys());
    const maxPaint = Math.max(...paintSamples.keys());
    // Keep existing points outside the painted time span, replace interior with painted samples (every 30 min)
    const kept = curve.points.filter((p) => p.minute < minPaint || p.minute > maxPaint);
    const painted = Array.from(paintSamples.entries())
      .sort((a, b) => a[0] - b[0])
      .filter((_, idx, arr) => idx === 0 || idx === arr.length - 1 || idx % 2 === 0)
      .map(([minute, value]) => ({ minute, value }));
    curve.points = normalizePts([...kept, ...painted]);
    onCurveChanged?.({ positionCurve, slatCurve });
  }

  function draw() {
    if (!canvas) return;
    resizeCanvas();
    const dpr = window.devicePixelRatio || 1;
    const ctx = canvas.getContext('2d');
    if (!ctx) return;

    ctx.save();
    ctx.scale(dpr, dpr);
    const box = getPlotBox();
    ctx.clearRect(0, 0, box.w, box.h);

    const isLight = document.documentElement.getAttribute('data-theme') === 'light';
    const gridColor = isLight ? 'rgba(15,23,42,0.1)' : 'rgba(148,163,184,0.13)';
    const textColor = isLight ? '#475569' : '#94a3b8';

    // Grid lines (every 2 hours X, every 25% Y)
    ctx.strokeStyle = gridColor;
    ctx.lineWidth = 1;
    ctx.font = '11px -apple-system, BlinkMacSystemFont, sans-serif';
    ctx.fillStyle = textColor;

    for (let pct = 0; pct <= 100; pct += 25) {
      const y = pctToY(pct, box);
      ctx.beginPath();
      ctx.moveTo(box.x0, y);
      ctx.lineTo(box.x0 + box.pw, y);
      ctx.stroke();
      ctx.textAlign = 'right';
      ctx.fillText(`${pct}%`, box.x0 - 8, y + 4);
    }

    for (let hr = 0; hr <= 24; hr += 2) {
      const x = minToX(hr * 60, box);
      ctx.beginPath();
      ctx.moveTo(x, box.y0);
      ctx.lineTo(x, box.y0 + box.ph);
      ctx.stroke();
      ctx.textAlign = 'center';
      ctx.fillText(`${String(hr).padStart(2, '0')}:00`, x, box.y0 + box.ph + 18);
    }

    // Background solar irradiance + facade sun window + hourly weather icons
    if (simData && simData.points?.length) {
      const pts = simData.points;

      // Hourly weather icon strip along top
      ctx.textAlign = 'center';
      ctx.font = '13px sans-serif';
      for (let h = 1; h < 24; h += 2) {
        const sample = pts.find((p) => p.minute === h * 60);
        if (sample) {
          const icon = WEATHER_EMOJI[sample.weatherCondition] || '☀️';
          ctx.fillText(icon, minToX(h * 60, box), box.y0 - 12);
        }
      }

      // Shade facade-hit hours + draw irradiance area (scaled 0..1000 W/m2 -> 0..100%)
      if (sideId) {
        ctx.beginPath();
        let started = false;
        for (const p of pts) {
          const s = p.sides?.[sideId];
          const wm2 = s ? s.effectiveIrradianceWm2 : 0;
          const pct = Math.min(100, (wm2 / 900) * 100);
          const x = minToX(p.minute, box);
          const y = pctToY(pct, box);
          if (!started) {
            ctx.moveTo(x, pctToY(0, box));
            ctx.lineTo(x, y);
            started = true;
          } else {
            ctx.lineTo(x, y);
          }
        }
        ctx.lineTo(minToX(1440, box), pctToY(0, box));
        ctx.closePath();
        const grad = ctx.createLinearGradient(0, box.y0, 0, box.y0 + box.ph);
        grad.addColorStop(0, 'rgba(251, 191, 36, 0.34)');
        grad.addColorStop(1, 'rgba(251, 191, 36, 0.04)');
        ctx.fillStyle = grad;
        ctx.fill();

        // Highlight exact sun-on-facade time band at bottom edge
        for (let k = 0; k < pts.length - 1; k++) {
          if (pts[k].sides?.[sideId]?.isSunOnFacade) {
            const x1 = minToX(pts[k].minute, box);
            const x2 = minToX(pts[k + 1].minute, box);
            ctx.fillStyle = 'rgba(245, 158, 11, 0.32)';
            ctx.fillRect(x1, box.y0 + box.ph - 5, x2 - x1 + 0.5, 5);
          }
        }

        // Dashed green effective output curve (from simulation engine including mode + weather)
        ctx.save();
        ctx.beginPath();
        ctx.setLineDash([5, 4]);
        ctx.strokeStyle = '#22c55e';
        ctx.lineWidth = 2;
        pts.forEach((p, idx) => {
          const s = p.sides?.[sideId];
          if (!s) return;
          const val = activeChannel === 'position' ? s.targetPositionPct : s.targetSlatPct;
          const x = minToX(p.minute, box);
          const y = pctToY(val, box);
          if (idx === 0) ctx.moveTo(x, y);
          else ctx.lineTo(x, y);
        });
        ctx.stroke();
        ctx.restore();
      }

      // Sunrise & sunset vertical markers
      const drawVMarker = (min, label, color) => {
        if (min === null || min === undefined) return;
        const x = minToX(min, box);
        ctx.save();
        ctx.strokeStyle = color;
        ctx.setLineDash([3, 3]);
        ctx.beginPath();
        ctx.moveTo(x, box.y0);
        ctx.lineTo(x, box.y0 + box.ph);
        ctx.stroke();
        ctx.fillStyle = color;
        ctx.font = '10px sans-serif';
        ctx.textAlign = 'center';
        ctx.fillText(label, x, box.y0 + 12);
        ctx.restore();
      };
      drawVMarker(simData.daySummary?.sunriseMinute, '↑', '#fbbf24');
      drawVMarker(simData.daySummary?.sunsetMinute, '↓', '#fb923c');
    }

    // Current time red line
    if (nowMinute !== null && nowMinute !== undefined) {
      const nx = minToX(nowMinute, box);
      ctx.save();
      ctx.strokeStyle = '#ef4444';
      ctx.lineWidth = 1.6;
      ctx.beginPath();
      ctx.moveTo(nx, box.y0);
      ctx.lineTo(nx, box.y0 + box.ph);
      ctx.stroke();
      ctx.restore();
    }

    // Draw inactive curve faintly, then active curve prominently with draggable handles
    const drawCurveLine = (curve, color, isActive) => {
      ctx.save();
      ctx.strokeStyle = color;
      ctx.lineWidth = isActive ? 3 : 1.75;
      ctx.globalAlpha = isActive ? 1 : 0.42;
      ctx.beginPath();
      for (let m = 0; m <= 1440; m += 5) {
        const v = evalCurveClient(curve, m);
        const x = minToX(m, box);
        const y = pctToY(v, box);
        if (m === 0) ctx.moveTo(x, y);
        else ctx.lineTo(x, y);
      }
      ctx.stroke();

      if (isActive) {
        curve.points.forEach((pt, idx) => {
          const x = minToX(pt.minute, box);
          const y = pctToY(pt.value, box);
          ctx.beginPath();
          ctx.arc(x, y, idx === draggingIdx ? 7.5 : 5.5, 0, Math.PI * 2);
          ctx.fillStyle = color;
          ctx.fill();
          ctx.lineWidth = 2;
          ctx.strokeStyle = '#ffffff';
          ctx.stroke();
        });
      }
      ctx.restore();
    };

    if (activeChannel === 'slat') {
      drawCurveLine(positionCurve, '#38bdf8', false);
      drawCurveLine(slatCurve, '#f59e0b', true);
    } else {
      drawCurveLine(slatCurve, '#f59e0b', false);
      drawCurveLine(positionCurve, '#38bdf8', true);
    }

    // Hover crosshair
    if (hoverMinute !== null) {
      const hx = minToX(hoverMinute, box);
      ctx.save();
      ctx.strokeStyle = 'rgba(255,255,255,0.28)';
      ctx.lineWidth = 1;
      ctx.beginPath();
      ctx.moveTo(hx, box.y0);
      ctx.lineTo(hx, box.y0 + box.ph);
      ctx.stroke();
      ctx.restore();
    }

    ctx.restore();
  }

  // Pointer interactions
  canvas.addEventListener('pointerdown', (ev) => {
    if (ev.button === 2) return;
    canvas.setPointerCapture(ev.pointerId);
    const c = clientToCoord(ev);
    if (tool === 'freehand') {
      painting = true;
      paintSamples = new Map([[c.minute, c.value]]);
      return;
    }
    const hit = findHitPoint(c.cx, c.cy, c.box);
    if (hit !== -1) {
      draggingIdx = hit;
    } else {
      const curve = getActiveCurve();
      curve.points.push({ minute: c.minute, value: c.value });
      curve.points = normalizePts(curve.points);
      draggingIdx = curve.points.findIndex((p) => p.minute === c.minute);
      onCurveChanged?.({ positionCurve, slatCurve });
    }
    draw();
  });

  canvas.addEventListener('pointermove', (ev) => {
    const c = clientToCoord(ev);
    hoverMinute = c.minute;
    const posVal = evalCurveClient(positionCurve, c.minute);
    const slatVal = evalCurveClient(slatCurve, c.minute);
    const simPt = simData?.points?.find((p) => p.minute === c.minute)?.sides?.[sideId];
    onHover?.({ minute: c.minute, posVal, slatVal, simPt });

    if (painting && tool === 'freehand') {
      paintSamples.set(c.minute, c.value);
      applyFreehandSamples();
      draw();
      return;
    }

    if (draggingIdx !== -1) {
      const curve = getActiveCurve();
      const pt = curve.points[draggingIdx];
      if (pt) {
        if (draggingIdx === 0) pt.minute = 0;
        else if (draggingIdx === curve.points.length - 1) pt.minute = 1440;
        else {
          const minBound = curve.points[draggingIdx - 1].minute + 15;
          const maxBound = curve.points[draggingIdx + 1].minute - 15;
          pt.minute = Math.max(minBound, Math.min(maxBound, c.minute));
        }
        pt.value = c.value;
        onCurveChanged?.({ positionCurve, slatCurve });
      }
    }
    draw();
  });

  const endPointer = () => {
    if (painting) {
      painting = false;
      applyFreehandSamples();
    }
    draggingIdx = -1;
    draw();
  };
  canvas.addEventListener('pointerup', endPointer);
  canvas.addEventListener('pointercancel', endPointer);
  canvas.addEventListener('pointerleave', () => {
    hoverMinute = null;
    draw();
  });

  const deletePointAt = (ev) => {
    ev.preventDefault();
    const c = clientToCoord(ev);
    const hit = findHitPoint(c.cx, c.cy, c.box);
    const curve = getActiveCurve();
    if (hit > 0 && hit < curve.points.length - 1 && curve.points.length > 2) {
      curve.points.splice(hit, 1);
      onCurveChanged?.({ positionCurve, slatCurve });
      draw();
    }
  };
  canvas.addEventListener('dblclick', deletePointAt);
  canvas.addEventListener('contextmenu', deletePointAt);
  window.addEventListener('resize', draw);

  return {
    setData({ posCurve, slCurve, simulation, activeSideId, currentMinute }) {
      if (posCurve) positionCurve = structuredClone(posCurve);
      if (slCurve) slatCurve = structuredClone(slCurve);
      if (simulation !== undefined) simData = simulation;
      if (activeSideId !== undefined) sideId = activeSideId;
      if (currentMinute !== undefined) nowMinute = currentMinute;
      draw();
    },
    setActiveChannel(ch) {
      activeChannel = ch;
      draw();
    },
    setTool(t) {
      tool = t;
      canvas.style.cursor = t === 'freehand' ? 'cell' : 'crosshair';
    },
    setInterpolation(interp) {
      getActiveCurve().interpolation = interp;
      onCurveChanged?.({ positionCurve, slatCurve });
      draw();
    },
    getCurves() {
      return {
        positionCurve: structuredClone(positionCurve),
        slatCurve: structuredClone(slatCurve),
      };
    },
    getActiveInterpolation() {
      return getActiveCurve().interpolation;
    },
    redraw: draw,
  };
}
__SONNENFOLGER_EOF_PUBLIC_TRACKER_JS__
  # === END EMBEDDED APP FILES ===
  msg_ok "Application files written."
}

build_app() {
  msg_info "Installing npm dependencies and compiling TypeScript..."
  cd "${APP_DIR}"
  npm install --no-audit --no-fund --loglevel=warn
  NODE_OPTIONS="--max-old-space-size=768" npm run build
  npm prune --omit=dev --no-audit --no-fund --loglevel=warn
  chown -R "${APP_USER}:${APP_USER}" "${APP_DIR}" "${CONF_DIR}" "${DATA_DIR}" "${LOG_DIR}"
  chmod 0750 "${CONF_DIR}" "${DATA_DIR}" "${LOG_DIR}"
  msg_ok "Built ${APP_NAME} in ${APP_DIR}/dist."
}

seed_initial_config() {
  if [[ -f "${CONF_DIR}/config.json" ]]; then
    msg_ok "Existing ${CONF_DIR}/config.json preserved."
    return 0
  fi

  local sysap_host=""
  local sysap_proto="http"
  local sysap_port="80"
  local sysap_user=""
  local sysap_pass=""
  local sysap_uuid="00000000-0000-0000-0000-000000000000"

  if [[ -z "${SYSAP_JSON_FILE}" && -n "${SYSAP_ENV_FILE}" && -f "${SYSAP_ENV_FILE}" ]]; then
    # shellcheck disable=SC1090
    source "${SYSAP_ENV_FILE}"
    sysap_host="${SYSAP_HOST:-}"
    sysap_proto="${SYSAP_PROTOCOL:-http}"
    sysap_port="${SYSAP_PORT:-80}"
    sysap_user="${SYSAP_USERNAME:-}"
    sysap_pass="${SYSAP_PASSWORD:-}"
    sysap_uuid="${SYSAP_UUID:-00000000-0000-0000-0000-000000000000}"
  fi

  msg_info "Seeding initial ${CONF_DIR}/config.json (automation disabled + dry-run enabled by default)..."
  SYSAP_JSON_FILE="${SYSAP_JSON_FILE}" \
  SEED_HOST="${sysap_host}" \
  SEED_PROTO="${sysap_proto}" \
  SEED_PORT="${sysap_port}" \
  SEED_USER="${sysap_user}" \
  SEED_PASS="${sysap_pass}" \
  SEED_UUID="${sysap_uuid}" \
  WEB_PORT="${WEB_PORT}" \
  TIMEZONE="${TIMEZONE}" \
  CONF_PATH="${CONF_DIR}/config.json" \
  LOG_PATH="${LOG_DIR}/sonnenfolger.jsonl" \
  node -e '
    const fs = require("node:fs");
    let sysap = {
      host: process.env.SEED_HOST || "",
      protocol: process.env.SEED_PROTO === "https" ? "https" : "http",
      port: Number(process.env.SEED_PORT || 80),
      username: process.env.SEED_USER || "",
      password: process.env.SEED_PASS || "",
      sysapUuid: process.env.SEED_UUID || "00000000-0000-0000-0000-000000000000",
      rejectUnauthorized: false,
      pollFallbackSeconds: 300
    };
    const jsonFile = process.env.SYSAP_JSON_FILE || "";
    if (jsonFile && fs.existsSync(jsonFile)) {
      const imported = JSON.parse(fs.readFileSync(jsonFile, "utf-8"));
      sysap = {
        host: String(imported.host || ""),
        protocol: imported.protocol === "https" ? "https" : "http",
        port: Number(imported.port || (imported.protocol === "https" ? 443 : 80)),
        username: String(imported.username || ""),
        password: String(imported.password || ""),
        sysapUuid: String(imported.sysapUuid || "00000000-0000-0000-0000-000000000000"),
        rejectUnauthorized: Boolean(imported.rejectUnauthorized ?? false),
        pollFallbackSeconds: 300
      };
    }
    const cfg = {
      version: 1,
      sysap,
      location: {
        address: "Vienna, Austria",
        lat: 48.2082,
        lng: 16.3738,
        timezone: process.env.TIMEZONE || "Europe/Vienna",
        mapZoom: 19,
        googleMapsApiKey: "",
        bergfexUrl: "https://www.bergfex.at/sommer/wien/wetter/"
      },
      polygon: [],
      sides: [],
      blindCalibration: {},
      weather: {
        provider: "open-meteo-local",
        refreshMinutes: 15,
        geosphereStationId: "11035",
        useLocalLux: true,
        localLuxSunnyThreshold: 25000,
        localLuxCloudyThreshold: 8000,
        cloudyCoverThresholdPct: 75
      },
      automation: {
        enabled: false,
        dryRun: true,
        seasonMode: "auto",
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
        nightCloseEnabled: false
      },
      web: {
        host: "0.0.0.0",
        port: Number(process.env.WEB_PORT || 8080)
      },
      logging: {
        level: "info",
        maxMemoryEntries: 2000,
        logFilePath: process.env.LOG_PATH || "/var/log/sonnenfolger/sonnenfolger.jsonl"
      }
    };
    fs.writeFileSync(process.env.CONF_PATH, JSON.stringify(cfg, null, 2) + "\n", { mode: 0o600 });
  '

  chown "${APP_USER}:${APP_USER}" "${CONF_DIR}/config.json"
  chmod 0600 "${CONF_DIR}/config.json"
  msg_ok "Initialized ${CONF_DIR}/config.json."
}

install_systemd_service() {
  msg_info "Installing ${APP_NAME}.service..."
  cat <<EOF >/etc/systemd/system/${APP_NAME}.service
[Unit]
Description=Sonnenfolger - free@home Solar Blind & Slat Tracker
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${APP_USER}
Group=${APP_USER}
WorkingDirectory=${APP_DIR}
Environment=NODE_ENV=production
Environment=TZ=${TIMEZONE}
Environment=CONFIG_PATH=${CONF_DIR}/config.json
Environment=DATA_DIR=${DATA_DIR}
Environment=LOG_FILE=${LOG_DIR}/sonnenfolger.jsonl
ExecStart=/usr/bin/node ${APP_DIR}/dist/index.js
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ReadWritePaths=${CONF_DIR} ${DATA_DIR} ${LOG_DIR}
StandardOutput=journal
StandardError=journal
SyslogIdentifier=${APP_NAME}

[Install]
WantedBy=multi-user.target
EOF

  cat <<'EOF' >/usr/local/bin/update
#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get upgrade -y -qq
apt-get autoremove -y -qq
systemctl daemon-reload
systemctl restart sonnenfolger.service
echo "✓ sonnenfolger updated and restarted."
EOF
  chmod 0755 /usr/local/bin/update

  systemctl daemon-reload
  systemctl enable --now "${APP_NAME}.service"

  local tries=0
  while (( tries < 20 )); do
    if curl -fsS --max-time 2 "http://127.0.0.1:${WEB_PORT}/healthz" >/dev/null 2>&1; then
      msg_ok "${APP_NAME}.service is healthy on port ${WEB_PORT}."
      return 0
    fi
    sleep 1
    tries=$((tries + 1))
  done

  journalctl -u "${APP_NAME}.service" -n 40 --no-pager >&2 || true
  die "${APP_NAME}.service failed health check on port ${WEB_PORT}."
}

main() {
  [[ "$(id -u)" -eq 0 ]] || die "Guest installer must run as root."

  if [[ "${UPDATE_APP_ONLY}" != "1" ]]; then
    install_os_packages
  fi

  setup_user_and_dirs
  write_app_files
  build_app

  if [[ "${UPDATE_APP_ONLY}" != "1" ]]; then
    seed_initial_config
    install_systemd_service
  else
    systemctl restart "${APP_NAME}.service"
  fi
}

main "$@"
