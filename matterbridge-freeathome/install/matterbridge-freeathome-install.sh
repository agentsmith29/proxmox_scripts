#!/usr/bin/env bash
# Copyright (c) 2026 agentsmith29
# License: MIT
# Description: Self-contained guest LXC installer for matterbridge-freeathome

set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export LC_ALL=C.UTF-8
export LANG=C.UTF-8

APP_NAME="matterbridge-freeathome"
APP_USER="matterbridge"
APP_DIR="/opt/matterbridge-freeathome"
CONF_DIR="/etc/matterbridge-freeathome"
DATA_DIR="/var/lib/matterbridge-freeathome"
LOG_DIR="/var/log/matterbridge-freeathome"
WEB_PORT="${WEB_PORT:-8080}"
MATTER_PORT="${MATTER_PORT:-5540}"
BRIDGE_NAME="${BRIDGE_NAME:-free@home Matter Bridge}"
UPDATE_APP_ONLY="${UPDATE_APP_ONLY:-0}"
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
    procps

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
    "${APP_DIR}/src/floorplan" \
    "${APP_DIR}/src/freeathome" \
    "${APP_DIR}/src/matter" \
    "${APP_DIR}/src/web" \
    "${APP_DIR}/public" \
    "${CONF_DIR}" \
    "${DATA_DIR}/matter" \
    "${LOG_DIR}"
}

write_app_files() {
  msg_info "Writing ${APP_NAME} application files to ${APP_DIR}..."
  # === BEGIN EMBEDDED APP FILES ===
  cat <<'__FAH_MATTER_EOF_PACKAGE_JSON__' >"${APP_DIR}/package.json"
{
  "name": "matterbridge-freeathome",
  "version": "1.0.0",
  "description": "Self-hosted Matter Bridge & Web UI for ABB / Busch-Jaeger free@home System Access Point 2.0 (Local API)",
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
    "@matter/main": "^0.15.0",
    "qrcode": "^1.5.4",
    "ws": "^8.18.0"
  },
  "devDependencies": {
    "@types/node": "^22.0.0",
    "@types/qrcode": "^1.5.5",
    "@types/ws": "^8.18.1",
    "tsx": "^4.19.2",
    "typescript": "^5.8.2"
  }
}
__FAH_MATTER_EOF_PACKAGE_JSON__
  cat <<'__FAH_MATTER_EOF_TSCONFIG_JSON__' >"${APP_DIR}/tsconfig.json"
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
__FAH_MATTER_EOF_TSCONFIG_JSON__
  cat <<'__FAH_MATTER_EOF_SRC_INDEX_TS__' >"${APP_DIR}/src/index.ts"
import fs from 'node:fs';
import path from 'node:path';
import { ConfigStore } from './config.js';
import { FreeAtHomeClient, type ReachabilityChangeEvent, type StateChangeEvent } from './freeathome/client.js';
import type { ChannelState, DiscoveredChannel } from './freeathome/types.js';
import { StructuredLogger } from './logger.js';
import { FreeAtHomeMatterBridge } from './matter/bridge.js';
import { BridgeWebServer } from './web/server.js';

export interface AppInstance {
  configStore: ConfigStore;
  logger: StructuredLogger;
  freeAtHome: FreeAtHomeClient;
  matterBridge: FreeAtHomeMatterBridge;
  webServer: BridgeWebServer;
  shutdown: () => Promise<void>;
}

interface CachedChannelsFile {
  savedAt: string;
  channels: DiscoveredChannel[];
  states: Record<string, ChannelState>;
}

function saveChannelCache(cachePath: string, channels: DiscoveredChannel[], states: Record<string, ChannelState>): void {
  if (!channels.length) return;
  try {
    fs.mkdirSync(path.dirname(cachePath), { recursive: true, mode: 0o750 });
    const tmp = `${cachePath}.tmp.${process.pid}`;
    const payload: CachedChannelsFile = { savedAt: new Date().toISOString(), channels, states };
    fs.writeFileSync(tmp, JSON.stringify(payload), { mode: 0o600 });
    fs.renameSync(tmp, cachePath);
  } catch {
    // Best-effort cache; never fail startup or discovery
  }
}

function loadChannelCache(cachePath: string): CachedChannelsFile | null {
  try {
    if (!fs.existsSync(cachePath)) return null;
    const parsed = JSON.parse(fs.readFileSync(cachePath, 'utf-8')) as CachedChannelsFile;
    if (Array.isArray(parsed?.channels) && parsed.channels.length > 0) {
      return parsed;
    }
  } catch {
    // Ignore corrupted cache
  }
  return null;
}

export async function bootstrap(options?: {
  configPath?: string;
  dataDir?: string;
  publicDir?: string;
}): Promise<AppInstance> {
  const configStore = new ConfigStore({
    configPath: options?.configPath,
    dataDir: options?.dataDir,
  });
  const cfg = configStore.get();
  const channelCachePath = path.join(configStore.dataDir, 'channels-cache.json');

  const logger = new StructuredLogger({
    level: cfg.logging.level,
    maxEntries: cfg.logging.maxMemoryEntries,
    logFilePath: cfg.logging.logFilePath,
  });

  logger.info('boot', 'Starting matterbridge-freeathome...', {
    version: '1.0.0',
    node: process.version,
    configPath: configStore.configPath,
    matterStorage: cfg.matter.storagePath,
    webPort: cfg.web.port,
    matterPort: cfg.matter.port,
  });

  const freeAtHome = new FreeAtHomeClient(cfg.sysap, logger);
  const matterBridge = new FreeAtHomeMatterBridge(cfg.matter, freeAtHome, logger);
  const webServer = new BridgeWebServer({
    configStore,
    freeAtHome,
    matterBridge,
    logger,
    publicDir: options?.publicDir,
  });

  // Wire live free@home events -> cache + Matter Bridge (once Matter Bridge is running)
  freeAtHome.on('discovered', (channels) => {
    const states = freeAtHome.getAllStates();
    saveChannelCache(channelCachePath, channels, states);
    if (matterBridge.getStatus().running) {
      matterBridge
        .syncChannels(channels, states, configStore.get().overrides)
        .catch((err) => {
          logger.error('boot', `Matter sync after discovery failed: ${err instanceof Error ? err.message : String(err)}`);
        });
    }
  });

  freeAtHome.on('stateChanged', (ev: StateChangeEvent) => {
    const override = configStore.get().overrides[ev.channelKey];
    matterBridge.handleStateChange(ev.channelKey, ev.channel, ev.state, override).catch((err) => {
      logger.warn('boot', `Failed pushing state update to Matter for ${ev.channelKey}: ${err instanceof Error ? err.message : String(err)}`);
    });
  });

  freeAtHome.on('reachabilityChanged', (ev: ReachabilityChangeEvent) => {
    const override = configStore.get().overrides[ev.channelKey];
    matterBridge.handleReachabilityChange(ev.channelKey, ev.channel, override).catch((err) => {
      logger.warn('boot', `Failed pushing reachability update to Matter for ${ev.channelKey}: ${err instanceof Error ? err.message : String(err)}`);
    });
  });

  // 1. Start Web UI first so configuration & live logs are immediately available
  await webServer.start();

  // 2. Discover free@home devices FIRST (before bringing Matter online!) so Aggregator
  //    starts with all bridged endpoints already mounted — preventing Apple Home from ever
  //    seeing an empty PartsList and wiping room assignments on restart!
  await freeAtHome.start();

  let initialChannels = freeAtHome.getChannels();
  let initialStates = freeAtHome.getAllStates();
  if (initialChannels.length === 0 && freeAtHome.isConfigured()) {
    const cached = loadChannelCache(channelCachePath);
    if (cached) {
      logger.warn(
        'boot',
        `SysAP unreachable at boot — pre-mounting ${cached.channels.length} cached channels from ${cached.savedAt} to preserve Apple Home room assignments`,
      );
      initialChannels = cached.channels;
      initialStates = cached.states;
    }
  }

  // 3. Start Matter Bridge with all endpoints pre-mounted BEFORE serverNode.start()
  await matterBridge.start(
    initialChannels.length > 0
      ? {
          channels: initialChannels,
          states: initialStates,
          overrides: configStore.get().overrides,
        }
      : undefined,
  );

  let shuttingDown = false;
  const shutdown = async () => {
    if (shuttingDown) return;
    shuttingDown = true;
    logger.info('boot', 'Graceful shutdown initiated...');
    freeAtHome.stop();
    await matterBridge.stop();
    await webServer.stop();
    logger.info('boot', 'Shutdown complete');
    logger.close();
  };

  return { configStore, logger, freeAtHome, matterBridge, webServer, shutdown };
}

// Execute when run directly as main module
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
      console.error('Fatal startup error:', err);
      process.exit(1);
    });
}
__FAH_MATTER_EOF_SRC_INDEX_TS__
  cat <<'__FAH_MATTER_EOF_SRC_LOGGER_TS__' >"${APP_DIR}/src/logger.ts"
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

const SECRET_KEYS = new Set([
  'password',
  'pass',
  'passwd',
  'authorization',
  'auth',
  'token',
  'tokenvalue',
  'tokenhash',
  'secret',
  'apikey',
  'api_key',
  'x-api-key',
  'cookie',
]);

export function redactMeta(value: unknown, depth = 0): unknown {
  if (depth > 6 || value === null || value === undefined) return value;
  if (typeof value === 'string') {
    if (value.startsWith('Basic ') || value.startsWith('Bearer ')) {
      return `${value.split(' ')[0]} [REDACTED]`;
    }
    if (value.includes('fah_mcp_')) {
      return value.replace(/fah_mcp_[A-Za-z0-9_-]+/g, 'fah_mcp_[REDACTED]');
    }
    return value;
  }
  if (Array.isArray(value)) {
    return value.map((item) => redactMeta(item, depth + 1));
  }
  if (typeof value === 'object') {
    const out: Record<string, unknown> = {};
    for (const [k, v] of Object.entries(value as Record<string, unknown>)) {
      if (SECRET_KEYS.has(k.toLowerCase())) {
        out[k] = v ? '[REDACTED]' : '';
      } else {
        out[k] = redactMeta(v, depth + 1);
      }
    }
    return out;
  }
  return value;
}

export class StructuredLogger extends EventEmitter {
  private level: LogLevel;
  private maxEntries: number;
  private buffer: LogEntry[] = [];
  private nextId = 1;
  private fileStream: fs.WriteStream | null = null;
  private logFilePath: string | null = null;

  constructor(options?: { level?: LogLevel; maxEntries?: number; logFilePath?: string | null }) {
    super();
    this.setMaxListeners(100);
    this.level = options?.level ?? 'info';
    this.maxEntries = Math.max(100, options?.maxEntries ?? 2000);
    if (options?.logFilePath) {
      this.enableFileLogging(options.logFilePath);
    }
  }

  public enableFileLogging(filePath: string): void {
    try {
      const dir = path.dirname(filePath);
      fs.mkdirSync(dir, { recursive: true, mode: 0o750 });
      this.fileStream?.end();
      this.logFilePath = filePath;
      this.fileStream = fs.createWriteStream(filePath, { flags: 'a', mode: 0o640 });
      this.fileStream.on('error', () => {
        this.fileStream = null;
      });
    } catch {
      this.fileStream = null;
    }
  }

  public setLevel(level: LogLevel): void {
    if (LEVEL_WEIGHT[level] === undefined) return;
    const prev = this.level;
    this.level = level;
    if (prev !== level) {
      this.info('logger', `Log level changed from '${prev}' to '${level}'`, { previous: prev, current: level });
    }
  }

  public getLevel(): LogLevel {
    return this.level;
  }

  public getLogFilePath(): string | null {
    return this.logFilePath;
  }

  public getEntries(filter?: {
    level?: LogLevel;
    component?: string;
    search?: string;
    limit?: number;
    sinceId?: number;
  }): LogEntry[] {
    let list = this.buffer;
    if (filter?.sinceId) {
      list = list.filter((e) => e.id > filter.sinceId!);
    }
    if (filter?.level) {
      const minW = LEVEL_WEIGHT[filter.level];
      list = list.filter((e) => LEVEL_WEIGHT[e.level] >= minW);
    }
    if (filter?.component) {
      const comp = filter.component.toLowerCase();
      list = list.filter((e) => e.component.toLowerCase().includes(comp));
    }
    if (filter?.search) {
      const q = filter.search.toLowerCase();
      list = list.filter((e) => {
        if (e.message.toLowerCase().includes(q) || e.component.toLowerCase().includes(q)) {
          return true;
        }
        if (e.meta) {
          return JSON.stringify(e.meta).toLowerCase().includes(q);
        }
        return false;
      });
    }
    if (filter?.limit && filter.limit > 0 && list.length > filter.limit) {
      return list.slice(list.length - filter.limit);
    }
    return list;
  }

  public clearBuffer(): void {
    this.buffer = [];
    this.info('logger', 'In-memory log buffer cleared by user');
  }

  public log(level: LogLevel, component: string, message: string, meta?: Record<string, unknown>): LogEntry | null {
    if (LEVEL_WEIGHT[level] < LEVEL_WEIGHT[this.level]) {
      return null;
    }

    const sanitizedMeta = meta ? (redactMeta(meta) as Record<string, unknown>) : undefined;
    const entry: LogEntry = {
      id: this.nextId++,
      timestamp: new Date().toISOString(),
      level,
      component,
      message,
      ...(sanitizedMeta && Object.keys(sanitizedMeta).length > 0 ? { meta: sanitizedMeta } : {}),
    };

    this.buffer.push(entry);
    if (this.buffer.length > this.maxEntries) {
      this.buffer.splice(0, this.buffer.length - this.maxEntries);
    }

    const metaSuffix = entry.meta ? ` ${JSON.stringify(entry.meta)}` : '';
    const line = `[${entry.timestamp}] [${level.toUpperCase().padEnd(5, ' ')}] [${component}] ${message}${metaSuffix}`;
    if (level === 'error') {
      process.stderr.write(`${line}\n`);
    } else {
      process.stdout.write(`${line}\n`);
    }

    if (this.fileStream) {
      try {
        this.fileStream.write(`${JSON.stringify(entry)}\n`);
      } catch {
        // Ignore file write errors to keep bridge responsive
      }
    }

    this.emit('entry', entry);
    return entry;
  }

  public debug(component: string, message: string, meta?: Record<string, unknown>): LogEntry | null {
    return this.log('debug', component, message, meta);
  }

  public info(component: string, message: string, meta?: Record<string, unknown>): LogEntry | null {
    return this.log('info', component, message, meta);
  }

  public warn(component: string, message: string, meta?: Record<string, unknown>): LogEntry | null {
    return this.log('warn', component, message, meta);
  }

  public error(component: string, message: string, meta?: Record<string, unknown>): LogEntry | null {
    return this.log('error', component, message, meta);
  }

  public close(): void {
    this.fileStream?.end();
    this.fileStream = null;
  }
}
__FAH_MATTER_EOF_SRC_LOGGER_TS__
  cat <<'__FAH_MATTER_EOF_SRC_CONFIG_TS__' >"${APP_DIR}/src/config.ts"
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import type { LogLevel } from './logger.js';

export type MatterDeviceType =
  | 'light'
  | 'dimmable_light'
  | 'outlet'
  | 'switch'
  | 'pump'
  | 'fan'
  | 'window_covering'
  | 'thermostat'
  | 'contact_sensor'
  | 'temperature_sensor'
  | 'occupancy_sensor'
  | 'illuminance_sensor'
  | 'excluded';

export const ALL_MATTER_DEVICE_TYPES: readonly MatterDeviceType[] = [
  'light',
  'dimmable_light',
  'outlet',
  'switch',
  'pump',
  'fan',
  'window_covering',
  'thermostat',
  'contact_sensor',
  'temperature_sensor',
  'occupancy_sensor',
  'illuminance_sensor',
  'excluded',
] as const;

export interface DeviceOverride {
  matterType?: MatterDeviceType;
  customName?: string;
  customRoom?: string;
  customGroup?: string;
  ungrouped?: boolean;
  invertPosition?: boolean;
  invertContact?: boolean;
  notes?: string;
}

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

export interface MatterBridgeConfig {
  port: number;
  passcode: number;
  discriminator: number;
  bridgeName: string;
  vendorName: string;
  productName: string;
  vendorId: number;
  productId: number;
  serialNumber: string;
  storagePath: string;
  networkInterface: string;
}

export interface WebConfig {
  host: string;
  port: number;
}

export interface LoggingConfig {
  level: LogLevel;
  maxMemoryEntries: number;
  logFilePath: string;
}

export interface McpTokenRecord {
  id: string;
  name: string;
  tokenHash: string;
  tokenPrefix: string;
  tokenValue: string;
  createdAt: string;
  lastUsedAt: string | null;
  requestCount: number;
  revokedAt: string | null;
}

export interface McpConfig {
  enabled: boolean;
  requireAuth: boolean;
  tokens: McpTokenRecord[];
}

export interface AppConfig {
  version: number;
  sysap: SysApConfig;
  matter: MatterBridgeConfig;
  web: WebConfig;
  logging: LoggingConfig;
  mcp: McpConfig;
  overrides: Record<string, DeviceOverride>;
}

const INVALID_MATTER_PASSCODES = new Set([
  0,
  11111111,
  22222222,
  33333333,
  44444444,
  55555555,
  66666666,
  77777777,
  88888888,
  99999999,
  12345678,
  87654321,
]);

export function generateValidMatterPasscode(): number {
  for (let i = 0; i < 100; i++) {
    const candidate = crypto.randomInt(1, 99999999);
    if (!INVALID_MATTER_PASSCODES.has(candidate)) {
      return candidate;
    }
  }
  return 20202027;
}

export function isValidMatterPasscode(passcode: number): boolean {
  return (
    Number.isInteger(passcode) &&
    passcode >= 1 &&
    passcode <= 99999998 &&
    !INVALID_MATTER_PASSCODES.has(passcode)
  );
}

export function generateDiscriminator(): number {
  return crypto.randomInt(0, 4096);
}

export function generateSerialNumber(): string {
  return `FAH-${crypto.randomBytes(4).toString('hex').toUpperCase()}`;
}

export function hashMcpToken(rawToken: string): string {
  return crypto.createHash('sha256').update(rawToken, 'utf-8').digest('hex');
}

export function createMcpTokenRecord(name: string): McpTokenRecord {
  const tokenValue = `fah_mcp_${crypto.randomBytes(24).toString('base64url')}`;
  return {
    id: `tok_${crypto.randomBytes(6).toString('hex')}`,
    name: name.trim().slice(0, 64) || 'AI Client',
    tokenHash: hashMcpToken(tokenValue),
    tokenPrefix: tokenValue.slice(0, 14),
    tokenValue,
    createdAt: new Date().toISOString(),
    lastUsedAt: null,
    requestCount: 0,
    revokedAt: null,
  };
}

export function createDefaultConfig(dataDir: string): AppConfig {
  const envPort = Number.parseInt(process.env.WEB_PORT ?? '8080', 10);
  const envMatterPort = Number.parseInt(process.env.MATTER_PORT ?? '5540', 10);
  const envLogLevel = (process.env.LOG_LEVEL ?? 'info') as LogLevel;

  return {
    version: 1,
    sysap: {
      host: process.env.SYSAP_HOST ?? '',
      protocol: process.env.SYSAP_PROTOCOL === 'https' ? 'https' : 'http',
      port: Number.parseInt(process.env.SYSAP_PORT ?? (process.env.SYSAP_PROTOCOL === 'https' ? '443' : '80'), 10),
      username: process.env.SYSAP_USERNAME ?? '',
      password: process.env.SYSAP_PASSWORD ?? '',
      sysapUuid: process.env.SYSAP_UUID ?? '00000000-0000-0000-0000-000000000000',
      rejectUnauthorized: process.env.SYSAP_TLS_VERIFY === '1',
      pollFallbackSeconds: 300,
    },
    matter: {
      port: Number.isFinite(envMatterPort) ? envMatterPort : 5540,
      passcode: generateValidMatterPasscode(),
      discriminator: generateDiscriminator(),
      bridgeName: 'free@home Matter Bridge',
      vendorName: 'free@home Open Bridge',
      productName: 'free@home Matter Bridge',
      vendorId: 0xfff1,
      productId: 0x8001,
      serialNumber: generateSerialNumber(),
      storagePath: process.env.MATTER_STORAGE_PATH ?? path.join(dataDir, 'matter'),
      networkInterface: process.env.MATTER_INTERFACE ?? '',
    },
    web: {
      host: process.env.WEB_HOST ?? '0.0.0.0',
      port: Number.isFinite(envPort) ? envPort : 8080,
    },
    logging: {
      level: ['debug', 'info', 'warn', 'error'].includes(envLogLevel) ? envLogLevel : 'info',
      maxMemoryEntries: 2000,
      logFilePath: process.env.LOG_FILE ?? path.join(dataDir, 'bridge.jsonl'),
    },
    mcp: {
      enabled: true,
      requireAuth: true,
      tokens: [createMcpTokenRecord('Default AI Client')],
    },
    overrides: {},
  };
}

export class ConfigStore {
  public readonly configPath: string;
  public readonly dataDir: string;
  private config: AppConfig;

  constructor(options?: { configPath?: string; dataDir?: string }) {
    this.dataDir = path.resolve(
      options?.dataDir ?? process.env.DATA_DIR ?? path.join(process.cwd(), 'data'),
    );
    this.configPath = path.resolve(
      options?.configPath ?? process.env.CONFIG_PATH ?? path.join(this.dataDir, 'config.json'),
    );
    this.config = this.loadOrInitialize();
  }

  private loadOrInitialize(): AppConfig {
    const defaults = createDefaultConfig(this.dataDir);
    if (!fs.existsSync(this.configPath)) {
      this.config = defaults;
      this.save();
      return this.config;
    }

    const raw = fs.readFileSync(this.configPath, 'utf-8');
    const parsed = JSON.parse(raw) as Partial<AppConfig>;

    const merged: AppConfig = {
      version: parsed.version ?? defaults.version,
      sysap: {
        ...defaults.sysap,
        ...(parsed.sysap ?? {}),
      },
      matter: {
        ...defaults.matter,
        ...(parsed.matter ?? {}),
      },
      web: {
        ...defaults.web,
        ...(parsed.web ?? {}),
      },
      logging: {
        ...defaults.logging,
        ...(parsed.logging ?? {}),
      },
      mcp: parsed.mcp
        ? {
            enabled: parsed.mcp.enabled !== false,
            requireAuth: parsed.mcp.requireAuth !== false,
            tokens: Array.isArray(parsed.mcp.tokens) ? parsed.mcp.tokens : [],
          }
        : defaults.mcp,
      overrides: { ...(parsed.overrides ?? {}) },
    };

    const needsInitialMcpSave = !parsed.mcp;

    if (!isValidMatterPasscode(merged.matter.passcode)) {
      merged.matter.passcode = generateValidMatterPasscode();
    }
    if (!Number.isInteger(merged.matter.discriminator) || merged.matter.discriminator < 0 || merged.matter.discriminator > 4095) {
      merged.matter.discriminator = generateDiscriminator();
    }
    if (!merged.matter.serialNumber) {
      merged.matter.serialNumber = generateSerialNumber();
    }

    if (needsInitialMcpSave) {
      this.config = merged;
      this.save();
    }

    return merged;
  }

  public get(): AppConfig {
    return structuredClone(this.config);
  }

  public getPublic(): Omit<AppConfig, 'sysap' | 'mcp'> & {
    sysap: Omit<SysApConfig, 'password'> & { hasPassword: boolean };
    mcp: { enabled: boolean; requireAuth: boolean; activeTokenCount: number; totalTokenCount: number };
  } {
    const clone = structuredClone(this.config);
    const { password, ...restSysAp } = clone.sysap;
    const { mcp, ...restAll } = clone;
    return {
      ...restAll,
      sysap: {
        ...restSysAp,
        hasPassword: Boolean(password),
      },
      mcp: {
        enabled: mcp.enabled,
        requireAuth: mcp.requireAuth,
        activeTokenCount: mcp.tokens.filter((t) => !t.revokedAt).length,
        totalTokenCount: mcp.tokens.length,
      },
    };
  }

  public updateMcpSettings(patch: Partial<Pick<McpConfig, 'enabled' | 'requireAuth'>>): McpConfig {
    if (patch.enabled !== undefined) this.config.mcp.enabled = Boolean(patch.enabled);
    if (patch.requireAuth !== undefined) this.config.mcp.requireAuth = Boolean(patch.requireAuth);
    this.save();
    return structuredClone(this.config.mcp);
  }

  public createMcpToken(name: string): McpTokenRecord {
    const rec = createMcpTokenRecord(name);
    this.config.mcp.tokens.unshift(rec);
    this.save();
    return structuredClone(rec);
  }

  public revokeMcpToken(id: string): McpTokenRecord | null {
    const target = this.config.mcp.tokens.find((t) => t.id === id);
    if (!target) return null;
    if (!target.revokedAt) {
      target.revokedAt = new Date().toISOString();
      this.save();
    }
    return structuredClone(target);
  }

  public rotateMcpToken(id: string): McpTokenRecord | null {
    const target = this.config.mcp.tokens.find((t) => t.id === id);
    if (!target) return null;
    if (!target.revokedAt) {
      target.revokedAt = new Date().toISOString();
    }
    const replacement = createMcpTokenRecord(target.name);
    this.config.mcp.tokens.unshift(replacement);
    this.save();
    return structuredClone(replacement);
  }

  public deleteMcpToken(id: string): boolean {
    const idx = this.config.mcp.tokens.findIndex((t) => t.id === id);
    if (idx === -1) return false;
    this.config.mcp.tokens.splice(idx, 1);
    this.save();
    return true;
  }

  public verifyMcpToken(rawToken: string): McpTokenRecord | null {
    const trimmed = rawToken.trim();
    if (!trimmed) return null;
    const candidateBuf = Buffer.from(hashMcpToken(trimmed), 'hex');
    for (const rec of this.config.mcp.tokens) {
      if (rec.revokedAt) continue;
      const expectedBuf = Buffer.from(rec.tokenHash, 'hex');
      if (candidateBuf.length === expectedBuf.length && crypto.timingSafeEqual(candidateBuf, expectedBuf)) {
        rec.lastUsedAt = new Date().toISOString();
        rec.requestCount = (rec.requestCount || 0) + 1;
        this.save();
        return structuredClone(rec);
      }
    }
    return null;
  }

  public updateSysAp(patch: Partial<SysApConfig>): AppConfig {
    const next = { ...this.config.sysap };
    if (patch.host !== undefined) next.host = patch.host.trim().replace(/^https?:\/\//i, '').replace(/\/+$/, '');
    if (patch.protocol !== undefined && (patch.protocol === 'http' || patch.protocol === 'https')) {
      next.protocol = patch.protocol;
    }
    if (patch.port !== undefined && Number.isInteger(patch.port) && patch.port >= 1 && patch.port <= 65535) {
      next.port = patch.port;
    }
    if (patch.username !== undefined) next.username = patch.username.trim();
    if (patch.password !== undefined && patch.password !== '') {
      next.password = patch.password;
    }
    if (patch.sysapUuid !== undefined && patch.sysapUuid.trim() !== '') {
      next.sysapUuid = patch.sysapUuid.trim();
    }
    if (patch.rejectUnauthorized !== undefined) {
      next.rejectUnauthorized = Boolean(patch.rejectUnauthorized);
    }
    if (
      patch.pollFallbackSeconds !== undefined &&
      Number.isInteger(patch.pollFallbackSeconds) &&
      patch.pollFallbackSeconds >= 15 &&
      patch.pollFallbackSeconds <= 86400
    ) {
      next.pollFallbackSeconds = patch.pollFallbackSeconds;
    }
    this.config.sysap = next;
    this.save();
    return this.get();
  }

  public updateMatter(patch: Partial<Pick<MatterBridgeConfig, 'bridgeName' | 'port' | 'passcode' | 'discriminator' | 'networkInterface'>>): AppConfig {
    const next = { ...this.config.matter };
    if (patch.bridgeName !== undefined && patch.bridgeName.trim()) {
      next.bridgeName = patch.bridgeName.trim().slice(0, 32);
    }
    if (patch.port !== undefined && Number.isInteger(patch.port) && patch.port >= 1024 && patch.port <= 65535) {
      next.port = patch.port;
    }
    if (patch.passcode !== undefined) {
      if (!isValidMatterPasscode(patch.passcode)) {
        throw new Error(`Invalid Matter passcode: ${patch.passcode}`);
      }
      next.passcode = patch.passcode;
    }
    if (patch.discriminator !== undefined) {
      if (!Number.isInteger(patch.discriminator) || patch.discriminator < 0 || patch.discriminator > 4095) {
        throw new Error(`Invalid Matter discriminator: ${patch.discriminator}`);
      }
      next.discriminator = patch.discriminator;
    }
    if (patch.networkInterface !== undefined) {
      next.networkInterface = patch.networkInterface.trim();
    }
    this.config.matter = next;
    this.save();
    return this.get();
  }

  public updateLogging(patch: Partial<LoggingConfig>): AppConfig {
    if (patch.level && ['debug', 'info', 'warn', 'error'].includes(patch.level)) {
      this.config.logging.level = patch.level;
    }
    this.save();
    return this.get();
  }

  public setDeviceOverride(channelKey: string, override: DeviceOverride | null): AppConfig {
    if (!override) {
      delete this.config.overrides[channelKey];
      this.save();
      return this.get();
    }

    const clean: DeviceOverride = {};
    if (override.matterType !== undefined) {
      if (!ALL_MATTER_DEVICE_TYPES.includes(override.matterType)) {
        throw new Error(`Unsupported Matter device type: ${override.matterType}`);
      }
      clean.matterType = override.matterType;
    }
    if (override.customName !== undefined && override.customName.trim() !== '') {
      clean.customName = override.customName.trim().slice(0, 64);
    }
    if (override.customRoom !== undefined && override.customRoom.trim() !== '') {
      clean.customRoom = override.customRoom.trim().slice(0, 48);
    }
    if (override.customGroup !== undefined && override.customGroup.trim() !== '') {
      clean.customGroup = override.customGroup.trim().slice(0, 64);
    }
    if (override.ungrouped) {
      clean.ungrouped = true;
      delete clean.customGroup;
    }
    if (override.invertPosition !== undefined) {
      clean.invertPosition = Boolean(override.invertPosition);
    }
    if (override.invertContact !== undefined) {
      clean.invertContact = Boolean(override.invertContact);
    }
    if (override.notes !== undefined && override.notes.trim() !== '') {
      clean.notes = override.notes.trim().slice(0, 200);
    }

    if (Object.keys(clean).length === 0) {
      delete this.config.overrides[channelKey];
    } else {
      this.config.overrides[channelKey] = clean;
    }

    this.save();
    return this.get();
  }

  public setDeviceOverridesBatch(
    updates: Array<{ channelKey: string; override: DeviceOverride | null }>,
  ): AppConfig {
    for (const { channelKey, override } of updates) {
      if (!channelKey) continue;
      if (!override) {
        delete this.config.overrides[channelKey];
        continue;
      }
      const clean: DeviceOverride = {};
      if (override.matterType !== undefined) {
        if (!ALL_MATTER_DEVICE_TYPES.includes(override.matterType)) {
          throw new Error(`Unsupported Matter device type: ${override.matterType}`);
        }
        clean.matterType = override.matterType;
      }
      if (override.customName !== undefined && override.customName.trim() !== '') {
        clean.customName = override.customName.trim().slice(0, 64);
      }
      if (override.customRoom !== undefined && override.customRoom.trim() !== '') {
        clean.customRoom = override.customRoom.trim().slice(0, 48);
      }
      if (override.customGroup !== undefined && override.customGroup.trim() !== '') {
        clean.customGroup = override.customGroup.trim().slice(0, 64);
      }
      if (override.ungrouped) {
        clean.ungrouped = true;
        delete clean.customGroup;
      }
      if (override.invertPosition !== undefined) {
        clean.invertPosition = Boolean(override.invertPosition);
      }
      if (override.invertContact !== undefined) {
        clean.invertContact = Boolean(override.invertContact);
      }
      if (override.notes !== undefined && override.notes.trim() !== '') {
        clean.notes = override.notes.trim().slice(0, 200);
      }
      if (Object.keys(clean).length === 0) {
        delete this.config.overrides[channelKey];
      } else {
        this.config.overrides[channelKey] = clean;
      }
    }
    this.save();
    return this.get();
  }

  public save(): void {
    const dir = path.dirname(this.configPath);
    fs.mkdirSync(dir, { recursive: true, mode: 0o750 });
    const tmp = `${this.configPath}.tmp.${process.pid}`;
    fs.writeFileSync(tmp, `${JSON.stringify(this.config, null, 2)}\n`, { mode: 0o600 });
    fs.renameSync(tmp, this.configPath);
  }
}
__FAH_MATTER_EOF_SRC_CONFIG_TS__
  cat <<'__FAH_MATTER_EOF_SRC_FLOORPLAN_STORE_TS__' >"${APP_DIR}/src/floorplan/store.ts"
import fs from 'node:fs';
import path from 'node:path';

export type FloorplanPoint = [number, number];

export interface FloorplanDimLine {
  x1: number;
  y1: number;
  x2: number;
  y2: number;
  text: string;
}

export interface FloorplanRoom {
  id: string;
  defaultRoom: string;
  archLabel?: string;
  dimsLabel?: string;
  areaM2: number;
  points: FloorplanPoint[];
  labelPos: [number, number];
  pinsBox: { x: number; y: number; w: number; h: number };
  dimLines?: FloorplanDimLine[];
}

export type WallKind = 'outer' | 'inner' | 'window' | 'door' | 'stair' | 'railing' | 'dashed' | 'fixture';

export interface FloorplanWallSegment {
  x1: number;
  y1: number;
  x2: number;
  y2: number;
  kind?: WallKind;
}

export interface FloorplanWallPoly {
  points: FloorplanPoint[];
  closed?: boolean;
  kind?: WallKind | 'shaft' | 'void';
}

export interface FloorplanTextNote {
  x: number;
  y: number;
  text: string;
  kind?: 'note' | 'void';
}

export interface FloorplanLevel {
  id: string;
  name: string;
  short: string;
  elevationMeters: number;
  elevation: string;
  zIndex: number;
  rooms: FloorplanRoom[];
  wallSegments?: FloorplanWallSegment[];
  wallPolys?: FloorplanWallPoly[];
  textNotes?: FloorplanTextNote[];
  useBuiltInArch?: 'gf' | 'uf';
}

export interface FloorplanBounds {
  minX: number;
  minY: number;
  maxX: number;
  maxY: number;
  widthCm: number;
  heightCm: number;
}

export interface FloorplanDocument {
  version: 1;
  source: 'builtin' | 'dxf' | 'svg' | 'json';
  sourceFileName?: string;
  updatedAt: string;
  units: 'cm';
  bounds: FloorplanBounds;
  roomBindings: Record<string, string>;
  floors: FloorplanLevel[];
}

export function formatElevation(meters: number): string {
  const n = Number.isFinite(meters) ? meters : 0;
  const sign = n >= 0 ? '+' : '';
  return `${sign}${n.toFixed(1)} m`;
}

export function createBuiltinFloorplan(): FloorplanDocument {
  return {
    version: 1,
    source: 'builtin',
    sourceFileName: 'Sample Blueprint (800 × 600 cm)',
    updatedAt: new Date().toISOString(),
    units: 'cm',
    bounds: {
      minX: 0,
      minY: 0,
      maxX: 800,
      maxY: 600,
      widthCm: 800,
      heightCm: 600,
    },
    roomBindings: {
      living_room: 'Living Room',
      kitchen: 'Kitchen',
      hallway: 'Hallway',
      bathroom: 'Bathroom',
      bedroom: 'Bedroom',
      office: 'Office',
      landing: 'Landing',
    },
    floors: [
      {
        id: 'gf',
        name: 'Ground Floor',
        short: 'GF',
        elevationMeters: 0.0,
        elevation: '+0.0 m',
        zIndex: 0,
        useBuiltInArch: 'gf',
        rooms: [
          {
            id: 'living_room',
            defaultRoom: 'Living Room',
            archLabel: 'Living Room',
            dimsLabel: '420 × 330 cm',
            areaM2: 13.9,
            points: [
              [30, 30],
              [450, 30],
              [450, 360],
              [30, 360],
            ],
            labelPos: [240, 155],
            pinsBox: { x: 46, y: 185, w: 388, h: 155 },
            dimLines: [
              { x1: 30, y1: 344, x2: 450, y2: 344, text: '420' },
              { x1: 46, y1: 30, x2: 46, y2: 360, text: '330' },
            ],
          },
          {
            id: 'kitchen',
            defaultRoom: 'Kitchen',
            archLabel: 'Kitchen',
            dimsLabel: '308 × 330 cm',
            areaM2: 10.2,
            points: [
              [462, 30],
              [770, 30],
              [770, 360],
              [462, 360],
            ],
            labelPos: [616, 155],
            pinsBox: { x: 478, y: 185, w: 276, h: 155 },
            dimLines: [
              { x1: 462, y1: 344, x2: 770, y2: 344, text: '308' },
              { x1: 754, y1: 30, x2: 754, y2: 360, text: '330' },
            ],
          },
          {
            id: 'hallway',
            defaultRoom: 'Hallway',
            archLabel: 'Hallway',
            dimsLabel: '510 × 198 cm',
            areaM2: 10.1,
            points: [
              [30, 372],
              [540, 372],
              [540, 570],
              [30, 570],
            ],
            labelPos: [285, 446],
            pinsBox: { x: 46, y: 474, w: 478, h: 80 },
            dimLines: [
              { x1: 30, y1: 554, x2: 540, y2: 554, text: '510' },
              { x1: 46, y1: 372, x2: 46, y2: 570, text: '198' },
            ],
          },
          {
            id: 'bathroom',
            defaultRoom: 'Bathroom',
            archLabel: 'Bathroom',
            dimsLabel: '218 × 198 cm',
            areaM2: 4.3,
            points: [
              [552, 372],
              [770, 372],
              [770, 570],
              [552, 570],
            ],
            labelPos: [661, 446],
            pinsBox: { x: 566, y: 474, w: 190, h: 80 },
            dimLines: [{ x1: 552, y1: 554, x2: 770, y2: 554, text: '218' }],
          },
        ],
      },
      {
        id: 'uf',
        name: 'Upper Floor',
        short: 'UF',
        elevationMeters: 3.0,
        elevation: '+3.0 m',
        zIndex: 1,
        useBuiltInArch: 'uf',
        rooms: [
          {
            id: 'bedroom',
            defaultRoom: 'Bedroom',
            archLabel: 'Bedroom',
            dimsLabel: '420 × 330 cm',
            areaM2: 13.9,
            points: [
              [30, 30],
              [450, 30],
              [450, 360],
              [30, 360],
            ],
            labelPos: [240, 155],
            pinsBox: { x: 46, y: 185, w: 388, h: 155 },
            dimLines: [
              { x1: 30, y1: 344, x2: 450, y2: 344, text: '420' },
              { x1: 46, y1: 30, x2: 46, y2: 360, text: '330' },
            ],
          },
          {
            id: 'office',
            defaultRoom: 'Office',
            archLabel: 'Office',
            dimsLabel: '308 × 330 cm',
            areaM2: 10.2,
            points: [
              [462, 30],
              [770, 30],
              [770, 360],
              [462, 360],
            ],
            labelPos: [616, 155],
            pinsBox: { x: 478, y: 185, w: 276, h: 155 },
            dimLines: [
              { x1: 462, y1: 344, x2: 770, y2: 344, text: '308' },
              { x1: 754, y1: 30, x2: 754, y2: 360, text: '330' },
            ],
          },
          {
            id: 'landing',
            defaultRoom: 'Landing',
            archLabel: 'Landing',
            dimsLabel: '740 × 198 cm',
            areaM2: 14.7,
            points: [
              [30, 372],
              [770, 372],
              [770, 570],
              [30, 570],
            ],
            labelPos: [400, 446],
            pinsBox: { x: 46, y: 474, w: 708, h: 80 },
            dimLines: [{ x1: 30, y1: 554, x2: 770, y2: 554, text: '740' }],
          },
        ],
      },
    ],
  };
}

export function validateFloorplanDocument(raw: unknown): FloorplanDocument {
  if (!raw || typeof raw !== 'object') {
    throw new Error('Floorplan payload must be a JSON object');
  }
  const obj = raw as Partial<FloorplanDocument>;
  if (!Array.isArray(obj.floors) || obj.floors.length === 0) {
    throw new Error('Floorplan must contain at least one floor');
  }
  if (obj.floors.length > 20) {
    throw new Error('Floorplan cannot exceed 20 floors');
  }

  let minX = Infinity;
  let minY = Infinity;
  let maxX = -Infinity;
  let maxY = -Infinity;

  const trackPt = (p: FloorplanPoint) => {
    if (p[0] < minX) minX = p[0];
    if (p[1] < minY) minY = p[1];
    if (p[0] > maxX) maxX = p[0];
    if (p[1] > maxY) maxY = p[1];
  };

  const sanitizedFloors: FloorplanLevel[] = obj.floors.map((fl, fIdx) => {
    if (!fl || typeof fl !== 'object') {
      throw new Error(`Invalid floor at index ${fIdx}`);
    }
    const id = String(fl.id || `floor_${fIdx + 1}`)
      .replace(/[^a-zA-Z0-9_-]/g, '_')
      .slice(0, 48);
    const name = String(fl.name || `Floor ${fIdx + 1}`).trim().slice(0, 64) || `Floor ${fIdx + 1}`;
    const short =
      String(fl.short || name.slice(0, 3).toUpperCase())
        .trim()
        .slice(0, 8) || `F${fIdx + 1}`;
    const elevM = Number.isFinite(Number(fl.elevationMeters)) ? Number(fl.elevationMeters) : fIdx * 3;
    const roomsRaw = Array.isArray(fl.rooms) ? fl.rooms : [];
    const rooms: FloorplanRoom[] = roomsRaw.map((rm, rIdx) => {
      if (!rm || !Array.isArray(rm.points) || rm.points.length < 3) {
        throw new Error(`Room ${rIdx + 1} on "${name}" must have at least 3 polygon points`);
      }
      const pts: FloorplanPoint[] = rm.points.map((pt) => {
        const x = Number(pt[0]);
        const y = Number(pt[1]);
        if (!Number.isFinite(x) || !Number.isFinite(y)) {
          throw new Error(`Invalid coordinate in room "${rm.id || rIdx}"`);
        }
        const pair: FloorplanPoint = [Math.round(x * 10) / 10, Math.round(y * 10) / 10];
        trackPt(pair);
        return pair;
      });
      const rId = String(rm.id || `${id}_room_${rIdx + 1}`)
        .replace(/[^a-zA-Z0-9_-]/g, '_')
        .slice(0, 64);
      const defaultRoom = String(rm.defaultRoom || rm.archLabel || `Room ${rIdx + 1}`).trim().slice(0, 64);
      const labelPos: [number, number] =
        Array.isArray(rm.labelPos) && Number.isFinite(Number(rm.labelPos[0])) && Number.isFinite(Number(rm.labelPos[1]))
          ? [Number(rm.labelPos[0]), Number(rm.labelPos[1])]
          : pts[0];
      const pb = rm.pinsBox || { x: labelPos[0] - 60, y: labelPos[1] + 20, w: 120, h: 48 };
      return {
        id: rId,
        defaultRoom,
        archLabel: rm.archLabel ? String(rm.archLabel).slice(0, 64) : defaultRoom,
        dimsLabel: rm.dimsLabel ? String(rm.dimsLabel).slice(0, 64) : '',
        areaM2: Number.isFinite(Number(rm.areaM2)) ? Math.max(0, Math.round(Number(rm.areaM2) * 10) / 10) : 0,
        points: pts,
        labelPos,
        pinsBox: {
          x: Number(pb.x) || 0,
          y: Number(pb.y) || 0,
          w: Math.max(40, Number(pb.w) || 120),
          h: Math.max(24, Number(pb.h) || 48),
        },
        ...(Array.isArray(rm.dimLines) ? { dimLines: rm.dimLines.slice(0, 20) } : {}),
      };
    });

    const wallSegments = Array.isArray(fl.wallSegments)
      ? fl.wallSegments
          .filter((s) => s && Number.isFinite(s.x1) && Number.isFinite(s.y1) && Number.isFinite(s.x2) && Number.isFinite(s.y2))
          .slice(0, 4000)
          .map((s) => {
            trackPt([s.x1, s.y1]);
            trackPt([s.x2, s.y2]);
            return {
              x1: Math.round(s.x1 * 10) / 10,
              y1: Math.round(s.y1 * 10) / 10,
              x2: Math.round(s.x2 * 10) / 10,
              y2: Math.round(s.y2 * 10) / 10,
              kind: s.kind || 'inner',
            };
          })
      : undefined;

    const wallPolys = Array.isArray(fl.wallPolys)
      ? fl.wallPolys
          .filter((wp) => wp && Array.isArray(wp.points) && wp.points.length >= 2)
          .slice(0, 1500)
          .map((wp) => {
            const pts: FloorplanPoint[] = wp.points.map((p) => {
              const pair: FloorplanPoint = [Math.round(Number(p[0]) * 10) / 10, Math.round(Number(p[1]) * 10) / 10];
              trackPt(pair);
              return pair;
            });
            return {
              points: pts,
              closed: Boolean(wp.closed),
              kind: wp.kind || 'inner',
            };
          })
      : undefined;

    const textNotes = Array.isArray(fl.textNotes)
      ? fl.textNotes
          .filter((t) => t && typeof t.text === 'string' && Number.isFinite(t.x) && Number.isFinite(t.y))
          .slice(0, 300)
          .map((t) => ({
            x: Math.round(t.x * 10) / 10,
            y: Math.round(t.y * 10) / 10,
            text: t.text.trim().slice(0, 80),
            kind: t.kind || 'note',
          }))
      : undefined;

    return {
      id,
      name,
      short,
      elevationMeters: elevM,
      elevation: formatElevation(elevM),
      zIndex: fIdx,
      rooms,
      ...(wallSegments && wallSegments.length ? { wallSegments } : {}),
      ...(wallPolys && wallPolys.length ? { wallPolys } : {}),
      ...(textNotes && textNotes.length ? { textNotes } : {}),
      ...(fl.useBuiltInArch ? { useBuiltInArch: fl.useBuiltInArch } : {}),
    };
  });

  // Sort floors bottom-to-top by elevationMeters so 3D stacking is always coherent
  sanitizedFloors.sort((a, b) => a.elevationMeters - b.elevationMeters);
  sanitizedFloors.forEach((f, idx) => {
    f.zIndex = idx;
  });

  const bounds: FloorplanBounds =
    obj.bounds &&
    Number.isFinite(obj.bounds.minX) &&
    Number.isFinite(obj.bounds.maxX) &&
    obj.bounds.maxX > obj.bounds.minX
      ? {
          minX: Math.round(obj.bounds.minX * 10) / 10,
          minY: Math.round(obj.bounds.minY * 10) / 10,
          maxX: Math.round(obj.bounds.maxX * 10) / 10,
          maxY: Math.round(obj.bounds.maxY * 10) / 10,
          widthCm: Math.round((obj.bounds.widthCm || obj.bounds.maxX - obj.bounds.minX) * 10) / 10,
          heightCm: Math.round((obj.bounds.heightCm || obj.bounds.maxY - obj.bounds.minY) * 10) / 10,
        }
      : {
          minX: Number.isFinite(minX) ? Math.floor(minX) : 0,
          minY: Number.isFinite(minY) ? Math.floor(minY) : 0,
          maxX: Number.isFinite(maxX) ? Math.ceil(maxX) : 800,
          maxY: Number.isFinite(maxY) ? Math.ceil(maxY) : 600,
          widthCm: Number.isFinite(maxX - minX) ? Math.round(maxX - minX) : 800,
          heightCm: Number.isFinite(maxY - minY) ? Math.round(maxY - minY) : 600,
        };

  const roomBindings: Record<string, string> = {};
  const rawBindings = obj.roomBindings && typeof obj.roomBindings === 'object' ? obj.roomBindings : {};
  for (const fl of sanitizedFloors) {
    for (const rm of fl.rooms) {
      const bound = typeof rawBindings[rm.id] === 'string' && rawBindings[rm.id].trim()
        ? rawBindings[rm.id].trim().slice(0, 64)
        : rm.defaultRoom;
      roomBindings[rm.id] = bound;
    }
  }

  return {
    version: 1,
    source: obj.source === 'dxf' || obj.source === 'svg' || obj.source === 'json' ? obj.source : 'builtin',
    sourceFileName: obj.sourceFileName ? String(obj.sourceFileName).slice(0, 128) : undefined,
    updatedAt: new Date().toISOString(),
    units: 'cm',
    bounds,
    roomBindings,
    floors: sanitizedFloors,
  };
}

export class FloorplanStore {
  public readonly filePath: string;
  private customDoc: FloorplanDocument | null = null;
  private builtinDoc: FloorplanDocument;

  constructor(configDir: string) {
    this.filePath = path.join(configDir, 'floorplan.json');
    this.builtinDoc = createBuiltinFloorplan();
    this.loadFromDisk();
  }

  private loadFromDisk(): void {
    try {
      if (!fs.existsSync(this.filePath)) return;
      const raw = JSON.parse(fs.readFileSync(this.filePath, 'utf-8'));
      const validated = validateFloorplanDocument(raw);
      if (validated.source === 'builtin') {
        // Only room bindings were customized on top of the built-in blueprint
        this.builtinDoc = {
          ...createBuiltinFloorplan(),
          roomBindings: { ...createBuiltinFloorplan().roomBindings, ...validated.roomBindings },
          updatedAt: validated.updatedAt,
        };
        this.customDoc = null;
      } else {
        this.customDoc = validated;
      }
    } catch {
      this.customDoc = null;
    }
  }

  private writeToDisk(doc: FloorplanDocument): void {
    const dir = path.dirname(this.filePath);
    fs.mkdirSync(dir, { recursive: true });
    const tmp = `${this.filePath}.tmp`;
    fs.writeFileSync(tmp, JSON.stringify(doc, null, 2) + '\n', { mode: 0o600 });
    fs.renameSync(tmp, this.filePath);
  }

  public hasCustom(): boolean {
    return this.customDoc !== null;
  }

  public get(): FloorplanDocument {
    return structuredClone(this.customDoc ?? this.builtinDoc);
  }

  public save(doc: FloorplanDocument): FloorplanDocument {
    const validated = validateFloorplanDocument(doc);
    if (validated.source === 'builtin') {
      this.builtinDoc = validated;
      this.customDoc = null;
    } else {
      this.customDoc = validated;
    }
    this.writeToDisk(validated);
    return this.get();
  }

  public updateRoomBindings(bindings: Record<string, string>): FloorplanDocument {
    const current = this.get();
    const nextBindings = { ...current.roomBindings };
    for (const [slotId, roomName] of Object.entries(bindings)) {
      if (typeof roomName === 'string' && roomName.trim()) {
        nextBindings[slotId] = roomName.trim().slice(0, 64);
      }
    }
    current.roomBindings = nextBindings;
    current.updatedAt = new Date().toISOString();
    return this.save(current);
  }

  public resetToDefault(): FloorplanDocument {
    this.customDoc = null;
    this.builtinDoc = createBuiltinFloorplan();
    try {
      if (fs.existsSync(this.filePath)) fs.unlinkSync(this.filePath);
    } catch {
      // Ignore cleanup error
    }
    return this.get();
  }
}
__FAH_MATTER_EOF_SRC_FLOORPLAN_STORE_TS__
  cat <<'__FAH_MATTER_EOF_SRC_FLOORPLAN_CAD_TS__' >"${APP_DIR}/src/floorplan/cad.ts"
import {
  type FloorplanDocument,
  type FloorplanLevel,
  type FloorplanPoint,
  type FloorplanRoom,
  type FloorplanTextNote,
  type FloorplanWallPoly,
  type FloorplanWallSegment,
  type WallKind,
  formatElevation,
  validateFloorplanDocument,
} from './store.js';

export interface UploadedCadFile {
  name: string;
  content: string;
}

export interface CadParseOptions {
  splitMode?: 'auto' | 'layers' | 'sheets' | 'files' | 'single';
  unitScale?: 'auto' | 'mm' | 'cm' | 'm';
}

export interface CadParseDiagnostics {
  format: 'dxf' | 'svg' | 'json';
  detectedUnits: string;
  splitStrategy: string;
  floorCount: number;
  roomCount: number;
  wallCount: number;
  warnings: string[];
}

export interface CadParseResult {
  document: FloorplanDocument;
  diagnostics: CadParseDiagnostics;
}

interface RawPoly {
  layer: string;
  layout: string;
  points: FloorplanPoint[];
  closed: boolean;
}

interface RawLine {
  layer: string;
  layout: string;
  x1: number;
  y1: number;
  x2: number;
  y2: number;
}

interface RawText {
  layer: string;
  layout: string;
  x: number;
  y: number;
  text: string;
}

interface RawPageBucket {
  key: string;
  name: string;
  short: string;
  elevationMeters: number;
  orderHint: number;
  polys: RawPoly[];
  lines: RawLine[];
  texts: RawText[];
}

// ============================================================================
// Geometry helpers (Shoelace area, point-in-polygon, concave-safe label point)
// ============================================================================

function polygonAreaCm2(pts: FloorplanPoint[]): number {
  let sum = 0;
  for (let i = 0; i < pts.length; i++) {
    const [x1, y1] = pts[i];
    const [x2, y2] = pts[(i + 1) % pts.length];
    sum += x1 * y2 - x2 * y1;
  }
  return Math.abs(sum) / 2;
}

function pointInPolygon(x: number, y: number, pts: FloorplanPoint[]): boolean {
  let inside = false;
  for (let i = 0, j = pts.length - 1; i < pts.length; j = i++) {
    const [xi, yi] = pts[i];
    const [xj, yj] = pts[j];
    const intersect = yi > y !== yj > y && x < ((xj - xi) * (y - yi)) / (yj - yi + 1e-12) + xi;
    if (intersect) inside = !inside;
  }
  return inside;
}

function bboxOfPoints(pts: FloorplanPoint[]): { minX: number; minY: number; maxX: number; maxY: number; w: number; h: number } {
  let minX = Infinity;
  let minY = Infinity;
  let maxX = -Infinity;
  let maxY = -Infinity;
  for (const [x, y] of pts) {
    if (x < minX) minX = x;
    if (y < minY) minY = y;
    if (x > maxX) maxX = x;
    if (y > maxY) maxY = y;
  }
  return { minX, minY, maxX, maxY, w: maxX - minX, h: maxY - minY };
}

/**
 * Finds an interior label point and usable horizontal span inside even concave/L-shaped room polygons
 * by scanning horizontal slices across the bounding box and picking the widest interior span.
 */
function computeInteriorAnchorAndPinsBox(pts: FloorplanPoint[]): {
  labelPos: [number, number];
  pinsBox: { x: number; y: number; w: number; h: number };
} {
  const bb = bboxOfPoints(pts);
  const slices = 11;
  let bestCx = (bb.minX + bb.maxX) / 2;
  let bestCy = (bb.minY + bb.maxY) / 2;
  let bestSpanW = 0;
  let bestSpanMinX = bb.minX;
  let bestSpanMaxX = bb.maxX;

  for (let s = 1; s < slices; s++) {
    const y = bb.minY + (bb.h * s) / slices;
    const xs: number[] = [];
    for (let i = 0, j = pts.length - 1; i < pts.length; j = i++) {
      const [xi, yi] = pts[i];
      const [xj, yj] = pts[j];
      if ((yi <= y && yj > y) || (yj <= y && yi > y)) {
        xs.push(xi + ((y - yi) * (xj - xi)) / (yj - yi));
      }
    }
    xs.sort((a, b) => a - b);
    for (let k = 0; k + 1 < xs.length; k += 2) {
      const w = xs[k + 1] - xs[k];
      // Slight preference toward upper-middle slice so label sits nicely above pins
      const centerBonus = 1 - Math.abs(s / slices - 0.42) * 0.28;
      if (w * centerBonus > bestSpanW) {
        bestSpanW = w * centerBonus;
        bestSpanMinX = xs[k];
        bestSpanMaxX = xs[k + 1];
        bestCx = (xs[k] + xs[k + 1]) / 2;
        bestCy = y;
      }
    }
  }

  const padX = Math.min(18, (bestSpanMaxX - bestSpanMinX) * 0.08);
  const pinX = Math.round((bestSpanMinX + padX) * 10) / 10;
  const pinW = Math.max(60, Math.round((bestSpanMaxX - bestSpanMinX - padX * 2) * 10) / 10);
  const labelY = Math.round(Math.max(bb.minY + 26, bestCy - Math.min(24, bb.h * 0.1)) * 10) / 10;
  const pinY = Math.round(Math.min(bb.maxY - 34, labelY + 24) * 10) / 10;
  const pinH = Math.max(32, Math.round(Math.min(bb.maxY - pinY - 12, bb.h * 0.48) * 10) / 10);

  return {
    labelPos: [Math.round(bestCx * 10) / 10, labelY],
    pinsBox: { x: pinX, y: pinY, w: pinW, h: pinH },
  };
}

function dedupeClosePoints(pts: FloorplanPoint[], tol = 0.5): FloorplanPoint[] {
  const out: FloorplanPoint[] = [];
  for (const p of pts) {
    if (!out.length) {
      out.push(p);
      continue;
    }
    const prev = out[out.length - 1];
    if (Math.hypot(p[0] - prev[0], p[1] - prev[1]) > tol) {
      out.push(p);
    }
  }
  if (out.length > 2 && Math.hypot(out[0][0] - out[out.length - 1][0], out[0][1] - out[out.length - 1][1]) <= tol) {
    out.pop();
  }
  return out;
}

// ============================================================================
// Layer & Floor Naming Conventions (Specified 2D CAD Convention + Common Arch)
// ============================================================================

interface ParsedLayerFloor {
  floorKey: string;
  floorName: string;
  short: string;
  elevationMeters: number;
  orderHint: number;
  subLayer: string;
}

function guessElevationFromFloorName(name: string, fallbackIdx: number): { elev: number; order: number; short: string } {
  const low = name.toLowerCase();
  if (/(^|\b)(kg|ug|keller|basement|untergeschoss)/.test(low)) return { elev: -3.0, order: 0, short: 'KG' };
  if (/(^|\b)(eg|erdgeschoss|ground|gf|f0|l0|level.?0)/.test(low)) return { elev: 0.0, order: 1, short: 'EG' };
  const ogNum = low.match(/(?:og|obergeschoss|floor|level|etage|stock)[\s_-]*(\d+)/);
  if (ogNum) {
    const n = Number.parseInt(ogNum[1], 10);
    return { elev: n * 3.0, order: 1 + n, short: `OG${n}` };
  }
  if (/(^|\b)(og|obergeschoss|upper|first)/.test(low)) return { elev: 3.0, order: 2, short: 'OG' };
  if (/(^|\b)(gal|galerie|mezzanin|loft|dg|dachgeschoss|attic)/.test(low)) {
    return { elev: 5.5, order: 5, short: low.includes('dg') || low.includes('dach') ? 'DG' : 'GAL' };
  }
  return { elev: fallbackIdx * 3.0, order: 10 + fallbackIdx, short: name.slice(0, 3).toUpperCase() || `F${fallbackIdx + 1}` };
}

/**
 * Parses our specified DXF layer format:
 *   FLOOR_<Order>_<FloorName>_<Elev>m__<KIND>   (e.g. FLOOR_01_Erdgeschoss_6.0m__ROOMS)
 *   FLOOR_<FloorName>__<KIND>                   (e.g. FLOOR_Galerie__WALLS)
 * as well as common architectural prefixes:
 *   EG_ROOMS, OG_WALLS, GALERIE_ROOMS, 01_EG_WALLS, L1_ROOMS, PAGE2_WALLS
 */
function parseLayerFloorInfo(layerName: string): ParsedLayerFloor | null {
  const raw = layerName.trim();
  if (!raw || raw === '0' || raw.toLowerCase() === 'defpoints') return null;

  // 1. Specified format: FLOOR_[nn_]<Name>[_<elev>m]__<SUBLAYER>
  const spec = raw.match(/^FLOOR_(?:(\d+)_)?([A-Za-z0-9ÄÖÜäöüß-]+?)(?:_([+-]?\d+(?:\.\d+)?)m)?(?:__(.+))?$/i);
  if (spec) {
    const order = spec[1] ? Number.parseInt(spec[1], 10) : 10;
    const floorName = spec[2].replace(/-/g, ' ');
    const guess = guessElevationFromFloorName(floorName, order);
    const elev = spec[3] !== undefined ? Number.parseFloat(spec[3]) : guess.elev;
    const subLayer = (spec[4] || '').toUpperCase();
    return {
      floorKey: `floor:${floorName.toLowerCase()}`,
      floorName,
      short: guess.short,
      elevationMeters: elev,
      orderHint: spec[1] ? order : guess.order,
      subLayer,
    };
  }

  // 2. Common architectural prefix: EG_*, OG_*, OG1_*, DG_*, KG_*, UG_*, GAL_*, GALERIE_*, F1_*, L1_*, PAGE1_*, 01_EG_*
  const arch = raw.match(/^(?:(\d{1,2})[\s_-]+)?(KG|UG|EG|OG\d*|DG|GAL|GALERIE|GF|F\d+|L\d+|LEVEL\d+|PAGE\d+|FLOOR\d+)(?:[\s_:-]+(.*))?$/i);
  if (arch) {
    const token = arch[2].toUpperCase();
    const prettyMap: Record<string, string> = {
      KG: 'Kellergeschoss',
      UG: 'Untergeschoss',
      EG: 'Erdgeschoss',
      GF: 'Ground Floor',
      OG: 'Obergeschoss',
      DG: 'Dachgeschoss',
      GAL: 'Galerie',
      GALERIE: 'Galerie',
    };
    const floorName = prettyMap[token] || token;
    const orderFromNum = arch[1] ? Number.parseInt(arch[1], 10) : undefined;
    const guess = guessElevationFromFloorName(floorName, orderFromNum ?? 0);
    return {
      floorKey: `arch:${token.toLowerCase()}`,
      floorName,
      short: token.slice(0, 4),
      elevationMeters: guess.elev,
      orderHint: orderFromNum ?? guess.order,
      subLayer: (arch[3] || '').toUpperCase(),
    };
  }

  return null;
}

function classifyLayerKind(layerName: string): { isRoom: boolean; isIgnore: boolean; wallKind: WallKind | 'shaft' | 'void' } {
  const up = layerName.toUpperCase();
  if (/(DEFPOINTS|DIM|BEMASS|GRID|RASTER|FRAME|TITLE|SHEET|TEXT|LABEL|ANNOT|HATCH|FURN|MOEBEL)/.test(up)) {
    return { isRoom: false, isIgnore: /(DEFPOINTS|TITLE|FRAME|SHEET)/.test(up), wallKind: 'fixture' };
  }
  if (/(ROOM|RAUM|ZIMMER|ZONE|AREA|FLAECHE|SPACE)/.test(up)) {
    return { isRoom: true, isIgnore: false, wallKind: 'inner' };
  }
  if (/(OUTER|AUSSEN|EXTERIOR|AW\b|FACADE)/.test(up)) {
    return { isRoom: false, isIgnore: false, wallKind: 'outer' };
  }
  if (/(WINDOW|FENSTER|GLAZ|GLASS)/.test(up)) {
    return { isRoom: false, isIgnore: false, wallKind: 'window' };
  }
  if (/(DOOR|TUER|TÜR)/.test(up)) {
    return { isRoom: false, isIgnore: false, wallKind: 'door' };
  }
  if (/(STAIR|TREPPE|STIEGE)/.test(up)) {
    return { isRoom: false, isIgnore: false, wallKind: 'stair' };
  }
  if (/(RAIL|GELAENDER|GELÄNDER|BALUST)/.test(up)) {
    return { isRoom: false, isIgnore: false, wallKind: 'railing' };
  }
  if (/(SHAFT|SCHACHT|KAMIN|CHIMNEY)/.test(up)) {
    return { isRoom: false, isIgnore: false, wallKind: 'shaft' };
  }
  if (/(VOID|LUFTRAUM|OPEN|DASH)/.test(up)) {
    return { isRoom: false, isIgnore: false, wallKind: 'dashed' };
  }
  return { isRoom: false, isIgnore: false, wallKind: 'inner' };
}

function cleanDxfText(raw: string): string {
  return raw
    .replace(/\\P/gi, ' ')
    .replace(/\\~|\\S/g, ' ')
    .replace(/\{\\[^;]*;([^}]*)\}/g, '$1')
    .replace(/\\[A-Za-z][^;]*;/g, '')
    .replace(/[{}]/g, '')
    .replace(/%%c/gi, 'Ø')
    .replace(/%%d/gi, '°')
    .replace(/\s+/g, ' ')
    .trim();
}

// ============================================================================
// ASCII DXF Parser (R12 / R2000 / R2018+)
// ============================================================================

function parseSingleDxfText(content: string): {
  insUnits: number;
  polys: RawPoly[];
  lines: RawLine[];
  texts: RawText[];
} {
  if (content.startsWith('AutoCAD Binary DXF')) {
    throw new Error('Binary DXF is not supported. Please save/export as ASCII DXF (.dxf) from your CAD software.');
  }

  const rawLines = content.replace(/\r\n/g, '\n').replace(/\r/g, '\n').split('\n');
  const pairs: Array<[number, string]> = [];
  for (let i = 0; i + 1 < rawLines.length; i += 2) {
    const code = Number.parseInt(rawLines[i].trim(), 10);
    if (!Number.isNaN(code)) {
      pairs.push([code, rawLines[i + 1].trim()]);
    }
  }

  let insUnits = 0;
  const polys: RawPoly[] = [];
  const lines: RawLine[] = [];
  const texts: RawText[] = [];

  let section = '';
  let idx = 0;

  while (idx < pairs.length) {
    const [code, val] = pairs[idx];
    if (code === 0 && val === 'SECTION') {
      if (idx + 1 < pairs.length && pairs[idx + 1][0] === 2) {
        section = pairs[idx + 1][1].toUpperCase();
        idx += 2;
        continue;
      }
    }
    if (code === 0 && val === 'ENDSEC') {
      section = '';
      idx += 1;
      continue;
    }

    if (section === 'HEADER') {
      if (code === 9 && val === '$INSUNITS' && idx + 1 < pairs.length && pairs[idx + 1][0] === 70) {
        insUnits = Number.parseInt(pairs[idx + 1][1], 10) || 0;
        idx += 2;
        continue;
      }
      idx += 1;
      continue;
    }

    if (section === 'ENTITIES' && code === 0) {
      const entityType = val.toUpperCase();
      idx += 1;

      if (entityType === 'LWPOLYLINE') {
        let layer = '0';
        let layout = 'Model';
        let flags = 0;
        const pts: FloorplanPoint[] = [];
        let pendingX: number | null = null;
        while (idx < pairs.length && pairs[idx][0] !== 0) {
          const [c, v] = pairs[idx];
          if (c === 8) layer = v;
          else if (c === 410) layout = v;
          else if (c === 70) flags = Number.parseInt(v, 10) || 0;
          else if (c === 10) pendingX = Number.parseFloat(v);
          else if (c === 20 && pendingX !== null) {
            const y = Number.parseFloat(v);
            if (Number.isFinite(pendingX) && Number.isFinite(y)) pts.push([pendingX, y]);
            pendingX = null;
          }
          idx += 1;
        }
        if (pts.length >= 2) {
          const closed =
            (flags & 1) === 1 ||
            (pts.length >= 3 && Math.hypot(pts[0][0] - pts[pts.length - 1][0], pts[0][1] - pts[pts.length - 1][1]) < 1e-2);
          polys.push({ layer, layout, points: pts, closed });
        }
        continue;
      }

      if (entityType === 'POLYLINE') {
        let layer = '0';
        let layout = 'Model';
        let flags = 0;
        const pts: FloorplanPoint[] = [];
        while (idx < pairs.length && pairs[idx][0] !== 0) {
          const [c, v] = pairs[idx];
          if (c === 8) layer = v;
          else if (c === 410) layout = v;
          else if (c === 70) flags = Number.parseInt(v, 10) || 0;
          idx += 1;
        }
        while (idx < pairs.length) {
          const [c0, v0] = pairs[idx];
          if (c0 === 0 && v0.toUpperCase() === 'VERTEX') {
            idx += 1;
            let vx: number | null = null;
            let vy: number | null = null;
            while (idx < pairs.length && pairs[idx][0] !== 0) {
              const [c, v] = pairs[idx];
              if (c === 10) vx = Number.parseFloat(v);
              else if (c === 20) vy = Number.parseFloat(v);
              idx += 1;
            }
            if (vx !== null && vy !== null && Number.isFinite(vx) && Number.isFinite(vy)) {
              pts.push([vx, vy]);
            }
            continue;
          }
          if (c0 === 0 && v0.toUpperCase() === 'SEQEND') {
            idx += 1;
            while (idx < pairs.length && pairs[idx][0] !== 0) idx += 1;
            break;
          }
          break;
        }
        if (pts.length >= 2) {
          const closed =
            (flags & 1) === 1 ||
            (pts.length >= 3 && Math.hypot(pts[0][0] - pts[pts.length - 1][0], pts[0][1] - pts[pts.length - 1][1]) < 1e-2);
          polys.push({ layer, layout, points: pts, closed });
        }
        continue;
      }

      if (entityType === 'LINE') {
        let layer = '0';
        let layout = 'Model';
        let x1 = 0;
        let y1 = 0;
        let x2 = 0;
        let y2 = 0;
        let has1 = false;
        let has2 = false;
        while (idx < pairs.length && pairs[idx][0] !== 0) {
          const [c, v] = pairs[idx];
          if (c === 8) layer = v;
          else if (c === 410) layout = v;
          else if (c === 10) {
            x1 = Number.parseFloat(v);
            has1 = true;
          } else if (c === 20) y1 = Number.parseFloat(v);
          else if (c === 11) {
            x2 = Number.parseFloat(v);
            has2 = true;
          } else if (c === 21) y2 = Number.parseFloat(v);
          idx += 1;
        }
        if (has1 && has2 && Number.isFinite(x1) && Number.isFinite(y1) && Number.isFinite(x2) && Number.isFinite(y2)) {
          lines.push({ layer, layout, x1, y1, x2, y2 });
        }
        continue;
      }

      if (entityType === 'CIRCLE' || entityType === 'ARC') {
        let layer = '0';
        let layout = 'Model';
        let cx = 0;
        let cy = 0;
        let r = 0;
        let aStart = 0;
        let aEnd = 360;
        while (idx < pairs.length && pairs[idx][0] !== 0) {
          const [c, v] = pairs[idx];
          if (c === 8) layer = v;
          else if (c === 410) layout = v;
          else if (c === 10) cx = Number.parseFloat(v);
          else if (c === 20) cy = Number.parseFloat(v);
          else if (c === 40) r = Number.parseFloat(v);
          else if (c === 50) aStart = Number.parseFloat(v);
          else if (c === 51) aEnd = Number.parseFloat(v);
          idx += 1;
        }
        if (r > 0 && Number.isFinite(cx) && Number.isFinite(cy)) {
          const isCircle = entityType === 'CIRCLE';
          let sweep = isCircle ? 360 : aEnd - aStart;
          if (sweep <= 0) sweep += 360;
          const segs = isCircle ? 16 : Math.max(6, Math.round(sweep / 20));
          const pts: FloorplanPoint[] = [];
          for (let s = 0; s <= (isCircle ? segs - 1 : segs); s++) {
            const rad = ((aStart + (sweep * s) / segs) * Math.PI) / 180;
            pts.push([cx + r * Math.cos(rad), cy + r * Math.sin(rad)]);
          }
          polys.push({ layer, layout, points: pts, closed: isCircle });
        }
        continue;
      }

      if (entityType === 'TEXT' || entityType === 'MTEXT') {
        let layer = '0';
        let layout = 'Model';
        let x = 0;
        let y = 0;
        let text = '';
        let hasPos = false;
        while (idx < pairs.length && pairs[idx][0] !== 0) {
          const [c, v] = pairs[idx];
          if (c === 8) layer = v;
          else if (c === 410) layout = v;
          else if (c === 10) {
            x = Number.parseFloat(v);
            hasPos = true;
          } else if (c === 20) y = Number.parseFloat(v);
          else if (c === 3) text += v;
          else if (c === 1) text += v;
          idx += 1;
        }
        const cleaned = cleanDxfText(text);
        if (hasPos && cleaned) {
          texts.push({ layer, layout, x, y, text: cleaned });
        }
        continue;
      }

      // Skip other entity types cleanly
      while (idx < pairs.length && pairs[idx][0] !== 0) idx += 1;
      continue;
    }

    idx += 1;
  }

  return { insUnits, polys, lines, texts };
}

/**
 * Stitches connected LINE segments on a ROOMS layer into closed room polygons.
 */
function stitchLinesIntoPolygons(segs: RawLine[], tol = 1.5): FloorplanPoint[][] {
  if (segs.length < 3) return [];
  const used = new Array<boolean>(segs.length).fill(false);
  const loops: FloorplanPoint[][] = [];

  for (let i = 0; i < segs.length; i++) {
    if (used[i]) continue;
    used[i] = true;
    const chain: FloorplanPoint[] = [
      [segs[i].x1, segs[i].y1],
      [segs[i].x2, segs[i].y2],
    ];
    let progressed = true;
    while (progressed) {
      progressed = false;
      const tail = chain[chain.length - 1];
      if (chain.length >= 3 && Math.hypot(tail[0] - chain[0][0], tail[1] - chain[0][1]) <= tol) {
        chain.pop();
        loops.push(chain);
        break;
      }
      for (let j = 0; j < segs.length; j++) {
        if (used[j]) continue;
        const s = segs[j];
        if (Math.hypot(s.x1 - tail[0], s.y1 - tail[1]) <= tol) {
          used[j] = true;
          chain.push([s.x2, s.y2]);
          progressed = true;
          break;
        }
        if (Math.hypot(s.x2 - tail[0], s.y2 - tail[1]) <= tol) {
          used[j] = true;
          chain.push([s.x1, s.y1]);
          progressed = true;
          break;
        }
      }
    }
  }
  return loops;
}

/**
 * Detects spatially separated sheets (side-by-side or stacked pages) in a single Model-Space DXF.
 */
function splitBySpatialSheets(
  polys: RawPoly[],
  lines: RawLine[],
  texts: RawText[],
): RawPageBucket[] | null {
  type Item = { minX: number; minY: number; maxX: number; maxY: number; kind: 'poly' | 'line' | 'text'; idx: number };
  const items: Item[] = [];

  polys.forEach((p, idx) => {
    if (!p.points.length) return;
    const b = bboxOfPoints(p.points);
    items.push({ minX: b.minX, minY: b.minY, maxX: b.maxX, maxY: b.maxY, kind: 'poly', idx });
  });
  lines.forEach((l, idx) => {
    items.push({
      minX: Math.min(l.x1, l.x2),
      minY: Math.min(l.y1, l.y2),
      maxX: Math.max(l.x1, l.x2),
      maxY: Math.max(l.y1, l.y2),
      kind: 'line',
      idx,
    });
  });
  texts.forEach((t, idx) => {
    items.push({ minX: t.x, minY: t.y, maxX: t.x, maxY: t.y, kind: 'text', idx });
  });

  if (items.length < 4) return null;

  const globalMinX = Math.min(...items.map((i) => i.minX));
  const globalMaxX = Math.max(...items.map((i) => i.maxX));
  const globalMinY = Math.min(...items.map((i) => i.minY));
  const globalMaxY = Math.max(...items.map((i) => i.maxY));
  const spanX = globalMaxX - globalMinX;
  const spanY = globalMaxY - globalMinY;

  const findAxisCuts = (axis: 'x' | 'y', totalSpan: number): number[] => {
    if (totalSpan <= 0) return [];
    const intervals = items
      .map((i) => (axis === 'x' ? [i.minX, i.maxX] : [i.minY, i.maxY]))
      .sort((a, b) => a[0] - b[0]);
    const cuts: number[] = [];
    let curMax = intervals[0][1];
    const minGap = totalSpan * 0.08;
    for (let k = 1; k < intervals.length; k++) {
      if (intervals[k][0] - curMax > minGap) {
        cuts.push((curMax + intervals[k][0]) / 2);
      }
      if (intervals[k][1] > curMax) curMax = intervals[k][1];
    }
    return cuts;
  };

  const xCuts = findAxisCuts('x', spanX);
  const yCuts = findAxisCuts('y', spanY);
  if (xCuts.length === 0 && yCuts.length === 0) return null;

  const useX = xCuts.length >= yCuts.length;
  const cuts = useX ? xCuts : yCuts;
  const pageCount = cuts.length + 1;
  if (pageCount < 2 || pageCount > 12) return null;

  const buckets: RawPageBucket[] = Array.from({ length: pageCount }, (_, i) => ({
    key: `sheet_${i + 1}`,
    name: i === 0 ? 'Erdgeschoss' : i === 1 ? 'Obergeschoss' : i === 2 ? 'Galerie' : `Floor ${i + 1}`,
    short: i === 0 ? 'EG' : i === 1 ? 'OG' : i === 2 ? 'GAL' : `F${i + 1}`,
    elevationMeters: i * 3.0,
    orderHint: i,
    polys: [],
    lines: [],
    texts: [],
  }));

  const bucketIdxFor = (val: number): number => {
    for (let c = 0; c < cuts.length; c++) {
      if (val < cuts[c]) return c;
    }
    return cuts.length;
  };

  for (const it of items) {
    const mid = useX ? (it.minX + it.maxX) / 2 : (it.minY + it.maxY) / 2;
    const bIdx = bucketIdxFor(mid);
    if (it.kind === 'poly') buckets[bIdx].polys.push(polys[it.idx]);
    else if (it.kind === 'line') buckets[bIdx].lines.push(lines[it.idx]);
    else buckets[bIdx].texts.push(texts[it.idx]);
  }

  const nonEmpty = buckets.filter((b) => b.polys.length > 0 || b.lines.length > 0);
  if (nonEmpty.length < 2) return null;

  // Re-origin each separated sheet to (0, 0) so all pages align vertically in 3D stack
  for (const b of nonEmpty) {
    const pts: FloorplanPoint[] = [];
    b.polys.forEach((p) => pts.push(...p.points));
    b.lines.forEach((l) => {
      pts.push([l.x1, l.y1], [l.x2, l.y2]);
    });
    if (!pts.length) continue;
    const bb = bboxOfPoints(pts);
    b.polys = b.polys.map((p) => ({
      ...p,
      points: p.points.map(([x, y]) => [x - bb.minX, y - bb.minY]),
    }));
    b.lines = b.lines.map((l) => ({
      ...l,
      x1: l.x1 - bb.minX,
      y1: l.y1 - bb.minY,
      x2: l.x2 - bb.minX,
      y2: l.y2 - bb.minY,
    }));
    b.texts = b.texts.map((t) => ({
      ...t,
      x: t.x - bb.minX,
      y: t.y - bb.minY,
    }));
  }

  return nonEmpty;
}

function determineScaleFactor(
  unitScale: CadParseOptions['unitScale'],
  insUnits: number,
  allPts: FloorplanPoint[],
): { factor: number; label: string } {
  if (unitScale === 'mm') return { factor: 0.1, label: 'millimeters (mm → cm)' };
  if (unitScale === 'cm') return { factor: 1.0, label: 'centimeters (cm)' };
  if (unitScale === 'm') return { factor: 100.0, label: 'meters (m → cm)' };

  if (insUnits === 4) return { factor: 0.1, label: 'DXF $INSUNITS=mm (→ cm)' };
  if (insUnits === 5) return { factor: 1.0, label: 'DXF $INSUNITS=cm' };
  if (insUnits === 6) return { factor: 100.0, label: 'DXF $INSUNITS=m (→ cm)' };
  if (insUnits === 1) return { factor: 2.54, label: 'DXF $INSUNITS=in (→ cm)' };
  if (insUnits === 2) return { factor: 30.48, label: 'DXF $INSUNITS=ft (→ cm)' };

  if (allPts.length >= 2) {
    const bb = bboxOfPoints(allPts);
    const maxSpan = Math.max(bb.w, bb.h);
    if (maxSpan > 2600) return { factor: 0.1, label: 'auto-detected mm (→ cm)' };
    if (maxSpan > 0 && maxSpan < 45) return { factor: 100.0, label: 'auto-detected m (→ cm)' };
  }
  return { factor: 1.0, label: 'auto-detected cm' };
}

function buildFloorplanFromBuckets(
  buckets: RawPageBucket[],
  source: 'dxf' | 'svg',
  sourceFileName: string,
  scaleFactor: number,
  flipY: boolean,
  unitLabel: string,
  splitStrategy: string,
): CadParseResult {
  const warnings: string[] = [];

  // Global bounding box across all pages (preserves exact multi-floor vertical alignment!)
  const allPts: FloorplanPoint[] = [];
  for (const b of buckets) {
    b.polys.forEach((p) => p.points.forEach((pt) => allPts.push([pt[0] * scaleFactor, pt[1] * scaleFactor])));
    b.lines.forEach((l) => {
      allPts.push([l.x1 * scaleFactor, l.y1 * scaleFactor], [l.x2 * scaleFactor, l.y2 * scaleFactor]);
    });
  }
  if (!allPts.length) {
    throw new Error('No 2D geometry (LWPOLYLINE / POLYLINE / LINE / polygon) found in uploaded CAD file.');
  }

  const gbb = bboxOfPoints(allPts);
  const toSvgPt = (rawX: number, rawY: number): FloorplanPoint => {
    const sx = rawX * scaleFactor - gbb.minX;
    const sy = flipY ? gbb.maxY - rawY * scaleFactor : rawY * scaleFactor - gbb.minY;
    return [Math.round(sx * 10) / 10, Math.round(sy * 10) / 10];
  };

  buckets.sort((a, b) => a.orderHint - b.orderHint || a.elevationMeters - b.elevationMeters);

  const floors: FloorplanLevel[] = [];
  const roomBindings: Record<string, string> = {};
  let totalRooms = 0;
  let totalWalls = 0;
  const usedRoomIds = new Set<string>();

  const uniqueId = (base: string): string => {
    const slug = base
      .toLowerCase()
      .replace(/ä/g, 'ae')
      .replace(/ö/g, 'oe')
      .replace(/ü/g, 'ue')
      .replace(/ß/g, 'ss')
      .replace(/[^a-z0-9]+/g, '_')
      .replace(/^_|_$/g, '')
      .slice(0, 36) || 'room';
    let cand = slug;
    let n = 2;
    while (usedRoomIds.has(cand)) {
      cand = `${slug}_${n++}`;
    }
    usedRoomIds.add(cand);
    return cand;
  };

  buckets.forEach((b, fIdx) => {
    const floorId = `fl_${fIdx + 1}_${b.short.toLowerCase().replace(/[^a-z0-9]/g, '') || fIdx + 1}`;
    const svgTexts = b.texts.map((t) => {
      const [x, y] = toSvgPt(t.x, t.y);
      return { x, y, text: t.text, layer: t.layer, matched: false };
    });

    const explicitRoomPolys: FloorplanPoint[][] = [];
    const candidateClosedPolys: Array<{ pts: FloorplanPoint[]; areaCm2: number; layer: string }> = [];
    const wallPolys: FloorplanWallPoly[] = [];
    const wallSegments: FloorplanWallSegment[] = [];
    const roomLayerLines: RawLine[] = [];

    for (const p of b.polys) {
      const info = classifyLayerKind(p.layer);
      if (info.isIgnore) continue;
      const pts = dedupeClosePoints(p.points.map(([x, y]) => toSvgPt(x, y)));
      if (pts.length < 2) continue;

      if (info.isRoom && pts.length >= 3) {
        explicitRoomPolys.push(pts);
      } else {
        wallPolys.push({ points: pts, closed: p.closed, kind: info.wallKind });
        totalWalls += 1;
        if (p.closed && pts.length >= 3 && info.wallKind !== 'shaft' && info.wallKind !== 'stair' && info.wallKind !== 'fixture') {
          const area = polygonAreaCm2(pts);
          if (area >= 8000) {
            // >= 0.8 m² candidate room if no explicit ROOMS layer exists
            candidateClosedPolys.push({ pts, areaCm2: area, layer: p.layer });
          }
        }
      }
    }

    for (const l of b.lines) {
      const info = classifyLayerKind(l.layer);
      if (info.isIgnore) continue;
      const [x1, y1] = toSvgPt(l.x1, l.y1);
      const [x2, y2] = toSvgPt(l.x2, l.y2);
      if (info.isRoom) {
        roomLayerLines.push({ ...l, x1, y1, x2, y2 });
      } else {
        wallSegments.push({ x1, y1, x2, y2, kind: info.wallKind === 'shaft' || info.wallKind === 'void' ? 'inner' : info.wallKind });
        totalWalls += 1;
      }
    }

    // Stitch LINE loops on explicit ROOMS layers
    if (roomLayerLines.length >= 3) {
      for (const loop of stitchLinesIntoPolygons(roomLayerLines)) {
        if (loop.length >= 3 && polygonAreaCm2(loop) >= 5000) {
          explicitRoomPolys.push(loop);
        }
      }
    }

    let finalRoomPolys: FloorplanPoint[][] = explicitRoomPolys;

    // Fallback when CAD file has no dedicated ROOMS layer: use interior closed polylines
    if (finalRoomPolys.length === 0 && candidateClosedPolys.length > 0) {
      // Exclude an outer envelope polygon if it strictly encloses 2+ smaller polygons
      candidateClosedPolys.sort((a, b) => a.areaCm2 - b.areaCm2);
      const kept = candidateClosedPolys.filter((cand, idx) => {
        if (idx === candidateClosedPolys.length - 1 && candidateClosedPolys.length >= 3) {
          let enclosed = 0;
          for (let j = 0; j < candidateClosedPolys.length - 1; j++) {
            const p0 = candidateClosedPolys[j].pts[0];
            if (pointInPolygon(p0[0], p0[1], cand.pts)) enclosed++;
          }
          if (enclosed >= 2) return false;
        }
        return true;
      });
      finalRoomPolys = kept.map((k) => k.pts);
      if (finalRoomPolys.length > 0) {
        warnings.push(`Floor "${b.name}": no explicit ROOMS layer found — auto-detected ${finalRoomPolys.length} closed room polygon(s).`);
      }
    }

    // Sort rooms smallest-first so innermost polygon claims nested text labels first
    const indexedRooms = finalRoomPolys
      .map((pts, idx) => ({ pts, areaCm2: polygonAreaCm2(pts), idx, label: '' }))
      .filter((r) => r.areaCm2 >= 4000) // >= 0.4 m²
      .sort((a, b) => a.areaCm2 - b.areaCm2);

    // Match TEXT / MTEXT inside each room polygon
    for (const rm of indexedRooms) {
      const insideTexts = svgTexts.filter((t) => !t.matched && pointInPolygon(t.x, t.y, rm.pts));
      if (insideTexts.length > 0) {
        // Prefer non-numeric text (ignore pure dimension numbers like "628" or "4.20")
        const nameText =
          insideTexts.find((t) => /[A-Za-zÄÖÜäöüß]{2,}/.test(t.text) && !/^\d+([.,]\d+)?\s*(m²|m2|cm|mm)?$/i.test(t.text)) ||
          insideTexts[0];
        rm.label = nameText.text;
        nameText.matched = true;
      }
    }

    const rooms: FloorplanRoom[] = indexedRooms.map((rm, rIdx) => {
      const bb = bboxOfPoints(rm.pts);
      const areaM2 = Math.round((rm.areaCm2 / 10000) * 10) / 10;
      const roomName = rm.label || `${b.short} Room ${rIdx + 1}`;
      const roomId = uniqueId(`${b.short}_${roomName}`);
      const { labelPos, pinsBox } = computeInteriorAnchorAndPinsBox(rm.pts);
      roomBindings[roomId] = roomName;
      totalRooms += 1;

      return {
        id: roomId,
        defaultRoom: roomName,
        archLabel: roomName,
        dimsLabel: `${Math.round(bb.w)} × ${Math.round(bb.h)} cm`,
        areaM2,
        points: rm.pts,
        labelPos,
        pinsBox,
        dimLines:
          bb.w >= 90 && bb.h >= 80
            ? [
                {
                  x1: Math.round(bb.minX),
                  y1: Math.round(bb.maxY - 12),
                  x2: Math.round(bb.maxX),
                  y2: Math.round(bb.maxY - 12),
                  text: String(Math.round(bb.w)),
                },
              ]
            : undefined,
      };
    });

    const textNotes: FloorplanTextNote[] = svgTexts
      .filter((t) => !t.matched && /[A-Za-zÄÖÜäöüß]{2,}/.test(t.text))
      .slice(0, 60)
      .map((t) => ({ x: t.x, y: t.y, text: t.text, kind: 'note' }));

    floors.push({
      id: floorId,
      name: b.name,
      short: b.short,
      elevationMeters: b.elevationMeters,
      elevation: formatElevation(b.elevationMeters),
      zIndex: fIdx,
      rooms,
      wallSegments: wallSegments.length ? wallSegments : undefined,
      wallPolys: wallPolys.length ? wallPolys : undefined,
      textNotes: textNotes.length ? textNotes : undefined,
    });
  });

  if (totalRooms === 0) {
    warnings.push(
      'No closed room polygons were detected. Draw closed LWPOLYLINEs on a "*_ROOMS" layer (or download our .DXF template) so rooms can be clicked and linked to free@home devices.',
    );
  }

  const widthCm = Math.max(100, Math.round((gbb.maxX - gbb.minX) * 10) / 10);
  const heightCm = Math.max(100, Math.round((gbb.maxY - gbb.minY) * 10) / 10);

  const doc = validateFloorplanDocument({
    version: 1,
    source,
    sourceFileName,
    updatedAt: new Date().toISOString(),
    units: 'cm',
    bounds: {
      minX: 0,
      minY: 0,
      maxX: widthCm,
      maxY: heightCm,
      widthCm,
      heightCm,
    },
    roomBindings,
    floors,
  });

  return {
    document: doc,
    diagnostics: {
      format: source,
      detectedUnits: unitLabel,
      splitStrategy,
      floorCount: doc.floors.length,
      roomCount: totalRooms,
      wallCount: totalWalls,
      warnings,
    },
  };
}

function parseDxfFiles(files: UploadedCadFile[], options: CadParseOptions): CadParseResult {
  const splitMode = options.splitMode || 'auto';

  // Case 1: Multi-file upload (each .dxf file is one floor/page)
  if (files.length > 1 || splitMode === 'files') {
    const parsedFiles = files.map((f) => ({ file: f, parsed: parseSingleDxfText(f.content) }));
    const allPts: FloorplanPoint[] = [];
    let firstInsUnits = 0;
    for (const pf of parsedFiles) {
      if (!firstInsUnits && pf.parsed.insUnits) firstInsUnits = pf.parsed.insUnits;
      pf.parsed.polys.forEach((p) => allPts.push(...p.points));
      pf.parsed.lines.forEach((l) => allPts.push([l.x1, l.y1], [l.x2, l.y2]));
    }
    const { factor, label } = determineScaleFactor(options.unitScale, firstInsUnits, allPts);
    const buckets: RawPageBucket[] = parsedFiles.map((pf, idx) => {
      const stem = pf.file.name.replace(/\.[^.]+$/, '').replace(/[_-]+/g, ' ').trim() || `Floor ${idx + 1}`;
      const guess = guessElevationFromFloorName(stem, idx);
      return {
        key: `file_${idx}`,
        name: stem,
        short: guess.short,
        elevationMeters: guess.elev,
        orderHint: guess.order,
        polys: pf.parsed.polys,
        lines: pf.parsed.lines,
        texts: pf.parsed.texts,
      };
    });
    return buildFloorplanFromBuckets(
      buckets,
      'dxf',
      files.map((f) => f.name).join(', '),
      factor,
      true,
      label,
      `Multi-file DXF (${files.length} files)`,
    );
  }

  // Case 2: Single multipage DXF file
  const f = files[0];
  const parsed = parseSingleDxfText(f.content);
  const allPts: FloorplanPoint[] = [];
  parsed.polys.forEach((p) => allPts.push(...p.points));
  parsed.lines.forEach((l) => allPts.push([l.x1, l.y1], [l.x2, l.y2]));
  const { factor, label } = determineScaleFactor(options.unitScale, parsed.insUnits, allPts);

  // 2a. Try layer-prefixed multi-floor split
  if (splitMode === 'auto' || splitMode === 'layers') {
    const layerBuckets = new Map<string, RawPageBucket>();
    const unprefixedPolys: RawPoly[] = [];
    const unprefixedLines: RawLine[] = [];
    const unprefixedTexts: RawText[] = [];

    const getBucket = (info: ParsedLayerFloor): RawPageBucket => {
      let b = layerBuckets.get(info.floorKey);
      if (!b) {
        b = {
          key: info.floorKey,
          name: info.floorName,
          short: info.short,
          elevationMeters: info.elevationMeters,
          orderHint: info.orderHint,
          polys: [],
          lines: [],
          texts: [],
        };
        layerBuckets.set(info.floorKey, b);
      }
      return b;
    };

    for (const p of parsed.polys) {
      const info = parseLayerFloorInfo(p.layer);
      if (info) getBucket(info).polys.push({ ...p, layer: info.subLayer || p.layer });
      else unprefixedPolys.push(p);
    }
    for (const l of parsed.lines) {
      const info = parseLayerFloorInfo(l.layer);
      if (info) getBucket(info).lines.push({ ...l, layer: info.subLayer || l.layer });
      else unprefixedLines.push(l);
    }
    for (const t of parsed.texts) {
      const info = parseLayerFloorInfo(t.layer);
      if (info) getBucket(info).texts.push({ ...t, layer: info.subLayer || t.layer });
      else unprefixedTexts.push(t);
    }

    if (layerBuckets.size >= 2 || (layerBuckets.size === 1 && splitMode === 'layers')) {
      const buckets = Array.from(layerBuckets.values());
      // If a few unprefixed elements exist alongside named floors, attach to first floor
      if (buckets.length === 1) {
        buckets[0].polys.push(...unprefixedPolys);
        buckets[0].lines.push(...unprefixedLines);
        buckets[0].texts.push(...unprefixedTexts);
      }
      return buildFloorplanFromBuckets(
        buckets,
        'dxf',
        f.name,
        factor,
        true,
        label,
        `Multipage DXF by floor layers (${buckets.length} floors)`,
      );
    }
  }

  // 2b. Try DXF Paper-Space layouts (group code 410)
  if (splitMode === 'auto') {
    const layoutMap = new Map<string, RawPageBucket>();
    const addToLayout = (layout: string) => {
      const key = layout || 'Model';
      let b = layoutMap.get(key);
      if (!b) {
        const idx = layoutMap.size;
        const guess = guessElevationFromFloorName(key, idx);
        b = {
          key,
          name: key,
          short: guess.short,
          elevationMeters: guess.elev,
          orderHint: idx,
          polys: [],
          lines: [],
          texts: [],
        };
        layoutMap.set(key, b);
      }
      return b;
    };
    parsed.polys.forEach((p) => addToLayout(p.layout).polys.push(p));
    parsed.lines.forEach((l) => addToLayout(l.layout).lines.push(l));
    parsed.texts.forEach((t) => addToLayout(t.layout).texts.push(t));
    if (layoutMap.size >= 2) {
      const buckets = Array.from(layoutMap.values());
      return buildFloorplanFromBuckets(
        buckets,
        'dxf',
        f.name,
        factor,
        true,
        label,
        `Multipage DXF by Paper-Space layouts (${buckets.length} layouts)`,
      );
    }
  }

  // 2c. Try Spatial Multi-Sheet clustering (side-by-side / stacked sheets in Model Space)
  if (splitMode === 'auto' || splitMode === 'sheets') {
    const sheets = splitBySpatialSheets(parsed.polys, parsed.lines, parsed.texts);
    if (sheets && sheets.length >= 2) {
      return buildFloorplanFromBuckets(
        sheets,
        'dxf',
        f.name,
        factor,
        true,
        label,
        `Multipage DXF by spatial sheets (${sheets.length} sheets aligned)`,
      );
    }
  }

  // 2d. Fallback: single floor
  const stem = f.name.replace(/\.[^.]+$/, '').replace(/[_-]+/g, ' ').trim() || 'Floor 1';
  const guess = guessElevationFromFloorName(stem, 0);
  return buildFloorplanFromBuckets(
    [
      {
        key: 'single',
        name: stem,
        short: guess.short,
        elevationMeters: guess.elev,
        orderHint: 0,
        polys: parsed.polys,
        lines: parsed.lines,
        texts: parsed.texts,
      },
    ],
    'dxf',
    f.name,
    factor,
    true,
    label,
    'Single-floor DXF',
  );
}

// ============================================================================
// Multi-Floor SVG Parser (zero-dependency)
// ============================================================================

function parseAttr(tag: string, name: string): string {
  const re = new RegExp(`\\b${name}\\s*=\\s*(?:"([^"]*)"|'([^']*)')`, 'i');
  const m = tag.match(re);
  return m ? (m[1] ?? m[2] ?? '').trim() : '';
}

function parsePointsAttr(raw: string): FloorplanPoint[] {
  const nums = raw
    .trim()
    .split(/[\s,]+/)
    .map(Number)
    .filter(Number.isFinite);
  const pts: FloorplanPoint[] = [];
  for (let i = 0; i + 1 < nums.length; i += 2) {
    pts.push([nums[i], nums[i + 1]]);
  }
  return pts;
}

function parseSvgChunkIntoBucket(chunk: string, bucket: RawPageBucket): void {
  // <polygon points="..." data-room="..." />
  for (const m of chunk.matchAll(/<polygon\b([^>]*)\/?>/gi)) {
    const attrs = m[1];
    const pts = parsePointsAttr(parseAttr(attrs, 'points'));
    if (pts.length < 3) continue;
    const roomAttr = parseAttr(attrs, 'data-room') || parseAttr(attrs, 'data-name');
    const cls = parseAttr(attrs, 'class');
    const isRoom = Boolean(roomAttr) || /room/i.test(cls) || /room/i.test(parseAttr(attrs, 'id'));
    bucket.polys.push({ layer: isRoom ? 'ROOMS' : 'WALLS', layout: 'Model', points: pts, closed: true });
    if (roomAttr) {
      const bb = bboxOfPoints(pts);
      bucket.texts.push({ layer: 'LABELS', layout: 'Model', x: (bb.minX + bb.maxX) / 2, y: (bb.minY + bb.maxY) / 2, text: roomAttr });
    }
  }
  // <rect x="..." y="..." width="..." height="..." />
  for (const m of chunk.matchAll(/<rect\b([^>]*)\/?>/gi)) {
    const attrs = m[1];
    const x = Number.parseFloat(parseAttr(attrs, 'x') || '0');
    const y = Number.parseFloat(parseAttr(attrs, 'y') || '0');
    const w = Number.parseFloat(parseAttr(attrs, 'width') || '0');
    const h = Number.parseFloat(parseAttr(attrs, 'height') || '0');
    if (!(w > 0 && h > 0)) continue;
    const pts: FloorplanPoint[] = [
      [x, y],
      [x + w, y],
      [x + w, y + h],
      [x, y + h],
    ];
    const roomAttr = parseAttr(attrs, 'data-room') || parseAttr(attrs, 'data-name');
    const cls = parseAttr(attrs, 'class');
    const isRoom = Boolean(roomAttr) || /room/i.test(cls) || /room/i.test(parseAttr(attrs, 'id'));
    bucket.polys.push({ layer: isRoom ? 'ROOMS' : 'WALLS', layout: 'Model', points: pts, closed: true });
    if (roomAttr) {
      bucket.texts.push({ layer: 'LABELS', layout: 'Model', x: x + w / 2, y: y + h / 2, text: roomAttr });
    }
  }
  // <polyline points="..." />
  for (const m of chunk.matchAll(/<polyline\b([^>]*)\/?>/gi)) {
    const pts = parsePointsAttr(parseAttr(m[1], 'points'));
    if (pts.length >= 2) {
      bucket.polys.push({ layer: 'WALLS', layout: 'Model', points: pts, closed: false });
    }
  }
  // <line x1 y1 x2 y2 />
  for (const m of chunk.matchAll(/<line\b([^>]*)\/?>/gi)) {
    const attrs = m[1];
    const x1 = Number.parseFloat(parseAttr(attrs, 'x1'));
    const y1 = Number.parseFloat(parseAttr(attrs, 'y1'));
    const x2 = Number.parseFloat(parseAttr(attrs, 'x2'));
    const y2 = Number.parseFloat(parseAttr(attrs, 'y2'));
    if ([x1, y1, x2, y2].every(Number.isFinite)) {
      bucket.lines.push({ layer: 'WALLS', layout: 'Model', x1, y1, x2, y2 });
    }
  }
  // <text x y>...</text>
  for (const m of chunk.matchAll(/<text\b([^>]*)>([\s\S]*?)<\/text>/gi)) {
    const attrs = m[1];
    const x = Number.parseFloat(parseAttr(attrs, 'x'));
    const y = Number.parseFloat(parseAttr(attrs, 'y'));
    const txt = m[2].replace(/<[^>]+>/g, '').trim();
    if (Number.isFinite(x) && Number.isFinite(y) && txt) {
      bucket.texts.push({ layer: 'LABELS', layout: 'Model', x, y, text: txt });
    }
  }
}

function parseSvgFiles(files: UploadedCadFile[], options: CadParseOptions): CadParseResult {
  const buckets: RawPageBucket[] = [];

  if (files.length === 1) {
    const content = files[0].content;
    // Check for multi-floor <g data-floor="..."> groups inside one SVG
    const groupMatches = Array.from(content.matchAll(/<g\b([^>]*data-floor\s*=[^>]*)>([\s\S]*?)<\/g>/gi));
    if (groupMatches.length >= 1) {
      groupMatches.forEach((gm, idx) => {
        const attrs = gm[1];
        const floorName = parseAttr(attrs, 'data-floor') || `Floor ${idx + 1}`;
        const elevAttr = Number.parseFloat(parseAttr(attrs, 'data-elevation'));
        const guess = guessElevationFromFloorName(floorName, idx);
        const bucket: RawPageBucket = {
          key: `svg_g_${idx}`,
          name: floorName,
          short: guess.short,
          elevationMeters: Number.isFinite(elevAttr) ? elevAttr : guess.elev,
          orderHint: idx,
          polys: [],
          lines: [],
          texts: [],
        };
        parseSvgChunkIntoBucket(gm[2], bucket);
        buckets.push(bucket);
      });
    }
  }

  if (buckets.length === 0) {
    files.forEach((f, idx) => {
      const stem = f.name.replace(/\.[^.]+$/, '').replace(/[_-]+/g, ' ').trim() || `Floor ${idx + 1}`;
      const guess = guessElevationFromFloorName(stem, idx);
      const bucket: RawPageBucket = {
        key: `svg_f_${idx}`,
        name: stem,
        short: guess.short,
        elevationMeters: guess.elev,
        orderHint: guess.order,
        polys: [],
        lines: [],
        texts: [],
      };
      parseSvgChunkIntoBucket(f.content, bucket);
      buckets.push(bucket);
    });
  }

  const allPts: FloorplanPoint[] = [];
  buckets.forEach((b) => {
    b.polys.forEach((p) => allPts.push(...p.points));
    b.lines.forEach((l) => allPts.push([l.x1, l.y1], [l.x2, l.y2]));
  });
  const { factor, label } = determineScaleFactor(options.unitScale, 0, allPts);

  return buildFloorplanFromBuckets(
    buckets,
    'svg',
    files.map((f) => f.name).join(', '),
    factor,
    false,
    label,
    files.length > 1 ? `Multi-file SVG (${files.length} pages)` : `Multi-floor SVG (${buckets.length} floor${buckets.length === 1 ? '' : 's'})`,
  );
}

// ============================================================================
// Public Entry Point: Parse DXF / SVG / JSON Multipage CAD Files
// ============================================================================

export function parseUploadedCad(files: UploadedCadFile[], options: CadParseOptions = {}): CadParseResult {
  if (!Array.isArray(files) || files.length === 0) {
    throw new Error('Please upload at least one 2D CAD file (.dxf, .svg, or .json).');
  }

  const first = files[0];
  const ext = first.name.toLowerCase().split('.').pop() || '';
  const trimmed = first.content.trimStart();

  if (ext === 'pdf' || trimmed.startsWith('%PDF-')) {
    throw new Error(
      'PDF files are print documents without structured CAD layers. Please export your drawing as ASCII DXF (.dxf), multi-floor SVG (.svg), or Floorplan JSON (.json) — or download our ready-to-edit .DXF template directly from this dialog.',
    );
  }

  if (ext === 'dwg' || trimmed.startsWith('AC10')) {
    throw new Error(
      'Proprietary binary DWG files cannot be read directly. In AutoCAD / ArchiCAD / LibreCAD / QCAD, choose "Save As → AutoCAD ASCII DXF (.dxf)" and upload the .dxf file.',
    );
  }

  if (ext === 'json' || trimmed.startsWith('{')) {
    const parsed = JSON.parse(first.content);
    const doc = validateFloorplanDocument({
      ...parsed,
      source: 'json',
      sourceFileName: first.name,
    });
    const roomCount = doc.floors.reduce((acc, fl) => acc + fl.rooms.length, 0);
    const wallCount = doc.floors.reduce(
      (acc, fl) => acc + (fl.wallSegments?.length || 0) + (fl.wallPolys?.length || 0),
      0,
    );
    return {
      document: doc,
      diagnostics: {
        format: 'json',
        detectedUnits: 'cm (Floorplan JSON)',
        splitStrategy: `Floorplan JSON (${doc.floors.length} floors)`,
        floorCount: doc.floors.length,
        roomCount,
        wallCount,
        warnings: [],
      },
    };
  }

  if (ext === 'svg' || trimmed.startsWith('<svg') || trimmed.startsWith('<?xml')) {
    return parseSvgFiles(files, options);
  }

  if (ext === 'dxf' || /\nSECTION\r?\n/.test(first.content.slice(0, 2000))) {
    return parseDxfFiles(files, options);
  }

  throw new Error(`Unsupported file format "${first.name}". Supported 2D CAD formats: ASCII DXF (.dxf), SVG (.svg), or Floorplan JSON (.json).`);
}

// ============================================================================
// Standards-Compliant Multi-Layer ASCII DXF Exporter (Round-Trip Template)
// ============================================================================

export function exportFloorplanToDxf(doc: FloorplanDocument): string {
  const maxY = doc.bounds.maxY || 600;
  const flipY = (y: number) => Math.round((maxY - y) * 10) / 10;

  const layerNames: Array<{ name: string; color: number }> = [];
  const entityLines: string[] = [];

  const emitPoly = (layer: string, pts: FloorplanPoint[], closed: boolean) => {
    if (pts.length < 2) return;
    entityLines.push('0', 'LWPOLYLINE', '8', layer, '90', String(pts.length), '70', closed ? '1' : '0');
    for (const [x, y] of pts) {
      entityLines.push('10', String(Math.round(x * 10) / 10), '20', String(flipY(y)));
    }
  };

  const emitLine = (layer: string, x1: number, y1: number, x2: number, y2: number) => {
    entityLines.push(
      '0',
      'LINE',
      '8',
      layer,
      '10',
      String(Math.round(x1 * 10) / 10),
      '20',
      String(flipY(y1)),
      '11',
      String(Math.round(x2 * 10) / 10),
      '21',
      String(flipY(y2)),
    );
  };

  const emitText = (layer: string, x: number, y: number, text: string, height = 18) => {
    entityLines.push(
      '0',
      'TEXT',
      '8',
      layer,
      '10',
      String(Math.round(x * 10) / 10),
      '20',
      String(flipY(y)),
      '40',
      String(height),
      '1',
      text,
    );
  };

  doc.floors.forEach((fl, idx) => {
    const safeName = fl.name.replace(/[^A-Za-z0-9ÄÖÜäöüß]+/g, '-').replace(/^-|-$/g, '') || `Floor${idx + 1}`;
    const order = String(idx + 1).padStart(2, '0');
    const prefix = `FLOOR_${order}_${safeName}_${fl.elevationMeters.toFixed(1)}m`;
    const outerLayer = `${prefix}__OUTER`;
    const wallsLayer = `${prefix}__WALLS`;
    const roomsLayer = `${prefix}__ROOMS`;
    const labelsLayer = `${prefix}__LABELS`;
    const stairsLayer = `${prefix}__STAIRS`;
    const shaftsLayer = `${prefix}__SHAFTS`;
    const windowsLayer = `${prefix}__WINDOWS`;
    const railingLayer = `${prefix}__RAILING`;

    layerNames.push(
      { name: outerLayer, color: 7 },
      { name: wallsLayer, color: 7 },
      { name: roomsLayer, color: 3 },
      { name: labelsLayer, color: 5 },
      { name: stairsLayer, color: 4 },
      { name: shaftsLayer, color: 8 },
      { name: windowsLayer, color: 4 },
      { name: railingLayer, color: 6 },
    );

    const emitRect = (layer: string, x: number, y: number, w: number, h: number) => {
      emitPoly(
        layer,
        [
          [x, y],
          [x + w, y],
          [x + w, y + h],
          [x, y + h],
        ],
        true,
      );
    };

    // Emit complete architectural walls, stairs & windows for built-in sample floors
    if (fl.useBuiltInArch === 'gf') {
      // Full outer shell 800 x 600 cm (30 cm exterior walls)
      emitRect(outerLayer, 0, 0, 800, 600);
      emitRect(outerLayer, 30, 30, 740, 540);
      // Interior partition walls (12 cm)
      emitRect(wallsLayer, 450, 30, 12, 330); // Living Room / Kitchen
      emitRect(wallsLayer, 30, 360, 740, 12); // North / South divider
      emitRect(wallsLayer, 540, 372, 12, 198); // Hallway / Bathroom
      // Staircase footprint in Hallway
      emitRect(stairsLayer, 40, 384, 180, 96);
      for (let sx = 64; sx <= 200; sx += 24) {
        emitLine(stairsLayer, sx, 384, sx, 480);
      }
      // Exterior windows
      emitRect(windowsLayer, 120, 6, 220, 18);
      emitRect(windowsLayer, 540, 6, 150, 18);
      emitRect(windowsLayer, 6, 110, 18, 170);
    } else if (fl.useBuiltInArch === 'uf') {
      // Full outer shell 800 x 600 cm (30 cm exterior walls)
      emitRect(outerLayer, 0, 0, 800, 600);
      emitRect(outerLayer, 30, 30, 740, 540);
      // Interior partition walls (12 cm)
      emitRect(wallsLayer, 450, 30, 12, 330); // Bedroom / Office
      emitRect(wallsLayer, 30, 360, 740, 12); // North / South divider
      // Stair arrival on Landing
      emitRect(stairsLayer, 40, 384, 180, 96);
      for (let sx = 64; sx <= 200; sx += 24) {
        emitLine(stairsLayer, sx, 384, sx, 480);
      }
      // Exterior windows
      emitRect(windowsLayer, 120, 6, 220, 18);
      emitRect(windowsLayer, 540, 6, 150, 18);
    }

    // Emit custom wall polys & segments
    for (const wp of fl.wallPolys || []) {
      const targetLayer =
        wp.kind === 'outer'
          ? outerLayer
          : wp.kind === 'stair'
            ? stairsLayer
            : wp.kind === 'shaft'
              ? shaftsLayer
              : wp.kind === 'window'
                ? windowsLayer
                : wp.kind === 'railing'
                  ? railingLayer
                  : wallsLayer;
      emitPoly(targetLayer, wp.points, Boolean(wp.closed));
    }
    for (const ws of fl.wallSegments || []) {
      const targetLayer =
        ws.kind === 'outer'
          ? outerLayer
          : ws.kind === 'stair'
            ? stairsLayer
            : ws.kind === 'window'
              ? windowsLayer
              : ws.kind === 'railing'
                ? railingLayer
                : wallsLayer;
      emitLine(targetLayer, ws.x1, ws.y1, ws.x2, ws.y2);
    }

    // Emit closed room polygons + interior text labels
    for (const rm of fl.rooms) {
      emitPoly(roomsLayer, rm.points, true);
      const boundName = doc.roomBindings[rm.id] || rm.defaultRoom;
      emitText(labelsLayer, rm.labelPos[0], rm.labelPos[1], boundName, 16);
    }
  });

  const out: string[] = [
    '0', 'SECTION',
    '2', 'HEADER',
    '9', '$ACADVER', '1', 'AC1015',
    '9', '$INSUNITS', '70', '5', // 5 = Centimeters
    '0', 'ENDSEC',
    '0', 'SECTION',
    '2', 'TABLES',
    '0', 'TABLE',
    '2', 'LAYER',
    '70', String(layerNames.length),
  ];

  for (const l of layerNames) {
    out.push('0', 'LAYER', '2', l.name, '70', '0', '62', String(l.color), '6', 'CONTINUOUS');
  }

  out.push(
    '0', 'ENDTAB',
    '0', 'ENDSEC',
    '0', 'SECTION',
    '2', 'ENTITIES',
    ...entityLines,
    '0', 'ENDSEC',
    '0', 'EOF',
    '',
  );

  return out.join('\n');
}

/**
 * Generates a clean schematic multi-floor layout directly from the live SysAP REST API floor/room hierarchy
 * (useful when no 2D CAD file is available yet; note that SysAP Local API only provides floor/room names,
 * not wall coordinates or background floorplan images).
 */
export function generateSchematicFromSysApFloors(
  sysapFloors: Array<{ floorId: string; name: string; rooms: Array<{ roomId: string; name: string }> }>,
): FloorplanDocument {
  const skipFloorRe = /^(others|aktionsebene|actions|sonstige|system)$/i;
  const filtered = sysapFloors.filter(
    (fl) => !skipFloorRe.test(fl.name.trim()) && Array.isArray(fl.rooms) && fl.rooms.length > 0,
  );
  if (filtered.length === 0) {
    throw new Error('SysAP Local API returned no floors with rooms to generate a schematic layout.');
  }

  const widthCm = 800;
  const heightCm = 600;
  const wallT = 30;
  const gap = 12;
  const innerW = widthCm - wallT * 2;
  const innerH = heightCm - wallT * 2;
  const roomBindings: Record<string, string> = {};

  const levels: FloorplanLevel[] = filtered.map((fl, fIdx) => {
    const guess = guessElevationFromFloorName(fl.name, fIdx);
    const n = fl.rooms.length;
    const cols = n <= 1 ? 1 : n <= 4 ? 2 : 3;
    const rows = Math.ceil(n / cols);
    const cellW = Math.floor((innerW - gap * (cols - 1)) / cols);
    const cellH = Math.floor((innerH - gap * (rows - 1)) / rows);

    const rooms: FloorplanRoom[] = fl.rooms.map((rm, rIdx) => {
      const col = rIdx % cols;
      const row = Math.floor(rIdx / cols);
      const isLastRow = row === rows - 1;
      const itemsInRow = isLastRow ? n - row * cols : cols;
      const rowCellW = Math.floor((innerW - gap * (itemsInRow - 1)) / itemsInRow);
      const x1 = wallT + col * (rowCellW + gap);
      const y1 = wallT + row * (cellH + gap);
      const x2 = col === itemsInRow - 1 ? wallT + innerW : x1 + rowCellW;
      const y2 = row === rows - 1 ? wallT + innerH : y1 + cellH;
      const w = x2 - x1;
      const h = y2 - y1;
      const id = `sysap_${fl.floorId}_${rm.roomId}`.replace(/[^a-zA-Z0-9_-]/g, '_');
      roomBindings[id] = rm.name;
      return {
        id,
        defaultRoom: rm.name,
        archLabel: rm.name,
        dimsLabel: `Schematic (${w} × ${h} cm)`,
        areaM2: Math.round(((w * h) / 10000) * 10) / 10,
        points: [
          [x1, y1],
          [x2, y1],
          [x2, y2],
          [x1, y2],
        ],
        labelPos: [Math.round(x1 + w / 2), Math.round(y1 + Math.min(44, h * 0.25))],
        pinsBox: {
          x: Math.round(x1 + 14),
          y: Math.round(y1 + Math.min(68, h * 0.36)),
          w: Math.max(80, Math.round(w - 28)),
          h: Math.max(40, Math.round(h - 84)),
        },
      };
    });

    return {
      id: `sysap_fl_${fl.floorId}`.replace(/[^a-zA-Z0-9_-]/g, '_'),
      name: fl.name,
      short: guess.short,
      elevationMeters: guess.elev,
      elevation: formatElevation(guess.elev),
      zIndex: guess.order,
      rooms,
      wallPolys: [
        {
          points: [
            [0, 0],
            [widthCm, 0],
            [widthCm, heightCm],
            [0, heightCm],
          ],
          closed: true,
          kind: 'outer',
        },
      ],
    };
  });

  return validateFloorplanDocument({
    version: 1,
    source: 'json',
    sourceFileName: 'SysAP REST Floor Hierarchy (Schematic)',
    updatedAt: new Date().toISOString(),
    units: 'cm',
    bounds: { minX: 0, minY: 0, maxX: widthCm, maxY: heightCm, widthCm, heightCm },
    roomBindings,
    floors: levels,
  });
}
__FAH_MATTER_EOF_SRC_FLOORPLAN_CAD_TS__
  cat <<'__FAH_MATTER_EOF_SRC_FREEATHOME_TYPES_TS__' >"${APP_DIR}/src/freeathome/types.ts"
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
__FAH_MATTER_EOF_SRC_FREEATHOME_TYPES_TS__
  cat <<'__FAH_MATTER_EOF_SRC_FREEATHOME_CATALOG_TS__' >"${APP_DIR}/src/freeathome/catalog.ts"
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
__FAH_MATTER_EOF_SRC_FREEATHOME_CATALOG_TS__
  cat <<'__FAH_MATTER_EOF_SRC_FREEATHOME_CLIENT_TS__' >"${APP_DIR}/src/freeathome/client.ts"
import { EventEmitter } from 'node:events';
import http from 'node:http';
import https from 'node:https';
import WebSocket from 'ws';
import type { SysApConfig } from '../config.js';
import type { StructuredLogger } from '../logger.js';
import { PAIRING_NAMES, parseConfigurationTree } from './catalog.js';
import type {
  ChannelState,
  DiscoveredChannel,
  RawConfigurationResponse,
  RawWebSocketMessage,
} from './types.js';

export type ConnectionStatus = 'unconfigured' | 'connecting' | 'connected' | 'reconnecting' | 'error';

export interface SysApStatus {
  status: ConnectionStatus;
  sysapName: string;
  sysapUuid: string;
  host: string;
  protocol: 'http' | 'https';
  port: number;
  wsConnected: boolean;
  lastDiscoveryAt: string | null;
  lastWsMessageAt: string | null;
  lastError: string | null;
  discoveredChannelCount: number;
  controllableChannelCount: number;
}

export interface StateChangeEvent {
  channelKey: string;
  channel: DiscoveredChannel;
  state: ChannelState;
  dpId: string;
  rawValue: string;
  source: 'websocket' | 'poll' | 'command';
}

export interface ReachabilityChangeEvent {
  channelKey: string;
  channel: DiscoveredChannel;
  unresponsive: boolean;
  defect: boolean;
  reachable: boolean;
  source: 'websocket' | 'discovery';
}

export interface TestConnectionResult {
  ok: boolean;
  latencyMs: number;
  sysapName?: string;
  sysapUuid?: string;
  totalChannels?: number;
  supportedChannels?: number;
  error?: string;
}

export interface SysApFloorHierarchy {
  floorId: string;
  name: string;
  rooms: Array<{ roomId: string; name: string }>;
}

export class FreeAtHomeClient extends EventEmitter {
  private cfg: SysApConfig;
  private logger: StructuredLogger;
  private channels = new Map<string, DiscoveredChannel>();
  private states = new Map<string, ChannelState>();
  private sysapFloors: SysApFloorHierarchy[] = [];
  private sysapName = '';
  private activeSysapUuid = '00000000-0000-0000-0000-000000000000';
  private status: ConnectionStatus = 'unconfigured';
  private lastDiscoveryAt: string | null = null;
  private lastWsMessageAt: string | null = null;
  private lastError: string | null = null;

  private ws: WebSocket | null = null;
  private wsConnected = false;
  private stopped = false;
  private reconnectTimer: NodeJS.Timeout | null = null;
  private reconnectAttempt = 0;
  private heartbeatTimer: NodeJS.Timeout | null = null;
  private pollTimer: NodeJS.Timeout | null = null;
  private dirtyReloadTimer: NodeJS.Timeout | null = null;

  constructor(cfg: SysApConfig, logger: StructuredLogger) {
    super();
    this.setMaxListeners(50);
    this.cfg = structuredClone(cfg);
    this.logger = logger;
    this.activeSysapUuid = cfg.sysapUuid || '00000000-0000-0000-0000-000000000000';
  }

  public isConfigured(): boolean {
    return Boolean(this.cfg.host && this.cfg.username && this.cfg.password);
  }

  public getStatus(): SysApStatus {
    let controllable = 0;
    for (const ch of this.channels.values()) {
      if (ch.detectedType !== 'excluded') controllable++;
    }
    return {
      status: this.status,
      sysapName: this.sysapName,
      sysapUuid: this.activeSysapUuid,
      host: this.cfg.host,
      protocol: this.cfg.protocol,
      port: this.cfg.port,
      wsConnected: this.wsConnected,
      lastDiscoveryAt: this.lastDiscoveryAt,
      lastWsMessageAt: this.lastWsMessageAt,
      lastError: this.lastError,
      discoveredChannelCount: this.channels.size,
      controllableChannelCount: controllable,
    };
  }

  public getChannels(): DiscoveredChannel[] {
    return Array.from(this.channels.values());
  }

  public getSysApFloors(): SysApFloorHierarchy[] {
    return structuredClone(this.sysapFloors);
  }

  public getChannel(channelKey: string): DiscoveredChannel | undefined {
    return this.channels.get(channelKey);
  }

  public getState(channelKey: string): ChannelState | undefined {
    const s = this.states.get(channelKey);
    return s ? { ...s } : undefined;
  }

  public getAllStates(): Record<string, ChannelState> {
    const out: Record<string, ChannelState> = {};
    for (const [k, v] of this.states.entries()) {
      out[k] = { ...v };
    }
    return out;
  }

  public async updateConfig(nextCfg: SysApConfig): Promise<void> {
    this.stop();
    this.cfg = structuredClone(nextCfg);
    this.activeSysapUuid = nextCfg.sysapUuid || '00000000-0000-0000-0000-000000000000';
    this.lastError = null;
    this.stopped = false;
    await this.start();
  }

  public async start(): Promise<void> {
    this.stopped = false;
    if (!this.isConfigured()) {
      this.status = 'unconfigured';
      this.logger.info('freeathome', 'SysAP connection not yet configured — waiting for setup in Web UI');
      this.emitStatus();
      return;
    }

    this.status = 'connecting';
    this.emitStatus();

    try {
      await this.discover();
      this.connectWebSocket();
      this.schedulePollFallback();
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      this.status = 'error';
      this.lastError = msg;
      this.logger.error('freeathome', `Initial SysAP discovery failed: ${msg}`, {
        host: this.cfg.host,
        port: this.cfg.port,
        protocol: this.cfg.protocol,
      });
      this.emitStatus();
      this.scheduleReconnect();
    }
  }

  public stop(): void {
    this.stopped = true;
    if (this.reconnectTimer) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = null;
    }
    if (this.heartbeatTimer) {
      clearInterval(this.heartbeatTimer);
      this.heartbeatTimer = null;
    }
    if (this.pollTimer) {
      clearInterval(this.pollTimer);
      this.pollTimer = null;
    }
    if (this.dirtyReloadTimer) {
      clearTimeout(this.dirtyReloadTimer);
      this.dirtyReloadTimer = null;
    }
    if (this.ws) {
      try {
        this.ws.removeAllListeners();
        this.ws.terminate();
      } catch {
        // ignore
      }
      this.ws = null;
    }
    this.wsConnected = false;
  }

  public async testConnection(testCfg: SysApConfig): Promise<TestConnectionResult> {
    const start = Date.now();
    try {
      const json = await this.httpRequestJson<RawConfigurationResponse>(
        testCfg,
        'GET',
        '/fhapi/v1/api/rest/configuration',
      );
      const parsed = parseConfigurationTree(json);
      const supported = parsed.channels.filter((c) => c.detectedType !== 'excluded').length;
      const latencyMs = Date.now() - start;
      this.logger.info('freeathome.rest', 'Connection test succeeded', {
        host: testCfg.host,
        protocol: testCfg.protocol,
        port: testCfg.port,
        sysapName: parsed.sysapName,
        totalChannels: parsed.channels.length,
        supportedChannels: supported,
        latencyMs,
      });
      return {
        ok: true,
        latencyMs,
        sysapName: parsed.sysapName,
        sysapUuid: parsed.sysapUuid,
        totalChannels: parsed.channels.length,
        supportedChannels: supported,
      };
    } catch (err) {
      const latencyMs = Date.now() - start;
      const error = err instanceof Error ? err.message : String(err);
      this.logger.warn('freeathome.rest', `Connection test failed: ${error}`, {
        host: testCfg.host,
        protocol: testCfg.protocol,
        port: testCfg.port,
        latencyMs,
      });
      return { ok: false, latencyMs, error };
    }
  }

  public async discover(): Promise<DiscoveredChannel[]> {
    if (!this.isConfigured()) {
      throw new Error('SysAP connection is not configured');
    }

    const t0 = Date.now();
    this.logger.debug('freeathome.discovery', 'Fetching full configuration from SysAP...', {
      host: this.cfg.host,
      port: this.cfg.port,
      protocol: this.cfg.protocol,
    });

    const json = await this.httpRequestJson<RawConfigurationResponse>(
      this.cfg,
      'GET',
      '/fhapi/v1/api/rest/configuration',
    );
    const parsed = parseConfigurationTree(json);

    // Capture live SysAP floor -> room hierarchy from /fhapi/v1/api/rest/configuration
    const rawRoot = json?.[parsed.sysapUuid] ?? Object.values(json ?? {})[0];
    const rawFloors = rawRoot?.floorplan?.floors ?? {};
    this.sysapFloors = Object.entries(rawFloors).map(([floorId, fObj]) => ({
      floorId,
      name: (fObj?.name || `Floor ${floorId}`).trim(),
      rooms: Object.entries(fObj?.rooms ?? {}).map(([roomId, rObj]) => ({
        roomId,
        name: (rObj?.name || `Room ${roomId}`).trim(),
      })),
    }));

    this.sysapName = parsed.sysapName;
    if (parsed.sysapUuid) {
      this.activeSysapUuid = parsed.sysapUuid;
    }

    const prevReachable = new Map<string, boolean>();
    for (const [k, oldCh] of this.channels.entries()) {
      prevReachable.set(k, !oldCh.unresponsive && !oldCh.defect);
    }

    this.channels.clear();
    for (const ch of parsed.channels) {
      this.channels.set(ch.key, ch);
    }

    for (const [key, state] of parsed.initialStates.entries()) {
      this.states.set(key, state);
    }

    // Emit reachability changes discovered via poll/re-discovery (without removing devices!)
    for (const ch of parsed.channels) {
      const nextReachable = !ch.unresponsive && !ch.defect;
      if (prevReachable.has(ch.key) && prevReachable.get(ch.key) !== nextReachable) {
        this.logger.warn(
          'freeathome.discovery',
          `Reachability changed for "${ch.defaultName}" (${ch.key}): ${nextReachable ? 'BACK ONLINE' : 'UNRESPONSIVE / OFFLINE'}`,
          { channelKey: ch.key, unresponsive: ch.unresponsive, defect: ch.defect, reachable: nextReachable },
        );
        const ev: ReachabilityChangeEvent = {
          channelKey: ch.key,
          channel: ch,
          unresponsive: ch.unresponsive,
          defect: ch.defect,
          reachable: nextReachable,
          source: 'discovery',
        };
        this.emit('reachabilityChanged', ev);
      }
    }

    this.lastDiscoveryAt = new Date().toISOString();
    this.lastError = null;
    if (this.status !== 'connected') {
      this.status = 'connected';
    }

    const controllable = parsed.channels.filter((c) => c.detectedType !== 'excluded').length;
    const latencyMs = Date.now() - t0;
    this.logger.info(
      'freeathome.discovery',
      `Discovered ${parsed.channels.length} channels (${controllable} actuators/sensors) from "${this.sysapName}" in ${latencyMs}ms`,
      {
        sysapUuid: this.activeSysapUuid,
        totalChannels: parsed.channels.length,
        controllableChannels: controllable,
        latencyMs,
      },
    );

    this.emit('discovered', parsed.channels);
    this.emitStatus();
    return parsed.channels;
  }

  public async setDatapoint(serial: string, channelId: string, dpId: string, value: string): Promise<void> {
    if (!this.isConfigured()) {
      throw new Error('SysAP connection is not configured');
    }

    const uuid = this.cfg.sysapUuid || this.activeSysapUuid || '00000000-0000-0000-0000-000000000000';
    const pathUrl = `/fhapi/v1/api/rest/datapoint/${encodeURIComponent(uuid)}/${encodeURIComponent(
      `${serial}.${channelId}.${dpId}`,
    )}`;
    const t0 = Date.now();

    try {
      await this.httpRequestRaw(this.cfg, 'PUT', pathUrl, value, 'text/plain');
      const latencyMs = Date.now() - t0;
      const ch = this.channels.get(`${serial}/${channelId}`);
      this.logger.info(
        'freeathome.rest',
        `PUT ${serial}/${channelId}/${dpId} = "${value}" (${ch?.defaultName ?? serial}) [${latencyMs}ms]`,
        { serial, channelId, dpId, value, latencyMs },
      );
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      this.logger.error(
        'freeathome.rest',
        `PUT ${serial}/${channelId}/${dpId} = "${value}" failed: ${msg}`,
        { serial, channelId, dpId, value },
      );
      throw err;
    }
  }

  // High-level dynamic actuator commands (never hard-coded dp IDs)
  public async setOnOff(channelKey: string, on: boolean): Promise<void> {
    const ch = this.requireControllableChannel(channelKey);
    if (ch.bindings.switchInput) {
      await this.setDatapoint(ch.serial, ch.channelId, ch.bindings.switchInput, on ? '1' : '0');
      this.applyOptimisticState(channelKey, ch.bindings.switchInput, on ? '1' : '0', { on });
      return;
    }
    if (ch.bindings.valveInput) {
      const pwmVal = on ? '100' : '0';
      await this.setDatapoint(ch.serial, ch.channelId, ch.bindings.valveInput, pwmVal);
      this.applyOptimisticState(channelKey, ch.bindings.valveInput, pwmVal, {
        on,
        heatingDemand: on ? 100 : 0,
      });
      return;
    }
    throw new Error(`Channel ${channelKey} (${ch.defaultName}) has no switch or valve input datapoint`);
  }

  public async setBrightness(channelKey: string, percent: number): Promise<void> {
    const ch = this.requireControllableChannel(channelKey);
    const clamped = Math.max(0, Math.min(100, Math.round(percent)));
    const dp = ch.bindings.dimLevelInput;
    if (!dp) {
      // Fallback to binary on/off if reassigned or binary switch
      await this.setOnOff(channelKey, clamped > 0);
      return;
    }
    await this.setDatapoint(ch.serial, ch.channelId, dp, String(clamped));
    this.applyOptimisticState(channelKey, dp, String(clamped), {
      brightness: clamped,
      on: clamped > 0,
    });
  }

  public async setBlindPosition(channelKey: string, percent: number): Promise<void> {
    const ch = this.requireControllableChannel(channelKey);
    const clamped = Math.max(0, Math.min(100, Math.round(percent)));
    if (ch.bindings.blindPositionInput) {
      await this.setDatapoint(ch.serial, ch.channelId, ch.bindings.blindPositionInput, String(clamped));
      this.applyOptimisticState(channelKey, ch.bindings.blindPositionInput, String(clamped), {
        position: clamped,
      });
      return;
    }
    if (ch.bindings.blindMoveInput) {
      // Simple up (0) / down (1) actuator without absolute positioning
      const dir = clamped >= 50 ? '1' : '0';
      await this.setDatapoint(ch.serial, ch.channelId, ch.bindings.blindMoveInput, dir);
      this.applyOptimisticState(channelKey, ch.bindings.blindMoveInput, dir, {
        position: clamped >= 50 ? 100 : 0,
      });
      return;
    }
    throw new Error(`Channel ${channelKey} (${ch.defaultName}) has no blind control datapoint`);
  }

  public async stopBlind(channelKey: string): Promise<void> {
    const ch = this.requireControllableChannel(channelKey);
    const dp = ch.bindings.blindStopInput;
    if (!dp) {
      this.logger.debug('freeathome.rest', `Channel ${channelKey} has no blind stop datapoint; skipping stop`);
      return;
    }
    await this.setDatapoint(ch.serial, ch.channelId, dp, '1');
  }

  public async setSlatPosition(channelKey: string, percent: number): Promise<void> {
    const ch = this.requireControllableChannel(channelKey);
    const clamped = Math.max(0, Math.min(100, Math.round(percent)));
    const dp = ch.bindings.slatPositionInput;
    if (!dp) return;
    await this.setDatapoint(ch.serial, ch.channelId, dp, String(clamped));
    this.applyOptimisticState(channelKey, dp, String(clamped), { slatPosition: clamped });
  }

  public async setThermostatSetpoint(channelKey: string, celsius: number): Promise<void> {
    const ch = this.requireControllableChannel(channelKey);
    const dp = ch.bindings.thermostatSetpointInput;
    if (!dp) {
      throw new Error(`Channel ${channelKey} (${ch.defaultName}) has no thermostat setpoint datapoint`);
    }
    const clamped = Math.max(5, Math.min(35, Math.round(celsius * 2) / 2));
    const val = clamped.toFixed(1);
    await this.setDatapoint(ch.serial, ch.channelId, dp, val);
    this.applyOptimisticState(channelKey, dp, val, { targetTemperature: clamped });
  }

  public async setThermostatEnabled(channelKey: string, enabled: boolean): Promise<void> {
    const ch = this.requireControllableChannel(channelKey);
    const dp = ch.bindings.thermostatOnOffInput;
    if (!dp) {
      this.logger.warn('freeathome.rest', `Channel ${channelKey} has no thermostat on/off datapoint`);
      return;
    }
    const val = enabled ? '1' : '0';
    await this.setDatapoint(ch.serial, ch.channelId, dp, val);
    this.applyOptimisticState(channelKey, dp, val, { thermostatEnabled: enabled });
  }

  public async getPairings(): Promise<Array<{ sensor: string; actuator: string }>> {
    if (!this.isConfigured()) throw new Error('SysAP connection is not configured');
    const raw = await this.httpRequestJson<unknown>(this.cfg, 'GET', '/fhapi/v1/api/rest/pairings');
    if (Array.isArray(raw)) {
      return raw.filter(
        (item): item is { sensor: string; actuator: string } =>
          Boolean(item && typeof item === 'object' && typeof (item as any).sensor === 'string' && typeof (item as any).actuator === 'string'),
      );
    }
    return [];
  }

  public async renameSysApDevice(serial: string, displayName: string): Promise<unknown> {
    if (!this.isConfigured()) throw new Error('SysAP connection is not configured');
    const clean = displayName.trim();
    if (!clean) throw new Error('displayName cannot be empty');
    const uuid = this.cfg.sysapUuid || this.activeSysapUuid || '00000000-0000-0000-0000-000000000000';
    const urlPath = `/fhapi/v1/api/rest/device/${encodeURIComponent(uuid)}/${encodeURIComponent(serial)}`;
    const text = await this.httpRequestRaw(this.cfg, 'POST', urlPath, JSON.stringify({ displayName: clean }), 'application/json');
    this.logger.info('freeathome.rest', `Renamed SysAP device ${serial} -> "${clean}"`, { serial, displayName: clean });
    try {
      return JSON.parse(text);
    } catch {
      return { raw: text };
    }
  }

  public async renameSysApChannel(serial: string, channelId: string, displayName: string): Promise<unknown> {
    if (!this.isConfigured()) throw new Error('SysAP connection is not configured');
    const clean = displayName.trim();
    if (!clean) throw new Error('displayName cannot be empty');
    const uuid = this.cfg.sysapUuid || this.activeSysapUuid || '00000000-0000-0000-0000-000000000000';
    const urlPath = `/fhapi/v1/api/rest/channel/${encodeURIComponent(uuid)}/${encodeURIComponent(`${serial}.${channelId}`)}`;
    const text = await this.httpRequestRaw(this.cfg, 'POST', urlPath, JSON.stringify({ displayName: clean }), 'application/json');
    this.logger.info('freeathome.rest', `Renamed SysAP channel ${serial}/${channelId} -> "${clean}"`, {
      serial,
      channelId,
      displayName: clean,
    });
    try {
      return JSON.parse(text);
    } catch {
      return { raw: text };
    }
  }

  public async upsertVirtualDevice(
    serial: string,
    opts: { type: string; displayName?: string; ttl?: string; floor?: string; room?: string },
  ): Promise<unknown> {
    if (!this.isConfigured()) throw new Error('SysAP connection is not configured');
    const uuid = this.cfg.sysapUuid || this.activeSysapUuid || '00000000-0000-0000-0000-000000000000';
    const urlPath = `/fhapi/v1/api/rest/virtualdevice/${encodeURIComponent(uuid)}/${encodeURIComponent(serial)}`;
    const props: Record<string, unknown> = {
      ttl: opts.ttl ?? '-1',
    };
    if (opts.displayName) props.displayname = opts.displayName;
    if (opts.floor) props.floor = opts.floor;
    if (opts.room) props.room = opts.room;
    const body = JSON.stringify({ type: opts.type, properties: props });
    const text = await this.httpRequestRaw(this.cfg, 'PUT', urlPath, body, 'application/json');
    this.logger.info('freeathome.rest', `Upserted virtual device ${serial} (${opts.type}, ttl=${props.ttl})`, {
      serial,
      type: opts.type,
      ttl: props.ttl,
    });
    try {
      return JSON.parse(text);
    } catch {
      return { raw: text };
    }
  }

  public async sendNotification(opts: {
    topicId?: string;
    subject: string;
    body: string;
    style?: 'styleInfo' | 'styleWarn' | 'styleAlert';
    timeoutMinutes?: number;
  }): Promise<unknown> {
    if (!this.isConfigured()) throw new Error('SysAP connection is not configured');
    const payload = {
      formatVersion: 1,
      topicId: opts.topicId || 'matterbridge-freeathome',
      timeoutMinutes: opts.timeoutMinutes ?? 60,
      displayHints: [opts.style || 'styleInfo'],
      retention: 7,
      terminals: ['app', 'panel', 'ui'],
      content: {
        utf8: {
          en: {
            title: opts.subject,
            body: opts.body,
          },
          de: {
            title: opts.subject,
            body: opts.body,
          },
        },
      },
    };
    const text = await this.httpRequestRaw(
      this.cfg,
      'POST',
      '/fhapi/v1/api/rest/notification',
      JSON.stringify(payload),
      'application/json',
    );
    this.logger.info('freeathome.rest', `Posted SysAP notification "${opts.subject}"`);
    try {
      return JSON.parse(text);
    } catch {
      return { raw: text };
    }
  }

  private requireChannel(channelKey: string): DiscoveredChannel {
    const ch = this.channels.get(channelKey);
    if (!ch) throw new Error(`Unknown free@home channel: ${channelKey}`);
    return ch;
  }

  private requireControllableChannel(channelKey: string): DiscoveredChannel {
    const ch = this.requireChannel(channelKey);
    if (ch.unresponsive || ch.defect) {
      const reason = ch.defect ? 'defect' : 'unresponsive / offline (no power)';
      this.logger.warn('freeathome.rest', `Blocked command on ${reason} device "${ch.defaultName}" (${channelKey})`, {
        channelKey,
        unresponsive: ch.unresponsive,
        defect: ch.defect,
      });
      throw new Error(`Device "${ch.defaultName}" is currently ${reason}`);
    }
    return ch;
  }

  private applyOptimisticState(
    channelKey: string,
    dpId: string,
    rawValue: string,
    patch: Partial<ChannelState>,
  ): void {
    const ch = this.channels.get(channelKey);
    if (!ch) return;
    const prev = this.states.get(channelKey) ?? {};
    const next: ChannelState = {
      ...prev,
      ...patch,
      lastUpdated: new Date().toISOString(),
    };
    this.states.set(channelKey, next);
    const event: StateChangeEvent = {
      channelKey,
      channel: ch,
      state: { ...next },
      dpId,
      rawValue,
      source: 'command',
    };
    this.emit('stateChanged', event);
  }

  private connectWebSocket(): void {
    if (this.stopped || !this.isConfigured()) return;

    if (this.ws) {
      try {
        this.ws.removeAllListeners();
        this.ws.terminate();
      } catch {
        // ignore
      }
      this.ws = null;
    }

    const wsProto = this.cfg.protocol === 'https' ? 'wss' : 'ws';
    const wsUrl = `${wsProto}://${this.cfg.host}:${this.cfg.port}/fhapi/v1/api/ws`;
    const authHeader = `Basic ${Buffer.from(`${this.cfg.username}:${this.cfg.password}`).toString('base64')}`;

    this.logger.info('freeathome.ws', `Connecting WebSocket to ${wsUrl}`);
    const ws = new WebSocket(wsUrl, {
      headers: { Authorization: authHeader },
      rejectUnauthorized: this.cfg.rejectUnauthorized,
      handshakeTimeout: 10000,
    });
    this.ws = ws;

    ws.on('open', () => {
      this.wsConnected = true;
      this.reconnectAttempt = 0;
      this.status = 'connected';
      this.lastError = null;
      this.logger.info('freeathome.ws', 'WebSocket connected — listening for real-time free@home events');
      this.emitStatus();

      if (this.heartbeatTimer) clearInterval(this.heartbeatTimer);
      this.heartbeatTimer = setInterval(() => {
        if (this.ws && this.ws.readyState === WebSocket.OPEN) {
          try {
            this.ws.ping();
          } catch {
            // handled by close/error
          }
        }
      }, 30000);
    });

    ws.on('message', (data: WebSocket.RawData) => {
      this.lastWsMessageAt = new Date().toISOString();
      const text = typeof data === 'string' ? data : data.toString('utf-8');
      this.handleWebSocketMessage(text);
    });

    ws.on('error', (err) => {
      const msg = err instanceof Error ? err.message : String(err);
      this.lastError = `WebSocket error: ${msg}`;
      this.logger.warn('freeathome.ws', `WebSocket error: ${msg}`);
    });

    ws.on('close', (code, reasonBuf) => {
      const reason = reasonBuf.toString('utf-8');
      this.wsConnected = false;
      if (this.heartbeatTimer) {
        clearInterval(this.heartbeatTimer);
        this.heartbeatTimer = null;
      }
      if (this.stopped) return;

      this.status = 'reconnecting';
      this.logger.warn('freeathome.ws', `WebSocket closed (code=${code}${reason ? `, reason=${reason}` : ''})`);
      this.emitStatus();
      this.scheduleReconnect();
    });
  }

  private scheduleReconnect(): void {
    if (this.stopped || this.reconnectTimer) return;
    const delayMs = Math.min(30000, 2000 * Math.pow(1.6, this.reconnectAttempt));
    this.reconnectAttempt++;
    this.logger.info('freeathome.ws', `Scheduling SysAP reconnect in ${Math.round(delayMs / 1000)}s (attempt ${this.reconnectAttempt})`);
    this.reconnectTimer = setTimeout(async () => {
      this.reconnectTimer = null;
      if (this.stopped) return;
      try {
        if (this.channels.size === 0) {
          await this.discover();
        }
        this.connectWebSocket();
      } catch (err) {
        const msg = err instanceof Error ? err.message : String(err);
        this.lastError = msg;
        this.status = 'error';
        this.logger.error('freeathome.ws', `Reconnect failed: ${msg}`);
        this.emitStatus();
        this.scheduleReconnect();
      }
    }, delayMs);
  }

  private schedulePollFallback(): void {
    if (this.pollTimer) clearInterval(this.pollTimer);
    const intervalMs = Math.max(15000, (this.cfg.pollFallbackSeconds || 300) * 1000);
    this.pollTimer = setInterval(async () => {
      if (this.stopped || !this.isConfigured()) return;
      try {
        this.logger.debug('freeathome.discovery', 'Running periodic fallback state sync...');
        await this.discover();
      } catch (err) {
        const msg = err instanceof Error ? err.message : String(err);
        this.logger.warn('freeathome.discovery', `Periodic fallback sync failed: ${msg}`);
      }
    }, intervalMs);
  }

  public handleWebSocketMessage(rawText: string): void {
    let payload: RawWebSocketMessage;
    try {
      payload = JSON.parse(rawText) as RawWebSocketMessage;
    } catch (err) {
      this.logger.warn('freeathome.ws', 'Received non-JSON WebSocket frame', {
        preview: rawText.slice(0, 120),
      });
      return;
    }

    for (const [uuid, body] of Object.entries(payload)) {
      if (!body || typeof body !== 'object') continue;

      if (body.datapoints && typeof body.datapoints === 'object') {
        for (const [dpPath, rawValue] of Object.entries(body.datapoints)) {
          this.applyDatapointUpdate(dpPath, String(rawValue));
        }
      }

      // Live device-level updates over WS (e.g. Hue lamp powered off -> unresponsive: true)
      if (body.devices && typeof body.devices === 'object') {
        for (const [serial, devPatch] of Object.entries(body.devices as Record<string, any>)) {
          if (!devPatch || typeof devPatch !== 'object') continue;
          const hasUnresp = typeof devPatch.unresponsive === 'boolean';
          const hasDefect = typeof devPatch.defect === 'boolean';
          if (!hasUnresp && !hasDefect) continue;
          for (const ch of this.channels.values()) {
            if (ch.serial !== serial) continue;
            const prevReachable = !ch.unresponsive && !ch.defect;
            if (hasUnresp) ch.unresponsive = devPatch.unresponsive;
            if (hasDefect) ch.defect = devPatch.defect;
            const nextReachable = !ch.unresponsive && !ch.defect;
            if (prevReachable !== nextReachable) {
              this.logger.warn(
                'freeathome.ws',
                `Device "${ch.defaultName}" (${ch.key}) is now ${nextReachable ? 'ONLINE (reachable)' : 'UNRESPONSIVE / OFFLINE'}`,
                { channelKey: ch.key, unresponsive: ch.unresponsive, defect: ch.defect, reachable: nextReachable },
              );
              const ev: ReachabilityChangeEvent = {
                channelKey: ch.key,
                channel: ch,
                unresponsive: ch.unresponsive,
                defect: ch.defect,
                reachable: nextReachable,
                source: 'websocket',
              };
              this.emit('reachabilityChanged', ev);
            }
          }
        }
      }

      const dirty = body.configDirty === true || body.configDirty === 'true';
      const topologyChanged =
        dirty ||
        (Array.isArray(body.devicesAdded) && body.devicesAdded.length > 0) ||
        (Array.isArray(body.devicesRemoved) && body.devicesRemoved.length > 0);

      if (topologyChanged) {
        this.logger.info('freeathome.ws', 'SysAP reported topology/config change — scheduling re-discovery', {
          sysapUuid: uuid,
          configDirty: body.configDirty,
          devicesAdded: body.devicesAdded,
          devicesRemoved: body.devicesRemoved,
        });
        if (this.dirtyReloadTimer) clearTimeout(this.dirtyReloadTimer);
        this.dirtyReloadTimer = setTimeout(() => {
          this.dirtyReloadTimer = null;
          this.discover().catch((err) => {
            this.logger.error('freeathome.discovery', `Auto re-discovery failed: ${err instanceof Error ? err.message : String(err)}`);
          });
        }, 2500);
      }
    }
  }

  private applyDatapointUpdate(dpPath: string, rawValue: string): void {
    // Handles both "SERIAL/ch0000/odp0000" and "SERIAL.ch0000.odp0000"
    const parts = dpPath.includes('/') ? dpPath.split('/') : dpPath.split('.');
    if (parts.length < 3) {
      this.logger.debug('freeathome.ws', `Ignoring malformed datapoint path: ${dpPath}`, { rawValue });
      return;
    }

    const [serial, channelId, dpId] = parts;
    const channelKey = `${serial}/${channelId}`;
    const ch = this.channels.get(channelKey);
    if (!ch) {
      this.logger.debug('freeathome.ws', `Update for unknown channel ${channelKey}/${dpId} = "${rawValue}"`);
      return;
    }

    // Update raw datapoint snapshot & detect unchanged repeat frames (e.g. weather station heartbeats)
    const dpInfo = ch.datapoints.find((d) => d.id === dpId);
    const unchangedValue = dpInfo !== undefined && dpInfo.value === rawValue;
    if (dpInfo) {
      dpInfo.value = rawValue;
    }

    const prev = this.states.get(channelKey) ?? {};
    const next: ChannelState = { ...prev, lastUpdated: new Date().toISOString() };
    const b = ch.bindings;
    let meaningful = false;

    const parseBool = (v: string) => v === '1' || v.toLowerCase() === 'true';
    const parseNum = (v: string) => {
      const n = Number.parseFloat(v);
      return Number.isFinite(n) ? n : undefined;
    };

    if (dpId === b.switchOutput || (!b.switchOutput && dpId === b.switchInput)) {
      next.on = parseBool(rawValue);
      meaningful = true;
    }
    if (dpId === b.dimLevelOutput || (!b.dimLevelOutput && dpId === b.dimLevelInput)) {
      const n = parseNum(rawValue);
      if (n !== undefined) {
        next.brightness = Math.max(0, Math.min(100, Math.round(n)));
        if (next.on === undefined) next.on = next.brightness > 0;
        meaningful = true;
      }
    }
    if (dpId === b.blindPositionOutput || (!b.blindPositionOutput && dpId === b.blindPositionInput)) {
      const n = parseNum(rawValue);
      if (n !== undefined) {
        next.position = Math.max(0, Math.min(100, Math.round(n)));
        meaningful = true;
      }
    }
    if (dpId === b.slatPositionOutput || (!b.slatPositionOutput && dpId === b.slatPositionInput)) {
      const n = parseNum(rawValue);
      if (n !== undefined) {
        next.slatPosition = Math.max(0, Math.min(100, Math.round(n)));
        meaningful = true;
      }
    }
    if (dpId === b.thermostatMeasuredTempOutput || dpId === b.temperatureOutput) {
      const n = parseNum(rawValue);
      if (n !== undefined) {
        next.measuredTemperature = n;
        meaningful = true;
      }
    }
    if (dpId === b.thermostatSetpointOutput || (!b.thermostatSetpointOutput && dpId === b.thermostatSetpointInput)) {
      const n = parseNum(rawValue);
      if (n !== undefined) {
        next.targetTemperature = n;
        meaningful = true;
      }
    }
    if (dpId === b.thermostatOnOffOutput || (!b.thermostatOnOffOutput && dpId === b.thermostatOnOffInput)) {
      next.thermostatEnabled = parseBool(rawValue);
      meaningful = true;
    }
    if (dpId === b.thermostatHeatingDemandOutput || dpId === b.valveOutput) {
      const n = parseNum(rawValue);
      if (n !== undefined) {
        next.heatingDemand = Math.max(0, Math.min(100, Math.round(n)));
        if (dpId === b.valveOutput && !b.switchOutput) {
          next.on = n > 0;
        }
        meaningful = true;
      }
    }
    if (dpId === b.contactOutput) {
      next.contactOpen = parseBool(rawValue);
      meaningful = true;
    }
    if (dpId === b.motionOutput) {
      next.motionDetected = parseBool(rawValue);
      meaningful = true;
    }
    if (dpId === b.illuminanceOutput) {
      const n = parseNum(rawValue);
      if (n !== undefined) {
        next.illuminanceLux = Math.max(0, n);
        meaningful = true;
      }
    }

    this.states.set(channelKey, next);

    const pidLabel = dpInfo ? `${dpInfo.pairingName} (PID ${dpInfo.pairingId})` : dpId;
    if (meaningful && !unchangedValue) {
      // Log high-frequency analog telemetry (lux, room/outdoor temp, wind) at debug so Matter logs stay readable
      const isNoisyTelemetry =
        dpId === b.illuminanceOutput ||
        dpId === b.thermostatMeasuredTempOutput ||
        dpId === b.temperatureOutput ||
        dpId === b.thermostatHeatingDemandOutput;
      const logMethod = isNoisyTelemetry ? 'debug' : 'info';
      this.logger[logMethod](
        'freeathome.ws',
        `Event ${ch.defaultName} [${channelKey}/${dpId}] ${pidLabel} = "${rawValue}"`,
        { channelKey, dpId, pairingName: dpInfo?.pairingName ?? PAIRING_NAMES[dpInfo?.pairingId ?? -1], rawValue, state: next },
      );
      const event: StateChangeEvent = {
        channelKey,
        channel: ch,
        state: { ...next },
        dpId,
        rawValue,
        source: 'websocket',
      };
      this.emit('stateChanged', event);
    } else if (meaningful && unchangedValue) {
      this.logger.debug('freeathome.ws', `Unchanged repeat ${ch.defaultName} [${channelKey}/${dpId}] ${pidLabel} = "${rawValue}"`);
    } else {
      this.logger.debug('freeathome.ws', `Auxiliary datapoint ${channelKey}/${dpId} (${pidLabel}) = "${rawValue}"`);
    }
  }

  private emitStatus(): void {
    this.emit('statusChanged', this.getStatus());
  }

  private httpRequestJson<T>(cfg: SysApConfig, method: string, urlPath: string): Promise<T> {
    return this.httpRequestRaw(cfg, method, urlPath).then((text) => {
      try {
        return JSON.parse(text) as T;
      } catch (err) {
        throw new Error(`Invalid JSON from SysAP ${urlPath}: ${err instanceof Error ? err.message : String(err)}`);
      }
    });
  }

  private httpRequestRaw(
    cfg: SysApConfig,
    method: string,
    urlPath: string,
    body?: string,
    contentType?: string,
  ): Promise<string> {
    return new Promise((resolve, reject) => {
      const mod = cfg.protocol === 'https' ? https : http;
      const auth = Buffer.from(`${cfg.username}:${cfg.password}`).toString('base64');
      const headers: Record<string, string> = {
        Authorization: `Basic ${auth}`,
        Accept: 'application/json, text/plain, */*',
      };
      if (body !== undefined) {
        headers['Content-Type'] = contentType ?? 'text/plain';
        headers['Content-Length'] = String(Buffer.byteLength(body, 'utf-8'));
      }

      const req = mod.request(
        {
          hostname: cfg.host,
          port: cfg.port,
          path: urlPath,
          method,
          headers,
          timeout: 15000,
          ...(cfg.protocol === 'https' ? { rejectUnauthorized: cfg.rejectUnauthorized } : {}),
        },
        (res) => {
          const chunks: Buffer[] = [];
          res.on('data', (chunk: Buffer) => chunks.push(chunk));
          res.on('end', () => {
            const text = Buffer.concat(chunks).toString('utf-8');
            const code = res.statusCode ?? 0;
            if (code >= 200 && code < 300) {
              resolve(text);
            } else if (code === 401 || code === 403) {
              reject(new Error(`HTTP ${code} Unauthorized — verify Local API is enabled and UUID username/password are correct`));
            } else {
              reject(new Error(`HTTP ${code} on ${method} ${urlPath}: ${text.slice(0, 200)}`));
            }
          });
        },
      );

      req.on('timeout', () => {
        req.destroy(new Error(`Request timed out after 15s (${cfg.protocol}://${cfg.host}:${cfg.port}${urlPath})`));
      });
      req.on('error', (err) => {
        reject(new Error(`Connection error (${cfg.protocol}://${cfg.host}:${cfg.port}): ${err.message}`));
      });

      if (body !== undefined) {
        req.write(body);
      }
      req.end();
    });
  }
}
__FAH_MATTER_EOF_SRC_FREEATHOME_CLIENT_TS__
  cat <<'__FAH_MATTER_EOF_SRC_MATTER_DEVICES_TS__' >"${APP_DIR}/src/matter/devices.ts"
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
__FAH_MATTER_EOF_SRC_MATTER_DEVICES_TS__
  cat <<'__FAH_MATTER_EOF_SRC_MATTER_BRIDGE_TS__' >"${APP_DIR}/src/matter/bridge.ts"
import dgram from 'node:dgram';
import { EventEmitter } from 'node:events';
import fs from 'node:fs';
import path from 'node:path';
import QRCode from 'qrcode';
import {
  Endpoint,
  Environment,
  LogFormat,
  LogLevel as MatterLogLevel,
  Logger as MatterLogger,
  ServerNode,
  ServerNodeStore,
  StorageService,
} from '@matter/main';
import { AdministratorCommissioningServer } from '@matter/main/behaviors/administrator-commissioning';
import { AdministratorCommissioning } from '@matter/main/clusters/administrator-commissioning';
import { AggregatorEndpoint } from '@matter/main/endpoints';
import { ChannelManager, DeviceCommissioner, FailsafeContext, MdnsService, SessionManager } from '@matter/main/protocol';
import type { DeviceOverride, MatterBridgeConfig, MatterDeviceType } from '../config.js';
import type { ChannelState, DiscoveredChannel } from '../freeathome/types.js';
import type { StructuredLogger } from '../logger.js';
import {
  type BridgeCommandDelegate,
  type ManagedBridgedEndpoint,
  PLUG_EQUIVALENT_TYPES,
  buildEndpointId,
  createBridgedEndpoint,
  isSameMatterClusterType,
  pushStateToEndpoint,
  resolveDisplayName,
  resolveMatterType,
} from './devices.js';

export interface FabricSummary {
  fabricIndex: number;
  fabricId: string;
  nodeId: string;
  label: string;
  rootVendorId: number;
  vendorName: string;
}

export interface BridgedEndpointInfo {
  channelKey: string;
  endpointId: string;
  endpointNumber: number | null;
  matterType: Exclude<MatterDeviceType, 'excluded'>;
  displayName: string;
  reachable: boolean;
}

export interface ActiveSessionSummary {
  sessionId: string;
  fabricIndex: number | null;
  fabricLabel: string;
  vendorName: string;
  peerNodeId: string;
  peerAddress: string | null;
  isPeerActive: boolean;
  activeSubscriptions: number;
  lastInteractionAt: string | null;
  lastActiveAt: string | null;
}

export interface MatterBridgeStatus {
  running: boolean;
  commissioned: boolean;
  port: number;
  bridgeName: string;
  serialNumber: string;
  passcode: number;
  discriminator: number;
  qrPairingCode: string;
  manualPairingCode: string;
  qrSvg: string;
  commissioningWindowStatus: string;
  fabrics: FabricSummary[];
  activeSessions: ActiveSessionSummary[];
  activeSessionCount: number;
  activeSubscriptionCount: number;
  lastControllerSeenAt: string | null;
  disconnectedSince: string | null;
  lastMdnsAnnounceAt: string | null;
  mdnsAnnounceCount: number;
  mdnsTtlPatched: boolean;
  healthWarning: string | null;
  bridgedCount: number;
  bridgedEndpoints: BridgedEndpointInfo[];
  lastError: string | null;
}

const KNOWN_FABRIC_VENDORS: Record<number, string> = {
  0x134b: 'Home Assistant',
  0x1349: 'Apple Home',
  0x1384: 'Apple Keychain',
  0x6006: 'Google Home',
  0x1002: 'Amazon Alexa',
  0x10e1: 'Samsung SmartThings',
  0xfff1: 'Matter Test Controller',
};

let matterLoggerWired = false;
let mdnsTtlPatchInstalled = false;

/**
 * RFC 6762 §11 requires mDNS packets (UDP port 5353) to be sent with IP TTL / IPv6 hop limit = 255.
 * @matter/nodejs leaves Node's default multicast TTL at 1, which causes strict mDNS responders
 * and cross-VLAN mDNS reflectors to drop or mishandle announcements.
 */
function installMdnsTtlPatch(logger: StructuredLogger): boolean {
  if (mdnsTtlPatchInstalled) return true;
  try {
    const proto = dgram.Socket.prototype as unknown as {
      bind: (...args: unknown[]) => dgram.Socket;
    };
    const origBind = proto.bind;
    proto.bind = function patchedBind(this: dgram.Socket, ...args: unknown[]) {
      this.once('listening', () => {
        try {
          const addr = this.address();
          if (addr && addr.port === 5353) {
            this.setMulticastTTL(255);
            this.setTTL(255);
            logger.debug('matter.mdns', `Enforced RFC 6762 TTL=255 on mDNS socket (${addr.family} ${addr.address}:${addr.port})`);
          }
        } catch (err) {
          logger.debug('matter.mdns', `Could not set TTL=255 on UDP socket: ${err instanceof Error ? err.message : String(err)}`);
        }
      });
      return origBind.apply(this, args);
    };
    mdnsTtlPatchInstalled = true;
    return true;
  } catch (err) {
    logger.warn('matter.mdns', `Failed to install mDNS TTL=255 patch: ${err instanceof Error ? err.message : String(err)}`);
    return false;
  }
}

function wireMatterLogger(logger: StructuredLogger): void {
  if (matterLoggerWired) return;
  matterLoggerWired = true;

  try {
    MatterLogger.level = MatterLogLevel.INFO;
    MatterLogger.format = LogFormat.PLAIN;
    MatterLogger.destinations.default.write = (text: string, message: any) => {
      const levelNum = typeof message?.level === 'number' ? message.level : MatterLogLevel.INFO;
      const facility = message?.facility ? `matter.${String(message.facility).toLowerCase()}` : 'matter.stack';
      // Strip leading timestamp/level prefix from plain formatted line
      const cleaned = text.replace(/^\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2}\.\d+\s+\w+\s+\S+\s*/, '').trim();
      if (!cleaned) return;
      if (levelNum >= MatterLogLevel.ERROR) {
        logger.error(facility, cleaned);
      } else if (levelNum >= MatterLogLevel.WARN) {
        logger.warn(facility, cleaned);
      } else if (levelNum >= MatterLogLevel.INFO) {
        logger.info(facility, cleaned);
      } else {
        logger.debug(facility, cleaned);
      }
    };
  } catch {
    // Fallback gracefully if internal Logger structure differs
  }
}

export class FreeAtHomeMatterBridge extends EventEmitter {
  private cfg: MatterBridgeConfig;
  private delegate: BridgeCommandDelegate;
  private logger: StructuredLogger;

  private serverNode: ServerNode | null = null;
  private aggregator: Endpoint<typeof AggregatorEndpoint> | null = null;
  private endpoints = new Map<string, ManagedBridgedEndpoint>();
  private running = false;
  private lastError: string | null = null;
  private cachedQrSvg = '';
  private cachedQrCode = '';
  private syncLock: Promise<void> = Promise.resolve();
  private localCommissioningOpen = false;
  private localCommissioningTimer: NodeJS.Timeout | null = null;
  private suppressEndCallbackStateReset = false;
  private watchdogTimer: NodeJS.Timeout | null = null;
  private lastControllerSeenAt: string | null = null;
  private disconnectedSinceMs: number | null = null;
  private lastWatchdogReannounceMs = 0;
  private lastMdnsAnnounceAt: string | null = null;
  private mdnsAnnounceCount = 0;

  constructor(cfg: MatterBridgeConfig, delegate: BridgeCommandDelegate, logger: StructuredLogger) {
    super();
    this.setMaxListeners(50);
    this.cfg = structuredClone(cfg);
    this.delegate = delegate;
    this.logger = logger;
    installMdnsTtlPatch(logger);
    wireMatterLogger(logger);
  }

  public async start(initialSync?: {
    channels: DiscoveredChannel[];
    states: Record<string, ChannelState>;
    overrides: Record<string, DeviceOverride>;
  }): Promise<void> {
    if (this.running) return;
    this.lastError = null;

    fs.mkdirSync(this.cfg.storagePath, { recursive: true, mode: 0o750 });

    const env = Environment.default;
    const storageService = env.get(StorageService);
    storageService.location = this.cfg.storagePath;

    this.logger.info('matter.node', `Starting Matter Bridge "${this.cfg.bridgeName}" on UDP port ${this.cfg.port}`, {
      storagePath: this.cfg.storagePath,
      port: this.cfg.port,
      discriminator: this.cfg.discriminator,
      serialNumber: this.cfg.serialNumber,
    });

    try {
      const bridgeRef = this;
      class BridgeAdministratorCommissioningServer extends AdministratorCommissioningServer {
        override async revokeCommissioning(): Promise<void> {
          if (this.internal.commissioningWindowTimeout === undefined && bridgeRef.isLocalCommissioningOpen()) {
            await bridgeRef.endLocalBasicWindowOnly('controller-revoke');
            this.state.windowStatus = AdministratorCommissioning.CommissioningWindowStatus.WindowNotOpen;
            this.state.adminFabricIndex = null;
            this.state.adminVendorId = null;
            return;
          }
          return super.revokeCommissioning();
        }

        override async openCommissioningWindow(request: Parameters<AdministratorCommissioningServer['openCommissioningWindow']>[0]): Promise<void> {
          if (bridgeRef.isLocalCommissioningOpen()) {
            await bridgeRef.endLocalBasicWindowOnly('controller-enhanced-handoff');
            this.state.windowStatus = AdministratorCommissioning.CommissioningWindowStatus.WindowNotOpen;
            this.state.adminFabricIndex = null;
            this.state.adminVendorId = null;
          }
          return super.openCommissioningWindow(request);
        }

        override async openBasicCommissioningWindow(request: Parameters<AdministratorCommissioningServer['openBasicCommissioningWindow']>[0]): Promise<void> {
          if (bridgeRef.isLocalCommissioningOpen()) {
            await bridgeRef.endLocalBasicWindowOnly('controller-basic-handoff');
            this.state.windowStatus = AdministratorCommissioning.CommissioningWindowStatus.WindowNotOpen;
            this.state.adminFabricIndex = null;
            this.state.adminVendorId = null;
          }
          return super.openBasicCommissioningWindow(request);
        }
      }

      const AdminCommBehavior = BridgeAdministratorCommissioningServer.with(
        AdministratorCommissioning.Feature.Basic,
      );
      const serverNode = await ServerNode.create(ServerNode.RootEndpoint.with(AdminCommBehavior), {
        id: 'freeathome-matter-bridge',
        network: {
          port: this.cfg.port,
        },
        commissioning: {
          passcode: this.cfg.passcode,
          discriminator: this.cfg.discriminator,
        },
        productDescription: {
          name: this.cfg.bridgeName,
          deviceType: AggregatorEndpoint.deviceType,
        },
        basicInformation: {
          vendorName: this.cfg.vendorName,
          vendorId: this.cfg.vendorId as any,
          nodeLabel: this.cfg.bridgeName,
          productName: this.cfg.productName,
          productLabel: this.cfg.productName,
          productId: this.cfg.productId,
          serialNumber: this.cfg.serialNumber,
          uniqueId: `UID-${this.cfg.serialNumber}`,
          hardwareVersion: 1,
          hardwareVersionString: '1.0',
          softwareVersion: 1,
          softwareVersionString: '1.0.0',
          capabilityMinima: {
            caseSessionsPerFabric: 10,
            subscriptionsPerFabric: 10,
          },
          maxPathsPerInvoke: 10,
        },
      });

      const aggregator = new Endpoint(AggregatorEndpoint, {
        id: 'aggregator',
      });
      await serverNode.add(aggregator);

      serverNode.events.commissioning.commissioned.on(() => {
        this.logger.info('matter.node', 'Bridge successfully commissioned onto a Matter fabric!');
        this.emitStatus();
      });

      serverNode.events.commissioning.decommissioned.on(() => {
        this.logger.warn('matter.node', 'Bridge decommissioned from all Matter fabrics');
        this.emitStatus();
      });

      serverNode.events.commissioning.fabricsChanged.on((fabricIndex: any, action: any) => {
        this.logger.info('matter.node', `Matter fabric changed (index=${fabricIndex}, action=${action})`, {
          fabricIndex,
          action,
        });
        this.emitStatus();
      });

      serverNode.events.administratorCommissioning.windowStatus$Changed.on((status: any) => {
        this.logger.info('matter.node', `Matter commissioning window status changed -> ${status}`, { windowStatus: status });
        this.emitStatus();
      });

      const onSessionActivity = (eventName: string, session: any) => {
        const subCount = this.getActiveSessions().reduce((acc, s) => acc + s.activeSubscriptions, 0);
        const nowIso = new Date().toISOString();
        if (subCount > 0 || eventName === 'opened') {
          this.lastControllerSeenAt = nowIso;
        }
        if (subCount > 0) {
          if (this.disconnectedSinceMs !== null) {
            const downSec = Math.round((Date.now() - this.disconnectedSinceMs) / 1000);
            this.logger.info(
              'matter.watchdog',
              `Controller subscription restored after ${downSec}s (${subCount} active subscription${subCount === 1 ? '' : 's'})`,
              { activeSubscriptions: subCount, downSec },
            );
            this.disconnectedSinceMs = null;
          }
        } else if (eventName !== 'opened' && this.isCommissioned() && this.disconnectedSinceMs === null) {
          this.disconnectedSinceMs = Date.now();
          this.logger.warn(
            'matter.watchdog',
            `All Matter controller subscriptions dropped (${eventName} for ${session?.name ?? 'session'}) — watchdog will monitor & re-announce mDNS`,
          );
        }
        this.emitStatus();
      };

      serverNode.events.sessions.opened.on((session: any) => onSessionActivity('opened', session));
      serverNode.events.sessions.closed.on((session: any) => onSessionActivity('closed', session));
      serverNode.events.sessions.subscriptionsChanged.on((session: any) => onSessionActivity('subscriptionsChanged', session));

      this.serverNode = serverNode;
      this.aggregator = aggregator;

      // CRITICAL FOR APPLE HOME: Pre-mount all bridged endpoints onto Aggregator BEFORE
      // serverNode.start() goes online. Otherwise Apple TV reconnects immediately upon start(),
      // sees an empty Aggregator PartsList = [], wipes room assignments, and treats all devices
      // as brand-new accessories when they are added 500ms later!
      if (initialSync && initialSync.channels.length > 0) {
        this.logger.info(
          'matter.bridge',
          `Pre-mounting ${initialSync.channels.length} discovered channels before bringing Matter Bridge online...`,
        );
        await this.performSyncChannels(initialSync.channels, initialSync.states, initialSync.overrides, true);
      }

      await serverNode.start();
      this.running = true;
      this.lastMdnsAnnounceAt = new Date().toISOString();
      this.mdnsAnnounceCount++;
      this.disconnectedSinceMs = this.isCommissioned() ? Date.now() : null;
      this.lastWatchdogReannounceMs = Date.now();
      this.startWatchdog();

      await this.refreshQrSvg();
      const codes = this.getPairingCodes();
      this.logger.info('matter.node', 'Matter Bridge online and ready', {
        commissioned: this.isCommissioned(),
        bridgedEndpoints: this.endpoints.size,
        manualPairingCode: codes.manualPairingCode,
        qrPairingCode: codes.qrPairingCode,
        fabrics: this.getFabrics().length,
        mdnsTtlPatched: mdnsTtlPatchInstalled,
      });
      this.emitStatus();
    } catch (err) {
      this.serverNode = null;
      this.aggregator = null;
      this.endpoints.clear();
      this.running = false;
      this.lastError = err instanceof Error ? err.message : String(err);
      this.logger.error('matter.node', `Failed to start Matter Bridge: ${this.lastError}`);
      throw err;
    }
  }

  public async stop(disposeMdns = false): Promise<void> {
    this.stopWatchdog();
    if (this.localCommissioningTimer) {
      clearTimeout(this.localCommissioningTimer);
      this.localCommissioningTimer = null;
    }
    this.localCommissioningOpen = false;
    if (!this.serverNode) return;
    this.logger.info('matter.node', 'Stopping Matter Bridge...');
    const env = this.serverNode.env;
    try {
      await this.serverNode.close();
      if (disposeMdns && env.has(MdnsService)) {
        try {
          const mdns = env.get(MdnsService) as any;
          if (typeof mdns?.[Symbol.asyncDispose] === 'function') {
            await mdns[Symbol.asyncDispose]();
            this.logger.info('matter.mdns', 'Disposed MdnsService cleanly before restart');
          }
        } catch (err) {
          this.logger.warn('matter.mdns', `MdnsService dispose warning: ${err instanceof Error ? err.message : String(err)}`);
        }
      }
    } catch (err) {
      this.logger.warn('matter.node', `Error while closing ServerNode: ${err instanceof Error ? err.message : String(err)}`);
    } finally {
      this.serverNode = null;
      this.aggregator = null;
      this.endpoints.clear();
      this.running = false;
      this.disconnectedSinceMs = null;
      this.emitStatus();
    }
  }

  public async restartWithConfig(
    nextCfg: MatterBridgeConfig,
    channels: DiscoveredChannel[],
    states: Record<string, ChannelState>,
    overrides: Record<string, DeviceOverride>,
  ): Promise<void> {
    await this.stop(true);
    this.cfg = structuredClone(nextCfg);
    await this.start({ channels, states, overrides });
  }

  public async reannounceMdns(reason = 'manual'): Promise<{ ok: boolean; announcedAt: string; announceCount: number }> {
    if (!this.serverNode || !this.running) {
      throw new Error('Matter Bridge is not running');
    }
    const mdns = this.serverNode.env.get(MdnsService);
    await mdns.broadcaster.announce(this.cfg.port);
    const nowIso = new Date().toISOString();
    this.lastMdnsAnnounceAt = nowIso;
    this.lastWatchdogReannounceMs = Date.now();
    this.mdnsAnnounceCount++;
    this.logger.info('matter.mdns', `Re-announced operational mDNS records on port ${this.cfg.port} (reason=${reason}, count=${this.mdnsAnnounceCount})`, {
      port: this.cfg.port,
      reason,
      announceCount: this.mdnsAnnounceCount,
    });
    this.emitStatus();
    return { ok: true, announcedAt: nowIso, announceCount: this.mdnsAnnounceCount };
  }

  private startWatchdog(): void {
    this.stopWatchdog();
    this.watchdogTimer = setInterval(() => {
      this.runWatchdogTick().catch((err) => {
        this.logger.debug('matter.watchdog', `Watchdog tick error: ${err instanceof Error ? err.message : String(err)}`);
      });
    }, 60_000);
    this.watchdogTimer.unref?.();
  }

  private stopWatchdog(): void {
    if (this.watchdogTimer) {
      clearInterval(this.watchdogTimer);
      this.watchdogTimer = null;
    }
  }

  private async runWatchdogTick(): Promise<void> {
    if (!this.running || !this.serverNode || !this.isCommissioned()) {
      this.disconnectedSinceMs = null;
      return;
    }
    const sessions = this.getActiveSessions();
    const activeSubs = sessions.reduce((acc, s) => acc + s.activeSubscriptions, 0);
    const now = Date.now();

    if (activeSubs > 0) {
      this.lastControllerSeenAt = new Date(now).toISOString();
      if (this.disconnectedSinceMs !== null) {
        this.disconnectedSinceMs = null;
        this.emitStatus();
      }
      return;
    }

    if (this.disconnectedSinceMs === null) {
      this.disconnectedSinceMs = now;
    }
    const downMs = now - this.disconnectedSinceMs;
    const sinceLastAnnounceMs = now - this.lastWatchdogReannounceMs;

    // Re-announce at 2 min, 5 min, and then every 10 min while 0 hubs are subscribed
    const shouldReannounce =
      (downMs >= 2 * 60_000 && downMs < 5 * 60_000 && sinceLastAnnounceMs >= 110_000) ||
      (downMs >= 5 * 60_000 && sinceLastAnnounceMs >= 10 * 60_000);

    if (shouldReannounce) {
      const downMin = Math.round(downMs / 60_000);
      this.logger.warn(
        'matter.watchdog',
        `Bridge is commissioned to ${this.getFabrics().length} fabric(s) but has 0 active controller subscriptions for ${downMin} min — re-announcing operational mDNS (TTL=255)`,
        { downMin, fabrics: this.getFabrics().length, activeSessions: sessions.length },
      );
      await this.reannounceMdns(`watchdog-no-subscriptions-${downMin}m`);
    } else if (downMs >= 2 * 60_000) {
      this.emitStatus();
    }
  }

  public async factoryReset(
    channels: DiscoveredChannel[],
    states: Record<string, ChannelState>,
    overrides: Record<string, DeviceOverride>,
  ): Promise<void> {
    this.logger.warn('matter.node', 'Factory-resetting Matter Bridge (erasing all Matter fabrics & commissioning state)...');
    if (this.serverNode) {
      try {
        await this.serverNode.erase();
      } catch (err) {
        this.logger.warn('matter.node', `ServerNode.erase() warning: ${err instanceof Error ? err.message : String(err)}`);
      }
      await this.stop();
    }
    try {
      fs.rmSync(this.cfg.storagePath, { recursive: true, force: true });
    } catch {
      // ignore
    }
    await this.start({ channels, states, overrides });
  }

  public isLocalCommissioningOpen(): boolean {
    return this.localCommissioningOpen;
  }

  private async endLocalBasicWindowOnly(reason: string): Promise<void> {
    if (this.localCommissioningTimer) {
      clearTimeout(this.localCommissioningTimer);
      this.localCommissioningTimer = null;
    }
    const wasLocal = this.localCommissioningOpen;
    this.localCommissioningOpen = false;
    if (!this.serverNode) return;

    this.logger.info('matter.node', `Closing active Matter commissioning window (reason=${reason})`, {
      reason,
      wasLocal,
    });
    const env = this.serverNode.env;
    const commissioner = env.get(DeviceCommissioner);
    this.suppressEndCallbackStateReset = true;
    try {
      await commissioner.endCommissioning();
    } catch {
      // Ignore if already closed
    } finally {
      this.suppressEndCallbackStateReset = false;
    }
    if (env.has(FailsafeContext)) {
      try {
        const failsafeContext = env.get(FailsafeContext);
        if (failsafeContext) {
          await failsafeContext.close();
        }
      } catch {
        // Ignore if failsafe already closed
      }
    }
  }

  private async setAdminWindowStatus(status: AdministratorCommissioning.CommissioningWindowStatus): Promise<void> {
    if (!this.serverNode || !this.running) return;
    try {
      await this.serverNode.act(async (agent) => {
        agent.administratorCommissioning.state.windowStatus = status;
        if (status === AdministratorCommissioning.CommissioningWindowStatus.WindowNotOpen) {
          agent.administratorCommissioning.state.adminFabricIndex = null;
          agent.administratorCommissioning.state.adminVendorId = null;
        }
      });
    } catch (err) {
      this.logger.debug(
        'matter.node',
        `Could not sync administratorCommissioning.windowStatus: ${err instanceof Error ? err.message : String(err)}`,
      );
    }
  }

  public async closeCommissioningWindow(reason = 'manual'): Promise<{
    closed: boolean;
    windowStatus: string;
  }> {
    if (!this.serverNode || !this.running) {
      throw new Error('Matter Bridge is not running');
    }
    const before = this.getCommissioningWindowStatus();
    if (!this.isCommissioned()) {
      return { closed: false, windowStatus: before };
    }
    const hasOpenWindow =
      this.localCommissioningOpen ||
      this.serverNode.state.administratorCommissioning.windowStatus !==
        AdministratorCommissioning.CommissioningWindowStatus.WindowNotOpen;

    if (!hasOpenWindow) {
      return { closed: false, windowStatus: before };
    }

    await this.endLocalBasicWindowOnly(reason);
    await this.setAdminWindowStatus(AdministratorCommissioning.CommissioningWindowStatus.WindowNotOpen);
    this.emitStatus();
    return { closed: true, windowStatus: this.getCommissioningWindowStatus() };
  }

  public async openCommissioningWindow(timeoutSeconds = 300): Promise<{
    manualPairingCode: string;
    qrPairingCode: string;
    qrSvg: string;
    windowStatus: string;
    timeoutSeconds: number;
  }> {
    if (!this.serverNode || !this.running) {
      throw new Error('Matter Bridge is not running');
    }

    const clampedTimeout = Math.max(180, Math.min(900, Math.round(timeoutSeconds)));

    if (!this.isCommissioned()) {
      this.logger.info('matter.node', 'Bridge is not yet commissioned — re-advertising initial pairing window');
      await this.serverNode.act(async (agent) => {
        agent.commissioning.beginAdvertising();
      });
    } else {
      // Close any existing local Basic OR remote Enhanced window cleanly before opening a new Basic window
      if (
        this.localCommissioningOpen ||
        this.serverNode.state.administratorCommissioning.windowStatus !==
          AdministratorCommissioning.CommissioningWindowStatus.WindowNotOpen
      ) {
        await this.closeCommissioningWindow('reopen-basic');
      }

      this.logger.info(
        'matter.node',
        `Opening Matter Multi-Admin Basic Commissioning Window for ${clampedTimeout}s...`,
        { timeoutSeconds: clampedTimeout },
      );
      const commissioner = this.serverNode.env.get(DeviceCommissioner);
      this.localCommissioningOpen = true;
      await commissioner.allowBasicCommissioning(() => {
        this.localCommissioningOpen = false;
        if (this.localCommissioningTimer) {
          clearTimeout(this.localCommissioningTimer);
          this.localCommissioningTimer = null;
        }
        this.logger.info('matter.node', 'Multi-Admin commissioning window closed');
        if (!this.suppressEndCallbackStateReset) {
          void this.setAdminWindowStatus(AdministratorCommissioning.CommissioningWindowStatus.WindowNotOpen).finally(() =>
            this.emitStatus(),
          );
        } else {
          this.emitStatus();
        }
      });
      await this.setAdminWindowStatus(AdministratorCommissioning.CommissioningWindowStatus.BasicWindowOpen);
      this.localCommissioningTimer = setTimeout(() => {
        this.localCommissioningTimer = null;
        if (!this.localCommissioningOpen) return;
        this.logger.info('matter.node', 'Multi-Admin commissioning window timed out — closing');
        void this.closeCommissioningWindow('timeout').catch(() => {});
      }, clampedTimeout * 1000);
    }

    await this.refreshQrSvg();
    this.emitStatus();
    const codes = this.getPairingCodes();
    return {
      manualPairingCode: codes.manualPairingCode,
      qrPairingCode: codes.qrPairingCode,
      qrSvg: this.cachedQrSvg,
      windowStatus: this.getCommissioningWindowStatus(),
      timeoutSeconds: clampedTimeout,
    };
  }

  public syncChannels(
    channels: DiscoveredChannel[],
    states: Record<string, ChannelState>,
    overrides: Record<string, DeviceOverride>,
  ): Promise<void> {
    this.syncLock = this.syncLock
      .then(() => this.performSyncChannels(channels, states, overrides))
      .catch((err) => {
        this.logger.error('matter.bridge', `Channel sync failed: ${err instanceof Error ? err.message : String(err)}`);
      });
    return this.syncLock;
  }

  private async flushEndpointNumberPersistence(): Promise<void> {
    if (!this.serverNode) return;
    try {
      const store = this.serverNode.env.get(ServerNodeStore);
      if (store?.endpointStores?.close) {
        await store.endpointStores.close();
      }
    } catch {
      // Ignore if store is not yet initialized
    }
  }

  private resolveStableEndpointId(
    channelKey: string,
    matterType: Exclude<MatterDeviceType, 'excluded'>,
  ): string {
    const preferred = buildEndpointId(channelKey, matterType);
    if (!PLUG_EQUIVALENT_TYPES.includes(matterType)) {
      return preferred;
    }
    // Preserve existing persisted endpointId & EP # across outlet <-> switch <-> pump switches
    // (all three map to OnOffPlugInUnit 0x010A with identical Matter clusters)
    const nodeStoreDir = path.join(this.cfg.storagePath, 'freeathome-matter-bridge');
    const candidates = [matterType, ...PLUG_EQUIVALENT_TYPES.filter((t) => t !== matterType)];
    for (const cand of candidates) {
      const candId = buildEndpointId(channelKey, cand);
      const numFile = path.join(nodeStoreDir, `root.parts.aggregator.parts.${candId}.__number__`);
      if (fs.existsSync(numFile)) {
        return candId;
      }
    }
    return preferred;
  }

  private async performSyncChannels(
    channels: DiscoveredChannel[],
    states: Record<string, ChannelState>,
    overrides: Record<string, DeviceOverride>,
    allowPreStart = false,
  ): Promise<void> {
    if (!this.aggregator || (!this.running && !allowPreStart)) {
      this.logger.debug('matter.bridge', 'Skipping channel sync because Matter Bridge is not running');
      return;
    }

    const desired = new Map<
      string,
      { channel: DiscoveredChannel; override?: DeviceOverride; matterType: Exclude<MatterDeviceType, 'excluded'> }
    >();

    for (const ch of channels) {
      const override = overrides[ch.key];
      const matterType = resolveMatterType(ch, override);
      if (matterType === 'excluded') continue;
      desired.set(ch.key, { channel: ch, override, matterType });
    }

    let added = 0;
    let removed = 0;
    let updated = 0;

    // 1. Remove endpoints no longer desired or whose actual Matter cluster type changed
    for (const [key, managed] of Array.from(this.endpoints.entries())) {
      const target = desired.get(key);
      if (!target || !isSameMatterClusterType(managed.matterType, target.matterType)) {
        const isHideOrTempRemoval = !target;
        this.logger.info(
          'matter.bridge',
          `Removing Matter endpoint "${managed.displayName}" (${managed.endpointId}) — ${
            isHideOrTempRemoval
              ? 'excluded/removed (preserving EP #)'
              : `reassigned ${managed.matterType} -> ${target.matterType}`
          }`,
          { channelKey: key, oldType: managed.matterType, newType: target?.matterType ?? 'excluded' },
        );
        try {
          if (isHideOrTempRemoval) {
            // close() removes from PartsList while preserving persisted EP # for seamless unhide
            await managed.endpoint.close();
          } else {
            // Actual Matter device type change (e.g. Light -> Outlet/Fan) must allocate a fresh EP #
            await managed.endpoint.delete();
          }
        } catch (err) {
          this.logger.warn(
            'matter.bridge',
            `Warning removing endpoint ${managed.endpointId}: ${err instanceof Error ? err.message : String(err)}`,
          );
        }
        this.endpoints.delete(key);
        removed++;
      }
    }

    // 2. Add new endpoints or update existing ones (flush endpoint number persistence once after
    //    the batch so runtime multi-add bursts settle within a single PartsList notification!)
    for (const [key, { channel, override, matterType }] of desired.entries()) {
      const existing = this.endpoints.get(key);
      const state = states[key];
      if (!existing) {
        try {
          const endpointId = this.resolveStableEndpointId(channel.key, matterType);
          const managed = createBridgedEndpoint(
            channel,
            state,
            override,
            matterType,
            this.delegate,
            this.logger,
            endpointId,
          );
          await this.aggregator.add(managed.endpoint);
          this.endpoints.set(key, managed);
          added++;
          this.logger.info(
            'matter.bridge',
            `Added Matter endpoint #${managed.endpoint.number} "${managed.displayName}" as [${matterType}] (${channel.key})`,
            {
              channelKey: channel.key,
              endpointId: managed.endpointId,
              endpointNumber: managed.endpoint.number,
              matterType,
              room: override?.customRoom || channel.roomName,
            },
          );
        } catch (err) {
          this.logger.error(
            'matter.bridge',
            `Failed to create Matter endpoint for ${channel.key} (${matterType}): ${err instanceof Error ? err.message : String(err)}`,
            { channelKey: channel.key, matterType },
          );
        }
      } else {
        if (existing.matterType !== matterType) {
          this.logger.info(
            'matter.bridge',
            `Updated Matter endpoint #${existing.endpoint.number} "${existing.displayName}" subtype in-place: ${existing.matterType} -> ${matterType} (EP # preserved)`,
            { channelKey: key, endpointNumber: existing.endpoint.number, oldType: existing.matterType, newType: matterType },
          );
          existing.matterType = matterType;
        }
        const nextName = resolveDisplayName(channel, override);
        const nextReachable = !channel.unresponsive && !channel.defect;
        if (state || existing.displayName !== nextName || existing.reachable !== nextReachable) {
          await pushStateToEndpoint(existing, channel, state ?? {}, override, this.logger);
          updated++;
        }
      }
    }

    if (added > 0 || removed > 0) {
      await this.flushEndpointNumberPersistence();
      this.logger.info(
        'matter.bridge',
        `Matter Bridge sync complete: ${this.endpoints.size} bridged devices (added=${added}, removed=${removed}, updated=${updated})`,
        { totalBridged: this.endpoints.size, added, removed, updated },
      );
      this.emitStatus();
    }
  }

  public async handleStateChange(
    channelKey: string,
    channel: DiscoveredChannel,
    state: ChannelState,
    override?: DeviceOverride,
  ): Promise<void> {
    const managed = this.endpoints.get(channelKey);
    if (!managed) return;
    await pushStateToEndpoint(managed, channel, state, override, this.logger);
  }

  public async handleReachabilityChange(
    channelKey: string,
    channel: DiscoveredChannel,
    override?: DeviceOverride,
  ): Promise<void> {
    const managed = this.endpoints.get(channelKey);
    if (!managed) return;
    await pushStateToEndpoint(managed, channel, {}, override, this.logger);
    this.emitStatus();
  }

  public isCommissioned(): boolean {
    if (!this.serverNode) return false;
    return Boolean(this.serverNode.state.commissioning.commissioned);
  }

  public getPairingCodes(): { manualPairingCode: string; qrPairingCode: string } {
    if (!this.serverNode) {
      return { manualPairingCode: '', qrPairingCode: '' };
    }
    const codes = this.serverNode.state.commissioning.pairingCodes;
    return {
      manualPairingCode: codes?.manualPairingCode ?? '',
      qrPairingCode: codes?.qrPairingCode ?? '',
    };
  }

  public getCommissioningWindowStatus(): string {
    if (!this.serverNode) return 'Offline';
    if (this.localCommissioningOpen) return 'BasicWindowOpen';
    const raw = this.serverNode.state.administratorCommissioning.windowStatus;
    switch (raw) {
      case AdministratorCommissioning.CommissioningWindowStatus.BasicWindowOpen:
        return 'BasicWindowOpen';
      case AdministratorCommissioning.CommissioningWindowStatus.EnhancedWindowOpen:
        return 'EnhancedWindowOpen';
      default:
        return this.isCommissioned() ? 'WindowNotOpen' : 'InitialCommissioningOpen';
    }
  }

  public getFabrics(): FabricSummary[] {
    if (!this.serverNode) return [];
    const fabricsObj = this.serverNode.state.commissioning.fabrics ?? {};
    const list: FabricSummary[] = [];
    for (const [idxStr, info] of Object.entries(fabricsObj as Record<string, any>)) {
      if (!info) continue;
      const vendorId = Number(info.rootVendorId ?? 0);
      list.push({
        fabricIndex: Number(info.fabricIndex ?? idxStr),
        fabricId: String(info.fabricId ?? ''),
        nodeId: String(info.nodeId ?? ''),
        label: String(info.label ?? ''),
        rootVendorId: vendorId,
        vendorName: KNOWN_FABRIC_VENDORS[vendorId] ?? `Vendor 0x${vendorId.toString(16).toUpperCase()}`,
      });
    }
    return list;
  }

  public getActiveSessions(): ActiveSessionSummary[] {
    if (!this.serverNode) return [];
    const rawSessions = (this.serverNode.state.sessions?.sessions ?? {}) as Record<string, any>;

    // Best-effort lookup of peer UDP IP:port from ChannelManager / SessionManager
    const peerIpByKey = new Map<string, string>();
    try {
      const env = this.serverNode.env;
      if (env.has(SessionManager) && env.has(ChannelManager)) {
        const sm = env.get(SessionManager) as any;
        const cm = env.get(ChannelManager) as any;
        for (const sess of sm.sessions ?? []) {
          if (!sess || sess.isPase) continue;
          try {
            const addr = sess.peerAddress;
            const ch = addr && typeof cm.getChannel === 'function' ? cm.getChannel(addr) : undefined;
            const netAddr = ch?.channel?.networkAddress;
            const addrStr = netAddr?.ip
              ? `${netAddr.ip}:${netAddr.port ?? ''}`
              : typeof ch?.channel?.name === 'string'
                ? ch.channel.name.replace(/^udp:\/\//, '')
                : null;
            if (addrStr) {
              peerIpByKey.set(String(sess.id), addrStr);
              if (sess.name) peerIpByKey.set(String(sess.name), addrStr);
            }
          } catch {
            // Peer may not currently have an open MessageChannel
          }
        }
      }
    } catch {
      // Ignore internal lookup failure
    }

    const out: ActiveSessionSummary[] = [];
    for (const [idStr, info] of Object.entries(rawSessions)) {
      if (!info) continue;
      const fab = info.fabric;
      const vendorId = Number(fab?.rootVendorId ?? 0);
      const fabricIndex = fab?.fabricIndex !== undefined ? Number(fab.fabricIndex) : null;
      const peerAddr = peerIpByKey.get(idStr) ?? (info.name ? peerIpByKey.get(String(info.name)) : undefined) ?? null;
      const toIso = (ts: unknown): string | null =>
        typeof ts === 'number' && Number.isFinite(ts) && ts > 0 ? new Date(ts).toISOString() : null;

      out.push({
        sessionId: idStr,
        fabricIndex,
        fabricLabel: String(fab?.label ?? ''),
        vendorName: vendorId ? (KNOWN_FABRIC_VENDORS[vendorId] ?? `Vendor 0x${vendorId.toString(16).toUpperCase()}`) : 'Unknown',
        peerNodeId: info.peerNodeId !== undefined ? `0x${BigInt(info.peerNodeId).toString(16)}` : '',
        peerAddress: peerAddr,
        isPeerActive: Boolean(info.isPeerActive),
        activeSubscriptions: Number(info.numberOfActiveSubscriptions ?? 0),
        lastInteractionAt: toIso(info.lastInteractionTimestamp),
        lastActiveAt: toIso(info.lastActiveTimestamp),
      });
    }
    return out;
  }

  public getStatus(): MatterBridgeStatus {
    const codes = this.getPairingCodes();
    const bridgedEndpoints: BridgedEndpointInfo[] = [];
    for (const m of this.endpoints.values()) {
      bridgedEndpoints.push({
        channelKey: m.channelKey,
        endpointId: m.endpointId,
        endpointNumber: m.endpoint.number ?? null,
        matterType: m.matterType,
        displayName: m.displayName,
        reachable: m.reachable,
      });
    }
    const fabrics = this.getFabrics();
    const activeSessions = this.getActiveSessions();
    const activeSubscriptionCount = activeSessions.reduce((acc, s) => acc + s.activeSubscriptions, 0);
    const commissioned = this.isCommissioned();
    const downMs =
      commissioned && activeSubscriptionCount === 0 && this.disconnectedSinceMs !== null
        ? Date.now() - this.disconnectedSinceMs
        : 0;
    let healthWarning: string | null = null;
    if (this.running && commissioned && activeSubscriptionCount === 0 && downMs >= 2 * 60_000) {
      const mins = Math.max(2, Math.round(downMs / 60_000));
      healthWarning = `No Matter controller/Home Hub is currently subscribed (disconnected ${mins} min). Click "Re-announce mDNS" or verify your Apple Home Preferred Home Hub.`;
    }
    return {
      running: this.running,
      commissioned,
      port: this.cfg.port,
      bridgeName: this.cfg.bridgeName,
      serialNumber: this.cfg.serialNumber,
      passcode: this.cfg.passcode,
      discriminator: this.cfg.discriminator,
      qrPairingCode: codes.qrPairingCode,
      manualPairingCode: codes.manualPairingCode,
      qrSvg: this.cachedQrSvg,
      commissioningWindowStatus: this.getCommissioningWindowStatus(),
      fabrics,
      activeSessions,
      activeSessionCount: activeSessions.length,
      activeSubscriptionCount,
      lastControllerSeenAt: this.lastControllerSeenAt,
      disconnectedSince:
        commissioned && activeSubscriptionCount === 0 && this.disconnectedSinceMs !== null
          ? new Date(this.disconnectedSinceMs).toISOString()
          : null,
      lastMdnsAnnounceAt: this.lastMdnsAnnounceAt,
      mdnsAnnounceCount: this.mdnsAnnounceCount,
      mdnsTtlPatched: mdnsTtlPatchInstalled,
      healthWarning,
      bridgedCount: bridgedEndpoints.length,
      bridgedEndpoints,
      lastError: this.lastError,
    };
  }

  private async refreshQrSvg(): Promise<void> {
    const { qrPairingCode } = this.getPairingCodes();
    if (!qrPairingCode || qrPairingCode === this.cachedQrCode) return;
    try {
      this.cachedQrSvg = await QRCode.toString(qrPairingCode, {
        type: 'svg',
        margin: 2,
        width: 220,
        color: {
          dark: '#0f172a',
          light: '#ffffff',
        },
      });
      this.cachedQrCode = qrPairingCode;
    } catch {
      this.cachedQrSvg = '';
    }
  }

  private emitStatus(): void {
    this.emit('statusChanged', this.getStatus());
  }
}
__FAH_MATTER_EOF_SRC_MATTER_BRIDGE_TS__
  cat <<'__FAH_MATTER_EOF_SRC_WEB_MCP_TS__' >"${APP_DIR}/src/web/mcp.ts"
import { ALL_MATTER_DEVICE_TYPES, type ConfigStore, type DeviceOverride, type MatterDeviceType } from '../config.js';
import { exportFloorplanToDxf, parseUploadedCad, type CadParseOptions, type UploadedCadFile } from '../floorplan/cad.js';
import type { FloorplanStore } from '../floorplan/store.js';
import type { FreeAtHomeClient } from '../freeathome/client.js';
import type { StructuredLogger } from '../logger.js';
import type { FreeAtHomeMatterBridge } from '../matter/bridge.js';
import { resolveDisplayName, resolveMatterType } from '../matter/devices.js';

export interface McpBridgeContext {
  configStore: ConfigStore;
  floorplanStore: FloorplanStore;
  freeAtHome: FreeAtHomeClient;
  matterBridge: FreeAtHomeMatterBridge;
  logger: StructuredLogger;
  buildStatusPayload: () => unknown;
  syncAndBroadcastDevices: () => Promise<void>;
  broadcastFloorplan: () => void;
}

interface JsonRpcRequest {
  jsonrpc?: string;
  id?: string | number | null;
  method?: string;
  params?: Record<string, unknown>;
}

interface McpToolDef {
  name: string;
  description: string;
  inputSchema: Record<string, unknown>;
}

const MCP_PROTOCOL_VERSION = '2025-03-26';

const MCP_TOOLS: McpToolDef[] = [
  {
    name: 'fah_get_status',
    description:
      'Get live status of the free@home SysAP 2.0 connection (REST/WebSocket), Matter bridge, paired Matter fabrics (Apple Home / Home Assistant), and bridged device counts.',
    inputSchema: { type: 'object', properties: {}, additionalProperties: false },
  },
  {
    name: 'fah_list_floors_rooms',
    description:
      'List the live ABB free@home SysAP floor -> room hierarchy plus all effective bridge rooms and active/bridged device counts per room.',
    inputSchema: { type: 'object', properties: {}, additionalProperties: false },
  },
  {
    name: 'fah_list_devices',
    description:
      'List and filter discovered free@home channels/devices with live states, room assignments, Matter endpoint info, and custom overrides.',
    inputSchema: {
      type: 'object',
      properties: {
        room: { type: 'string', description: 'Filter by room name (case-insensitive substring, or "__unassigned__" for devices with no room).' },
        floor: { type: 'string', description: 'Filter by SysAP floor name (case-insensitive substring).' },
        matterType: {
          type: 'string',
          enum: [...ALL_MATTER_DEVICE_TYPES],
          description: 'Filter by effective Matter device type.',
        },
        search: { type: 'string', description: 'Search by device name, serial, channelId, function name, or notes.' },
        onlyBridged: { type: 'boolean', description: 'Return only channels currently bridged to Matter.' },
        onlyActive: { type: 'boolean', description: 'Return only devices currently turned ON / open / motion detected.' },
        includeHidden: { type: 'boolean', description: 'Include devices excluded/hidden from Matter (default: false).' },
        includeWallButtons: { type: 'boolean', description: 'Include non-actuator wall buttons & auxiliary channels (default: false).' },
      },
      additionalProperties: false,
    },
  },
  {
    name: 'fah_get_device',
    description:
      'Get complete details for a single free@home channel (including raw input/output datapoints idpXXXX/odpXXXX, pairing IDs, live values, allowed Matter reassignment types, and overrides).',
    inputSchema: {
      type: 'object',
      properties: {
        channelKey: { type: 'string', description: 'Channel key in format "<serial>/<channelId>", e.g. "ABB700000001/ch0000".' },
      },
      required: ['channelKey'],
      additionalProperties: false,
    },
  },
  {
    name: 'fah_list_pairings',
    description:
      'Read all sensor/wall-switch <-> actuator pairings directly from SysAP (GET /fhapi/v1/api/rest/pairings), enriched with channel names and rooms.',
    inputSchema: {
      type: 'object',
      properties: {
        filter: { type: 'string', description: 'Optional substring filter matching sensor/actuator key, name, or room.' },
      },
      additionalProperties: false,
    },
  },
  {
    name: 'fah_control_device',
    description:
      'Control any free@home actuator (switch, light, dimmer, blind/shutter, thermostat) or write a raw datapoint (e.g. to trigger an existing SysAP scene/action).',
    inputSchema: {
      type: 'object',
      properties: {
        channelKey: { type: 'string', description: 'Channel key "<serial>/<channelId>".' },
        action: {
          type: 'string',
          enum: [
            'onOff',
            'brightness',
            'blindPosition',
            'stopBlind',
            'slatPosition',
            'thermostatSetpoint',
            'thermostatEnabled',
            'setDatapoint',
          ],
          description: 'Action to execute.',
        },
        value: {
          description:
            'Action value: boolean for onOff/thermostatEnabled, 0-100 for brightness/blindPosition/slatPosition, °C for thermostatSetpoint, string for setDatapoint.',
        },
        dpId: { type: 'string', description: 'Required only when action is "setDatapoint" (e.g. "idp0000").' },
      },
      required: ['channelKey', 'action'],
      additionalProperties: false,
    },
  },
  {
    name: 'fah_rename_sysap_device',
    description:
      'Rename a device or channel displayName directly on the ABB free@home SysAP 2.0 (POST /fhapi/v1/api/rest/device or /channel) and refresh discovery.',
    inputSchema: {
      type: 'object',
      properties: {
        serial: { type: 'string', description: 'SysAP device serial number (e.g. "ABB700000001").' },
        channelId: {
          type: 'string',
          description: 'Optional channel ID (e.g. "ch0000"). If provided, renames the channel; otherwise renames the parent device.',
        },
        displayName: { type: 'string', description: 'New display name to save on the SysAP.' },
        rediscover: { type: 'boolean', description: 'Whether to re-discover SysAP & resync Matter immediately (default: true).' },
      },
      required: ['serial', 'displayName'],
      additionalProperties: false,
    },
  },
  {
    name: 'fah_organize_devices',
    description:
      'Organize free@home devices on the bridge (persisted & immediately synced to Apple Home and Home Assistant via Matter): hide/unhide from Matter, move to a room, group into a UI cluster, ungroup, reassign Matter device type (e.g. light -> pump/fan/outlet/switch), or set custom name/notes.',
    inputSchema: {
      type: 'object',
      properties: {
        channelKeys: {
          type: 'array',
          items: { type: 'string' },
          description: 'One or more channel keys ("<serial>/<channelId>") to update.',
        },
        action: {
          type: 'string',
          enum: ['hide', 'unhide', 'reassign', 'setRoom', 'setGroup', 'ungroup', 'setOverride', 'reset'],
          description: 'Organization action to apply.',
        },
        matterType: {
          type: 'string',
          enum: [...ALL_MATTER_DEVICE_TYPES],
          description: 'Target Matter type (used when action="reassign" or "setOverride").',
        },
        customRoom: { type: 'string', description: 'Room name (used when action="setRoom" or "setOverride"; empty string clears override).' },
        customGroup: { type: 'string', description: 'Cluster/group name (used when action="setGroup" or "setOverride").' },
        customName: { type: 'string', description: 'Custom display name (used when action="setOverride").' },
        notes: { type: 'string', description: 'Optional notes (used when action="setOverride").' },
        invertPosition: { type: 'boolean', description: 'Invert blind open/closed percentage (action="setOverride").' },
        invertContact: { type: 'boolean', description: 'Invert contact sensor state (action="setOverride").' },
      },
      required: ['channelKeys', 'action'],
      additionalProperties: false,
    },
  },
  {
    name: 'fah_rediscover',
    description: 'Re-fetch the full free@home SysAP configuration tree and resync all bridged Matter endpoints.',
    inputSchema: { type: 'object', properties: {}, additionalProperties: false },
  },
  {
    name: 'fah_manage_virtual_device',
    description:
      'Create, update, or remove (set ttl="0") a virtual device directly on the ABB SysAP 2.0 (PUT /fhapi/v1/api/rest/virtualdevice).',
    inputSchema: {
      type: 'object',
      properties: {
        serial: { type: 'string', description: 'Custom unique serial ID for the virtual device (e.g. "vdev_ai_01").' },
        type: {
          type: 'string',
          description:
            'ABB VirtualDeviceType (e.g. "SwitchingActuator", "BinarySensor", "DimActuator", "ShutterActuator", "RTC", "WindowSensor", "Weather-TemperatureSensor").',
        },
        displayName: { type: 'string', description: 'Display name shown in free@home.' },
        ttl: { type: 'string', description: 'Time-to-live in seconds ("-1" for persistent, "0" to delete).' },
        floor: { type: 'string', description: 'Optional SysAP floor ID (e.g. "02").' },
        room: { type: 'string', description: 'Optional SysAP room ID (e.g. "01").' },
      },
      required: ['serial', 'type'],
      additionalProperties: false,
    },
  },
  {
    name: 'fah_send_notification',
    description: 'Send a notification banner to free@home NEXT app / SysAP panels (POST /fhapi/v1/api/rest/notification).',
    inputSchema: {
      type: 'object',
      properties: {
        subject: { type: 'string', description: 'Short notification title.' },
        body: { type: 'string', description: 'Notification message text.' },
        style: { type: 'string', enum: ['styleInfo', 'styleWarn', 'styleAlert'], description: 'Visual severity style (default: styleInfo).' },
        timeoutMinutes: { type: 'number', description: 'Auto-expire duration in minutes (default: 60).' },
      },
      required: ['subject', 'body'],
      additionalProperties: false,
    },
  },
  {
    name: 'fah_get_floorplan',
    description:
      'Get the active 2D/3D multipage floorplan (floors, elevations, rooms, areas, dimensions, room bindings, and live active device counts per room).',
    inputSchema: { type: 'object', properties: {}, additionalProperties: false },
  },
  {
    name: 'fah_bind_floorplan_rooms',
    description: 'Bind one or more floorplan room slot IDs to SysAP room names (persisted on server and broadcast live to all UIs).',
    inputSchema: {
      type: 'object',
      properties: {
        roomBindings: {
          type: 'object',
          additionalProperties: { type: 'string' },
          description: 'Map of floorplan slotId -> SysAP room name (e.g. {"living_room":"Living Room","kitchen":"Kitchen"}).',
        },
      },
      required: ['roomBindings'],
      additionalProperties: false,
    },
  },
  {
    name: 'fah_upload_cad_floorplan',
    description:
      'Parse and optionally save a multipage 2D CAD floorplan (ASCII .dxf, multi-floor .svg, or .json) to update the 2D & 3D floorplan live.',
    inputSchema: {
      type: 'object',
      properties: {
        files: {
          type: 'array',
          items: {
            type: 'object',
            properties: {
              name: { type: 'string' },
              content: { type: 'string' },
            },
            required: ['name', 'content'],
          },
          description: 'One multipage CAD file or multiple per-floor CAD files.',
        },
        splitMode: { type: 'string', enum: ['auto', 'layers', 'sheets', 'files', 'single'] },
        unitScale: { type: 'string', enum: ['auto', 'mm', 'cm', 'm'] },
        apply: { type: 'boolean', description: 'If true, saves & broadcasts immediately; if false, returns dry-run parse diagnostics only (default: false).' },
      },
      required: ['files'],
      additionalProperties: false,
    },
  },
  {
    name: 'fah_export_floorplan_dxf',
    description: 'Export the active multipage 2D/3D floorplan as a standards-compliant ASCII DXF (.dxf) string.',
    inputSchema: { type: 'object', properties: {}, additionalProperties: false },
  },
];

const MCP_RESOURCES = [
  {
    uri: 'freeathome://status',
    name: 'Bridge & SysAP Status',
    description: 'Live status of the free@home SysAP connection, Matter bridge, and paired fabrics.',
    mimeType: 'application/json',
  },
  {
    uri: 'freeathome://floors',
    name: 'SysAP Floors & Rooms',
    description: 'Floor and room hierarchy discovered from ABB free@home SysAP 2.0.',
    mimeType: 'application/json',
  },
  {
    uri: 'freeathome://floorplan',
    name: 'Active Multipage Floorplan',
    description: 'Active 2D/3D floorplan document with room polygons and SysAP bindings.',
    mimeType: 'application/json',
  },
];

function isChannelActive(matterType: MatterDeviceType, state: Record<string, unknown>): boolean {
  switch (matterType) {
    case 'light':
    case 'dimmable_light':
    case 'outlet':
    case 'switch':
    case 'pump':
    case 'fan':
      return state.on !== undefined ? Boolean(state.on) : Number(state.brightness ?? 0) > 0;
    case 'contact_sensor':
      return Boolean(state.contactOpen);
    case 'occupancy_sensor':
      return Boolean(state.motionDetected);
    case 'thermostat':
      return state.thermostatEnabled !== false;
    default:
      return false;
  }
}

export class FreeAtHomeMcpHandler {
  private readonly ctx: McpBridgeContext;

  constructor(ctx: McpBridgeContext) {
    this.ctx = ctx;
  }

  public getCatalogSummary(): {
    protocolVersion: string;
    tools: Array<{ name: string; description: string }>;
    resources: Array<{ uri: string; name: string; description: string }>;
  } {
    return {
      protocolVersion: MCP_PROTOCOL_VERSION,
      tools: MCP_TOOLS.map((t) => ({ name: t.name, description: t.description })),
      resources: MCP_RESOURCES.map((r) => ({ uri: r.uri, name: r.name, description: r.description })),
    };
  }

  public async handleRpcBody(raw: unknown): Promise<{ status: number; body?: unknown }> {
    if (Array.isArray(raw)) {
      const results = [];
      for (const item of raw) {
        const res = await this.handleSingle(item as JsonRpcRequest);
        if (res !== null) results.push(res);
      }
      return results.length === 0 ? { status: 202 } : { status: 200, body: results };
    }
    const single = await this.handleSingle(raw as JsonRpcRequest);
    if (single === null) return { status: 202 };
    return { status: 200, body: single };
  }

  private async handleSingle(req: JsonRpcRequest): Promise<unknown | null> {
    if (!req || typeof req !== 'object' || typeof req.method !== 'string') {
      return {
        jsonrpc: '2.0',
        id: req?.id ?? null,
        error: { code: -32600, message: 'Invalid JSON-RPC 2.0 request' },
      };
    }

    const isNotification = req.id === undefined;
    const method = req.method;
    const params = (req.params && typeof req.params === 'object' ? req.params : {}) as Record<string, unknown>;

    if (method === 'notifications/initialized' || method === 'notifications/cancelled') {
      return null;
    }

    try {
      let result: unknown;

      if (method === 'initialize') {
        result = {
          protocolVersion: MCP_PROTOCOL_VERSION,
          capabilities: {
            tools: { listChanged: false },
            resources: { subscribe: false, listChanged: false },
          },
          serverInfo: {
            name: 'matterbridge-freeathome',
            version: '1.0.0',
          },
          instructions:
            'ABB / Busch-Jaeger free@home Local API v1 + Matter Bridge MCP server. Use fah_list_floors_rooms and fah_list_devices to inspect devices and live states, fah_list_pairings to inspect wall-switch <-> actuator links, fah_control_device to actuate lights/dimmers/blinds/thermostats/scenes, fah_rename_sysap_device to update displayName on SysAP, fah_organize_devices to manage rooms/groups/Matter types/visibility synced to Apple Home & Home Assistant, and fah_get_floorplan/fah_bind_floorplan_rooms/fah_upload_cad_floorplan for 2D/3D floorplan management.',
        };
      } else if (method === 'ping') {
        result = {};
      } else if (method === 'tools/list') {
        result = { tools: MCP_TOOLS };
      } else if (method === 'resources/list') {
        result = { resources: MCP_RESOURCES };
      } else if (method === 'resources/read') {
        const uri = String(params.uri || '');
        result = this.readResource(uri);
      } else if (method === 'tools/call') {
        const toolName = String(params.name || '');
        const toolArgs = (params.arguments && typeof params.arguments === 'object' ? params.arguments : {}) as Record<string, unknown>;
        result = await this.callTool(toolName, toolArgs);
      } else {
        if (isNotification) return null;
        return {
          jsonrpc: '2.0',
          id: req.id ?? null,
          error: { code: -32601, message: `Method not found: ${method}` },
        };
      }

      if (isNotification) return null;
      return { jsonrpc: '2.0', id: req.id ?? null, result };
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      this.ctx.logger.warn('mcp.server', `MCP error on ${method}: ${msg}`);
      if (isNotification) return null;
      return {
        jsonrpc: '2.0',
        id: req.id ?? null,
        error: { code: -32603, message: msg },
      };
    }
  }

  private readResource(uri: string): { contents: Array<{ uri: string; mimeType: string; text: string }> } {
    let payload: unknown;
    if (uri === 'freeathome://status') {
      payload = this.ctx.buildStatusPayload();
    } else if (uri === 'freeathome://floors') {
      payload = { sysapFloors: this.ctx.freeAtHome.getSysApFloors() };
    } else if (uri === 'freeathome://floorplan') {
      payload = this.ctx.floorplanStore.get();
    } else {
      throw new Error(`Unknown MCP resource URI: ${uri}`);
    }
    return {
      contents: [{ uri, mimeType: 'application/json', text: JSON.stringify(payload, null, 2) }],
    };
  }

  private formatToolOk(data: unknown): { content: Array<{ type: 'text'; text: string }>; isError: false } {
    return {
      content: [{ type: 'text', text: typeof data === 'string' ? data : JSON.stringify(data, null, 2) }],
      isError: false,
    };
  }

  private formatToolErr(message: string): { content: Array<{ type: 'text'; text: string }>; isError: true } {
    return {
      content: [{ type: 'text', text: JSON.stringify({ ok: false, error: message }) }],
      isError: true,
    };
  }

  private async callTool(name: string, args: Record<string, unknown>) {
    try {
      this.ctx.logger.info('mcp.server', `MCP tool call: ${name}`, { tool: name });

      if (name === 'fah_get_status') {
        return this.formatToolOk(this.ctx.buildStatusPayload());
      }

      if (name === 'fah_list_floors_rooms') {
        const overrides = this.ctx.configStore.get().overrides;
        const states = this.ctx.freeAtHome.getAllStates();
        const bridgedMap = new Map(this.ctx.matterBridge.getStatus().bridgedEndpoints.map((b) => [b.channelKey, b]));
        const roomStats = new Map<string, { total: number; bridged: number; active: number; floor: string }>();

        for (const ch of this.ctx.freeAtHome.getChannels()) {
          const ov = overrides[ch.key];
          const effType = resolveMatterType(ch, ov);
          if (ch.category === 'non_actuator' && effType === 'excluded') continue;
          const room = ov?.customRoom?.trim() || ch.roomName || '(Unassigned)';
          const cur = roomStats.get(room) || { total: 0, bridged: 0, active: 0, floor: ch.floorName || '' };
          cur.total += 1;
          if (bridgedMap.has(ch.key)) cur.bridged += 1;
          if (isChannelActive(effType, (states[ch.key] ?? {}) as Record<string, unknown>)) cur.active += 1;
          if (!cur.floor && ch.floorName) cur.floor = ch.floorName;
          roomStats.set(room, cur);
        }

        return this.formatToolOk({
          sysapFloors: this.ctx.freeAtHome.getSysApFloors(),
          effectiveRooms: Array.from(roomStats.entries())
            .sort(([a], [b]) => a.localeCompare(b))
            .map(([room, stats]) => ({ room, ...stats })),
        });
      }

      if (name === 'fah_list_devices') {
        const overrides = this.ctx.configStore.get().overrides;
        const states = this.ctx.freeAtHome.getAllStates();
        const bridgedMap = new Map(this.ctx.matterBridge.getStatus().bridgedEndpoints.map((b) => [b.channelKey, b]));

        const roomFilter = typeof args.room === 'string' ? args.room.trim().toLowerCase() : '';
        const floorFilter = typeof args.floor === 'string' ? args.floor.trim().toLowerCase() : '';
        const typeFilter = typeof args.matterType === 'string' ? args.matterType : '';
        const search = typeof args.search === 'string' ? args.search.trim().toLowerCase() : '';
        const onlyBridged = Boolean(args.onlyBridged);
        const onlyActive = Boolean(args.onlyActive);
        const includeHidden = Boolean(args.includeHidden);
        const includeWallButtons = Boolean(args.includeWallButtons);

        const list = [];
        for (const ch of this.ctx.freeAtHome.getChannels()) {
          const ov = overrides[ch.key];
          const effectiveType = resolveMatterType(ch, ov);
          if (!includeWallButtons && ch.category === 'non_actuator' && effectiveType === 'excluded') continue;
          if (!includeHidden && typeFilter !== 'excluded' && effectiveType === 'excluded') continue;
          if (typeFilter && effectiveType !== typeFilter) continue;

          const effectiveRoom = ov?.customRoom?.trim() || ch.roomName || '';
          if (roomFilter === '__unassigned__') {
            if (effectiveRoom) continue;
          } else if (roomFilter && !effectiveRoom.toLowerCase().includes(roomFilter)) {
            continue;
          }
          if (floorFilter && !(ch.floorName || '').toLowerCase().includes(floorFilter)) continue;

          const bridged = bridgedMap.get(ch.key) ?? null;
          if (onlyBridged && !bridged) continue;

          const st = (states[ch.key] ?? {}) as Record<string, unknown>;
          const active = isChannelActive(effectiveType, st);
          if (onlyActive && !active) continue;

          const effectiveName = resolveDisplayName(ch, ov);
          if (search) {
            const hay = `${effectiveName} ${ch.defaultName} ${ch.serial} ${ch.channelId} ${effectiveRoom} ${ch.functionName} ${ov?.notes ?? ''}`.toLowerCase();
            if (!hay.includes(search)) continue;
          }

          list.push({
            key: ch.key,
            serial: ch.serial,
            channelId: ch.channelId,
            effectiveName,
            defaultName: ch.defaultName,
            effectiveRoom,
            floorName: ch.floorName,
            deviceInterface: ch.deviceInterface,
            functionId: ch.functionId,
            functionName: ch.functionName,
            selectedIcon: ch.selectedIcon,
            selectedIconLabel: ch.selectedIconLabel,
            detectedType: ch.detectedType,
            effectiveType,
            reachable: !ch.unresponsive && !ch.defect,
            unresponsive: ch.unresponsive,
            defect: ch.defect,
            active,
            bridged: bridged ? { endpointNumber: bridged.endpointNumber, matterType: bridged.matterType, reachable: bridged.reachable } : null,
            state: st,
            override: ov ?? null,
          });
        }

        return this.formatToolOk({ count: list.length, devices: list });
      }

      if (name === 'fah_get_device') {
        const key = String(args.channelKey || '').trim();
        const ch = this.ctx.freeAtHome.getChannel(key);
        if (!ch) return this.formatToolErr(`Unknown channelKey: ${key}`);
        const ov = this.ctx.configStore.get().overrides[ch.key] ?? null;
        const bridged = this.ctx.matterBridge.getStatus().bridgedEndpoints.find((b) => b.channelKey === ch.key) ?? null;
        return this.formatToolOk({
          ...ch,
          effectiveName: resolveDisplayName(ch, ov ?? undefined),
          effectiveType: resolveMatterType(ch, ov ?? undefined),
          effectiveRoom: ov?.customRoom?.trim() || ch.roomName || '',
          reachable: !ch.unresponsive && !ch.defect,
          state: this.ctx.freeAtHome.getState(ch.key) ?? {},
          override: ov,
          bridged,
        });
      }

      if (name === 'fah_list_pairings') {
        const rawPairings = await this.ctx.freeAtHome.getPairings();
        const overrides = this.ctx.configStore.get().overrides;
        const filter = typeof args.filter === 'string' ? args.filter.trim().toLowerCase() : '';
        const enriched = rawPairings
          .map((p) => {
            const sCh = this.ctx.freeAtHome.getChannel(p.sensor);
            const aCh = this.ctx.freeAtHome.getChannel(p.actuator);
            return {
              sensor: p.sensor,
              sensorName: sCh ? resolveDisplayName(sCh, overrides[sCh.key]) : p.sensor,
              sensorRoom: sCh ? overrides[sCh.key]?.customRoom || sCh.roomName || '' : '',
              sensorFunction: sCh?.functionName || '',
              actuator: p.actuator,
              actuatorName: aCh ? resolveDisplayName(aCh, overrides[aCh.key]) : p.actuator,
              actuatorRoom: aCh ? overrides[aCh.key]?.customRoom || aCh.roomName || '' : '',
              actuatorFunction: aCh?.functionName || '',
            };
          })
          .filter((item) => {
            if (!filter) return true;
            const hay = `${item.sensor} ${item.sensorName} ${item.sensorRoom} ${item.actuator} ${item.actuatorName} ${item.actuatorRoom}`.toLowerCase();
            return hay.includes(filter);
          });
        return this.formatToolOk({ count: enriched.length, pairings: enriched });
      }

      if (name === 'fah_control_device') {
        const key = String(args.channelKey || '').trim();
        const action = String(args.action || '');
        const ch = this.ctx.freeAtHome.getChannel(key);
        if (!ch) return this.formatToolErr(`Unknown channelKey: ${key}`);

        if (action === 'onOff') {
          await this.ctx.freeAtHome.setOnOff(key, Boolean(args.value));
        } else if (action === 'brightness') {
          await this.ctx.freeAtHome.setBrightness(key, Number(args.value));
        } else if (action === 'blindPosition') {
          await this.ctx.freeAtHome.setBlindPosition(key, Number(args.value));
        } else if (action === 'stopBlind') {
          await this.ctx.freeAtHome.stopBlind(key);
        } else if (action === 'slatPosition') {
          await this.ctx.freeAtHome.setSlatPosition(key, Number(args.value));
        } else if (action === 'thermostatSetpoint') {
          await this.ctx.freeAtHome.setThermostatSetpoint(key, Number(args.value));
        } else if (action === 'thermostatEnabled') {
          await this.ctx.freeAtHome.setThermostatEnabled(key, Boolean(args.value));
        } else if (action === 'setDatapoint') {
          const dpId = String(args.dpId || '').trim();
          if (!dpId) return this.formatToolErr('dpId is required when action="setDatapoint"');
          await this.ctx.freeAtHome.setDatapoint(ch.serial, ch.channelId, dpId, String(args.value ?? '1'));
        } else {
          return this.formatToolErr(`Unsupported action: ${action}`);
        }
        return this.formatToolOk({ ok: true, channelKey: key, action, state: this.ctx.freeAtHome.getState(key) ?? {} });
      }

      if (name === 'fah_rename_sysap_device') {
        const serial = String(args.serial || '').trim();
        const displayName = String(args.displayName || '').trim();
        const channelId = typeof args.channelId === 'string' && args.channelId.trim() ? args.channelId.trim() : '';
        if (!serial || !displayName) return this.formatToolErr('serial and displayName are required');

        const apiRes = channelId
          ? await this.ctx.freeAtHome.renameSysApChannel(serial, channelId, displayName)
          : await this.ctx.freeAtHome.renameSysApDevice(serial, displayName);

        if (args.rediscover !== false) {
          await this.ctx.freeAtHome.discover();
          await this.ctx.syncAndBroadcastDevices();
        }
        return this.formatToolOk({ ok: true, serial, channelId: channelId || null, displayName, sysapResponse: apiRes });
      }

      if (name === 'fah_organize_devices') {
        const keys = Array.isArray(args.channelKeys) ? args.channelKeys.map(String) : [];
        const action = String(args.action || '');
        if (!keys.length) return this.formatToolErr('channelKeys must be a non-empty array');

        const existingOverrides = this.ctx.configStore.get().overrides;
        const updates: Record<string, DeviceOverride | null> = {};
        const skipped: string[] = [];

        for (const key of keys) {
          const ch = this.ctx.freeAtHome.getChannel(key);
          if (!ch) {
            skipped.push(key);
            continue;
          }
          const cur: DeviceOverride = { ...(existingOverrides[key] ?? {}) };

          if (action === 'reset') {
            updates[key] = null;
            continue;
          } else if (action === 'hide') {
            if (ch.detectedType === 'excluded') delete cur.matterType;
            else cur.matterType = 'excluded';
          } else if (action === 'unhide') {
            if (ch.detectedType === 'excluded') {
              skipped.push(key);
              continue;
            }
            delete cur.matterType;
          } else if (action === 'reassign') {
            const mt = args.matterType as MatterDeviceType | undefined;
            if (!mt || !ch.allowedTypes.includes(mt)) {
              skipped.push(key);
              continue;
            }
            if (mt === ch.detectedType) delete cur.matterType;
            else cur.matterType = mt;
          } else if (action === 'setRoom') {
            const r = typeof args.customRoom === 'string' ? args.customRoom.trim() : '';
            if (r) cur.customRoom = r;
            else delete cur.customRoom;
          } else if (action === 'setGroup') {
            const g = typeof args.customGroup === 'string' ? args.customGroup.trim() : '';
            if (!g) return this.formatToolErr('customGroup is required for action="setGroup"');
            cur.customGroup = g;
            delete cur.ungrouped;
          } else if (action === 'ungroup') {
            delete cur.customGroup;
            cur.ungrouped = true;
          } else if (action === 'setOverride') {
            if (typeof args.matterType === 'string') {
              const mt = args.matterType as MatterDeviceType;
              if (!ch.allowedTypes.includes(mt)) {
                skipped.push(key);
                continue;
              }
              if (mt === ch.detectedType) delete cur.matterType;
              else cur.matterType = mt;
            }
            if (typeof args.customName === 'string') {
              if (args.customName.trim()) cur.customName = args.customName.trim();
              else delete cur.customName;
            }
            if (typeof args.customRoom === 'string') {
              if (args.customRoom.trim()) cur.customRoom = args.customRoom.trim();
              else delete cur.customRoom;
            }
            if (typeof args.customGroup === 'string') {
              if (args.customGroup.trim()) {
                cur.customGroup = args.customGroup.trim();
                delete cur.ungrouped;
              } else {
                delete cur.customGroup;
              }
            }
            if (typeof args.notes === 'string') {
              if (args.notes.trim()) cur.notes = args.notes.trim();
              else delete cur.notes;
            }
            if (typeof args.invertPosition === 'boolean') cur.invertPosition = args.invertPosition;
            if (typeof args.invertContact === 'boolean') cur.invertContact = args.invertContact;
          } else {
            return this.formatToolErr(`Unsupported organize action: ${action}`);
          }

          updates[key] = Object.keys(cur).length > 0 ? cur : null;
        }

        const updatedCount = Object.keys(updates).length;
        if (updatedCount > 0) {
          const batchList = Object.entries(updates).map(([channelKey, override]) => ({ channelKey, override }));
          this.ctx.configStore.setDeviceOverridesBatch(batchList);
          await this.ctx.syncAndBroadcastDevices();
        }
        return this.formatToolOk({
          ok: true,
          action,
          updatedCount,
          skipped,
          bridgedDevices: this.ctx.matterBridge.getStatus().bridgedCount,
        });
      }

      if (name === 'fah_rediscover') {
        const channels = await this.ctx.freeAtHome.discover();
        await this.ctx.syncAndBroadcastDevices();
        return this.formatToolOk({
          ok: true,
          discoveredChannels: channels.length,
          bridgedDevices: this.ctx.matterBridge.getStatus().bridgedCount,
        });
      }

      if (name === 'fah_manage_virtual_device') {
        const serial = String(args.serial || '').trim();
        const type = String(args.type || '').trim();
        if (!serial || !type) return this.formatToolErr('serial and type are required');
        const res = await this.ctx.freeAtHome.upsertVirtualDevice(serial, {
          type,
          displayName: typeof args.displayName === 'string' ? args.displayName : undefined,
          ttl: typeof args.ttl === 'string' ? args.ttl : '-1',
          floor: typeof args.floor === 'string' ? args.floor : undefined,
          room: typeof args.room === 'string' ? args.room : undefined,
        });
        return this.formatToolOk({ ok: true, serial, type, sysapResponse: res });
      }

      if (name === 'fah_send_notification') {
        const subject = String(args.subject || '').trim();
        const body = String(args.body || '').trim();
        if (!subject || !body) return this.formatToolErr('subject and body are required');
        const res = await this.ctx.freeAtHome.sendNotification({
          subject,
          body,
          style: args.style as 'styleInfo' | 'styleWarn' | 'styleAlert' | undefined,
          timeoutMinutes: typeof args.timeoutMinutes === 'number' ? args.timeoutMinutes : undefined,
        });
        return this.formatToolOk({ ok: true, sysapResponse: res });
      }

      if (name === 'fah_get_floorplan') {
        const doc = this.ctx.floorplanStore.get();
        return this.formatToolOk({
          hasCustom: this.ctx.floorplanStore.hasCustom(),
          source: doc.source,
          sourceFileName: doc.sourceFileName,
          bounds: doc.bounds,
          roomBindings: doc.roomBindings,
          floors: doc.floors.map((fl) => ({
            id: fl.id,
            name: fl.name,
            elevation: fl.elevation,
            elevationMeters: fl.elevationMeters,
            rooms: fl.rooms.map((r) => ({
              id: r.id,
              boundRoom: doc.roomBindings[r.id] || r.defaultRoom,
              archLabel: r.archLabel,
              dimsLabel: r.dimsLabel,
              areaM2: r.areaM2,
            })),
          })),
        });
      }

      if (name === 'fah_bind_floorplan_rooms') {
        const bindings = args.roomBindings;
        if (!bindings || typeof bindings !== 'object' || Array.isArray(bindings)) {
          return this.formatToolErr('roomBindings must be an object mapping slotId -> roomName');
        }
        const saved = this.ctx.floorplanStore.updateRoomBindings(bindings as Record<string, string>);
        this.ctx.broadcastFloorplan();
        return this.formatToolOk({ ok: true, roomBindings: saved.roomBindings });
      }

      if (name === 'fah_upload_cad_floorplan') {
        const files = args.files as UploadedCadFile[] | undefined;
        if (!Array.isArray(files) || files.length === 0) {
          return this.formatToolErr('files must be a non-empty array of { name, content }');
        }
        const parsed = parseUploadedCad(files, {
          splitMode: args.splitMode as CadParseOptions['splitMode'],
          unitScale: args.unitScale as CadParseOptions['unitScale'],
        });
        const apply = Boolean(args.apply);
        if (apply) {
          this.ctx.floorplanStore.save(parsed.document);
          this.ctx.broadcastFloorplan();
        }
        return this.formatToolOk({
          ok: true,
          applied: apply,
          diagnostics: parsed.diagnostics,
          floors: parsed.document.floors.map((f) => ({
            id: f.id,
            name: f.name,
            elevation: f.elevation,
            rooms: f.rooms.map((r) => ({ id: r.id, name: r.defaultRoom, areaM2: r.areaM2 })),
          })),
        });
      }

      if (name === 'fah_export_floorplan_dxf') {
        return this.formatToolOk(exportFloorplanToDxf(this.ctx.floorplanStore.get()));
      }

      return this.formatToolErr(`Unknown MCP tool: ${name}`);
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      this.ctx.logger.warn('mcp.server', `Tool ${name} failed: ${msg}`);
      return this.formatToolErr(msg);
    }
  }
}
__FAH_MATTER_EOF_SRC_WEB_MCP_TS__
  cat <<'__FAH_MATTER_EOF_SRC_WEB_SERVER_TS__' >"${APP_DIR}/src/web/server.ts"
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import type { ConfigStore, DeviceOverride, MatterDeviceType, SysApConfig } from '../config.js';
import {
  exportFloorplanToDxf,
  generateSchematicFromSysApFloors,
  parseUploadedCad,
  type CadParseOptions,
  type UploadedCadFile,
} from '../floorplan/cad.js';
import { FloorplanStore, type FloorplanDocument } from '../floorplan/store.js';
import type { FreeAtHomeClient, ReachabilityChangeEvent, StateChangeEvent } from '../freeathome/client.js';
import type { LogEntry, LogLevel, StructuredLogger } from '../logger.js';
import type { FreeAtHomeMatterBridge } from '../matter/bridge.js';
import { resolveDisplayName, resolveMatterType } from '../matter/devices.js';
import { FreeAtHomeMcpHandler } from './mcp.js';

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

const MAX_BODY_BYTES = 256 * 1024;
const MAX_CAD_BODY_BYTES = 12 * 1024 * 1024;

export interface WebServerOptions {
  configStore: ConfigStore;
  freeAtHome: FreeAtHomeClient;
  matterBridge: FreeAtHomeMatterBridge;
  logger: StructuredLogger;
  publicDir?: string;
}

export class BridgeWebServer {
  private readonly configStore: ConfigStore;
  private readonly floorplanStore: FloorplanStore;
  private readonly mcpHandler: FreeAtHomeMcpHandler;
  private readonly freeAtHome: FreeAtHomeClient;
  private readonly matterBridge: FreeAtHomeMatterBridge;
  private readonly logger: StructuredLogger;
  private readonly publicDir: string;
  private readonly startedAt = Date.now();
  private server: http.Server | null = null;
  private sseClients = new Set<http.ServerResponse>();
  private sseHeartbeat: NodeJS.Timeout | null = null;

  private boundOnLog: (entry: LogEntry) => void;
  private boundOnState: (ev: StateChangeEvent) => void;
  private boundOnReachability: (ev: ReachabilityChangeEvent) => void;
  private boundOnStatus: () => void;
  private boundOnDiscovered: () => void;

  constructor(options: WebServerOptions) {
    this.configStore = options.configStore;
    this.floorplanStore = new FloorplanStore(path.dirname(options.configStore.configPath));
    this.freeAtHome = options.freeAtHome;
    this.matterBridge = options.matterBridge;
    this.logger = options.logger;
    this.publicDir = options.publicDir ?? path.resolve(__dirname, '../../public');

    this.boundOnLog = (entry) => this.broadcastSse('log', entry);
    this.boundOnState = (ev) =>
      this.broadcastSse('state', {
        channelKey: ev.channelKey,
        state: ev.state,
        dpId: ev.dpId,
        rawValue: ev.rawValue,
        source: ev.source,
      });
    this.boundOnReachability = (ev) => {
      this.broadcastSse('reachability', {
        channelKey: ev.channelKey,
        unresponsive: ev.unresponsive,
        defect: ev.defect,
        reachable: ev.reachable,
        source: ev.source,
      });
      this.broadcastSse('status', this.buildStatusPayload());
    };
    this.boundOnStatus = () => this.broadcastSse('status', this.buildStatusPayload());
    this.boundOnDiscovered = () => this.broadcastSse('devices', { updatedAt: new Date().toISOString() });

    this.mcpHandler = new FreeAtHomeMcpHandler({
      configStore: this.configStore,
      floorplanStore: this.floorplanStore,
      freeAtHome: this.freeAtHome,
      matterBridge: this.matterBridge,
      logger: this.logger,
      buildStatusPayload: () => this.buildStatusPayload(),
      syncAndBroadcastDevices: async () => {
        await this.matterBridge.syncChannels(
          this.freeAtHome.getChannels(),
          this.freeAtHome.getAllStates(),
          this.configStore.get().overrides,
        );
        this.broadcastSse('status', this.buildStatusPayload());
        this.broadcastSse('devices', { updatedAt: new Date().toISOString() });
      },
      broadcastFloorplan: () => {
        this.broadcastSse('floorplan', {
          hasCustom: this.floorplanStore.hasCustom(),
          floorplan: this.floorplanStore.get(),
          sysapFloors: this.freeAtHome.getSysApFloors(),
        });
      },
    });
  }

  public async start(): Promise<{ host: string; port: number }> {
    const cfg = this.configStore.get().web;
    this.logger.on('entry', this.boundOnLog);
    this.freeAtHome.on('stateChanged', this.boundOnState);
    this.freeAtHome.on('reachabilityChanged', this.boundOnReachability);
    this.freeAtHome.on('statusChanged', this.boundOnStatus);
    this.freeAtHome.on('discovered', this.boundOnDiscovered);
    this.matterBridge.on('statusChanged', this.boundOnStatus);

    this.server = http.createServer((req, res) => {
      this.handleRequest(req, res).catch((err) => {
        const msg = err instanceof Error ? err.message : String(err);
        this.logger.error('web.http', `Unhandled request error: ${msg}`, {
          method: req.method,
          url: req.url,
        });
        if (!res.headersSent) {
          this.sendJson(res, 500, { error: msg });
        }
      });
    });

    await new Promise<void>((resolve, reject) => {
      this.server!.once('error', reject);
      this.server!.listen(cfg.port, cfg.host, () => {
        this.server!.off('error', reject);
        resolve();
      });
    });

    this.sseHeartbeat = setInterval(() => {
      for (const client of this.sseClients) {
        try {
          client.write(': keepalive\n\n');
        } catch {
          this.sseClients.delete(client);
        }
      }
    }, 20000);

    const addr = this.server.address();
    const boundPort = typeof addr === 'object' && addr ? addr.port : cfg.port;
    this.logger.info('web.http', `Web UI & API listening on http://${cfg.host}:${boundPort}`, {
      host: cfg.host,
      port: boundPort,
      publicDir: this.publicDir,
    });
    return { host: cfg.host, port: boundPort };
  }

  public async stop(): Promise<void> {
    this.logger.off('entry', this.boundOnLog);
    this.freeAtHome.off('stateChanged', this.boundOnState);
    this.freeAtHome.off('reachabilityChanged', this.boundOnReachability);
    this.freeAtHome.off('statusChanged', this.boundOnStatus);
    this.freeAtHome.off('discovered', this.boundOnDiscovered);
    this.matterBridge.off('statusChanged', this.boundOnStatus);

    if (this.sseHeartbeat) {
      clearInterval(this.sseHeartbeat);
      this.sseHeartbeat = null;
    }
    for (const client of this.sseClients) {
      try {
        client.end();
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

  private broadcastSse(eventName: string, data: unknown): void {
    if (this.sseClients.size === 0) return;
    const payload = `event: ${eventName}\ndata: ${JSON.stringify(data)}\n\n`;
    for (const client of this.sseClients) {
      try {
        client.write(payload);
      } catch {
        this.sseClients.delete(client);
      }
    }
  }

  private getNetworkAddresses(): { ipv4: string[]; ipv6: string[] } {
    const ipv4: string[] = [];
    const ipv6: string[] = [];
    const ifaces = os.networkInterfaces();
    for (const [name, list] of Object.entries(ifaces)) {
      if (!list) continue;
      for (const info of list) {
        if (info.internal) continue;
        if (info.family === 'IPv4') ipv4.push(`${info.address} (${name})`);
        if (info.family === 'IPv6') ipv6.push(`${info.address} (${name})`);
      }
    }
    return { ipv4, ipv6 };
  }

  private buildStatusPayload() {
    const sysap = this.freeAtHome.getStatus();
    const matter = this.matterBridge.getStatus();
    const pubConfig = this.configStore.getPublic();
    const channels = this.freeAtHome.getChannels();
    const overrides = pubConfig.overrides;

    let reassignedCount = 0;
    let excludedCount = 0;
    let actionableCount = 0;
    let unresponsiveCount = 0;
    for (const ch of channels) {
      const ov = overrides[ch.key];
      const eff = resolveMatterType(ch, ov);
      if (ch.category !== 'non_actuator') actionableCount++;
      if (eff !== 'excluded' && (ch.unresponsive || ch.defect)) {
        unresponsiveCount++;
      }
      if (
        ov &&
        (ov.matterType ||
          ov.customName ||
          ov.customRoom ||
          ov.customGroup ||
          ov.ungrouped ||
          ov.invertPosition ||
          ov.invertContact)
      ) {
        reassignedCount++;
      }
      if (ch.category !== 'non_actuator' && eff === 'excluded') {
        excludedCount++;
      }
    }

    return {
      ok: true,
      uptimeSec: Math.floor((Date.now() - this.startedAt) / 1000),
      nodeVersion: process.version,
      logLevel: this.logger.getLevel(),
      network: this.getNetworkAddresses(),
      sysap,
      matter,
      config: pubConfig,
      counts: {
        totalChannels: channels.length,
        actionableChannels: actionableCount,
        bridgedDevices: matter.bridgedCount,
        reassignedCount,
        excludedCount,
        unresponsiveCount,
      },
    };
  }

  private buildDevicesPayload() {
    const channels = this.freeAtHome.getChannels();
    const states = this.freeAtHome.getAllStates();
    const overrides = this.configStore.get().overrides;
    const matterStatus = this.matterBridge.getStatus();
    const endpointMap = new Map(matterStatus.bridgedEndpoints.map((e) => [e.channelKey, e]));

    const items = channels.map((ch) => {
      const override = overrides[ch.key] ?? null;
      const effectiveType = resolveMatterType(ch, override ?? undefined);
      const effectiveName = resolveDisplayName(ch, override ?? undefined);
      const effectiveRoom = override?.customRoom || ch.roomName || '';
      const effectiveGroup = override?.customGroup || '';
      const isUngrouped = Boolean(override?.ungrouped);
      const bridged = endpointMap.get(ch.key) ?? null;

      return {
        ...ch,
        reachable: !ch.unresponsive && !ch.defect,
        state: states[ch.key] ?? {},
        override,
        effectiveType,
        effectiveName,
        effectiveRoom,
        effectiveGroup,
        isUngrouped,
        isReassigned: Boolean(override?.matterType && override.matterType !== ch.detectedType),
        isCustomized: Boolean(
          override &&
            (override.matterType ||
              override.customName ||
              override.customRoom ||
              override.customGroup ||
              override.ungrouped ||
              override.invertPosition ||
              override.invertContact ||
              override.notes),
        ),
        bridged: bridged
          ? {
              endpointId: bridged.endpointId,
              endpointNumber: bridged.endpointNumber,
              matterType: bridged.matterType,
              reachable: bridged.reachable,
            }
          : null,
      };
    });

    const rooms = Array.from(new Set(items.map((i) => i.effectiveRoom).filter(Boolean))).sort();
    return {
      devices: items,
      rooms,
      sysapName: this.freeAtHome.getStatus().sysapName,
      total: items.length,
    };
  }

  private async handleRequest(req: http.IncomingMessage, res: http.ServerResponse): Promise<void> {
    const method = (req.method ?? 'GET').toUpperCase();
    const url = new URL(req.url ?? '/', `http://${req.headers.host ?? 'localhost'}`);
    const pathname = url.pathname;

    // Security headers
    res.setHeader('X-Content-Type-Options', 'nosniff');
    res.setHeader('Referrer-Policy', 'same-origin');

    if (method === 'GET' && pathname === '/healthz') {
      const m = this.matterBridge.getStatus();
      const s = this.freeAtHome.getStatus();
      this.sendJson(res, 200, {
        ok: true,
        uptimeSec: Math.floor((Date.now() - this.startedAt) / 1000),
        matterRunning: m.running,
        bridgedDevices: m.bridgedCount,
        commissioned: m.commissioned,
        fabrics: m.fabrics.length,
        activeSessions: m.activeSessionCount,
        activeSubscriptions: m.activeSubscriptionCount,
        lastControllerSeenAt: m.lastControllerSeenAt,
        mdnsTtlPatched: m.mdnsTtlPatched,
        healthWarning: m.healthWarning,
        sysapStatus: s.status,
      });
      return;
    }

    if (method === 'GET' && pathname === '/api/events') {
      res.writeHead(200, {
        'Content-Type': 'text/event-stream; charset=utf-8',
        'Cache-Control': 'no-cache, no-transform',
        Connection: 'keep-alive',
      });
      res.write(`event: status\ndata: ${JSON.stringify(this.buildStatusPayload())}\n\n`);
      this.sseClients.add(res);
      req.on('close', () => {
        this.sseClients.delete(res);
      });
      return;
    }

    if (method === 'GET' && pathname === '/api/status') {
      this.sendJson(res, 200, this.buildStatusPayload());
      return;
    }

    if (method === 'GET' && pathname === '/api/devices') {
      this.sendJson(res, 200, this.buildDevicesPayload());
      return;
    }

    if (method === 'POST' && pathname === '/api/devices/override') {
      const body = await this.readJsonBody<{
        channelKey: string;
        override: DeviceOverride | null;
        syncNameToSysAp?: boolean;
      }>(req);
      if (!body.channelKey || typeof body.channelKey !== 'string') {
        this.sendJson(res, 400, { error: 'Missing channelKey' });
        return;
      }

      let overrideToSave: DeviceOverride | null = body.override ? { ...body.override } : null;
      let syncedNameToSysAp = false;
      let sysapSyncWarning: string | undefined;

      // Two-way name sync: optionally write displayName directly back to SysAP channel!
      if (body.syncNameToSysAp && overrideToSave?.customName && overrideToSave.customName.trim()) {
        const ch = this.freeAtHome.getChannel(body.channelKey);
        if (ch) {
          try {
            await this.freeAtHome.renameSysApChannel(ch.serial, ch.channelId, overrideToSave.customName.trim());
            await this.freeAtHome.discover();
            syncedNameToSysAp = true;
            // Name is now persisted natively in free@home SysAP — remove redundant local customName override
            delete overrideToSave.customName;
            if (Object.keys(overrideToSave).length === 0) overrideToSave = null;
          } catch (err) {
            sysapSyncWarning = err instanceof Error ? err.message : String(err);
            this.logger.warn('config', `Could not sync displayName back to SysAP for ${body.channelKey}: ${sysapSyncWarning}`);
          }
        }
      }

      const nextCfg = this.configStore.setDeviceOverride(body.channelKey, overrideToSave);
      this.logger.info('config', `Updated device override for ${body.channelKey}`, {
        channelKey: body.channelKey,
        override: overrideToSave ?? 'reset-to-auto',
        syncedNameToSysAp,
      });
      await this.matterBridge.syncChannels(
        this.freeAtHome.getChannels(),
        this.freeAtHome.getAllStates(),
        nextCfg.overrides,
      );
      this.broadcastSse('devices', { updatedAt: new Date().toISOString() });
      this.broadcastSse('status', this.buildStatusPayload());
      this.sendJson(res, 200, {
        ok: true,
        syncedNameToSysAp,
        ...(sysapSyncWarning ? { sysapSyncWarning } : {}),
        devices: this.buildDevicesPayload().devices,
        matter: this.matterBridge.getStatus(),
      });
      return;
    }

    if (method === 'POST' && pathname === '/api/devices/overrides/batch') {
      const body = await this.readJsonBody<{
        channelKeys?: string[];
        action?: 'hide' | 'unhide' | 'reassign' | 'setRoom' | 'setGroup' | 'ungroup' | 'reset';
        matterType?: MatterDeviceType;
        customRoom?: string;
        customGroup?: string;
        updates?: Array<{ channelKey: string; override: DeviceOverride | null }>;
      }>(req);

      const currentOverrides = this.configStore.get().overrides;
      const updates: Array<{ channelKey: string; override: DeviceOverride | null }> = [];
      const skipped: string[] = [];

      if (Array.isArray(body.updates) && body.updates.length > 0) {
        for (const item of body.updates) {
          if (item && typeof item.channelKey === 'string' && item.channelKey) {
            updates.push({ channelKey: item.channelKey, override: item.override ?? null });
          }
        }
      } else if (Array.isArray(body.channelKeys) && body.channelKeys.length > 0 && body.action) {
        const uniqueKeys = Array.from(new Set(body.channelKeys.filter((k) => typeof k === 'string' && k)));
        for (const channelKey of uniqueKeys) {
          const ch = this.freeAtHome.getChannel(channelKey);
          const existing = { ...(currentOverrides[channelKey] ?? {}) };

          if (body.action === 'reset') {
            updates.push({ channelKey, override: null });
          } else if (body.action === 'hide') {
            existing.matterType = 'excluded';
            updates.push({ channelKey, override: existing });
          } else if (body.action === 'unhide') {
            delete existing.matterType;
            updates.push({
              channelKey,
              override: Object.keys(existing).length > 0 ? existing : null,
            });
          } else if (body.action === 'reassign') {
            if (!body.matterType) {
              this.sendJson(res, 400, { error: 'matterType is required for reassign action' });
              return;
            }
            if (ch && !ch.allowedTypes.includes(body.matterType)) {
              skipped.push(channelKey);
              continue;
            }
            if (ch && body.matterType === ch.detectedType) {
              delete existing.matterType;
            } else {
              existing.matterType = body.matterType;
            }
            updates.push({
              channelKey,
              override: Object.keys(existing).length > 0 ? existing : null,
            });
          } else if (body.action === 'setRoom') {
            const roomVal = (body.customRoom ?? '').trim();
            if (roomVal) {
              existing.customRoom = roomVal;
            } else {
              delete existing.customRoom;
            }
            updates.push({
              channelKey,
              override: Object.keys(existing).length > 0 ? existing : null,
            });
          } else if (body.action === 'setGroup') {
            const groupVal = (body.customGroup ?? '').trim();
            if (groupVal) {
              existing.customGroup = groupVal;
              delete existing.ungrouped;
            } else {
              delete existing.customGroup;
            }
            updates.push({
              channelKey,
              override: Object.keys(existing).length > 0 ? existing : null,
            });
          } else if (body.action === 'ungroup') {
            delete existing.customGroup;
            existing.ungrouped = true;
            updates.push({
              channelKey,
              override: existing,
            });
          } else {
            this.sendJson(res, 400, { error: `Unknown batch action: ${String(body.action)}` });
            return;
          }
        }
      } else {
        this.sendJson(res, 400, { error: 'Provide either channelKeys + action, or updates array' });
        return;
      }

      const nextCfg = this.configStore.setDeviceOverridesBatch(updates);
      this.logger.info('config', `Batch device update (${body.action ?? 'custom'}): ${updates.length} updated, ${skipped.length} skipped`, {
        action: body.action ?? 'custom',
        matterType: body.matterType,
        updatedCount: updates.length,
        skippedCount: skipped.length,
      });

      await this.matterBridge.syncChannels(
        this.freeAtHome.getChannels(),
        this.freeAtHome.getAllStates(),
        nextCfg.overrides,
      );
      this.broadcastSse('devices', { updatedAt: new Date().toISOString() });
      this.broadcastSse('status', this.buildStatusPayload());

      this.sendJson(res, 200, {
        ok: true,
        updatedCount: updates.length,
        skipped,
        devices: this.buildDevicesPayload().devices,
        matter: this.matterBridge.getStatus(),
      });
      return;
    }

    if (method === 'POST' && pathname === '/api/devices/command') {
      const body = await this.readJsonBody<{
        channelKey: string;
        action: 'onOff' | 'brightness' | 'blindPosition' | 'stopBlind' | 'slatPosition' | 'thermostatSetpoint' | 'thermostatEnabled';
        value?: boolean | number;
      }>(req);
      if (!body.channelKey || !body.action) {
        this.sendJson(res, 400, { error: 'Missing channelKey or action' });
        return;
      }
      this.logger.info('web.http', `Web UI command: ${body.action} on ${body.channelKey}`, {
        channelKey: body.channelKey,
        action: body.action,
        value: body.value,
      });

      switch (body.action) {
        case 'onOff':
          await this.freeAtHome.setOnOff(body.channelKey, Boolean(body.value));
          break;
        case 'brightness':
          await this.freeAtHome.setBrightness(body.channelKey, Number(body.value ?? 0));
          break;
        case 'blindPosition':
          await this.freeAtHome.setBlindPosition(body.channelKey, Number(body.value ?? 0));
          break;
        case 'stopBlind':
          await this.freeAtHome.stopBlind(body.channelKey);
          break;
        case 'slatPosition':
          await this.freeAtHome.setSlatPosition(body.channelKey, Number(body.value ?? 0));
          break;
        case 'thermostatSetpoint':
          await this.freeAtHome.setThermostatSetpoint(body.channelKey, Number(body.value ?? 21));
          break;
        case 'thermostatEnabled':
          await this.freeAtHome.setThermostatEnabled(body.channelKey, Boolean(body.value));
          break;
        default:
          this.sendJson(res, 400, { error: `Unknown action: ${String(body.action)}` });
          return;
      }

      this.sendJson(res, 200, {
        ok: true,
        state: this.freeAtHome.getState(body.channelKey) ?? {},
      });
      return;
    }

    if (method === 'POST' && pathname === '/api/sysap/test') {
      const body = await this.readJsonBody<Partial<SysApConfig>>(req);
      const current = this.configStore.get().sysap;
      const testCfg: SysApConfig = {
        ...current,
        ...body,
        host: (body.host ?? current.host).trim().replace(/^https?:\/\//i, '').replace(/\/+$/, ''),
        port: Number(body.port ?? current.port) || (body.protocol === 'https' ? 443 : 80),
        password: body.password && body.password !== '' ? body.password : current.password,
      };
      if (!testCfg.host || !testCfg.username || !testCfg.password) {
        this.sendJson(res, 400, { ok: false, error: 'Host, Local API username, and password are required' });
        return;
      }
      const result = await this.freeAtHome.testConnection(testCfg);
      this.sendJson(res, result.ok ? 200 : 502, result);
      return;
    }

    if (method === 'PUT' && pathname === '/api/sysap/config') {
      const body = await this.readJsonBody<Partial<SysApConfig>>(req);
      const nextCfg = this.configStore.updateSysAp(body);
      this.logger.info('config', 'Saved SysAP connection settings — reconnecting & discovering devices', {
        host: nextCfg.sysap.host,
        protocol: nextCfg.sysap.protocol,
        port: nextCfg.sysap.port,
        username: nextCfg.sysap.username,
      });
      await this.freeAtHome.updateConfig(nextCfg.sysap);
      await this.matterBridge.syncChannels(
        this.freeAtHome.getChannels(),
        this.freeAtHome.getAllStates(),
        nextCfg.overrides,
      );
      this.broadcastSse('devices', { updatedAt: new Date().toISOString() });
      this.broadcastSse('status', this.buildStatusPayload());
      this.sendJson(res, 200, { ok: true, status: this.buildStatusPayload() });
      return;
    }

    if (method === 'POST' && pathname === '/api/sysap/rediscover') {
      const channels = await this.freeAtHome.discover();
      await this.matterBridge.syncChannels(
        channels,
        this.freeAtHome.getAllStates(),
        this.configStore.get().overrides,
      );
      this.broadcastSse('devices', { updatedAt: new Date().toISOString() });
      this.broadcastSse('status', this.buildStatusPayload());
      this.sendJson(res, 200, {
        ok: true,
        discovered: channels.length,
        bridged: this.matterBridge.getStatus().bridgedCount,
      });
      return;
    }

    if (method === 'POST' && pathname === '/api/matter/commission') {
      const body = await this.readJsonBody<{ timeoutSeconds?: number }>(req).catch(() => ({ timeoutSeconds: 300 }));
      const result = await this.matterBridge.openCommissioningWindow(body.timeoutSeconds ?? 300);
      this.broadcastSse('status', this.buildStatusPayload());
      this.sendJson(res, 200, { ok: true, ...result, status: this.buildStatusPayload() });
      return;
    }

    if (method === 'POST' && pathname === '/api/matter/commission/close') {
      const result = await this.matterBridge.closeCommissioningWindow('manual-api');
      this.broadcastSse('status', this.buildStatusPayload());
      this.sendJson(res, 200, { ok: true, ...result, status: this.buildStatusPayload() });
      return;
    }

    if (method === 'POST' && pathname === '/api/matter/reannounce') {
      const result = await this.matterBridge.reannounceMdns('manual-api');
      this.broadcastSse('status', this.buildStatusPayload());
      this.sendJson(res, 200, { ...result, status: this.buildStatusPayload() });
      return;
    }

    if (method === 'PUT' && pathname === '/api/matter/config') {
      const body = await this.readJsonBody<{
        bridgeName?: string;
        port?: number;
        passcode?: number;
        discriminator?: number;
        networkInterface?: string;
      }>(req);
      const nextCfg = this.configStore.updateMatter(body);
      this.logger.info('config', 'Updated Matter Bridge settings — restarting Matter server...', {
        bridgeName: nextCfg.matter.bridgeName,
        port: nextCfg.matter.port,
        discriminator: nextCfg.matter.discriminator,
      });
      await this.matterBridge.restartWithConfig(
        nextCfg.matter,
        this.freeAtHome.getChannels(),
        this.freeAtHome.getAllStates(),
        nextCfg.overrides,
      );
      this.broadcastSse('status', this.buildStatusPayload());
      this.sendJson(res, 200, { ok: true, status: this.buildStatusPayload() });
      return;
    }

    if (method === 'POST' && pathname === '/api/matter/factory-reset') {
      const body = await this.readJsonBody<{ confirm?: string }>(req);
      if (body.confirm !== 'RESET') {
        this.sendJson(res, 400, { error: 'Confirmation string "RESET" is required' });
        return;
      }
      await this.matterBridge.factoryReset(
        this.freeAtHome.getChannels(),
        this.freeAtHome.getAllStates(),
        this.configStore.get().overrides,
      );
      this.broadcastSse('status', this.buildStatusPayload());
      this.sendJson(res, 200, { ok: true, status: this.buildStatusPayload() });
      return;
    }

    if (method === 'GET' && pathname === '/api/logs') {
      const level = (url.searchParams.get('level') as LogLevel | null) ?? undefined;
      const component = url.searchParams.get('component') ?? undefined;
      const search = url.searchParams.get('search') ?? undefined;
      const limit = Number.parseInt(url.searchParams.get('limit') ?? '500', 10);
      const sinceId = Number.parseInt(url.searchParams.get('sinceId') ?? '0', 10);
      const format = url.searchParams.get('format') ?? 'json';

      const entries = this.logger.getEntries({
        level: level && ['debug', 'info', 'warn', 'error'].includes(level) ? level : undefined,
        component,
        search,
        limit: Number.isFinite(limit) ? Math.min(2000, Math.max(1, limit)) : 500,
        sinceId: Number.isFinite(sinceId) && sinceId > 0 ? sinceId : undefined,
      });

      if (format === 'jsonl') {
        res.writeHead(200, {
          'Content-Type': 'application/x-ndjson; charset=utf-8',
          'Content-Disposition': `attachment; filename="matterbridge-freeathome-logs-${new Date().toISOString().slice(0, 10)}.jsonl"`,
        });
        res.end(entries.map((e) => JSON.stringify(e)).join('\n') + '\n');
        return;
      }

      this.sendJson(res, 200, {
        level: this.logger.getLevel(),
        entries,
      });
      return;
    }

    if (method === 'PUT' && pathname === '/api/logs/level') {
      const body = await this.readJsonBody<{ level: LogLevel }>(req);
      if (!body.level || !['debug', 'info', 'warn', 'error'].includes(body.level)) {
        this.sendJson(res, 400, { error: 'Invalid log level (must be debug, info, warn, or error)' });
        return;
      }
      this.configStore.updateLogging({ level: body.level });
      this.logger.setLevel(body.level);
      this.broadcastSse('status', this.buildStatusPayload());
      this.sendJson(res, 200, { ok: true, level: this.logger.getLevel() });
      return;
    }

    if (method === 'DELETE' && pathname === '/api/logs') {
      this.logger.clearBuffer();
      this.sendJson(res, 200, { ok: true });
      return;
    }

    // Floorplan & Multipage 2D CAD API
    if (method === 'GET' && pathname === '/api/floorplan') {
      this.sendJson(res, 200, {
        hasCustom: this.floorplanStore.hasCustom(),
        floorplan: this.floorplanStore.get(),
        sysapFloors: this.freeAtHome.getSysApFloors(),
      });
      return;
    }

    if (method === 'POST' && pathname === '/api/floorplan/sync-sysap') {
      try {
        const doc = generateSchematicFromSysApFloors(this.freeAtHome.getSysApFloors());
        const roomCount = doc.floors.reduce((acc, fl) => acc + fl.rooms.length, 0);
        this.sendJson(res, 200, {
          ok: true,
          floorplan: doc,
          diagnostics: {
            format: 'json',
            detectedUnits: 'SysAP REST hierarchy (schematic)',
            splitStrategy: `Synced ${doc.floors.length} floors from SysAP REST API`,
            floorCount: doc.floors.length,
            roomCount,
            wallCount: doc.floors.length,
            warnings: [
              'ABB free@home Local REST API provides floor & room names (not wall coordinates). You can export this as .DXF, refine exact walls in CAD, and re-upload anytime.',
            ],
          },
        });
      } catch (err) {
        const msg = err instanceof Error ? err.message : String(err);
        this.sendJson(res, 400, { error: msg });
      }
      return;
    }

    if (method === 'GET' && pathname === '/api/floorplan/export') {
      const format = (url.searchParams.get('format') ?? 'dxf').toLowerCase();
      const doc = this.floorplanStore.get();
      if (format === 'json') {
        const body = JSON.stringify(doc, null, 2) + '\n';
        res.writeHead(200, {
          'Content-Type': 'application/json; charset=utf-8',
          'Content-Disposition': 'attachment; filename="floorplan-multipage.json"',
          'Cache-Control': 'no-store',
        });
        res.end(body);
        return;
      }
      const dxf = exportFloorplanToDxf(doc);
      res.writeHead(200, {
        'Content-Type': 'application/dxf; charset=utf-8',
        'Content-Disposition': 'attachment; filename="floorplan-multipage-2d.dxf"',
        'Cache-Control': 'no-store',
      });
      res.end(dxf);
      return;
    }

    if (method === 'POST' && pathname === '/api/floorplan/parse') {
      const body = await this.readJsonBody<{
        files?: UploadedCadFile[];
        options?: CadParseOptions;
      }>(req, MAX_CAD_BODY_BYTES);
      if (!Array.isArray(body.files) || body.files.length === 0) {
        this.sendJson(res, 400, { error: 'At least one CAD file is required' });
        return;
      }
      try {
        const result = parseUploadedCad(body.files, body.options || {});
        this.logger.info('floorplan.cad', `Parsed uploaded CAD (${result.diagnostics.format})`, {
          files: body.files.map((f) => f.name),
          floors: result.diagnostics.floorCount,
          rooms: result.diagnostics.roomCount,
          walls: result.diagnostics.wallCount,
          strategy: result.diagnostics.splitStrategy,
          units: result.diagnostics.detectedUnits,
        });
        this.sendJson(res, 200, {
          ok: true,
          floorplan: result.document,
          diagnostics: result.diagnostics,
        });
      } catch (err) {
        const msg = err instanceof Error ? err.message : String(err);
        this.logger.warn('floorplan.cad', `CAD parse failed: ${msg}`);
        this.sendJson(res, 400, { error: msg });
      }
      return;
    }

    if (method === 'PUT' && pathname === '/api/floorplan') {
      const body = await this.readJsonBody<{ floorplan?: FloorplanDocument } & Partial<FloorplanDocument>>(
        req,
        MAX_CAD_BODY_BYTES,
      );
      const rawDoc = body.floorplan ?? body;
      try {
        const saved = this.floorplanStore.save(rawDoc as FloorplanDocument);
        this.logger.info('floorplan.cad', `Saved floorplan (${saved.source}, ${saved.floors.length} floors)`, {
          sourceFileName: saved.sourceFileName,
          floors: saved.floors.map((f) => f.name),
        });
        const payload = { hasCustom: this.floorplanStore.hasCustom(), floorplan: saved };
        this.broadcastSse('floorplan', payload);
        this.sendJson(res, 200, { ok: true, ...payload });
      } catch (err) {
        const msg = err instanceof Error ? err.message : String(err);
        this.sendJson(res, 400, { error: msg });
      }
      return;
    }

    if (method === 'PUT' && pathname === '/api/floorplan/bindings') {
      const body = await this.readJsonBody<{ roomBindings?: Record<string, string> }>(req);
      if (!body.roomBindings || typeof body.roomBindings !== 'object') {
        this.sendJson(res, 400, { error: 'roomBindings object is required' });
        return;
      }
      const saved = this.floorplanStore.updateRoomBindings(body.roomBindings);
      const payload = { hasCustom: this.floorplanStore.hasCustom(), floorplan: saved };
      this.broadcastSse('floorplan', payload);
      this.sendJson(res, 200, { ok: true, ...payload });
      return;
    }

    if (method === 'DELETE' && pathname === '/api/floorplan') {
      const resetDoc = this.floorplanStore.resetToDefault();
      this.logger.info('floorplan.cad', 'Reset floorplan to built-in default blueprint');
      const payload = { hasCustom: false, floorplan: resetDoc };
      this.broadcastSse('floorplan', payload);
      this.sendJson(res, 200, { ok: true, ...payload });
      return;
    }

    // MCP Access Token & Settings Management API (local Web UI)
    if (method === 'GET' && pathname === '/api/mcp') {
      const mcpCfg = this.configStore.get().mcp;
      const catalog = this.mcpHandler.getCatalogSummary();
      this.sendJson(res, 200, {
        enabled: mcpCfg.enabled,
        requireAuth: mcpCfg.requireAuth,
        protocolVersion: catalog.protocolVersion,
        tools: catalog.tools,
        resources: catalog.resources,
        tokens: mcpCfg.tokens.map((t) => ({
          id: t.id,
          name: t.name,
          tokenPrefix: t.tokenPrefix,
          tokenValue: t.revokedAt ? '' : t.tokenValue,
          createdAt: t.createdAt,
          lastUsedAt: t.lastUsedAt,
          requestCount: t.requestCount,
          revokedAt: t.revokedAt,
        })),
      });
      return;
    }

    if (method === 'PUT' && pathname === '/api/mcp/config') {
      const body = await this.readJsonBody<{ enabled?: boolean; requireAuth?: boolean }>(req);
      const updated = this.configStore.updateMcpSettings(body);
      this.logger.info(
        'mcp.server',
        `Updated MCP settings: enabled=${updated.enabled}, requireAuth=${updated.requireAuth}`,
      );
      this.broadcastSse('status', this.buildStatusPayload());
      this.sendJson(res, 200, { ok: true, enabled: updated.enabled, requireAuth: updated.requireAuth });
      return;
    }

    if (method === 'POST' && pathname === '/api/mcp/tokens') {
      const body = await this.readJsonBody<{ name?: string }>(req);
      const rec = this.configStore.createMcpToken(body.name || 'AI Client');
      this.logger.info('mcp.server', `Created MCP access token "${rec.name}" (${rec.id})`);
      this.broadcastSse('status', this.buildStatusPayload());
      this.sendJson(res, 201, {
        ok: true,
        token: {
          id: rec.id,
          name: rec.name,
          tokenPrefix: rec.tokenPrefix,
          tokenValue: rec.tokenValue,
          createdAt: rec.createdAt,
          lastUsedAt: rec.lastUsedAt,
          requestCount: rec.requestCount,
          revokedAt: rec.revokedAt,
        },
      });
      return;
    }

    if (method === 'POST' && pathname === '/api/mcp/tokens/revoke') {
      const body = await this.readJsonBody<{ id?: string }>(req);
      if (!body.id) {
        this.sendJson(res, 400, { error: 'Token id is required' });
        return;
      }
      const revoked = this.configStore.revokeMcpToken(body.id);
      if (!revoked) {
        this.sendJson(res, 404, { error: `Token not found: ${body.id}` });
        return;
      }
      this.logger.warn('mcp.server', `Revoked MCP access token "${revoked.name}" (${revoked.id})`);
      this.broadcastSse('status', this.buildStatusPayload());
      this.sendJson(res, 200, { ok: true, id: revoked.id, revokedAt: revoked.revokedAt });
      return;
    }

    if (method === 'POST' && pathname === '/api/mcp/tokens/rotate') {
      const body = await this.readJsonBody<{ id?: string }>(req);
      if (!body.id) {
        this.sendJson(res, 400, { error: 'Token id is required' });
        return;
      }
      const next = this.configStore.rotateMcpToken(body.id);
      if (!next) {
        this.sendJson(res, 404, { error: `Token not found: ${body.id}` });
        return;
      }
      this.logger.info('mcp.server', `Rotated MCP access token "${next.name}" -> new id ${next.id}`);
      this.broadcastSse('status', this.buildStatusPayload());
      this.sendJson(res, 200, {
        ok: true,
        token: {
          id: next.id,
          name: next.name,
          tokenPrefix: next.tokenPrefix,
          tokenValue: next.tokenValue,
          createdAt: next.createdAt,
          lastUsedAt: next.lastUsedAt,
          requestCount: next.requestCount,
          revokedAt: next.revokedAt,
        },
      });
      return;
    }

    if (method === 'DELETE' && pathname === '/api/mcp/tokens') {
      const body = await this.readJsonBody<{ id?: string }>(req);
      const id = body.id || url.searchParams.get('id') || '';
      if (!id) {
        this.sendJson(res, 400, { error: 'Token id is required' });
        return;
      }
      const deleted = this.configStore.deleteMcpToken(id);
      if (!deleted) {
        this.sendJson(res, 404, { error: `Token not found: ${id}` });
        return;
      }
      this.logger.info('mcp.server', `Deleted MCP access token record (${id})`);
      this.broadcastSse('status', this.buildStatusPayload());
      this.sendJson(res, 200, { ok: true, id });
      return;
    }

    // Streamable HTTP Model Context Protocol (MCP 2025-03-26) endpoint
    // Supports BOTH /mcp (with Authorization: Bearer <token> or X-API-Key) AND /mcp/t/<token> (private URL)
    const isStandardMcpPath = pathname === '/mcp' || pathname === '/mcp/';
    const privateTokenMatch = pathname.match(/^\/mcp\/t\/([^/]+)\/?$/);
    if (isStandardMcpPath || privateTokenMatch) {
      const mcpCfg = this.configStore.get().mcp;
      if (!mcpCfg.enabled) {
        this.sendJson(res, 503, { error: 'MCP server is currently disabled in Web UI settings' });
        return;
      }

      if (mcpCfg.requireAuth) {
        let candidate = '';
        if (privateTokenMatch) {
          candidate = decodeURIComponent(privateTokenMatch[1]);
        } else {
          const authHeader = String(req.headers.authorization || '');
          const bearerMatch = authHeader.match(/^Bearer\s+(.+)$/i);
          if (bearerMatch) {
            candidate = bearerMatch[1].trim();
          } else if (typeof req.headers['x-api-key'] === 'string') {
            candidate = req.headers['x-api-key'].trim();
          }
        }

        const verified = candidate ? this.configStore.verifyMcpToken(candidate) : null;
        if (!verified) {
          this.logger.warn('mcp.server', `Rejected unauthorized MCP request (${method} ${isStandardMcpPath ? '/mcp' : '/mcp/t/[REDACTED]'})`);
          res.writeHead(401, {
            'Content-Type': 'application/json; charset=utf-8',
            'WWW-Authenticate': 'Bearer realm="matterbridge-freeathome"',
            'Cache-Control': 'no-store',
          });
          res.end(
            JSON.stringify({
              jsonrpc: '2.0',
              id: null,
              error: {
                code: -32001,
                message: 'Unauthorized: valid MCP access token required (use Authorization: Bearer <token> or private URL /mcp/t/<token>)',
              },
            }),
          );
          return;
        }
      }

      if (method === 'POST') {
        const body = await this.readJsonBody<unknown>(req, MAX_CAD_BODY_BYTES);
        const mcpRes = await this.mcpHandler.handleRpcBody(body);
        if (mcpRes.status === 202) {
          res.writeHead(202, { 'Cache-Control': 'no-store' });
          res.end();
        } else {
          this.sendJson(res, mcpRes.status, mcpRes.body);
        }
        return;
      }
      if (method === 'DELETE') {
        res.writeHead(200, { 'Cache-Control': 'no-store' });
        res.end();
        return;
      }
      if (method === 'GET') {
        res.writeHead(405, { Allow: 'POST, DELETE', 'Content-Type': 'application/json; charset=utf-8' });
        res.end(
          JSON.stringify({
            error: 'Streamable HTTP MCP endpoint expects POST JSON-RPC 2.0 requests',
            protocolVersion: '2025-03-26',
            server: 'matterbridge-freeathome',
          }),
        );
        return;
      }
    }

    // Static assets
    if (method === 'GET' || method === 'HEAD') {
      this.serveStatic(pathname, method === 'HEAD', res);
      return;
    }

    this.sendJson(res, 404, { error: 'Not found' });
  }

  private serveStatic(pathname: string, headOnly: boolean, res: http.ServerResponse): void {
    const rel = pathname === '/' ? 'index.html' : pathname.replace(/^\/+/, '');
    const safePath = path.resolve(this.publicDir, rel);
    if (!safePath.startsWith(this.publicDir + path.sep) && safePath !== this.publicDir) {
      this.sendJson(res, 403, { error: 'Forbidden' });
      return;
    }

    const filePath = fs.existsSync(safePath) && fs.statSync(safePath).isFile()
      ? safePath
      : path.join(this.publicDir, 'index.html');

    if (!fs.existsSync(filePath)) {
      this.sendJson(res, 404, { error: 'UI assets not found' });
      return;
    }

    const ext = path.extname(filePath).toLowerCase();
    const mime = MIME_TYPES[ext] ?? 'application/octet-stream';
    const content = fs.readFileSync(filePath);
    res.writeHead(200, {
      'Content-Type': mime,
      'Content-Length': content.length,
      'Cache-Control': 'no-cache',
    });
    if (headOnly) {
      res.end();
    } else {
      res.end(content);
    }
  }

  private readJsonBody<T>(req: http.IncomingMessage, maxBytes = MAX_BODY_BYTES): Promise<T> {
    return new Promise((resolve, reject) => {
      const chunks: Buffer[] = [];
      let total = 0;
      req.on('data', (chunk: Buffer) => {
        total += chunk.length;
        if (total > maxBytes) {
          req.destroy();
          reject(new Error(`Request body too large (max ${Math.round(maxBytes / 1024)} KB)`));
          return;
        }
        chunks.push(chunk);
      });
      req.on('end', () => {
        const text = Buffer.concat(chunks).toString('utf-8').trim();
        if (!text) {
          resolve({} as T);
          return;
        }
        try {
          resolve(JSON.parse(text) as T);
        } catch {
          reject(new Error('Invalid JSON payload'));
        }
      });
      req.on('error', reject);
    });
  }

  private sendJson(res: http.ServerResponse, status: number, data: unknown): void {
    const payload = Buffer.from(JSON.stringify(data), 'utf-8');
    res.writeHead(status, {
      'Content-Type': 'application/json; charset=utf-8',
      'Content-Length': payload.length,
      'Cache-Control': 'no-store',
    });
    res.end(payload);
  }
}
__FAH_MATTER_EOF_SRC_WEB_SERVER_TS__
  cat <<'__FAH_MATTER_EOF_PUBLIC_INDEX_HTML__' >"${APP_DIR}/public/index.html"
<!DOCTYPE html>
<html lang="en" data-theme="dark">
<head>
  <meta charset="UTF-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
  <title>free@home Matter Bridge</title>
  <link rel="stylesheet" href="/styles.css" />
</head>
<body>
  <div class="bg-glow" aria-hidden="true"></div>

  <div class="app-shell">
    <!-- Top Hero Bar -->
    <header class="hero">
      <div class="hero-left">
        <div class="brand-mark" aria-hidden="true">
          <svg viewBox="0 0 28 28" width="26" height="26" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
            <circle cx="14" cy="6" r="3" />
            <circle cx="6.5" cy="19.5" r="3" />
            <circle cx="21.5" cy="19.5" r="3" />
            <path d="M14 9v5m0 0-5 3.5m5-3.5 5 3.5" />
          </svg>
        </div>
        <div>
          <div class="brand-title-row">
            <h1 id="hero-title">free@home Matter Bridge</h1>
            <span class="version-chip">v1.0</span>
          </div>
          <p class="hero-subtitle" id="hero-subtitle">ABB / Busch-Jaeger Local API → Native Multi-Admin Matter Bridge</p>
        </div>
      </div>

      <div class="hero-right">
        <div class="status-pills">
          <button class="status-pill" id="pill-sysap" data-tab-jump="sysap" title="Click to configure SysAP">
            <span class="dot"></span>
            <span class="pill-label">SysAP: <strong id="pill-sysap-text">Checking...</strong></span>
          </button>
          <button class="status-pill" id="pill-matter" data-tab-jump="pairing" title="Click to view Matter pairing">
            <span class="dot"></span>
            <span class="pill-label">Matter: <strong id="pill-matter-text">Starting...</strong></span>
          </button>
        </div>

        <div class="hero-actions">
          <button class="btn btn-secondary" id="btn-rediscover" title="Re-scan all channels from SysAP">
            <svg viewBox="0 0 24 24" width="16" height="16" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
              <path d="M21 12a9 9 0 0 0-9-9 9.75 9.75 0 0 0-6.74 2.74L3 8" />
              <path d="M3 3v5h5" />
              <path d="M3 12a9 9 0 0 0 9 9 9.75 9.75 0 0 0 6.74-2.74L21 16" />
              <path d="M16 16h5v5" />
            </svg>
            <span>Re-discover</span>
          </button>
          <button class="btn btn-icon" id="btn-theme" title="Toggle dark/light theme" aria-label="Toggle theme">
            <svg id="icon-theme-sun" viewBox="0 0 24 24" width="17" height="17" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
              <circle cx="12" cy="12" r="4" /><path d="M12 2v2m0 16v2M4.93 4.93l1.41 1.41m11.32 11.32 1.41 1.41M2 12h2m16 0h2M6.34 17.66l-1.41 1.41M19.07 4.93l-1.41 1.41" />
            </svg>
          </button>
        </div>
      </div>
    </header>

    <!-- Onboarding Banner (shown when SysAP is unconfigured) -->
    <section class="banner banner-warn hidden" id="banner-unconfigured">
      <div class="banner-body">
        <strong>Connect your free@home System Access Point 2.0</strong>
        <span>Enter your SysAP IP address and Local API UUID credentials to auto-discover all rooms and devices.</span>
      </div>
      <button class="btn btn-primary" data-tab-jump="sysap">Configure SysAP</button>
    </section>

    <!-- Matter Controller Watchdog Banner (shown when commissioned but 0 hubs subscribed) -->
    <section class="banner banner-warn hidden" id="banner-no-controllers">
      <div class="banner-body">
        <strong>No Matter Home Hub currently connected</strong>
        <span id="banner-no-controllers-text">No Apple Home / Home Assistant controller has an active subscription.</span>
      </div>
      <div style="display:flex;gap:8px;flex-wrap:wrap">
        <button class="btn btn-primary" id="btn-banner-reannounce">Re-announce mDNS</button>
        <button class="btn btn-secondary" data-tab-jump="pairing">View Sessions</button>
      </div>
    </section>

    <!-- Navigation Tabs -->
    <nav class="tabs" role="tablist">
      <button class="tab active" data-tab="devices" role="tab" aria-selected="true">
        <span>Devices &amp; Mapping</span>
        <span class="tab-badge" id="tab-badge-devices">0</span>
      </button>
      <button class="tab" data-tab="floorplan" role="tab" aria-selected="false">
        <span>Floorplan</span>
        <span class="tab-badge" id="tab-badge-floorplan">0 on</span>
      </button>
      <button class="tab" data-tab="pairing" role="tab" aria-selected="false">
        <span>Matter Pairing &amp; Fabrics</span>
        <span class="tab-badge" id="tab-badge-fabrics">0</span>
      </button>
      <button class="tab" data-tab="sysap" role="tab" aria-selected="false">
        <span>SysAP Connection</span>
      </button>
      <button class="tab" data-tab="mcp" role="tab" aria-selected="false">
        <span>MCP Server</span>
        <span class="tab-badge" id="tab-badge-mcp">0</span>
      </button>
      <button class="tab" data-tab="logs" role="tab" aria-selected="false">
        <span>Live Logs</span>
        <span class="tab-badge" id="tab-badge-logs">0</span>
      </button>
    </nav>

    <!-- TAB 1: DEVICES & MAPPING -->
    <main class="tab-panel active" id="panel-devices">
      <section class="kpi-grid">
        <div class="kpi-card">
          <div class="kpi-label">Bridged to Matter</div>
          <div class="kpi-value accent-online" id="kpi-bridged">0</div>
        </div>
        <div class="kpi-card">
          <div class="kpi-label">Reassigned / Custom</div>
          <div class="kpi-value accent-primary" id="kpi-reassigned">0</div>
        </div>
        <div class="kpi-card">
          <div class="kpi-label">Excluded Actuators</div>
          <div class="kpi-value accent-muted" id="kpi-excluded">0</div>
        </div>
        <div class="kpi-card">
          <div class="kpi-label">Unresponsive / Offline</div>
          <div class="kpi-value accent-danger" id="kpi-unresponsive">0</div>
        </div>
        <div class="kpi-card">
          <div class="kpi-label">Total SysAP Channels</div>
          <div class="kpi-value" id="kpi-total">0</div>
        </div>
      </section>

      <section class="toolbar">
        <div class="search-wrap">
          <svg viewBox="0 0 24 24" width="16" height="16" fill="none" stroke="currentColor" stroke-width="2">
            <circle cx="11" cy="11" r="8" /><path d="m21 21-4.3-4.3" />
          </svg>
          <input type="search" id="filter-search" placeholder="Search devices, rooms, serials, FIDs..." />
        </div>
        <select id="filter-room" aria-label="Filter by room">
          <option value="">All Rooms</option>
        </select>
        <select id="filter-type" aria-label="Filter by Matter device type">
          <option value="">All Matter Types</option>
          <option value="light">Light</option>
          <option value="dimmable_light">Dimmable Light</option>
          <option value="outlet">Outlet / Plug</option>
          <option value="switch">Switch</option>
          <option value="pump">Pump</option>
          <option value="fan">Fan</option>
          <option value="window_covering">Blind / Shutter</option>
          <option value="thermostat">Thermostat</option>
          <option value="contact_sensor">Contact Sensor</option>
          <option value="temperature_sensor">Temperature Sensor</option>
          <option value="occupancy_sensor">Motion Sensor</option>
          <option value="illuminance_sensor">Brightness Sensor</option>
          <option value="excluded">Excluded / Hidden</option>
        </select>
        <label class="checkbox-pill">
          <input type="checkbox" id="filter-group-rooms" checked />
          <span>Group by room</span>
        </label>
        <label class="checkbox-pill" id="wrap-subgroup-type">
          <input type="checkbox" id="filter-subgroup-type" checked />
          <span>Subgroup by type</span>
        </label>
        <label class="checkbox-pill">
          <input type="checkbox" id="filter-cluster-devices" checked />
          <span>Cluster grouped devices</span>
        </label>
        <label class="checkbox-pill">
          <input type="checkbox" id="filter-show-hidden" />
          <span id="label-show-hidden">Show hidden (0)</span>
        </label>
        <label class="checkbox-pill">
          <input type="checkbox" id="filter-show-all" />
          <span>Show wall buttons &amp; auxiliary</span>
        </label>
        <button class="btn btn-sm btn-secondary" id="btn-select-visible" title="Select all currently visible cards">Select visible</button>
        <button class="btn btn-sm btn-secondary hidden" id="btn-select-unassigned" title="Select all devices without a room assigned in free@home">Select unassigned</button>
      </section>

      <!-- Sticky Batch Action Bar -->
      <section class="batch-bar hidden" id="batch-bar" aria-live="polite">
        <div class="batch-bar-left">
          <span class="batch-count"><strong id="batch-count">0</strong> selected</span>
          <span class="batch-hint">Tip: Shift+Click for range</span>
        </div>
        <div class="batch-bar-actions">
          <button class="btn btn-sm btn-danger-outline" id="btn-batch-hide">Hide from Matter</button>
          <button class="btn btn-sm btn-primary" id="btn-batch-unhide">Unhide / Restore</button>
          <div class="batch-reassign-group">
            <input type="text" id="batch-room-input" list="rooms-datalist" placeholder="Room name..." aria-label="Assign room" />
            <datalist id="rooms-datalist"></datalist>
            <button class="btn btn-sm btn-secondary" id="btn-batch-room">Move to Room</button>
          </div>
          <div class="batch-reassign-group">
            <button class="btn btn-sm btn-secondary" id="btn-batch-group" title="Cluster selected devices into one expandable UI card">Group</button>
            <button class="btn btn-sm btn-secondary" id="btn-batch-ungroup" title="Remove custom cluster grouping">Ungroup</button>
          </div>
          <div class="batch-reassign-group">
            <select id="batch-reassign-type" aria-label="Batch reassign type">
              <option value="outlet">Outlet / Plug</option>
              <option value="pump">Pump</option>
              <option value="switch">Switch</option>
              <option value="fan">Fan</option>
              <option value="light">Light</option>
              <option value="dimmable_light">Dimmable Light</option>
              <option value="excluded">Excluded (Hidden)</option>
            </select>
            <button class="btn btn-sm btn-secondary" id="btn-batch-reassign">Reassign</button>
          </div>
          <button class="btn btn-sm btn-secondary" id="btn-batch-clear">Clear</button>
        </div>
      </section>

      <section id="devices-container" class="devices-root"></section>

      <div id="devices-empty" class="empty-state hidden">
        <h3 id="devices-empty-title">No devices discovered yet</h3>
        <p id="devices-empty-desc">Configure your SysAP 2.0 Local API connection to automatically load all free@home channels.</p>
      </div>
    </main>

    <!-- TAB 1B: INTERACTIVE 2D / 3D FLOORPLAN -->
    <main class="tab-panel" id="panel-floorplan">
      <section class="fp-top-bar">
        <div class="fp-summary-strip" id="fp-summary-strip"></div>
        <div class="fp-top-actions">
          <span class="chip" id="fp-source-badge">Default Blueprint</span>
          <a class="btn btn-sm btn-secondary" href="/api/floorplan/export?format=dxf" download title="Download current multipage floorplan as an editable 2D CAD .DXF file">
            Export .DXF
          </a>
          <button class="btn btn-sm btn-primary" data-fp-action="open-cad-modal" title="Upload a multipage 2D CAD file (.dxf, .svg, or .json) to update the floorplan">
            Upload 2D CAD
          </button>
        </div>
      </section>

      <section class="fp-toolbar">
        <div class="fp-seg-group" role="group" aria-label="Floorplan View Mode">
          <button class="fp-seg-btn active" data-fp-mode="2d">2D Plan</button>
          <button class="fp-seg-btn" data-fp-mode="3d">3D Multilayer</button>
        </div>

        <div class="fp-seg-group fp-floor-pills" id="fp-floor-pills" role="group" aria-label="Select Floor"></div>

        <div class="fp-toolbar-right">
          <label class="checkbox-pill">
            <input type="checkbox" id="fp-toggle-dims" checked />
            <span>Dimensions (cm)</span>
          </label>
          <label class="checkbox-pill">
            <input type="checkbox" id="fp-toggle-off" checked />
            <span>Show Off Devices</span>
          </label>
        </div>
      </section>

      <section class="fp-3d-controls hidden" id="fp-3d-controls">
        <div class="fp-3d-presets">
          <span class="meta-k">3D View:</span>
          <button class="btn btn-sm btn-secondary" data-fp-cam="iso">Isometric</button>
          <button class="btn btn-sm btn-secondary" data-fp-cam="front">Front</button>
          <button class="btn btn-sm btn-secondary" data-fp-cam="right">Right</button>
          <button class="btn btn-sm btn-secondary" data-fp-cam="top">Top Tilt</button>
        </div>
        <label class="fp-spread-wrap">
          <span>Layer Spread</span>
          <input type="range" id="fp-3d-spread" min="55" max="230" value="135" />
        </label>
      </section>

      <section class="fp-workspace">
        <div class="fp-stage fp-stage-2d is-multi" id="fp-stage"></div>
        <aside class="card fp-inspector" id="fp-inspector" aria-live="polite"></aside>
      </section>
    </main>

    <!-- TAB 2: MATTER PAIRING & FABRICS -->
    <main class="tab-panel" id="panel-pairing">
      <div class="two-col">
        <section class="card">
          <div class="card-head">
            <div>
              <h2>Matter Pairing &amp; Multi-Admin</h2>
              <p class="muted">Scan with Apple Home, Home Assistant, Google Home, or Alexa.</p>
            </div>
            <span class="chip" id="matter-window-chip">Offline</span>
          </div>

          <div class="pairing-layout">
            <div class="qr-frame" id="matter-qr-box">
              <div class="muted">Loading QR...</div>
            </div>

            <div class="pairing-details">
              <div class="code-box">
                <span class="code-label">11-Digit Manual Pairing Code</span>
                <div class="code-value-row">
                  <code id="matter-manual-code">—</code>
                  <button class="btn btn-sm btn-secondary" id="btn-copy-manual">Copy</button>
                </div>
              </div>

              <div class="code-box">
                <span class="code-label">QR Payload</span>
                <div class="code-value-row">
                  <code class="small-code" id="matter-qr-code">—</code>
                  <button class="btn btn-sm btn-secondary" id="btn-copy-qr">Copy</button>
                </div>
              </div>

              <div class="meta-grid">
                <div><span class="meta-k">UDP Port</span><strong id="matter-port">5540</strong></div>
                <div><span class="meta-k">Discriminator</span><strong id="matter-discriminator">—</strong></div>
                <div><span class="meta-k">Passcode</span><strong id="matter-passcode">—</strong></div>
                <div><span class="meta-k">Serial</span><strong id="matter-serial">—</strong></div>
              </div>

              <div class="pairing-actions">
                <button class="btn btn-primary" id="btn-open-window">
                  Open Multi-Admin Pairing Window (5 min)
                </button>
                <button class="btn btn-danger-outline hidden" id="btn-close-window" title="Close the currently active Basic or Enhanced Matter commissioning window">
                  Close Window
                </button>
                <button class="btn btn-secondary" id="btn-reannounce-mdns" title="Re-broadcast operational _matter._tcp mDNS records (RFC 6762 TTL=255)">
                  Re-announce mDNS
                </button>
              </div>
            </div>
          </div>

          <div class="tips-box">
            <h4>Quick Pairing Guide</h4>
            <ul>
              <li><strong>Apple Home:</strong> Home App → <em>+ Add Accessory</em> → Scan QR (or <em>More options → Enter code</em>). When Apple shows <em>"Uncertified Accessory"</em>, tap <strong>Add Anyway</strong>.</li>
              <li><strong>Home Assistant (Multi-Admin):</strong> Click <strong>Open Multi-Admin Pairing Window</strong> above, then in HA go to <em>Matter Server → Open Web UI → + Commission node → Commission existing device</em> and paste the 11-digit code.</li>
            </ul>
          </div>
        </section>

        <div class="stack">
          <section class="card">
            <div class="card-head">
              <div>
                <h2>Connected Matter Fabrics &amp; Live Hubs</h2>
                <p class="muted">Live controller CASE sessions, subscriptions, and mDNS watchdog status.</p>
              </div>
              <span class="chip chip-online" id="fabrics-count-chip">0 Fabrics</span>
            </div>
            <div id="fabrics-list" class="fabrics-list"></div>
            <div class="divider"></div>
            <div class="telemetry-grid">
              <div><span class="meta-k">Active Subscriptions</span><strong id="tel-matter-subs">0</strong></div>
              <div><span class="meta-k">Last Hub Activity</span><strong id="tel-matter-last-seen">—</strong></div>
              <div><span class="meta-k">Last mDNS Announce</span><strong id="tel-matter-mdns">—</strong></div>
              <div><span class="meta-k">mDNS RFC 6762 TTL</span><strong id="tel-matter-ttl">—</strong></div>
            </div>
          </section>

          <section class="card">
            <div class="card-head">
              <div>
                <h2>Bridge Identity &amp; Network</h2>
                <p class="muted">Changing identity restarts the Matter server.</p>
              </div>
            </div>
            <form id="form-matter-config" class="form-grid">
              <label>
                <span>Bridge Name</span>
                <input type="text" id="input-matter-name" maxlength="32" required />
              </label>
              <label>
                <span>Matter UDP Port</span>
                <input type="number" id="input-matter-port" min="1024" max="65535" required />
              </label>
              <div class="form-full">
                <span class="meta-k">Host Network Interfaces (IPv4 / IPv6)</span>
                <div id="network-ips" class="ip-chips"></div>
              </div>
              <div class="form-actions form-full">
                <button type="submit" class="btn btn-primary">Save &amp; Restart Matter</button>
                <button type="button" class="btn btn-danger-outline" id="btn-factory-reset">Factory Reset Fabrics</button>
              </div>
            </form>
          </section>
        </div>
      </div>
    </main>

    <!-- TAB 3: SYSAP CONNECTION -->
    <main class="tab-panel" id="panel-sysap">
      <div class="two-col">
        <section class="card">
          <div class="card-head">
            <div>
              <h2>free@home System Access Point 2.0</h2>
              <p class="muted">Connect via the official ABB local REST &amp; WebSocket API (100% local, zero cloud).</p>
            </div>
          </div>

          <form id="form-sysap" class="form-grid">
            <label class="form-full">
              <span>SysAP Host / IP Address</span>
              <input type="text" id="input-sysap-host" placeholder="e.g. 192.168.50.10" required />
            </label>

            <label>
              <span>Protocol</span>
              <select id="input-sysap-protocol">
                <option value="http">HTTP (port 80)</option>
                <option value="https">HTTPS (port 443)</option>
              </select>
            </label>

            <label>
              <span>Port</span>
              <input type="number" id="input-sysap-port" min="1" max="65535" value="80" required />
            </label>

            <label class="form-full">
              <span>Local API Username (UUID)</span>
              <input type="text" id="input-sysap-username" placeholder="e.g. 680b1f84-xxxx-xxxx-xxxx-xxxxxxxxxxxx" autocomplete="username" required />
            </label>

            <label class="form-full">
              <span>Local API Password</span>
              <input type="password" id="input-sysap-password" placeholder="Enter password (leave blank to keep existing)" autocomplete="current-password" />
            </label>

            <label>
              <span>Fallback Sync Interval (seconds)</span>
              <input type="number" id="input-sysap-poll" min="15" max="86400" value="300" />
            </label>

            <label class="checkbox-field">
              <input type="checkbox" id="input-sysap-tls" />
              <span>Verify HTTPS TLS certificate (off for SysAP self-signed cert)</span>
            </label>

            <div class="form-actions form-full">
              <button type="button" class="btn btn-secondary" id="btn-test-sysap">Test Connection</button>
              <button type="submit" class="btn btn-primary">Save &amp; Discover Devices</button>
            </div>
          </form>

          <div id="sysap-test-result" class="test-result hidden"></div>
        </section>

        <section class="card">
          <div class="card-head">
            <div>
              <h2>Where to find Local API credentials</h2>
              <p class="muted">ABB free@home SysAP 2.0 (Firmware ≥ 2.6.0)</p>
            </div>
          </div>
          <ol class="guide-steps">
            <li>Open your <strong>free@home SysAP web interface</strong> or the <strong>free@home NEXT app</strong>.</li>
            <li>Go to <strong>Settings → free@home Settings → Local API</strong>.</li>
            <li>Enable the <strong>Local API</strong> toggle.</li>
            <li>Copy the generated <strong>Local API Username</strong> (a UUID string like <code>680b1f84-...</code> — not your display name).</li>
            <li>Use the password of the associated SysAP installer/user account.</li>
          </ol>

          <div class="divider"></div>
          <h3>Live Connection Telemetry</h3>
          <div class="telemetry-grid">
            <div><span class="meta-k">SysAP Name</span><strong id="tel-sysap-name">—</strong></div>
            <div><span class="meta-k">SysAP UUID</span><code id="tel-sysap-uuid">—</code></div>
            <div><span class="meta-k">WebSocket</span><strong id="tel-ws">—</strong></div>
            <div><span class="meta-k">Last Discovery</span><strong id="tel-last-disc">—</strong></div>
            <div><span class="meta-k">Last WS Event</span><strong id="tel-last-ws">—</strong></div>
            <div><span class="meta-k">Last Error</span><strong id="tel-last-err">None</strong></div>
          </div>
        </section>
      </div>
    </main>

    <!-- TAB 3B: MCP SERVER & ACCESS TOKENS -->
    <main class="tab-panel" id="panel-mcp">
      <div class="two-col">
        <div class="stack">
          <section class="card">
            <div class="card-head">
              <div>
                <h2>free@home MCP Server (Streamable HTTP)</h2>
                <p class="muted">Connect Antigravity, Claude, Cursor, or any MCP client to inspect, control, and organize your free@home system.</p>
              </div>
              <span class="chip chip-online" id="mcp-status-chip">Active</span>
            </div>

            <div class="mcp-toggles">
              <label class="checkbox-pill">
                <input type="checkbox" id="mcp-toggle-enabled" checked />
                <span>Enable MCP Server</span>
              </label>
              <label class="checkbox-pill">
                <input type="checkbox" id="mcp-toggle-auth" checked />
                <span>Require Access Token</span>
              </label>
              <label class="checkbox-pill">
                <input type="checkbox" id="mcp-toggle-reveal" />
                <span>Reveal secret tokens</span>
              </label>
            </div>

            <div class="code-box">
              <span class="code-label">Standard MCP Endpoint URL (use with Authorization: Bearer header)</span>
              <div class="code-value-row">
                <code class="small-code" id="mcp-standard-url">—</code>
                <button class="btn btn-sm btn-secondary" id="btn-copy-mcp-url">Copy URL</button>
              </div>
            </div>

            <div class="mcp-active-selector hidden" id="mcp-active-selector-wrap">
              <label class="inline-select" style="width:100%;justify-content:space-between">
                <span>Selected Token for Quick Copy &amp; Snippets:</span>
                <select id="mcp-selected-token"></select>
              </label>
            </div>

            <div class="code-box">
              <span class="code-label">Private Direct URL (Token embedded — no custom header needed)</span>
              <div class="code-value-row">
                <code class="small-code" id="mcp-private-url">—</code>
                <button class="btn btn-sm btn-primary" id="btn-copy-mcp-private-url">Copy Private URL</button>
              </div>
            </div>

            <div class="code-box">
              <span class="code-label">Bearer Access Token</span>
              <div class="code-value-row">
                <code class="small-code" id="mcp-active-token">—</code>
                <button class="btn btn-sm btn-secondary" id="btn-copy-mcp-token">Copy Token</button>
              </div>
            </div>
          </section>

          <section class="card">
            <div class="card-head">
              <div>
                <h2>Client Configuration Snippets</h2>
                <p class="muted">Paste straight into Antigravity, Claude Desktop, Cursor, or terminal.</p>
              </div>
              <button class="btn btn-sm btn-primary" id="btn-copy-mcp-snippet">Copy Snippet</button>
            </div>

            <div class="fp-seg-group" id="mcp-snippet-tabs" role="group" aria-label="Snippet format">
              <button class="fp-seg-btn active" data-mcp-snippet="header">mcp_config.json (Header)</button>
              <button class="fp-seg-btn" data-mcp-snippet="private">mcp_config.json (Private URL)</button>
              <button class="fp-seg-btn" data-mcp-snippet="cli">Antigravity CLI</button>
              <button class="fp-seg-btn" data-mcp-snippet="curl">curl Test</button>
            </div>

            <pre class="mcp-snippet-pre"><code id="mcp-snippet-code">—</code></pre>
          </section>
        </div>

        <div class="stack">
          <section class="card">
            <div class="card-head">
              <div>
                <h2>Access Tokens</h2>
                <p class="muted">Create separate tokens per AI client and revoke any key instantly.</p>
              </div>
              <span class="chip" id="mcp-tokens-count-chip">0 Active</span>
            </div>

            <form id="form-mcp-create-token" class="mcp-create-row">
              <input type="text" id="input-mcp-token-name" maxlength="64" placeholder="Client name (e.g. Antigravity Mac, Claude)..." required />
              <button type="submit" class="btn btn-primary">+ Create Token</button>
            </form>

            <div id="mcp-tokens-list" class="mcp-tokens-list"></div>
          </section>

          <section class="card">
            <div class="card-head">
              <div>
                <h2>Exposed MCP Tools &amp; Resources</h2>
                <p class="muted">Protocol <code id="mcp-protocol-ver">2025-03-26</code> · Official ABB SysAP Local API v1 + Bridge + Floorplan.</p>
              </div>
              <span class="chip" id="mcp-tools-count-chip">15 Tools</span>
            </div>
            <div id="mcp-tools-list" class="mcp-tools-list"></div>
          </section>
        </div>
      </div>
    </main>

    <!-- TAB 4: LIVE LOGS -->
    <main class="tab-panel" id="panel-logs">
      <section class="card logs-card">
        <div class="logs-toolbar">
          <div class="logs-toolbar-left">
            <label class="inline-select">
              <span>Server Level:</span>
              <select id="log-server-level">
                <option value="debug">DEBUG</option>
                <option value="info" selected>INFO</option>
                <option value="warn">WARN</option>
                <option value="error">ERROR</option>
              </select>
            </label>
            <select id="log-filter-component" aria-label="Filter component">
              <option value="">All Components</option>
              <option value="freeathome.ws">freeathome.ws</option>
              <option value="freeathome.rest">freeathome.rest</option>
              <option value="freeathome.discovery">freeathome.discovery</option>
              <option value="matter.cmd">matter.cmd</option>
              <option value="matter.bridge">matter.bridge</option>
              <option value="matter.node">matter.node</option>
              <option value="matter.">matter.* (all)</option>
              <option value="config">config</option>
              <option value="mcp.server">mcp.server</option>
              <option value="floorplan.cad">floorplan.cad</option>
              <option value="web.http">web.http</option>
              <option value="boot">boot</option>
            </select>
            <input type="search" id="log-filter-search" placeholder="Filter log text or JSON metadata..." />
          </div>
          <div class="logs-toolbar-right">
            <label class="checkbox-pill">
              <input type="checkbox" id="log-autoscroll" checked />
              <span>Auto-scroll</span>
            </label>
            <a class="btn btn-sm btn-secondary" href="/api/logs?format=jsonl&limit=2000" download>Export .jsonl</a>
            <button class="btn btn-sm btn-danger-outline" id="btn-clear-logs">Clear</button>
          </div>
        </div>

        <div id="logs-viewport" class="logs-viewport" role="log" aria-live="polite"></div>
      </section>
    </main>
  </div>

  <!-- Device Details / Reassignment Modal -->
  <div class="modal-backdrop hidden" id="device-modal">
    <div class="modal" role="dialog" aria-modal="true" aria-labelledby="modal-title">
      <div class="modal-head">
        <div>
          <h2 id="modal-title">Edit Device</h2>
          <p class="muted" id="modal-subtitle">—</p>
        </div>
        <button class="btn btn-icon" id="btn-modal-close" aria-label="Close">✕</button>
      </div>

      <form id="form-device-edit" class="form-grid">
        <input type="hidden" id="edit-channel-key" />
        <label>
          <span>Matter Device Type (Reassign)</span>
          <select id="edit-matter-type"></select>
        </label>
        <label>
          <span>Custom Display Name (optional)</span>
          <input type="text" id="edit-custom-name" maxlength="64" placeholder="Uses SysAP name if blank" />
        </label>
        <label>
          <span>Custom Room (optional)</span>
          <input type="text" id="edit-custom-room" list="rooms-datalist" maxlength="48" placeholder="Uses SysAP floorplan room" />
        </label>
        <label>
          <span>Device Cluster / Group (optional)</span>
          <input type="text" id="edit-custom-group" maxlength="64" placeholder="e.g. Living Room Spots (clusters into 1 card)" />
        </label>
        <label class="form-full">
          <span>Notes (optional)</span>
          <input type="text" id="edit-notes" maxlength="200" placeholder="e.g. Circulation pump, garden plug" />
        </label>
        <label class="checkbox-field form-full">
          <input type="checkbox" id="edit-sync-name-sysap" checked />
          <span>Sync custom name back to free@home SysAP (two-way name sync)</span>
        </label>
        <label class="checkbox-field form-full">
          <input type="checkbox" id="edit-ungrouped" />
          <span>Keep standalone (do not auto-cluster with sibling devices)</span>
        </label>
        <label class="checkbox-field" id="wrap-invert-pos">
          <input type="checkbox" id="edit-invert-position" />
          <span>Invert blind/shutter open/closed percentage</span>
        </label>
        <label class="checkbox-field" id="wrap-invert-contact">
          <input type="checkbox" id="edit-invert-contact" />
          <span>Invert contact sensor open/closed logic</span>
        </label>

        <div class="form-actions form-full">
          <button type="button" class="btn btn-secondary" id="btn-reset-override">Reset to Auto-Detected</button>
          <button type="submit" class="btn btn-primary">Save &amp; Sync to Matter</button>
        </div>
      </form>

      <div class="divider"></div>
      <div class="dp-section">
        <h3>Raw free@home Datapoints &amp; Bindings</h3>
        <div class="table-scroll">
          <table class="dp-table">
            <thead>
              <tr>
                <th>Datapoint</th>
                <th>Direction</th>
                <th>Pairing ID</th>
                <th>Name</th>
                <th>Live Value</th>
              </tr>
            </thead>
            <tbody id="modal-dp-tbody"></tbody>
          </table>
        </div>
      </div>
    </div>
  </div>

  <!-- Multipage 2D CAD Upload Modal -->
  <div class="modal-backdrop hidden" id="cad-upload-modal">
    <div class="modal modal-wide" role="dialog" aria-modal="true" aria-labelledby="cad-modal-title">
      <div class="modal-head">
        <div>
          <h2 id="cad-modal-title">Upload Multipage 2D CAD Floorplan</h2>
          <p class="muted">Import ASCII DXF (<code>.dxf</code>), Multi-Floor SVG (<code>.svg</code>), or Floorplan JSON (<code>.json</code>) to replace the 2D &amp; 3D layout.</p>
        </div>
        <button class="btn btn-icon" id="btn-cad-modal-close" aria-label="Close">✕</button>
      </div>

      <div class="cad-quick-actions">
        <a class="btn btn-sm btn-secondary" href="/api/floorplan/export?format=dxf" download>Download .DXF Template</a>
        <a class="btn btn-sm btn-secondary" href="/api/floorplan/export?format=json" download>Export .JSON</a>
        <button type="button" class="btn btn-sm btn-secondary" id="btn-cad-sync-sysap" title="Generate a schematic multi-floor layout from SysAP Local REST API floor/room names">
          Sync Floors from SysAP REST
        </button>
        <button type="button" class="btn btn-sm btn-danger-outline hidden" id="btn-cad-reset-default">
          Reset to Built-in Blueprint
        </button>
      </div>

      <label class="cad-dropzone" id="cad-dropzone" for="cad-file-input">
        <input type="file" id="cad-file-input" accept=".dxf,.svg,.json" multiple class="hidden" />
        <div class="cad-dropzone-icon" aria-hidden="true">📐</div>
        <strong>Click to choose 2D CAD file(s) or drag &amp; drop here</strong>
        <span class="muted" id="cad-selected-files">Drop a multipage .dxf, multiple .dxf/.svg files (one per floor), or a .json floorplan here</span>
      </label>

      <div class="cad-options-row">
        <label>
          <span>Multipage Split Strategy</span>
          <select id="cad-split-mode">
            <option value="auto" selected>Auto-detect (Layers → Layouts → Side-by-Side Sheets)</option>
            <option value="layers">Single DXF — Split by Floor Layers</option>
            <option value="sheets">Single DXF — Split by Spatial Sheets</option>
            <option value="files">Multi-File — One File per Floor</option>
            <option value="single">Force Single Floor</option>
          </select>
        </label>
        <label>
          <span>CAD Drawing Units</span>
          <select id="cad-unit-scale">
            <option value="auto" selected>Auto ($INSUNITS / coordinate scale)</option>
            <option value="mm">Millimeters (mm)</option>
            <option value="cm">Centimeters (cm)</option>
            <option value="m">Meters (m)</option>
          </select>
        </label>
      </div>

      <details class="cad-spec-box">
        <summary>Specified 2D Multipage CAD Format Guide (AutoCAD / LibreCAD / QCAD / ArchiCAD / FreeCAD)</summary>
        <ul>
          <li><strong>Format:</strong> ASCII DXF (<code>.dxf</code>, R12/R2000+), Multi-Floor SVG (<code>.svg</code>), or Floorplan JSON (<code>.json</code>). Easiest starting point: click <strong>Download .DXF Template</strong> above, edit in CAD, and re-upload!</li>
          <li><strong>Multipage / Multi-Floor DXF:</strong>
            Use layer prefixes <code>FLOOR_01_Erdgeschoss_6.0m__ROOMS</code>, <code>FLOOR_01_Erdgeschoss_6.0m__WALLS</code>, <code>FLOOR_01_Erdgeschoss_6.0m__LABELS</code> (or short prefixes like <code>EG_ROOMS</code>, <code>OG_WALLS</code>, <code>GAL_ROOMS</code>), <em>OR</em> place floors on separate Paper-Space layouts, <em>OR</em> place pages side-by-side in Model Space, <em>OR</em> select multiple <code>.dxf</code> files together (one per floor).</li>
          <li><strong>Rooms &amp; Auto-Labeling:</strong> Draw each room as a closed <code>LWPOLYLINE</code> (or closed <code>LINE</code> loop) on a <code>*ROOMS</code> layer and place a <code>TEXT</code> / <code>MTEXT</code> label inside it — rooms are automatically named, measured (m²), and linked to your free@home SysAP rooms.</li>
        </ul>
      </details>

      <div id="cad-parse-status" class="test-result hidden"></div>
      <div id="cad-preview-wrap" class="cad-preview-wrap hidden"></div>

      <div class="form-actions">
        <button type="button" class="btn btn-secondary" id="btn-cad-cancel">Cancel</button>
        <button type="button" class="btn btn-primary" id="btn-cad-apply" disabled>Save &amp; Apply Floorplan</button>
      </div>
    </div>
  </div>

  <!-- Toast Container -->
  <div id="toast-container" class="toast-container" aria-live="polite"></div>

  <script src="/app.js" type="module"></script>
</body>
</html>
__FAH_MATTER_EOF_PUBLIC_INDEX_HTML__
  cat <<'__FAH_MATTER_EOF_PUBLIC_STYLES_CSS__' >"${APP_DIR}/public/styles.css"
/* free@home Matter Bridge — Modern Dark/Light Homelab UI */

:root {
  --bg: #0b0f17;
  --bg-elevated: rgba(17, 24, 39, 0.86);
  --bg-card: rgba(19, 27, 43, 0.9);
  --bg-card-hover: rgba(26, 36, 56, 0.98);
  --bg-input: rgba(12, 19, 34, 0.95);
  --bg-code: rgba(9, 14, 26, 0.92);
  --border: rgba(148, 163, 184, 0.16);
  --border-strong: rgba(148, 163, 184, 0.3);
  --text: #f1f5f9;
  --text-muted: #94a3b8;
  --text-dim: #64748b;
  --accent: #38bdf8;
  --accent-strong: #0ea5e9;
  --accent-warm: #f97316;
  --online: #10b981;
  --online-bg: rgba(16, 185, 129, 0.14);
  --warn: #f59e0b;
  --warn-bg: rgba(245, 158, 11, 0.15);
  --danger: #ef4444;
  --danger-bg: rgba(239, 68, 68, 0.14);
  --purple: #a78bfa;
  --purple-bg: rgba(167, 139, 250, 0.15);
  --shadow: 0 12px 32px rgba(0, 0, 0, 0.34);
  --radius: 16px;
  --mono: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", monospace;
  --sans: -apple-system, BlinkMacSystemFont, "Segoe UI", Inter, Roboto, Helvetica, Arial, sans-serif;
}

[data-theme="light"] {
  --bg: #f1f5f9;
  --bg-elevated: rgba(255, 255, 255, 0.92);
  --bg-card: #ffffff;
  --bg-card-hover: #ffffff;
  --bg-input: #f8fafc;
  --bg-code: #f1f5f9;
  --border: rgba(15, 23, 42, 0.11);
  --border-strong: rgba(15, 23, 42, 0.24);
  --text: #0f172a;
  --text-muted: #475569;
  --text-dim: #64748b;
  --accent: #0284c7;
  --accent-strong: #0369a1;
  --shadow: 0 8px 24px rgba(15, 23, 42, 0.06);
}

*, *::before, *::after {
  box-sizing: border-box;
}

html, body {
  margin: 0;
  padding: 0;
  min-height: 100%;
  background: var(--bg);
  color: var(--text);
  font-family: var(--sans);
  font-size: 14px;
  line-height: 1.5;
  -webkit-font-smoothing: antialiased;
}

.bg-glow {
  position: fixed;
  inset: 0;
  pointer-events: none;
  z-index: 0;
  background:
    radial-gradient(820px 420px at 12% -6%, rgba(56, 189, 248, 0.14), transparent 70%),
    radial-gradient(760px 420px at 88% -2%, rgba(249, 115, 22, 0.11), transparent 68%);
}

[data-theme="light"] .bg-glow {
  background:
    radial-gradient(820px 420px at 12% -6%, rgba(14, 165, 233, 0.1), transparent 70%),
    radial-gradient(760px 420px at 88% -2%, rgba(249, 115, 22, 0.07), transparent 68%);
}

.hidden { display: none !important; }
.muted { color: var(--text-muted); margin: 0; }

.app-shell {
  position: relative;
  z-index: 1;
  max-width: 1380px;
  margin: 0 auto;
  padding: 22px 20px 44px;
  display: flex;
  flex-direction: column;
  gap: 18px;
}

/* Hero */
.hero {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 16px;
  padding: 18px 22px;
  background: var(--bg-elevated);
  border: 1px solid var(--border);
  border-radius: 20px;
  backdrop-filter: blur(14px);
  box-shadow: var(--shadow);
}

.hero-left {
  display: flex;
  align-items: center;
  gap: 14px;
}

.brand-mark {
  width: 46px;
  height: 46px;
  border-radius: 14px;
  display: grid;
  place-items: center;
  background: linear-gradient(135deg, var(--accent-strong), var(--accent-warm));
  color: #fff;
  flex-shrink: 0;
  box-shadow: 0 6px 18px rgba(14, 165, 233, 0.28);
}

.brand-title-row {
  display: flex;
  align-items: center;
  gap: 8px;
}

.hero h1 {
  margin: 0;
  font-size: 1.25rem;
  font-weight: 700;
  letter-spacing: -0.02em;
}

.version-chip {
  font-size: 11px;
  font-weight: 600;
  padding: 2px 7px;
  border-radius: 999px;
  background: var(--purple-bg);
  color: var(--purple);
  font-family: var(--mono);
}

.hero-subtitle {
  margin: 2px 0 0;
  font-size: 12.5px;
  color: var(--text-muted);
}

.hero-right {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 10px;
}

.status-pills {
  display: flex;
  flex-wrap: wrap;
  gap: 8px;
}

.status-pill {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  padding: 7px 12px;
  border-radius: 999px;
  background: var(--bg-input);
  border: 1px solid var(--border);
  color: var(--text);
  cursor: pointer;
  font-size: 12.5px;
  transition: border-color 0.15s, background 0.15s;
}

.status-pill:hover {
  border-color: var(--border-strong);
}

.status-pill .dot {
  width: 8px;
  height: 8px;
  border-radius: 50%;
  background: var(--text-dim);
  flex-shrink: 0;
}

.status-pill.is-online .dot { background: var(--online); box-shadow: 0 0 8px var(--online); }
.status-pill.is-warn .dot { background: var(--warn); box-shadow: 0 0 8px var(--warn); }
.status-pill.is-error .dot { background: var(--danger); box-shadow: 0 0 8px var(--danger); }

.hero-actions {
  display: flex;
  align-items: center;
  gap: 8px;
}

/* Banner */
.banner {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 14px;
  padding: 14px 18px;
  border-radius: 14px;
  border: 1px solid var(--border);
}

.banner-warn {
  background: var(--warn-bg);
  border-color: rgba(245, 158, 11, 0.35);
}

.banner-body {
  display: flex;
  flex-direction: column;
  gap: 2px;
}

.banner-body span {
  font-size: 13px;
  color: var(--text-muted);
}

/* Buttons */
.btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 7px;
  padding: 8px 14px;
  border-radius: 10px;
  border: 1px solid transparent;
  font-family: inherit;
  font-size: 13px;
  font-weight: 600;
  cursor: pointer;
  text-decoration: none;
  transition: all 0.15s ease;
  white-space: nowrap;
}

.btn:disabled {
  opacity: 0.55;
  cursor: not-allowed;
}

.btn-primary {
  background: linear-gradient(135deg, var(--accent-strong), var(--accent));
  color: #fff;
  box-shadow: 0 4px 14px rgba(14, 165, 233, 0.25);
}

.btn-primary:hover:not(:disabled) {
  filter: brightness(1.08);
}

.btn-secondary {
  background: var(--bg-input);
  border-color: var(--border);
  color: var(--text);
}

.btn-secondary:hover:not(:disabled) {
  border-color: var(--border-strong);
  background: var(--bg-card-hover);
}

.btn-danger-outline {
  background: transparent;
  border-color: rgba(239, 68, 68, 0.45);
  color: var(--danger);
}

.btn-danger-outline:hover:not(:disabled) {
  background: var(--danger-bg);
}

.btn-icon {
  width: 36px;
  height: 36px;
  padding: 0;
  background: var(--bg-input);
  border-color: var(--border);
  color: var(--text);
}

.btn-icon:hover { border-color: var(--border-strong); }

.btn-sm {
  padding: 5px 10px;
  font-size: 12px;
  border-radius: 8px;
}

/* Tabs */
.tabs {
  display: flex;
  flex-wrap: wrap;
  gap: 8px;
  padding: 6px;
  background: var(--bg-elevated);
  border: 1px solid var(--border);
  border-radius: 14px;
}

.tab {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  padding: 9px 16px;
  border-radius: 10px;
  border: none;
  background: transparent;
  color: var(--text-muted);
  font-family: inherit;
  font-size: 13.5px;
  font-weight: 600;
  cursor: pointer;
  transition: all 0.15s;
}

.tab:hover {
  color: var(--text);
  background: rgba(148, 163, 184, 0.08);
}

.tab.active {
  background: var(--bg-card);
  color: var(--text);
  box-shadow: 0 2px 10px rgba(0, 0, 0, 0.2);
  outline: 1px solid var(--border-strong);
}

.tab-badge {
  font-size: 11px;
  font-family: var(--mono);
  padding: 1px 7px;
  border-radius: 999px;
  background: rgba(148, 163, 184, 0.15);
  color: var(--text-muted);
}

.tab.active .tab-badge {
  background: rgba(56, 189, 248, 0.18);
  color: var(--accent);
}

.tab-panel { display: none; flex-direction: column; gap: 18px; }
.tab-panel.active { display: flex; }

/* KPI Grid */
.kpi-grid {
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(180px, 1fr));
  gap: 14px;
}

.kpi-card {
  padding: 16px 18px;
  background: var(--bg-card);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  box-shadow: var(--shadow);
}

.kpi-label {
  font-size: 12px;
  color: var(--text-muted);
  text-transform: uppercase;
  letter-spacing: 0.04em;
}

.kpi-value {
  font-size: 1.75rem;
  font-weight: 700;
  margin-top: 4px;
  font-variant-numeric: tabular-nums;
}

.accent-online { color: var(--online); }
.accent-primary { color: var(--accent); }
.accent-muted { color: var(--text-muted); }
.accent-danger { color: var(--danger); }

/* Toolbar */
.toolbar {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 10px;
}

.search-wrap {
  position: relative;
  flex: 1 1 260px;
  display: flex;
  align-items: center;
}

.search-wrap svg {
  position: absolute;
  left: 12px;
  color: var(--text-dim);
  pointer-events: none;
}

.search-wrap input {
  width: 100%;
  padding-left: 36px;
}

input[type="text"],
input[type="password"],
input[type="number"],
input[type="search"],
select {
  background: var(--bg-input);
  color: var(--text);
  border: 1px solid var(--border);
  border-radius: 10px;
  padding: 8px 12px;
  font-family: inherit;
  font-size: 13px;
  outline: none;
  transition: border-color 0.15s;
}

input:focus, select:focus {
  border-color: var(--accent);
}

.checkbox-pill {
  display: inline-flex;
  align-items: center;
  gap: 7px;
  padding: 7px 12px;
  border-radius: 10px;
  background: var(--bg-input);
  border: 1px solid var(--border);
  font-size: 12.5px;
  color: var(--text-muted);
  cursor: pointer;
  user-select: none;
}

/* Devices Grid */
.devices-grid {
  display: grid;
  grid-template-columns: repeat(auto-fill, minmax(340px, 1fr));
  gap: 14px;
}

.device-card {
  display: flex;
  flex-direction: column;
  gap: 12px;
  padding: 16px;
  background: var(--bg-card);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  box-shadow: var(--shadow);
  transition: border-color 0.15s, transform 0.15s;
}

.device-card:hover {
  border-color: var(--border-strong);
}

.device-card.is-excluded {
  opacity: 0.62;
  border-style: dashed;
}

.device-card.is-unresponsive,
.cluster-entity-row.is-unresponsive,
.fp-insp-device.is-unresponsive {
  border-color: rgba(239, 68, 68, 0.45);
  border-style: dashed;
  opacity: 0.78;
}

.device-card.is-unresponsive .device-icon,
.fp-insp-device.is-unresponsive .fp-insp-icon {
  background: var(--danger-bg);
  color: var(--danger);
}

.badge-danger {
  background: var(--danger-bg);
  color: var(--danger);
}

.unresponsive-banner {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  font-size: 12px;
  font-weight: 600;
  color: var(--danger);
}

/* Type Subgroups inside Room View */
.room-subgroups {
  display: flex;
  flex-direction: column;
  gap: 14px;
}

.room-section.is-collapsed .room-subgroups {
  display: none;
}

.type-subgroup {
  display: flex;
  flex-direction: column;
  gap: 10px;
  padding: 10px 12px 12px;
  border-radius: 14px;
  background: rgba(15, 23, 42, 0.28);
  border: 1px solid var(--border);
}

[data-theme="light"] .type-subgroup {
  background: rgba(241, 245, 249, 0.7);
}

.type-subgroup.is-collapsed .devices-grid {
  display: none;
}

.type-subgroup-head {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
}

.type-subgroup-left {
  display: flex;
  align-items: center;
  gap: 8px;
}

.type-subgroup-btn {
  display: inline-flex;
  align-items: center;
  gap: 7px;
  background: transparent;
  border: none;
  color: var(--text);
  font-family: inherit;
  font-size: 0.88rem;
  font-weight: 700;
  cursor: pointer;
  padding: 2px 4px;
}

.type-subgroup-btn .chev {
  display: inline-block;
  transition: transform 0.15s ease;
  color: var(--text-dim);
  font-size: 11px;
}

.type-subgroup.is-collapsed .type-subgroup-btn .chev {
  transform: rotate(-90deg);
}

.type-subgroup-icon {
  display: inline-flex;
  color: var(--accent);
}

.fp-pin.is-unresponsive rect {
  fill: rgba(239, 68, 68, 0.16);
  stroke: rgba(239, 68, 68, 0.72);
  stroke-width: 1.8;
  stroke-dasharray: 4 3;
}

.fp-pin.is-unresponsive .fp-pin-dot {
  fill: var(--danger);
}

.fp-pin.is-unresponsive text {
  fill: var(--danger);
}

.device-card.is-active {
  border-color: rgba(56, 189, 248, 0.45);
}

.device-card.is-selected {
  border-color: var(--accent);
  box-shadow: 0 0 0 2px rgba(56, 189, 248, 0.28), var(--shadow);
  background: var(--bg-card-hover);
}

.device-select-wrap {
  display: inline-flex;
  align-items: center;
  padding-top: 2px;
  flex-shrink: 0;
}

.device-select-cb {
  width: 17px;
  height: 17px;
  accent-color: var(--accent);
  cursor: pointer;
  margin: 0;
}

.btn-hide-toggle {
  width: 30px;
  height: 30px;
  padding: 0;
  border-radius: 8px;
  background: transparent;
  border: 1px solid var(--border);
  color: var(--text-muted);
  flex-shrink: 0;
}

.btn-hide-toggle:hover {
  border-color: var(--border-strong);
  color: var(--text);
  background: var(--bg-input);
}

.btn-hide-toggle.is-hidden-state {
  border-color: rgba(16, 185, 129, 0.4);
  color: var(--online);
  background: var(--online-bg);
}

/* Sticky Batch Action Bar */
.batch-bar {
  position: sticky;
  top: 12px;
  z-index: 40;
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  padding: 12px 16px;
  border-radius: 14px;
  background: var(--bg-elevated);
  border: 1px solid var(--accent);
  backdrop-filter: blur(14px);
  box-shadow: 0 12px 32px rgba(0, 0, 0, 0.42);
}

.batch-bar-left {
  display: flex;
  align-items: baseline;
  gap: 10px;
}

.batch-count {
  font-size: 13.5px;
  color: var(--text);
}

.batch-count strong {
  color: var(--accent);
  font-family: var(--mono);
  font-size: 15px;
}

.batch-hint {
  font-size: 11.5px;
  color: var(--text-dim);
}

.batch-bar-actions {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 8px;
}

.batch-reassign-group {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  padding-left: 6px;
  border-left: 1px solid var(--border);
}

.batch-reassign-group select,
.batch-reassign-group input[type="text"] {
  padding: 5px 9px;
  font-size: 12px;
}

.batch-reassign-group input[type="text"] {
  width: 130px;
}

/* Room Sections & Clustered Devices */
.devices-root {
  display: flex;
  flex-direction: column;
  gap: 18px;
}

.room-section {
  display: flex;
  flex-direction: column;
  gap: 12px;
  background: var(--bg-elevated);
  border: 1px solid var(--border);
  border-radius: 18px;
  padding: 14px 16px 16px;
}

.room-section.is-unassigned {
  border-style: dashed;
  border-color: rgba(245, 158, 11, 0.32);
}

.room-header {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 10px;
}

.room-header-left {
  display: flex;
  align-items: center;
  gap: 10px;
}

.room-toggle-btn {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  background: transparent;
  border: none;
  color: var(--text);
  font-family: inherit;
  font-size: 1rem;
  font-weight: 700;
  cursor: pointer;
  padding: 2px 4px;
}

.room-toggle-btn .chev {
  display: inline-block;
  transition: transform 0.15s ease;
  color: var(--text-muted);
  font-size: 12px;
}

.room-section.is-collapsed .room-toggle-btn .chev {
  transform: rotate(-90deg);
}

.room-section.is-collapsed .devices-grid {
  display: none;
}

.room-header-meta {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 6px;
}

/* Multi-Entity Clustered Card */
.device-cluster-card {
  grid-column: span 1;
}

.device-cluster-card.is-expanded {
  grid-column: 1 / -1;
  border-color: rgba(56, 189, 248, 0.45);
}

.cluster-expand-btn {
  display: inline-flex;
  align-items: center;
  gap: 6px;
}

.cluster-expand-btn .chev {
  transition: transform 0.15s ease;
  font-size: 11px;
}

.device-cluster-card.is-expanded .cluster-expand-btn .chev {
  transform: rotate(180deg);
}

.cluster-drawer {
  display: none;
  flex-direction: column;
  gap: 8px;
  padding-top: 10px;
  border-top: 1px solid var(--border);
}

.device-cluster-card.is-expanded .cluster-drawer {
  display: flex;
}

.cluster-drawer-head {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  font-size: 12px;
  color: var(--text-muted);
}

.cluster-entity-list {
  display: grid;
  grid-template-columns: repeat(auto-fill, minmax(330px, 1fr));
  gap: 8px;
}

.cluster-entity-row {
  display: flex;
  flex-direction: column;
  gap: 8px;
  padding: 10px 12px;
  border-radius: 12px;
  background: var(--bg-input);
  border: 1px solid var(--border);
}

.cluster-entity-row.is-primary {
  border-color: rgba(56, 189, 248, 0.4);
  background: rgba(56, 189, 248, 0.06);
}

.cluster-entity-row.is-excluded {
  opacity: 0.58;
  border-style: dashed;
}

.cluster-entity-row.is-selected {
  border-color: var(--accent);
  box-shadow: 0 0 0 1px var(--accent);
}

.cluster-entity-top {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
}

.cluster-entity-title {
  display: flex;
  align-items: center;
  gap: 8px;
  min-width: 0;
  font-weight: 600;
  font-size: 13px;
}

.cluster-entity-title span {
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
}

.cluster-entity-bottom {
  display: flex;
  align-items: center;
  gap: 6px;
}

.cluster-entity-bottom .reassign-select {
  padding: 4px 8px;
  font-size: 12px;
}

.device-head {
  display: flex;
  align-items: flex-start;
  justify-content: space-between;
  gap: 10px;
}

.device-id-wrap {
  display: flex;
  align-items: flex-start;
  gap: 11px;
  min-width: 0;
}

.device-icon {
  width: 38px;
  height: 38px;
  border-radius: 11px;
  display: grid;
  place-items: center;
  background: rgba(148, 163, 184, 0.12);
  color: var(--text-muted);
  flex-shrink: 0;
}

.device-card.is-active .device-icon {
  background: rgba(56, 189, 248, 0.18);
  color: var(--accent);
}

.device-card.type-light.is-active .device-icon,
.device-card.type-dimmable_light.is-active .device-icon {
  background: rgba(245, 158, 11, 0.2);
  color: var(--warn);
}

.device-card.type-outlet.is-active .device-icon,
.device-card.type-pump.is-active .device-icon,
.device-card.type-switch.is-active .device-icon {
  background: var(--online-bg);
  color: var(--online);
}

.device-name {
  font-weight: 700;
  font-size: 14.5px;
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
}

.device-meta {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 5px;
  margin-top: 3px;
  font-size: 11.5px;
  color: var(--text-dim);
  font-family: var(--mono);
}

.badge {
  display: inline-flex;
  align-items: center;
  padding: 2px 7px;
  border-radius: 999px;
  font-size: 11px;
  font-weight: 600;
  font-family: var(--sans);
}

.badge-room { background: rgba(148, 163, 184, 0.14); color: var(--text-muted); }
.badge-custom { background: var(--purple-bg); color: var(--purple); }
.badge-ep { background: var(--online-bg); color: var(--online); font-family: var(--mono); }
.badge-off { background: rgba(100, 116, 139, 0.16); color: var(--text-dim); }
.badge-warn { background: var(--warn-bg); color: var(--warn); }

.device-controls {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 10px;
  padding: 10px 12px;
  border-radius: 11px;
  background: var(--bg-input);
  border: 1px solid var(--border);
  min-height: 44px;
}

.control-group {
  display: flex;
  align-items: center;
  gap: 8px;
  flex: 1;
  min-width: 0;
}

.control-slider {
  flex: 1;
  accent-color: var(--accent);
  cursor: pointer;
}

.state-readout {
  font-family: var(--mono);
  font-size: 12.5px;
  font-weight: 600;
  color: var(--text);
  white-space: nowrap;
}

/* Toggle Switch */
.toggle-btn {
  position: relative;
  width: 44px;
  height: 24px;
  border-radius: 999px;
  border: 1px solid var(--border-strong);
  background: rgba(100, 116, 139, 0.3);
  cursor: pointer;
  padding: 0;
  flex-shrink: 0;
  transition: background 0.15s, border-color 0.15s;
}

.toggle-btn::after {
  content: "";
  position: absolute;
  top: 2px;
  left: 2px;
  width: 18px;
  height: 18px;
  border-radius: 50%;
  background: #fff;
  transition: transform 0.15s;
}

.toggle-btn.is-on {
  background: var(--online);
  border-color: var(--online);
}

.toggle-btn.is-on::after {
  transform: translateX(20px);
}

.device-footer {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
}

.reassign-select {
  flex: 1;
  font-size: 12.5px;
  padding: 6px 10px;
}

.device-note {
  font-size: 12px;
  color: var(--text-muted);
  font-style: italic;
  margin-top: -4px;
}

/* Cards & Layouts */
.two-col {
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(380px, 1fr));
  gap: 18px;
  align-items: start;
}

.stack {
  display: flex;
  flex-direction: column;
  gap: 18px;
}

.card {
  background: var(--bg-card);
  border: 1px solid var(--border);
  border-radius: var(--radius);
  padding: 20px 22px;
  box-shadow: var(--shadow);
  display: flex;
  flex-direction: column;
  gap: 16px;
}

.card-head {
  display: flex;
  align-items: flex-start;
  justify-content: space-between;
  gap: 12px;
}

.card h2 {
  margin: 0 0 3px;
  font-size: 1.05rem;
}

.card h3 {
  margin: 0;
  font-size: 0.95rem;
}

.chip {
  padding: 4px 10px;
  border-radius: 999px;
  font-size: 11.5px;
  font-weight: 600;
  font-family: var(--mono);
  background: rgba(148, 163, 184, 0.15);
  color: var(--text-muted);
  white-space: nowrap;
}

.chip-online { background: var(--online-bg); color: var(--online); }
.chip-warn { background: var(--warn-bg); color: var(--warn); }

/* Pairing */
.pairing-layout {
  display: flex;
  flex-wrap: wrap;
  gap: 20px;
  align-items: center;
}

.qr-frame {
  width: 224px;
  height: 224px;
  padding: 10px;
  border-radius: 16px;
  background: #ffffff;
  display: grid;
  place-items: center;
  flex-shrink: 0;
  box-shadow: 0 6px 20px rgba(0, 0, 0, 0.25);
}

.qr-frame svg {
  width: 100%;
  height: 100%;
  display: block;
}

.pairing-details {
  flex: 1 1 260px;
  display: flex;
  flex-direction: column;
  gap: 12px;
}

.code-box {
  background: var(--bg-code);
  border: 1px solid var(--border);
  border-radius: 12px;
  padding: 10px 12px;
}

.code-label {
  display: block;
  font-size: 11px;
  text-transform: uppercase;
  letter-spacing: 0.05em;
  color: var(--text-dim);
  margin-bottom: 4px;
}

.code-value-row {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 10px;
}

.code-value-row code {
  font-family: var(--mono);
  font-size: 1.15rem;
  font-weight: 700;
  letter-spacing: 0.06em;
  color: var(--accent);
}

.code-value-row code.small-code {
  font-size: 0.85rem;
  letter-spacing: 0.02em;
  word-break: break-all;
}

.meta-grid, .telemetry-grid {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 10px;
}

.meta-k {
  display: block;
  font-size: 11px;
  color: var(--text-dim);
  text-transform: uppercase;
  letter-spacing: 0.04em;
}

.tips-box {
  padding: 12px 14px;
  border-radius: 12px;
  background: rgba(56, 189, 248, 0.08);
  border: 1px solid rgba(56, 189, 248, 0.22);
  font-size: 12.5px;
}

.tips-box h4 { margin: 0 0 6px; font-size: 13px; }
.tips-box ul { margin: 0; padding-left: 18px; display: flex; flex-direction: column; gap: 5px; }

/* Fabrics */
.fabrics-list {
  display: flex;
  flex-direction: column;
  gap: 10px;
}

.fabric-row {
  display: flex;
  align-items: center;
  justify-content: space-between;
  padding: 11px 14px;
  border-radius: 12px;
  background: var(--bg-input);
  border: 1px solid var(--border);
}

.ip-chips {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
  margin-top: 6px;
}

/* Forms */
.form-grid {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 14px;
}

.form-grid label {
  display: flex;
  flex-direction: column;
  gap: 5px;
  font-size: 12.5px;
  color: var(--text-muted);
}

.form-grid .checkbox-field {
  flex-direction: row;
  align-items: center;
  gap: 8px;
  color: var(--text);
}

.form-full { grid-column: 1 / -1; }

.form-actions {
  display: flex;
  flex-wrap: wrap;
  justify-content: flex-end;
  gap: 10px;
  margin-top: 4px;
}

.test-result {
  padding: 12px 14px;
  border-radius: 12px;
  font-size: 13px;
  border: 1px solid var(--border);
}

.test-result.ok { background: var(--online-bg); border-color: rgba(16, 185, 129, 0.4); }
.test-result.err { background: var(--danger-bg); border-color: rgba(239, 68, 68, 0.4); }

.guide-steps {
  margin: 0;
  padding-left: 20px;
  display: flex;
  flex-direction: column;
  gap: 8px;
  color: var(--text-muted);
}

.guide-steps code {
  font-family: var(--mono);
  background: var(--bg-code);
  padding: 2px 5px;
  border-radius: 5px;
  color: var(--accent);
}

.divider {
  height: 1px;
  background: var(--border);
  margin: 4px 0;
}

/* Logs */
.logs-card {
  gap: 12px;
}

.logs-toolbar {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 10px;
}

.logs-toolbar-left, .logs-toolbar-right {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 8px;
}

.inline-select {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  font-size: 12.5px;
  color: var(--text-muted);
}

.logs-viewport {
  height: 540px;
  overflow-y: auto;
  background: var(--bg-code);
  border: 1px solid var(--border);
  border-radius: 12px;
  padding: 10px 12px;
  font-family: var(--mono);
  font-size: 12px;
  display: flex;
  flex-direction: column;
  gap: 3px;
}

.log-line {
  display: flex;
  align-items: baseline;
  gap: 8px;
  padding: 3px 6px;
  border-radius: 6px;
  word-break: break-word;
}

.log-line:hover { background: rgba(148, 163, 184, 0.07); }
.log-ts { color: var(--text-dim); flex-shrink: 0; font-size: 11px; }
.log-lvl { font-weight: 700; width: 46px; flex-shrink: 0; text-align: center; border-radius: 4px; font-size: 10.5px; padding: 1px 4px; }
.log-lvl-debug { background: rgba(100, 116, 139, 0.2); color: #94a3b8; }
.log-lvl-info { background: rgba(56, 189, 248, 0.16); color: var(--accent); }
.log-lvl-warn { background: var(--warn-bg); color: var(--warn); }
.log-lvl-error { background: var(--danger-bg); color: var(--danger); }
.log-comp { color: var(--purple); flex-shrink: 0; }
.log-msg { color: var(--text); }
.log-meta { color: var(--text-dim); font-size: 11px; }

/* Modal */
.modal-backdrop {
  position: fixed;
  inset: 0;
  z-index: 100;
  background: rgba(2, 6, 23, 0.72);
  backdrop-filter: blur(6px);
  display: grid;
  place-items: center;
  padding: 18px;
}

.modal {
  width: min(760px, 100%);
  max-height: 90vh;
  overflow-y: auto;
  background: var(--bg-card);
  border: 1px solid var(--border-strong);
  border-radius: 18px;
  padding: 22px;
  box-shadow: 0 24px 64px rgba(0, 0, 0, 0.55);
  display: flex;
  flex-direction: column;
  gap: 16px;
}

.modal-head {
  display: flex;
  align-items: flex-start;
  justify-content: space-between;
  gap: 12px;
}

.modal-head h2 { margin: 0 0 2px; }

.table-scroll {
  overflow-x: auto;
  border: 1px solid var(--border);
  border-radius: 10px;
}

.dp-table {
  width: 100%;
  border-collapse: collapse;
  font-size: 12px;
  font-family: var(--mono);
}

.dp-table th, .dp-table td {
  text-align: left;
  padding: 8px 10px;
  border-bottom: 1px solid var(--border);
}

.dp-table th {
  background: var(--bg-input);
  color: var(--text-muted);
  font-family: var(--sans);
  font-weight: 600;
}

.dp-table tr:last-child td { border-bottom: none; }

.empty-state {
  text-align: center;
  padding: 48px 20px;
  background: var(--bg-card);
  border: 1px dashed var(--border-strong);
  border-radius: var(--radius);
}

/* Toasts */
.toast-container {
  position: fixed;
  right: 18px;
  bottom: 18px;
  z-index: 200;
  display: flex;
  flex-direction: column;
  gap: 8px;
  max-width: 360px;
}

.toast {
  padding: 11px 14px;
  border-radius: 12px;
  background: var(--bg-card);
  border: 1px solid var(--border-strong);
  color: var(--text);
  box-shadow: var(--shadow);
  font-size: 13px;
  animation: slideIn 0.18s ease-out;
}

.toast.ok { border-left: 4px solid var(--online); }
.toast.err { border-left: 4px solid var(--danger); }
.toast.info { border-left: 4px solid var(--accent); }

@keyframes slideIn {
  from { opacity: 0; transform: translateY(8px); }
  to { opacity: 1; transform: translateY(0); }
}

/* ============================================================================
   Interactive 2D / 3D Multilayer Floorplan & 2D CAD Uploader
   ============================================================================ */

.tab-badge.is-lit {
  background: var(--warn-bg);
  color: var(--warn);
}

.fp-top-bar {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
}

.fp-summary-strip {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 8px;
}

.fp-top-actions {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 8px;
}

.fp-stat-pill {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  padding: 7px 12px;
  border-radius: 999px;
  background: var(--bg-card);
  border: 1px solid var(--border);
  color: var(--text);
  font-size: 12.5px;
  font-family: inherit;
  transition: border-color 0.15s, background 0.15s, box-shadow 0.15s;
}

button.fp-stat-pill {
  cursor: pointer;
}

button.fp-stat-pill:hover {
  border-color: var(--border-strong);
  background: var(--bg-card-hover);
}

.fp-stat-pill.is-warm {
  border-color: rgba(245, 158, 11, 0.45);
  background: rgba(245, 158, 11, 0.08);
}

.fp-stat-pill.is-cool {
  border-color: rgba(16, 185, 129, 0.42);
  background: rgba(16, 185, 129, 0.08);
}

.fp-stat-pill.is-selected {
  box-shadow: 0 0 0 2px rgba(56, 189, 248, 0.35);
  border-color: var(--accent);
}

.fp-stat-dot {
  width: 8px;
  height: 8px;
  border-radius: 50%;
  flex-shrink: 0;
}

.fp-stat-dot.warm { background: var(--warn); box-shadow: 0 0 8px var(--warn); }
.fp-stat-dot.cool { background: var(--online); box-shadow: 0 0 8px var(--online); }
.fp-stat-dot.accent { background: var(--accent); }
.fp-stat-dot.slate { background: var(--text-dim); }

.fp-toolbar {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 10px;
  padding: 10px 12px;
  background: var(--bg-elevated);
  border: 1px solid var(--border);
  border-radius: 14px;
}

.fp-seg-group {
  display: inline-flex;
  flex-wrap: wrap;
  gap: 4px;
  padding: 3px;
  background: var(--bg-input);
  border: 1px solid var(--border);
  border-radius: 10px;
}

.fp-seg-btn {
  padding: 6px 12px;
  border: none;
  border-radius: 7px;
  background: transparent;
  color: var(--text-muted);
  font-family: inherit;
  font-size: 12.5px;
  font-weight: 600;
  cursor: pointer;
  transition: all 0.15s;
}

.fp-seg-btn:hover {
  color: var(--text);
}

.fp-seg-btn.active {
  background: linear-gradient(135deg, var(--accent-strong), var(--accent));
  color: #fff;
  box-shadow: 0 2px 8px rgba(14, 165, 233, 0.3);
}

.fp-toolbar-right {
  margin-left: auto;
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 8px;
}

.fp-3d-controls {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  padding: 9px 14px;
  background: var(--bg-card);
  border: 1px solid var(--border);
  border-radius: 12px;
}

.fp-3d-presets {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 6px;
}

.fp-spread-wrap {
  display: inline-flex;
  align-items: center;
  gap: 10px;
  font-size: 12.5px;
  color: var(--text-muted);
}

.fp-spread-wrap input[type="range"] {
  width: 150px;
  accent-color: var(--accent);
}

/* Floorplan Workspace (Blueprint Stage + Room Inspector) */
.fp-workspace {
  display: grid;
  grid-template-columns: minmax(0, 1fr) 365px;
  gap: 18px;
  align-items: start;
}

.fp-stage-2d.is-multi {
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(310px, 1fr));
  gap: 16px;
}

.fp-stage-2d.is-single {
  display: block;
}

.fp-floor-card {
  background: var(--bg-card);
  border: 1px solid var(--border);
  border-radius: 18px;
  padding: 14px 16px 16px;
  box-shadow: var(--shadow);
  display: flex;
  flex-direction: column;
  gap: 10px;
  transition: border-color 0.2s;
}

.fp-floor-card.has-active {
  border-color: rgba(245, 158, 11, 0.35);
}

.fp-floor-card-head {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 10px;
}

.fp-floor-title-wrap {
  display: flex;
  align-items: center;
  gap: 8px;
}

.fp-floor-title-wrap h3 {
  margin: 0;
  font-size: 0.98rem;
}

.fp-floor-elev {
  font-family: var(--mono);
  font-size: 11px;
  font-weight: 700;
  padding: 2px 7px;
  border-radius: 6px;
  background: rgba(56, 189, 248, 0.14);
  color: var(--accent);
}

.fp-floor-card-badges {
  display: flex;
  align-items: center;
  gap: 6px;
}

.fp-svg-wrap {
  width: 100%;
  background: var(--bg-code);
  border: 1px solid var(--border);
  border-radius: 14px;
  padding: 8px;
  overflow: hidden;
}

.fp-stage-2d.is-single .fp-svg-wrap {
  max-height: 760px;
  display: flex;
  justify-content: center;
}

.fp-svg {
  width: 100%;
  height: auto;
  max-height: 740px;
  display: block;
  user-select: none;
}

/* SVG Architectural Styles */
.fp-room-poly {
  fill: rgba(30, 41, 59, 0.62);
  stroke: rgba(148, 163, 184, 0.28);
  stroke-width: 2;
  cursor: pointer;
  transition: fill 0.2s ease, stroke 0.2s ease, filter 0.2s ease;
}

[data-theme="light"] .fp-room-poly {
  fill: rgba(226, 232, 240, 0.72);
  stroke: rgba(71, 85, 105, 0.28);
}

.fp-room-poly:hover {
  fill: rgba(56, 189, 248, 0.16);
  stroke: var(--accent);
  stroke-width: 3;
}

.fp-room-poly.is-lit-warm {
  fill: rgba(245, 158, 11, var(--room-glow-op, 0.28));
  stroke: rgba(251, 191, 36, 0.68);
  stroke-width: 2.5;
}

.fp-room-poly.is-lit-cool {
  fill: rgba(16, 185, 129, var(--room-glow-op, 0.2));
  stroke: rgba(52, 211, 153, 0.65);
  stroke-width: 2.5;
}

.fp-room-poly.is-selected {
  stroke: var(--accent);
  stroke-width: 5;
  filter: drop-shadow(0 0 8px rgba(56, 189, 248, 0.4));
}

.fp-wall-outer {
  fill: #334155;
  stroke: #64748b;
  stroke-width: 2;
  pointer-events: none;
}

.fp-wall-inner {
  fill: #475569;
  stroke: #64748b;
  stroke-width: 1.2;
  pointer-events: none;
}

[data-theme="light"] .fp-wall-outer {
  fill: #334155;
  stroke: #0f172a;
}

[data-theme="light"] .fp-wall-inner {
  fill: #475569;
  stroke: #334155;
}

.fp-wall-moved {
  fill: #0284c7;
  stroke: #38bdf8;
}

.fp-ignored-zone {
  fill: none;
  stroke: rgba(148, 163, 184, 0.22);
  stroke-width: 2;
  stroke-dasharray: 8 6;
  pointer-events: none;
}

.fp-shaft {
  fill: rgba(15, 23, 42, 0.85);
  stroke: #64748b;
  stroke-width: 2;
  pointer-events: none;
}

.fp-shaft-flue {
  fill: none;
  stroke: rgba(148, 163, 184, 0.45);
  stroke-width: 1.5;
  pointer-events: none;
}

.fp-shaft-x {
  stroke: rgba(148, 163, 184, 0.35);
  stroke-width: 1.5;
  pointer-events: none;
}

.fp-stair-bg {
  fill: rgba(51, 65, 85, 0.38);
  stroke: rgba(148, 163, 184, 0.55);
  stroke-width: 1.8;
  pointer-events: none;
}

.fp-stair-ghost {
  stroke-dasharray: 6 4;
  fill: rgba(51, 65, 85, 0.22);
}

.fp-stair-step {
  stroke: rgba(148, 163, 184, 0.45);
  stroke-width: 1.4;
  pointer-events: none;
}

.fp-stair-arrow {
  fill: none;
  stroke: var(--accent);
  stroke-width: 2.2;
  stroke-linecap: round;
  stroke-linejoin: round;
  pointer-events: none;
}

.fp-fixture {
  fill: rgba(148, 163, 184, 0.08);
  stroke: rgba(148, 163, 184, 0.34);
  stroke-width: 1.6;
  pointer-events: none;
}

.fp-door-gap {
  fill: var(--bg-code);
  pointer-events: none;
}

.fp-window {
  fill: rgba(56, 189, 248, 0.32);
  stroke: rgba(56, 189, 248, 0.85);
  stroke-width: 1.6;
  pointer-events: none;
}

.fp-open-divider {
  stroke: rgba(148, 163, 184, 0.48);
  stroke-width: 2;
  stroke-dasharray: 10 7;
  pointer-events: none;
}

.fp-overhang-hint {
  fill: none;
  stroke: rgba(167, 139, 250, 0.48);
  stroke-width: 2.2;
  stroke-dasharray: 10 6;
  pointer-events: none;
}

.fp-deck-line {
  stroke: rgba(148, 163, 184, 0.14);
  stroke-width: 1.2;
  pointer-events: none;
}

.fp-void-envelope {
  fill: rgba(15, 23, 42, 0.16);
  stroke: rgba(148, 163, 184, 0.3);
  stroke-width: 2;
  stroke-dasharray: 10 8;
  pointer-events: none;
}

.fp-void-label {
  fill: var(--text-dim);
  font-size: 18px;
  font-style: italic;
  text-anchor: middle;
  pointer-events: none;
}

.fp-gal-shell {
  fill: none;
  stroke: var(--accent);
  stroke-width: 5;
  stroke-linecap: round;
  pointer-events: none;
}

.fp-gal-border {
  fill: none;
  stroke: #64748b;
  stroke-width: 10;
  stroke-linejoin: round;
  pointer-events: none;
}

.fp-balustrade-post {
  fill: var(--accent);
  pointer-events: none;
}

.fp-arch-note {
  fill: var(--text-muted);
  font-size: 14px;
  font-weight: 600;
  text-anchor: middle;
  pointer-events: none;
}

.fp-arch-note-left {
  text-anchor: start;
  fill: var(--purple);
  font-size: 13px;
}

/* Custom uploaded CAD vector layers */
.fp-cad-poly, .fp-cad-seg {
  fill: none;
  stroke: #64748b;
  stroke-width: 3;
  stroke-linecap: round;
  stroke-linejoin: round;
  pointer-events: none;
}

.fp-cad-kind-outer {
  stroke: #94a3b8;
  stroke-width: 7;
}

.fp-cad-kind-inner {
  stroke: #64748b;
  stroke-width: 3.5;
}

.fp-cad-kind-window {
  stroke: var(--accent);
  stroke-width: 4;
}

.fp-cad-kind-door {
  stroke: var(--warn);
  stroke-width: 2.5;
  stroke-dasharray: 5 4;
}

.fp-cad-kind-stair {
  stroke: var(--accent);
  stroke-width: 2;
}

.fp-cad-kind-railing {
  stroke: var(--purple);
  stroke-width: 3.5;
}

.fp-cad-kind-shaft {
  fill: rgba(15, 23, 42, 0.72);
  stroke: #64748b;
  stroke-width: 2.5;
}

.fp-cad-kind-dashed {
  stroke: rgba(148, 163, 184, 0.5);
  stroke-width: 2;
  stroke-dasharray: 9 6;
}

.fp-cad-kind-fixture {
  stroke: rgba(148, 163, 184, 0.32);
  stroke-width: 1.5;
}

/* Live Blind Bars */
.fp-blind-bar rect {
  transition: fill 0.2s;
}

.fp-blind-bar.is-closed rect {
  fill: rgba(167, 139, 250, 0.85);
  stroke: #c4b5fd;
  stroke-width: 1.2;
}

.fp-blind-bar.is-open rect {
  fill: rgba(56, 189, 248, 0.25);
  stroke: rgba(56, 189, 248, 0.75);
  stroke-width: 1.2;
}

/* Architectural Dimension Lines */
.fp-dims-outer line {
  stroke: rgba(148, 163, 184, 0.45);
  stroke-width: 1.4;
}

.fp-dims-outer text {
  fill: var(--text-muted);
  font-size: 16px;
  font-family: var(--mono);
  font-weight: 600;
  text-anchor: middle;
}

.fp-dim-inner line {
  stroke: rgba(56, 189, 248, 0.34);
  stroke-width: 1.2;
  stroke-dasharray: 4 3;
  pointer-events: none;
}

.fp-dim-inner text {
  fill: rgba(148, 163, 184, 0.85);
  font-size: 13px;
  font-family: var(--mono);
  text-anchor: middle;
  pointer-events: none;
}

.fp-compass circle {
  fill: var(--bg-card);
  stroke: var(--border-strong);
  stroke-width: 1.5;
}

.fp-compass polygon {
  fill: var(--accent);
}

.fp-compass text {
  fill: var(--text);
  font-size: 10px;
  font-weight: 700;
  text-anchor: middle;
}

/* Room Labels & Live Device Pins inside SVG */
.fp-room-title {
  fill: var(--text);
  font-size: 20px;
  font-weight: 700;
  text-anchor: middle;
  paint-order: stroke;
  stroke: rgba(9, 14, 26, 0.75);
  stroke-width: 4px;
  stroke-linejoin: round;
}

[data-theme="light"] .fp-room-title {
  stroke: rgba(255, 255, 255, 0.85);
}

.fp-room-title.is-selected {
  fill: var(--accent);
}

.fp-room-sub {
  fill: var(--text-muted);
  font-size: 13.5px;
  font-family: var(--mono);
  font-weight: 600;
  text-anchor: middle;
  paint-order: stroke;
  stroke: rgba(9, 14, 26, 0.72);
  stroke-width: 3px;
}

[data-theme="light"] .fp-room-sub {
  stroke: rgba(255, 255, 255, 0.88);
}

.fp-pin {
  cursor: pointer;
  transition: opacity 0.15s;
}

.fp-pin rect {
  fill: rgba(15, 23, 42, 0.78);
  stroke: rgba(148, 163, 184, 0.4);
  stroke-width: 1.5;
  transition: all 0.15s;
}

[data-theme="light"] .fp-pin rect {
  fill: rgba(255, 255, 255, 0.88);
  stroke: rgba(71, 85, 105, 0.32);
}

.fp-pin text {
  fill: var(--text-muted);
  font-size: 13px;
  font-weight: 600;
  pointer-events: none;
}

.fp-pin .fp-pin-dot {
  fill: var(--text-dim);
}

.fp-pin:hover rect {
  stroke: var(--accent);
  stroke-width: 2.2;
}

.fp-pin.is-on.fp-pin-light rect {
  fill: rgba(245, 158, 11, 0.92);
  stroke: #fde68a;
  stroke-width: 2;
}

.fp-pin.is-on.fp-pin-light .fp-pin-dot {
  fill: #fffbeb;
}

.fp-pin.is-on.fp-pin-light text {
  fill: #0f172a;
}

.fp-pin.is-on.fp-pin-power rect {
  fill: rgba(16, 185, 129, 0.92);
  stroke: #a7f3d0;
  stroke-width: 2;
}

.fp-pin.is-on.fp-pin-power .fp-pin-dot {
  fill: #ecfdf5;
}

.fp-pin.is-on.fp-pin-power text {
  fill: #022c22;
}

.fp-pin-more text {
  fill: var(--text-muted);
  font-size: 12.5px;
  font-style: italic;
  pointer-events: none;
}

/* ============================================================================
   3D Multilayer Isometric Architectural Stack
   ============================================================================ */

.fp-stage-3d {
  background: var(--bg-card);
  border: 1px solid var(--border);
  border-radius: 18px;
  box-shadow: var(--shadow);
  overflow: hidden;
}

.fp-3d-viewport {
  position: relative;
  height: 700px;
  perspective: 1700px;
  display: grid;
  place-items: center;
  cursor: grab;
  overflow: hidden;
  background:
    radial-gradient(620px 380px at 50% 50%, rgba(56, 189, 248, 0.1), transparent 72%),
    var(--bg-code);
}

.fp-3d-viewport:active {
  cursor: grabbing;
}

.fp-3d-hint {
  position: absolute;
  top: 12px;
  left: 14px;
  z-index: 20;
  padding: 5px 10px;
  border-radius: 999px;
  background: var(--bg-elevated);
  border: 1px solid var(--border);
  color: var(--text-muted);
  font-size: 11.5px;
  pointer-events: none;
}

.fp-3d-scene {
  position: relative;
  width: 440px;
  height: 580px;
  transform-style: preserve-3d;
  transition: transform 0.08s ease-out;
}

.fp-3d-plate {
  position: absolute;
  inset: 0;
  transform-style: preserve-3d;
  border-radius: 16px;
  background: rgba(15, 23, 42, 0.72);
  border: 1.5px solid rgba(148, 163, 184, 0.34);
  box-shadow: 0 18px 34px rgba(0, 0, 0, 0.42);
  transition: opacity 0.25s ease, border-color 0.25s ease, transform 0.22s ease;
  padding: 6px;
}

[data-theme="light"] .fp-3d-plate {
  background: rgba(255, 255, 255, 0.84);
  box-shadow: 0 18px 34px rgba(15, 23, 42, 0.14);
}

.fp-3d-plate.has-active {
  border-color: rgba(245, 158, 11, 0.65);
  box-shadow: 0 18px 38px rgba(245, 158, 11, 0.14), 0 10px 28px rgba(0, 0, 0, 0.4);
}

.fp-3d-plate.is-dimmed {
  opacity: 0.16;
  pointer-events: none;
}

.fp-3d-plate.is-dimmed .fp-3d-label {
  pointer-events: auto;
  opacity: 0.9;
}

.fp-3d-svg-host {
  width: 100%;
  height: 100%;
}

.fp-3d-svg-host .fp-svg {
  width: 100%;
  height: 100%;
  max-height: none;
}

.fp-3d-label {
  position: absolute;
  top: 10px;
  left: -136px;
  display: inline-flex;
  align-items: center;
  gap: 7px;
  padding: 6px 11px;
  border-radius: 10px;
  background: var(--bg-elevated);
  border: 1px solid var(--border-strong);
  color: var(--text);
  font-family: inherit;
  font-size: 12px;
  cursor: pointer;
  white-space: nowrap;
  box-shadow: 0 6px 18px rgba(0, 0, 0, 0.35);
  transform: translateZ(14px);
}

.fp-3d-label:hover {
  border-color: var(--accent);
}

.fp-3d-elev {
  font-family: var(--mono);
  font-size: 10.5px;
  color: var(--accent);
  font-weight: 700;
}

.fp-3d-dot {
  min-width: 18px;
  height: 18px;
  padding: 0 5px;
  border-radius: 999px;
  background: var(--warn);
  color: #0f172a;
  font-size: 11px;
  font-weight: 700;
  display: grid;
  place-items: center;
}

/* Sticky Room Inspector Side Panel */
.fp-inspector {
  position: sticky;
  top: 14px;
  max-height: calc(100vh - 36px);
  overflow-y: auto;
  gap: 14px;
  padding: 18px;
}

.fp-insp-head {
  display: flex;
  align-items: flex-start;
  justify-content: space-between;
  gap: 10px;
}

.fp-insp-kicker {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 6px;
  margin-bottom: 5px;
}

.fp-insp-binding label {
  display: flex;
  flex-direction: column;
  gap: 5px;
  font-size: 11.5px;
  color: var(--text-muted);
}

.fp-insp-section {
  display: flex;
  flex-direction: column;
  gap: 8px;
}

.fp-insp-sec-title {
  font-size: 11.5px;
  font-weight: 700;
  text-transform: uppercase;
  letter-spacing: 0.05em;
  color: var(--text-dim);
}

.fp-insp-sec-title.is-on {
  color: var(--warn);
}

.fp-insp-list {
  display: flex;
  flex-direction: column;
  gap: 8px;
}

.fp-insp-active-wrap {
  display: flex;
  flex-direction: column;
  gap: 4px;
}

.fp-insp-room-tag {
  font-size: 11px;
  font-weight: 700;
  color: var(--accent);
  text-transform: uppercase;
  letter-spacing: 0.04em;
}

.fp-insp-device {
  display: flex;
  flex-direction: column;
  gap: 8px;
  padding: 10px 12px;
  border-radius: 12px;
  background: var(--bg-input);
  border: 1px solid var(--border);
}

.fp-insp-device.is-active {
  border-color: rgba(245, 158, 11, 0.45);
  background: rgba(245, 158, 11, 0.06);
}

.fp-insp-device.is-active.type-outlet,
.fp-insp-device.is-active.type-pump,
.fp-insp-device.is-active.type-switch {
  border-color: rgba(16, 185, 129, 0.45);
  background: rgba(16, 185, 129, 0.06);
}

.fp-insp-device-top {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
}

.fp-insp-device-id {
  display: flex;
  align-items: center;
  gap: 9px;
  min-width: 0;
}

.fp-insp-icon {
  width: 30px;
  height: 30px;
  border-radius: 9px;
  display: grid;
  place-items: center;
  background: rgba(148, 163, 184, 0.12);
  color: var(--text-muted);
  flex-shrink: 0;
}

.fp-insp-device.is-active .fp-insp-icon {
  background: var(--warn-bg);
  color: var(--warn);
}

.fp-insp-name {
  font-weight: 700;
  font-size: 13px;
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
}

.fp-insp-meta {
  display: flex;
  align-items: center;
  gap: 5px;
  font-size: 11px;
  color: var(--text-dim);
}

.fp-insp-empty {
  padding: 20px 14px;
  border-radius: 12px;
  border: 1px dashed var(--border-strong);
  color: var(--text-muted);
  text-align: center;
  font-size: 13px;
}

.fp-unmapped-drawer {
  border-top: 1px solid var(--border);
  padding-top: 10px;
}

.fp-unmapped-drawer summary {
  cursor: pointer;
  font-size: 12.5px;
  font-weight: 600;
  color: var(--text-muted);
}

/* Multipage 2D CAD Upload Modal */
.modal-wide {
  width: min(980px, 100%);
}

.cad-quick-actions {
  display: flex;
  flex-wrap: wrap;
  gap: 8px;
}

.cad-dropzone {
  display: flex;
  flex-direction: column;
  align-items: center;
  justify-content: center;
  gap: 6px;
  padding: 26px 18px;
  border-radius: 14px;
  border: 2px dashed var(--border-strong);
  background: var(--bg-input);
  text-align: center;
  cursor: pointer;
  transition: border-color 0.15s, background 0.15s;
}

.cad-dropzone:hover,
.cad-dropzone.is-dragover {
  border-color: var(--accent);
  background: rgba(56, 189, 248, 0.08);
}

.cad-dropzone-icon {
  font-size: 28px;
  line-height: 1;
}

.cad-options-row {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 12px;
}

.cad-options-row label {
  display: flex;
  flex-direction: column;
  gap: 5px;
  font-size: 12.5px;
  color: var(--text-muted);
}

.cad-spec-box {
  padding: 10px 14px;
  border-radius: 12px;
  background: rgba(56, 189, 248, 0.06);
  border: 1px solid rgba(56, 189, 248, 0.22);
  font-size: 12.5px;
}

.cad-spec-box summary {
  cursor: pointer;
  font-weight: 600;
  color: var(--accent);
}

.cad-spec-box ul {
  margin: 8px 0 0;
  padding-left: 18px;
  display: flex;
  flex-direction: column;
  gap: 5px;
  color: var(--text-muted);
}

.cad-spec-box code {
  font-family: var(--mono);
  background: var(--bg-code);
  padding: 1px 5px;
  border-radius: 4px;
  color: var(--accent);
}

.cad-warn-list {
  margin: 6px 0 0;
  padding-left: 18px;
  font-size: 12px;
  color: var(--warn);
}

.cad-preview-grid {
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(270px, 1fr));
  gap: 12px;
}

.cad-preview-card {
  background: var(--bg-input);
  border: 1px solid var(--border);
  border-radius: 14px;
  padding: 12px;
  display: flex;
  flex-direction: column;
  gap: 10px;
}

.cad-preview-head {
  display: flex;
  align-items: center;
  gap: 8px;
}

.cad-floor-name {
  flex: 1;
  min-width: 0;
  padding: 5px 9px !important;
  font-weight: 600;
}

.cad-elev-input {
  display: inline-flex;
  align-items: center;
  gap: 4px;
  font-size: 11.5px;
  color: var(--text-muted);
}

.cad-elev-input input {
  width: 64px;
  padding: 5px 6px;
}

.cad-preview-svg {
  background: var(--bg-code);
  border: 1px solid var(--border);
  border-radius: 10px;
  padding: 6px;
  max-height: 240px;
  display: flex;
  justify-content: center;
}

.cad-preview-svg .fp-svg {
  max-height: 224px;
}

.cad-preview-rooms {
  display: flex;
  flex-direction: column;
  gap: 6px;
  max-height: 160px;
  overflow-y: auto;
}

.cad-room-map-row {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  font-size: 12px;
}

.cad-room-label {
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
}

.cad-room-label em {
  color: var(--text-dim);
  font-style: normal;
}

.cad-room-select {
  width: 132px;
  padding: 4px 7px;
  font-size: 12px;
}

/* ============================================================================
   MCP Server & Access Tokens Tab
   ============================================================================ */

.mcp-toggles {
  display: flex;
  flex-wrap: wrap;
  gap: 8px;
}

.mcp-active-selector {
  display: flex;
  align-items: center;
}

.mcp-snippet-pre {
  margin: 0;
  padding: 12px 14px;
  border-radius: 12px;
  background: var(--bg-code);
  border: 1px solid var(--border);
  font-family: var(--mono);
  font-size: 12px;
  line-height: 1.5;
  color: var(--text);
  overflow-x: auto;
  white-space: pre;
}

.mcp-create-row {
  display: flex;
  gap: 8px;
}

.mcp-create-row input {
  flex: 1;
  min-width: 0;
}

.mcp-tokens-list {
  display: flex;
  flex-direction: column;
  gap: 10px;
}

.mcp-token-row {
  display: flex;
  flex-direction: column;
  gap: 8px;
  padding: 12px 14px;
  border-radius: 12px;
  background: var(--bg-input);
  border: 1px solid var(--border);
}

.mcp-token-row.is-revoked {
  opacity: 0.6;
  border-style: dashed;
}

.mcp-token-top {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
}

.mcp-token-title {
  display: flex;
  align-items: center;
  gap: 8px;
  font-weight: 700;
  font-size: 13.5px;
}

.mcp-token-actions {
  display: flex;
  flex-wrap: wrap;
  gap: 6px;
}

.mcp-token-meta {
  display: flex;
  flex-wrap: wrap;
  gap: 10px;
  font-size: 11.5px;
  font-family: var(--mono);
  color: var(--text-dim);
}

.mcp-tools-list {
  display: flex;
  flex-direction: column;
  gap: 6px;
  max-height: 360px;
  overflow-y: auto;
}

.mcp-tool-item {
  padding: 8px 10px;
  border-radius: 10px;
  background: var(--bg-input);
  border: 1px solid var(--border);
  display: flex;
  flex-direction: column;
  gap: 2px;
}

.mcp-tool-item code {
  font-family: var(--mono);
  font-size: 12px;
  font-weight: 700;
  color: var(--accent);
}

.mcp-tool-item span {
  font-size: 12px;
  color: var(--text-muted);
}

@media (max-width: 1040px) {
  .fp-workspace {
    grid-template-columns: 1fr;
  }
  .fp-inspector {
    position: static;
    max-height: none;
  }
}

@media (max-width: 680px) {
  .form-grid, .two-col, .cad-options-row { grid-template-columns: 1fr; }
  .devices-grid { grid-template-columns: 1fr; }
  .fp-3d-viewport { height: 500px; }
  .fp-3d-scene { width: 290px; height: 390px; }
  .fp-3d-label { left: 6px; top: 6px; }
}
__FAH_MATTER_EOF_PUBLIC_STYLES_CSS__
  cat <<'__FAH_MATTER_EOF_PUBLIC_APP_JS__' >"${APP_DIR}/public/app.js"
// free@home Matter Bridge — Interactive SPA Client
import { createFloorplanController } from './floorplan.js';

const TYPE_LABELS = {
  light: 'Light',
  dimmable_light: 'Dimmable Light',
  outlet: 'Outlet / Plug',
  switch: 'Switch',
  pump: 'Pump',
  fan: 'Fan',
  window_covering: 'Blind / Shutter',
  thermostat: 'Thermostat',
  contact_sensor: 'Contact Sensor',
  temperature_sensor: 'Temp Sensor',
  occupancy_sensor: 'Motion Sensor',
  illuminance_sensor: 'Light Sensor',
  excluded: 'Excluded (Hidden)',
};

const TYPE_ICONS = {
  light: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><path d="M9 18h6M10 22h4M12 2a7 7 0 0 0-4 12.7c.6.5 1 1.2 1 2h6c0-.8.4-1.5 1-2A7 7 0 0 0 12 2Z"/></svg>',
  dimmable_light: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><circle cx="12" cy="12" r="4"/><path d="M12 2v2m0 16v2M4.93 4.93l1.41 1.41m11.32 11.32 1.41 1.41M2 12h2m16 0h2M6.34 17.66l-1.41 1.41M19.07 4.93l-1.41 1.41"/></svg>',
  outlet: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><path d="M12 22v-5M9 8V2m6 6V2M18 8v5a4 4 0 0 1-4 4h-4a4 4 0 0 1-4-4V8Z"/></svg>',
  switch: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><rect x="2" y="6" width="20" height="12" rx="6"/><circle cx="16" cy="12" r="3"/></svg>',
  pump: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><path d="M12 2.69l5.66 5.66a8 8 0 1 1-11.31 0z"/></svg>',
  fan: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><path d="M10.827 16.379a6.082 6.082 0 0 1-8.618-7.002l5.412 1.45a6.082 6.082 0 0 1 7.002-8.618l-1.45 5.412a6.082 6.082 0 0 1 8.618 7.002l-5.412-1.45a6.082 6.082 0 0 1-7.002 8.618l1.45-5.412Z"/><circle cx="12" cy="12" r="1"/></svg>',
  window_covering: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><rect x="3" y="3" width="18" height="18" rx="2"/><path d="M3 8h18M3 13h18M12 13v8"/></svg>',
  thermostat: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><path d="M14 4v10.54a4 4 0 1 1-4 0V4a2 2 0 0 1 4 0Z"/></svg>',
  contact_sensor: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><path d="M18 20V6a2 2 0 0 0-2-2H8a2 2 0 0 0-2 2v14M2 20h20M14 12v.01"/></svg>',
  temperature_sensor: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><path d="M14 4v10.54a4 4 0 1 1-4 0V4a2 2 0 0 1 4 0Z"/></svg>',
  occupancy_sensor: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><circle cx="12" cy="5" r="2"/><path d="m9 20 2-6 3 2v4m-5-9 3-2 4 2 2-2"/></svg>',
  illuminance_sensor: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><circle cx="12" cy="12" r="5"/><path d="M12 1v2m0 18v2M4.22 4.22l1.42 1.42m12.72 12.72 1.42 1.42M1 12h2m18 0h2"/></svg>',
  excluded: '<svg viewBox="0 0 24 24" width="19" height="19" fill="none" stroke="currentColor" stroke-width="2"><circle cx="12" cy="12" r="9"/><path d="m4.93 4.93 14.14 14.14"/></svg>',
};

const state = {
  status: null,
  devices: [],
  rooms: [],
  logs: [],
  activeTab: 'devices',
  sysapFormHydrated: false,
  matterFormHydrated: false,
  selectedKeys: new Set(),
  lastVisibleKeys: [],
  lastCheckedKey: null,
  collapsedRooms: new Set(),
  collapsedSubgroups: new Set(),
  expandedClusters: new Set(),
  clustersById: new Map(),
  roomKeysMap: new Map(),
  subgroupKeysMap: new Map(),
  mcp: null,
  mcpSelectedTokenId: '',
  mcpRevealSecrets: false,
  mcpSnippetTab: 'header',
};

let floorplan = null;

const $ = (id) => document.getElementById(id);

function escapeHtml(str) {
  return String(str ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function toast(message, type = 'info') {
  const container = $('toast-container');
  const el = document.createElement('div');
  el.className = `toast ${type}`;
  el.textContent = message;
  container.appendChild(el);
  setTimeout(() => el.remove(), 4200);
}

async function api(url, options = {}) {
  const res = await fetch(url, {
    headers: { 'Content-Type': 'application/json', ...(options.headers || {}) },
    ...options,
  });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) {
    throw new Error(data.error || `HTTP ${res.status}`);
  }
  return data;
}

// Theme
function initTheme() {
  const saved = localStorage.getItem('fah-theme') || 'dark';
  document.documentElement.setAttribute('data-theme', saved);
  $('btn-theme').addEventListener('click', () => {
    const cur = document.documentElement.getAttribute('data-theme');
    const next = cur === 'dark' ? 'light' : 'dark';
    document.documentElement.setAttribute('data-theme', next);
    localStorage.setItem('fah-theme', next);
  });
}

// Tabs
function switchTab(tabName) {
  state.activeTab = tabName;
  document.querySelectorAll('.tab').forEach((btn) => {
    const active = btn.dataset.tab === tabName;
    btn.classList.toggle('active', active);
    btn.setAttribute('aria-selected', String(active));
  });
  document.querySelectorAll('.tab-panel').forEach((panel) => {
    panel.classList.toggle('active', panel.id === `panel-${tabName}`);
  });
  if (tabName === 'logs') {
    scrollLogsToBottom();
  } else if (tabName === 'floorplan') {
    floorplan?.render();
  } else if (tabName === 'mcp') {
    loadMcp().catch(() => {});
  }
}

function initTabs() {
  document.querySelectorAll('[data-tab]').forEach((btn) => {
    btn.addEventListener('click', () => switchTab(btn.dataset.tab));
  });
  document.querySelectorAll('[data-tab-jump]').forEach((btn) => {
    btn.addEventListener('click', () => switchTab(btn.dataset.tabJump));
  });
}

// Render status
function renderStatus(status) {
  state.status = status;
  const sysap = status.sysap;
  const matter = status.matter;

  $('hero-title').textContent = matter.bridgeName || 'free@home Matter Bridge';
  $('hero-subtitle').textContent = sysap.sysapName
    ? `${sysap.sysapName} (${sysap.host}) → Native Multi-Admin Matter Bridge`
    : 'ABB / Busch-Jaeger Local API → Native Multi-Admin Matter Bridge';

  // SysAP pill
  const pillSysap = $('pill-sysap');
  pillSysap.className = 'status-pill';
  if (sysap.status === 'connected') {
    pillSysap.classList.add('is-online');
    $('pill-sysap-text').textContent = sysap.wsConnected ? 'Connected (WS Live)' : 'Connected (REST)';
  } else if (sysap.status === 'unconfigured') {
    pillSysap.classList.add('is-warn');
    $('pill-sysap-text').textContent = 'Not Configured';
  } else if (sysap.status === 'connecting' || sysap.status === 'reconnecting') {
    pillSysap.classList.add('is-warn');
    $('pill-sysap-text').textContent = 'Connecting...';
  } else {
    pillSysap.classList.add('is-error');
    $('pill-sysap-text').textContent = 'Error';
  }

  // Matter pill
  const pillMatter = $('pill-matter');
  pillMatter.className = 'status-pill';
  const activeSubs = matter.activeSubscriptionCount ?? 0;
  const activeSess = matter.activeSessionCount ?? 0;
  if (!matter.running) {
    pillMatter.classList.add('is-error');
    $('pill-matter-text').textContent = 'Stopped';
  } else if (matter.healthWarning) {
    pillMatter.classList.add('is-warn');
    $('pill-matter-text').textContent = `${matter.bridgedCount} devices · 0 hubs connected`;
  } else if (matter.commissioned && activeSubs > 0) {
    pillMatter.classList.add('is-online');
    $('pill-matter-text').textContent = `${matter.bridgedCount} devices · ${activeSubs} sub${activeSubs === 1 ? '' : 's'} live`;
  } else {
    pillMatter.classList.add('is-online');
    $('pill-matter-text').textContent = `${matter.bridgedCount} devices · ${matter.fabrics.length} fabric${matter.fabrics.length === 1 ? '' : 's'}`;
  }

  $('banner-unconfigured').classList.toggle('hidden', sysap.status !== 'unconfigured');
  const noCtrlBanner = $('banner-no-controllers');
  if (noCtrlBanner) {
    noCtrlBanner.classList.toggle('hidden', !matter.healthWarning);
    if (matter.healthWarning) {
      $('banner-no-controllers-text').textContent = matter.healthWarning;
    }
  }

  // KPIs & badges
  $('kpi-bridged').textContent = String(status.counts.bridgedDevices);
  $('kpi-reassigned').textContent = String(status.counts.reassignedCount);
  $('kpi-excluded').textContent = String(status.counts.excludedCount);
  const kpiUnresp = $('kpi-unresponsive');
  if (kpiUnresp) {
    const uCount = status.counts.unresponsiveCount ?? 0;
    kpiUnresp.textContent = String(uCount);
    kpiUnresp.className = `kpi-value ${uCount > 0 ? 'accent-danger' : 'accent-muted'}`;
  }
  $('kpi-total').textContent = String(status.counts.totalChannels);
  $('tab-badge-devices').textContent = String(status.counts.bridgedDevices);
  $('tab-badge-fabrics').textContent = String(matter.fabrics.length);
  const mcpBadge = $('tab-badge-mcp');
  if (mcpBadge && status.config?.mcp) {
    const m = status.config.mcp;
    mcpBadge.textContent = !m.enabled ? 'Off' : !m.requireAuth ? 'Open' : `${m.activeTokenCount} key${m.activeTokenCount === 1 ? '' : 's'}`;
  }

  // Matter Pairing Tab
  const winChip = $('matter-window-chip');
  winChip.textContent = matter.commissioningWindowStatus;
  winChip.className = 'chip ' + (matter.commissioningWindowStatus.includes('Open') ? 'chip-online' : 'chip-warn');
  const closeWinBtn = $('btn-close-window');
  if (closeWinBtn) {
    const canClose =
      Boolean(matter.commissioned) &&
      (matter.commissioningWindowStatus === 'BasicWindowOpen' ||
        matter.commissioningWindowStatus === 'EnhancedWindowOpen');
    closeWinBtn.classList.toggle('hidden', !canClose);
  }
  $('matter-manual-code').textContent = formatManualCode(matter.manualPairingCode);
  $('matter-qr-code').textContent = matter.qrPairingCode || '—';
  $('matter-port').textContent = String(matter.port);
  $('matter-discriminator').textContent = String(matter.discriminator);
  $('matter-passcode').textContent = String(matter.passcode);
  $('matter-serial').textContent = matter.serialNumber || '—';
  if (matter.qrSvg) {
    $('matter-qr-box').innerHTML = matter.qrSvg;
  }

  // Fabrics + live controller sessions per fabric
  const fabricsChip = $('fabrics-count-chip');
  fabricsChip.textContent = `${matter.fabrics.length} Fabric${matter.fabrics.length === 1 ? '' : 's'} · ${activeSubs} Live Sub${activeSubs === 1 ? '' : 's'}`;
  fabricsChip.className = 'chip ' + (matter.healthWarning ? 'chip-warn' : 'chip-online');

  const sessionsByFabric = new Map();
  for (const sess of matter.activeSessions || []) {
    const key = sess.fabricIndex ?? -1;
    const arr = sessionsByFabric.get(key) || [];
    arr.push(sess);
    sessionsByFabric.set(key, arr);
  }

  const fabricsEl = $('fabrics-list');
  if (!matter.fabrics.length) {
    fabricsEl.innerHTML = '<p class="muted">No Matter controllers paired yet. Scan the QR code with Apple Home or paste the 11-digit code into Home Assistant.</p>';
  } else {
    fabricsEl.innerHTML = matter.fabrics
      .map((f) => {
        const fSessions = sessionsByFabric.get(f.fabricIndex) || [];
        const fSubs = fSessions.reduce((acc, s) => acc + (s.activeSubscriptions || 0), 0);
        const peers = fSessions
          .map((s) => `${s.peerAddress || s.peerNodeId}${s.activeSubscriptions ? ` (${s.activeSubscriptions} sub)` : ''}`)
          .join(', ');
        const badgeHtml =
          fSubs > 0
            ? `<span class="badge badge-ep">Connected (${fSubs} sub${fSubs === 1 ? '' : 's'})</span>`
            : fSessions.length > 0
              ? '<span class="badge badge-warn">Session Idle</span>'
              : '<span class="badge badge-warn">Disconnected</span>';
        return `
      <div class="fabric-row">
        <div>
          <strong>${escapeHtml(f.vendorName)}${f.label ? ` — ${escapeHtml(f.label)}` : ''}</strong>
          <div class="device-meta">Fabric #${f.fabricIndex} · Node ${escapeHtml(f.nodeId)} · Vendor 0x${f.rootVendorId.toString(16).toUpperCase()}</div>
          ${peers ? `<div class="device-meta">Hub peer: <code>${escapeHtml(peers)}</code></div>` : ''}
        </div>
        ${badgeHtml}
      </div>`;
      })
      .join('');
  }

  const telSubs = $('tel-matter-subs');
  if (telSubs) {
    telSubs.textContent = `${activeSubs} (${activeSess} session${activeSess === 1 ? '' : 's'})`;
    $('tel-matter-last-seen').textContent = formatTime(matter.lastControllerSeenAt);
    $('tel-matter-mdns').textContent = matter.lastMdnsAnnounceAt
      ? `${formatTime(matter.lastMdnsAnnounceAt)} (#${matter.mdnsAnnounceCount || 1})`
      : '—';
    $('tel-matter-ttl').textContent = matter.mdnsTtlPatched ? '255 (RFC 6762 ✓)' : 'Default (1)';
  }

  // Network IPs
  const allIps = [...(status.network?.ipv4 || []), ...(status.network?.ipv6 || [])];
  $('network-ips').innerHTML = allIps.length
    ? allIps.map((ip) => `<span class="chip">${escapeHtml(ip)}</span>`).join('')
    : '<span class="muted">No external interfaces detected</span>';

  // Hydrate forms once
  if (!state.sysapFormHydrated && status.config?.sysap) {
    const sc = status.config.sysap;
    $('input-sysap-host').value = sc.host || '';
    $('input-sysap-protocol').value = sc.protocol || 'http';
    $('input-sysap-port').value = sc.port || 80;
    $('input-sysap-username').value = sc.username || '';
    $('input-sysap-password').placeholder = sc.hasPassword
      ? '•••••••• (saved — leave blank to keep)'
      : 'Enter Local API password';
    $('input-sysap-poll').value = sc.pollFallbackSeconds || 300;
    $('input-sysap-tls').checked = Boolean(sc.rejectUnauthorized);
    state.sysapFormHydrated = true;
  }

  if (!state.matterFormHydrated && status.config?.matter) {
    $('input-matter-name').value = status.config.matter.bridgeName || 'free@home Matter Bridge';
    $('input-matter-port').value = status.config.matter.port || 5540;
    state.matterFormHydrated = true;
  }

  // Telemetry
  $('tel-sysap-name').textContent = sysap.sysapName || '—';
  $('tel-sysap-uuid').textContent = sysap.sysapUuid || '—';
  $('tel-ws').textContent = sysap.wsConnected ? 'Connected' : 'Disconnected';
  $('tel-last-disc').textContent = formatTime(sysap.lastDiscoveryAt);
  $('tel-last-ws').textContent = formatTime(sysap.lastWsMessageAt);
  $('tel-last-err').textContent = sysap.lastError || 'None';

  // Log level select
  if (status.logLevel) {
    $('log-server-level').value = status.logLevel;
  }
}

function formatManualCode(code) {
  if (!code) return '—';
  const digits = code.replace(/\D/g, '');
  if (digits.length === 11) {
    return `${digits.slice(0, 4)}-${digits.slice(4, 7)}-${digits.slice(7)}`;
  }
  return code;
}

function formatTime(iso) {
  if (!iso) return '—';
  try {
    return new Date(iso).toLocaleTimeString();
  } catch {
    return iso;
  }
}

// Devices
function renderRoomFilter() {
  const select = $('filter-room');
  const prev = select.value;
  const unassignedCount = state.devices.filter(
    (d) => !d.effectiveRoom && (d.category !== 'non_actuator' || d.effectiveType !== 'excluded'),
  ).length;
  let html = '<option value="">All Rooms</option>';
  if (unassignedCount > 0) {
    html += `<option value="__unassigned__">Unassigned / No Room (${unassignedCount})</option>`;
  }
  html += state.rooms.map((r) => `<option value="${escapeHtml(r)}">${escapeHtml(r)}</option>`).join('');
  select.innerHTML = html;
  if (prev === '__unassigned__' && unassignedCount > 0) {
    select.value = prev;
  } else if (state.rooms.includes(prev)) {
    select.value = prev;
  }

  const unassignedBtn = $('btn-select-unassigned');
  const visibleUnassigned = state.devices.filter(
    (d) => !d.effectiveRoom && d.category !== 'non_actuator' && d.effectiveType !== 'excluded',
  ).length;
  unassignedBtn.classList.toggle('hidden', visibleUnassigned === 0);
  if (visibleUnassigned > 0) {
    unassignedBtn.textContent = `Select unassigned (${visibleUnassigned})`;
  }

  const datalist = $('rooms-datalist');
  if (datalist) {
    datalist.innerHTML = state.rooms.map((r) => `<option value="${escapeHtml(r)}"></option>`).join('');
  }
}

function updateBatchBar() {
  const count = state.selectedKeys.size;
  $('batch-count').textContent = String(count);
  $('batch-bar').classList.toggle('hidden', count === 0);
}

function isDeviceOffline(dev) {
  return Boolean(dev?.unresponsive || dev?.defect || dev?.reachable === false);
}

function isDeviceActive(dev) {
  if (isDeviceOffline(dev)) return false;
  const s = dev.state || {};
  switch (dev.effectiveType) {
    case 'light':
    case 'dimmable_light':
    case 'outlet':
    case 'switch':
    case 'pump':
    case 'fan':
      return s.on !== undefined ? Boolean(s.on) : (s.brightness ?? 0) > 0;
    case 'contact_sensor':
      return Boolean(s.contactOpen);
    case 'occupancy_sensor':
      return Boolean(s.motionDetected);
    case 'thermostat':
      return s.thermostatEnabled !== false;
    default:
      return false;
  }
}

function buildDeviceControlsHtml(dev) {
  const s = dev.state || {};
  const keyAttr = escapeHtml(dev.key);
  const t = dev.effectiveType;

  if (t === 'excluded') {
    return `<span class="muted">Hidden from Matter (${escapeHtml(dev.reason)})</span>`;
  }

  if (isDeviceOffline(dev)) {
    const why = dev.defect ? 'Device reported defect' : 'Unresponsive / No Power (Matter: Not Reachable)';
    return `<span class="unresponsive-banner" title="${escapeHtml(why)}">⊘ ${escapeHtml(why)}</span>`;
  }

  if (t === 'light' || t === 'outlet' || t === 'switch' || t === 'pump') {
    const on = Boolean(s.on);
    return `
      <div class="control-group">
        <span class="state-readout">${on ? 'ON' : 'OFF'}</span>
      </div>
      <button class="toggle-btn ${on ? 'is-on' : ''}" data-action="toggle-onoff" data-key="${keyAttr}" data-on="${on}" aria-label="Toggle ${escapeHtml(dev.effectiveName)}"></button>
    `;
  }

  if (t === 'dimmable_light' || t === 'fan') {
    const on = s.on !== undefined ? Boolean(s.on) : (s.brightness ?? 0) > 0;
    const pct = on ? (s.brightness !== undefined ? s.brightness : 100) : (s.brightness ?? 0);
    const hasDim = Boolean(dev.bindings?.dimLevelInput);
    return `
      <div class="control-group">
        ${
          hasDim
            ? `<input type="range" class="control-slider" min="0" max="100" value="${pct}" data-action="slider-brightness" data-key="${keyAttr}" />
               <span class="state-readout">${pct}%</span>`
            : `<span class="state-readout">${on ? 'ON' : 'OFF'}</span>`
        }
      </div>
      <button class="toggle-btn ${on ? 'is-on' : ''}" data-action="toggle-onoff" data-key="${keyAttr}" data-on="${on}" aria-label="Toggle"></button>
    `;
  }

  if (t === 'window_covering') {
    const rawPos = s.position ?? 0;
    const pos = dev.override?.invertPosition ? 100 - rawPos : rawPos;
    return `
      <div class="control-group">
        <button class="btn btn-sm btn-secondary" data-action="blind-pos" data-key="${keyAttr}" data-val="0" title="Open">▲</button>
        <button class="btn btn-sm btn-secondary" data-action="blind-stop" data-key="${keyAttr}" title="Stop">■</button>
        <button class="btn btn-sm btn-secondary" data-action="blind-pos" data-key="${keyAttr}" data-val="100" title="Close">▼</button>
        <input type="range" class="control-slider" min="0" max="100" value="${pos}" data-action="slider-blind" data-key="${keyAttr}" />
        <span class="state-readout">${pos}%</span>
      </div>
    `;
  }

  if (t === 'thermostat') {
    const measured = s.measuredTemperature !== undefined ? `${s.measuredTemperature.toFixed(1)}°C` : '—';
    const target = s.targetTemperature !== undefined ? s.targetTemperature : 21.0;
    const enabled = s.thermostatEnabled !== false;
    return `
      <div class="control-group">
        <span class="badge badge-room">Now ${measured}</span>
        <button class="btn btn-sm btn-secondary" data-action="temp-step" data-key="${keyAttr}" data-val="${(target - 0.5).toFixed(1)}">−</button>
        <span class="state-readout">${target.toFixed(1)}°C</span>
        <button class="btn btn-sm btn-secondary" data-action="temp-step" data-key="${keyAttr}" data-val="${(target + 0.5).toFixed(1)}">+</button>
      </div>
      <button class="toggle-btn ${enabled ? 'is-on' : ''}" data-action="toggle-thermostat" data-key="${keyAttr}" data-on="${enabled}" title="Heating On/Off"></button>
    `;
  }

  if (t === 'contact_sensor') {
    const open = dev.override?.invertContact ? !s.contactOpen : Boolean(s.contactOpen);
    return `<span class="badge ${open ? 'badge-warn' : 'badge-ep'}">${open ? 'OPEN' : 'CLOSED'}</span>`;
  }

  if (t === 'temperature_sensor') {
    const val = s.measuredTemperature !== undefined ? `${s.measuredTemperature.toFixed(1)} °C` : '—';
    return `<span class="state-readout">${val}</span>`;
  }

  if (t === 'occupancy_sensor') {
    const occ = Boolean(s.motionDetected);
    return `<span class="badge ${occ ? 'badge-warn' : 'badge-off'}">${occ ? 'MOTION DETECTED' : 'CLEAR'}</span>`;
  }

  if (t === 'illuminance_sensor') {
    const val = s.illuminanceLux !== undefined ? `${Math.round(s.illuminanceLux)} lx` : '—';
    return `<span class="state-readout">${val}</span>`;
  }

  return `<span class="muted">—</span>`;
}

const EYE_SVG = '<svg viewBox="0 0 24 24" width="15" height="15" fill="none" stroke="currentColor" stroke-width="2"><path d="M2 12s3-7 10-7 10 7 10 7-3 7-10 7-10-7-10-7Z"/><circle cx="12" cy="12" r="3"/></svg>';
const EYE_OFF_SVG = '<svg viewBox="0 0 24 24" width="15" height="15" fill="none" stroke="currentColor" stroke-width="2"><path d="M9.88 9.88a3 3 0 1 0 4.24 4.24"/><path d="M10.73 5.08A10.43 10.43 0 0 1 12 5c7 0 10 7 10 7a13.16 13.16 0 0 1-1.67 2.68"/><path d="M6.61 6.61A13.526 13.526 0 0 0 2 12s3 7 10 7a9.74 9.74 0 0 0 5.39-1.61"/><line x1="2" x2="22" y1="2" y2="22"/></svg>';

function extractSeriesInfo(rawName) {
  const clean = String(rawName || '').trim();
  const match = clean.match(/^(.*?)[\s_-]+(?:#|nr\.?|no\.?)?(\d+)$/i);
  if (match && match[1].trim().length >= 3) {
    return {
      stem: match[1].trim().toLowerCase(),
      displayStem: match[1].trim(),
      hasNumber: true,
      num: Number.parseInt(match[2], 10),
    };
  }
  return {
    stem: clean.toLowerCase(),
    displayStem: clean,
    hasNumber: false,
    num: 0,
  };
}

function stemsMatch(stemA, stemB) {
  if (!stemA || !stemB || stemA.length < 3 || stemB.length < 3) return false;
  if (stemA === stemB) return true;
  if (stemA + 's' === stemB || stemB + 's' === stemA) return true;
  if (stemA + 'e' === stemB || stemB + 'e' === stemA) return true;
  if (stemA + 'en' === stemB || stemB + 'en' === stemA) return true;
  return false;
}

function buildDeviceClusters(devices, enableClustering) {
  if (!enableClustering) {
    return devices.map((dev) => ({
      id: `single:${dev.key}`,
      title: dev.effectiveName,
      room: dev.effectiveRoom || '',
      primary: dev,
      members: [dev],
      isCluster: false,
      isCustomGroup: false,
      source: 'single',
    }));
  }

  const assigned = new Set();
  const clusters = [];

  const finalizeCluster = (id, title, members, isCustomGroup, source) => {
    // Pick best primary: huegroup > un-numbered with room > un-numbered > first bridged > first
    const sorted = [...members].sort((a, b) => {
      const score = (d) => {
        let s = 0;
        if (d.deviceInterface === 'huegroup') s += 100;
        if (!extractSeriesInfo(d.effectiveName).hasNumber) s += 40;
        if (d.effectiveRoom) s += 20;
        if (d.bridged) s += 10;
        return s;
      };
      const diff = score(b) - score(a);
      if (diff !== 0) return diff;
      return a.effectiveName.localeCompare(b.effectiveName, undefined, { numeric: true });
    });
    const primary = sorted[0];
    const room = primary.effectiveRoom || sorted.find((m) => m.effectiveRoom)?.effectiveRoom || '';
    const hasParentGroup =
      primary.deviceInterface === 'huegroup' ||
      (!extractSeriesInfo(primary.effectiveName).hasNumber &&
        sorted.slice(1).some((m) => extractSeriesInfo(m.effectiveName).hasNumber));

    clusters.push({
      id,
      title: title || primary.effectiveName,
      room,
      primary,
      hasParentGroup,
      members: sorted,
      isCluster: sorted.length > 1,
      isCustomGroup,
      source,
    });
  };

  // 1. Explicit user-defined custom groups (always win)
  const customMap = new Map();
  for (const dev of devices) {
    if (dev.effectiveGroup && !dev.isUngrouped) {
      const norm = dev.effectiveGroup.trim().toLowerCase();
      if (!customMap.has(norm)) customMap.set(norm, { title: dev.effectiveGroup.trim(), members: [] });
      customMap.get(norm).members.push(dev);
      assigned.add(dev.key);
    }
  }
  for (const [norm, grp] of customMap.entries()) {
    finalizeCluster(`custom:${norm}`, grp.title, grp.members, true, 'custom');
  }

  // 2. Multi-channel physical devices sharing the same serial AND deviceDisplayName prefix (e.g. Weather station)
  const bySerial = new Map();
  for (const dev of devices) {
    if (assigned.has(dev.key) || dev.isUngrouped) continue;
    if (!bySerial.has(dev.serial)) bySerial.set(dev.serial, []);
    bySerial.get(dev.serial).push(dev);
  }
  for (const [serial, list] of bySerial.entries()) {
    if (list.length < 2) continue;
    const baseDevName = (list[0].deviceDisplayName || '').trim().toLowerCase();
    // Only merge channels of the same serial when channels share the physical device name (avoids merging unrelated MDRC breaker relays)
    const allShareDeviceName =
      baseDevName.length >= 3 &&
      !baseDevName.includes('mdrc') &&
      !baseDevName.includes('gang') &&
      list.every((d) => d.channelDisplayName.toLowerCase().startsWith(baseDevName));
    if (allShareDeviceName) {
      list.forEach((d) => assigned.add(d.key));
      finalizeCluster(`serial:${serial}`, list[0].deviceDisplayName, list, false, 'multi-channel');
    }
  }

  // 3. Detect multi-device virtual bridge prefixes generically (e.g., 8-char Hue bridge prefix)
  const prefixSerials = new Map();
  for (const dev of devices) {
    if (dev.serial && dev.serial.length >= 10) {
      const pfx = dev.serial.slice(0, 8);
      if (!prefixSerials.has(pfx)) prefixSerials.set(pfx, new Set());
      prefixSerials.get(pfx).add(dev.serial);
    }
  }
  const virtualPrefixes = new Set(
    Array.from(prefixSerials.entries())
      .filter(([, s]) => s.size >= 2)
      .map(([pfx]) => pfx),
  );

  // 4. Sibling / Hue group + sub-entity series clustering
  const remaining = devices.filter((d) => !assigned.has(d.key) && !d.isUngrouped);
  // Seed buckets from numbered series or huegroups
  const remainingUsed = new Set();

  // Normalize interface family so e.g. Hue bulbs ('hue') cluster with Hue groups ('huegroup'),
  // but NEVER auto-cluster across unrelated ecosystems (e.g. 'hue' vs 'vdev:homeconnect-connector').
  const ifaceFamily = (d) => {
    const raw = (d.deviceInterface || '').trim().toLowerCase();
    if (raw === 'hue' || raw === 'huegroup') return 'hue';
    return raw || 'unknown';
  };

  // Group by compatible interface family AND (same virtual bridge prefix OR same non-empty room)
  const sameScope = (a, b) => {
    if (ifaceFamily(a) !== ifaceFamily(b)) return false;
    const pfxA = a.serial?.length >= 10 ? a.serial.slice(0, 8) : '';
    const pfxB = b.serial?.length >= 10 ? b.serial.slice(0, 8) : '';
    if (pfxA && pfxA === pfxB && virtualPrefixes.has(pfxA)) return true;
    if (a.effectiveRoom && a.effectiveRoom === b.effectiveRoom) return true;
    return false;
  };

  // First attach hue/sibling numbered bulbs to matching huegroup / un-numbered parent
  for (const parent of remaining) {
    if (remainingUsed.has(parent.key)) continue;
    const pInfo = extractSeriesInfo(parent.effectiveName);
    if (pInfo.hasNumber || pInfo.stem.length < 3) continue;

    const kids = remaining.filter((cand) => {
      if (cand.key === parent.key || remainingUsed.has(cand.key)) return false;
      if (!sameScope(parent, cand)) return false;
      const cInfo = extractSeriesInfo(cand.effectiveName);
      if (stemsMatch(pInfo.stem, cInfo.stem)) return true;
      // Match Hue group multi-word title (e.g. "Kitchen Hood" + "Kitchen Hood 1", "Kitchen Hood 2")
      if (
        parent.deviceInterface === 'huegroup' &&
        cand.deviceInterface === 'hue' &&
        cInfo.hasNumber &&
        cInfo.stem.length >= 4 &&
        pInfo.stem.startsWith(`${cInfo.stem} `)
      ) {
        return true;
      }
      return false;
    });

    if (kids.length > 0) {
      const members = [parent, ...kids];
      members.forEach((m) => {
        remainingUsed.add(m.key);
        assigned.add(m.key);
      });
      finalizeCluster(`series:${parent.key}`, parent.effectiveName, members, false, 'auto-group');
    }
  }

  // Next cluster remaining numbered siblings (e.g. "Hallway 1..5", "Spot 1..3")
  for (const seed of remaining) {
    if (remainingUsed.has(seed.key)) continue;
    const sInfo = extractSeriesInfo(seed.effectiveName);
    if (!sInfo.hasNumber || sInfo.stem.length < 3) continue;

    const siblings = remaining.filter((cand) => {
      if (remainingUsed.has(cand.key)) return false;
      if (cand.key === seed.key) return true;
      if (!sameScope(seed, cand)) return false;
      const cInfo = extractSeriesInfo(cand.effectiveName);
      return stemsMatch(sInfo.stem, cInfo.stem);
    });

    if (siblings.length >= 2) {
      siblings.forEach((m) => {
        remainingUsed.add(m.key);
        assigned.add(m.key);
      });
      finalizeCluster(`series:${sInfo.stem}:${seed.serial.slice(0, 8)}`, sInfo.displayStem, siblings, false, 'auto-series');
    }
  }

  // 5. Everything left becomes a normal single device card
  for (const dev of devices) {
    if (assigned.has(dev.key)) continue;
    clusters.push({
      id: `single:${dev.key}`,
      title: dev.effectiveName,
      room: dev.effectiveRoom || '',
      primary: dev,
      hasParentGroup: false,
      members: [dev],
      isCluster: false,
      isCustomGroup: false,
      source: 'single',
    });
  }

  clusters.sort((a, b) => a.title.localeCompare(b.title, undefined, { numeric: true }));
  return clusters;
}

function renderSingleCardHtml(dev, insideRoomSection) {
  const offline = isDeviceOffline(dev);
  const active = !offline && isDeviceActive(dev);
  const excluded = dev.effectiveType === 'excluded';
  const selected = state.selectedKeys.has(dev.key);
  const icon = TYPE_ICONS[dev.effectiveType] || TYPE_ICONS.excluded;
  const optionsHtml = dev.allowedTypes
    .map((t) => {
      const autoTag = t === dev.detectedType ? ' (Auto)' : '';
      const sel = t === dev.effectiveType ? 'selected' : '';
      return `<option value="${t}" ${sel}>${escapeHtml(TYPE_LABELS[t] || t)}${autoTag}</option>`;
    })
    .join('');

  const canUnhide = excluded && dev.detectedType !== 'excluded';
  const hideBtnHtml = excluded
    ? canUnhide
      ? `<button class="btn btn-hide-toggle is-hidden-state" data-action="quick-unhide" data-key="${escapeHtml(dev.key)}" title="Unhide and restore to Matter">${EYE_SVG}</button>`
      : ''
    : `<button class="btn btn-hide-toggle" data-action="quick-hide" data-key="${escapeHtml(dev.key)}" title="Hide from Matter">${EYE_OFF_SVG}</button>`;

  const ifaceBadge =
    dev.deviceInterface === 'huegroup'
      ? '<span class="badge badge-custom">Hue Group</span>'
      : dev.deviceInterface === 'hue'
        ? '<span class="badge badge-room">Hue</span>'
        : '';

  const iconBadge =
    dev.selectedIconLabel && !dev.isReassigned && ['light', 'outlet', 'pump', 'fan', 'switch'].includes(dev.effectiveType)
      ? `<span class="badge badge-room" title="Synced from free@home icon 0x${escapeHtml(dev.selectedIcon)}">${escapeHtml(dev.selectedIconLabel)}</span>`
      : '';

  return `
    <article class="device-card type-${escapeHtml(dev.effectiveType)} ${active ? 'is-active' : ''} ${offline ? 'is-unresponsive' : ''} ${excluded ? 'is-excluded' : ''} ${selected ? 'is-selected' : ''}" data-card-key="${escapeHtml(dev.key)}">
      <div class="device-head">
        <div class="device-id-wrap">
          <label class="device-select-wrap" title="Select for batch action (Shift+Click for range)">
            <input type="checkbox" class="device-select-cb" data-action="select-card" data-key="${escapeHtml(dev.key)}" ${selected ? 'checked' : ''} />
          </label>
          <div class="device-icon">${icon}</div>
          <div style="min-width:0">
            <div class="device-name" title="${escapeHtml(dev.effectiveName)}">${escapeHtml(dev.effectiveName)}</div>
            <div class="device-meta">
              ${
                !insideRoomSection
                  ? dev.effectiveRoom
                    ? `<span class="badge badge-room">${escapeHtml(dev.effectiveRoom)}</span>`
                    : `<span class="badge badge-warn">Unassigned${dev.floorName ? ` · ${escapeHtml(dev.floorName)}` : ''}</span>`
                  : !dev.effectiveRoom && dev.floorName
                    ? `<span class="badge badge-room">${escapeHtml(dev.floorName)}</span>`
                    : ''
              }
              ${offline ? `<span class="badge badge-danger">${dev.defect ? 'Defect' : 'Unresponsive'}</span>` : ''}
              ${ifaceBadge}
              ${iconBadge}
              ${dev.bridged ? `<span class="badge badge-ep">EP #${dev.bridged.endpointNumber ?? '?'}</span>` : '<span class="badge badge-off">Hidden</span>'}
              ${dev.isCustomized ? '<span class="badge badge-custom">Custom</span>' : ''}
              <span>${escapeHtml(dev.serial)}/${escapeHtml(dev.channelId)}</span>
            </div>
          </div>
        </div>
        ${hideBtnHtml}
      </div>

      ${dev.override?.notes ? `<div class="device-note">${escapeHtml(dev.override.notes)}</div>` : ''}

      <div class="device-controls">
        ${buildDeviceControlsHtml(dev)}
      </div>

      <div class="device-footer">
        <select class="reassign-select" data-action="quick-reassign" data-key="${escapeHtml(dev.key)}" title="Reassign Matter device type">
          ${optionsHtml}
        </select>
        <button class="btn btn-sm btn-secondary" data-action="inspect" data-key="${escapeHtml(dev.key)}">Details</button>
      </div>
    </article>`;
}

function buildClusterSummaryControlsHtml(cluster) {
  const cid = escapeHtml(cluster.id);
  // If cluster has an explicit primary actuator group (like "Living Room Spots"), control it directly!
  if (cluster.hasParentGroup && cluster.primary.effectiveType !== 'excluded') {
    return buildDeviceControlsHtml(cluster.primary);
  }

  // Otherwise check if members are switchable/dimmable -> provide Master On/Off toggle
  const switchables = cluster.members.filter(
    (m) =>
      m.effectiveType !== 'excluded' &&
      !isDeviceOffline(m) &&
      ['light', 'dimmable_light', 'outlet', 'switch', 'pump', 'fan'].includes(m.effectiveType),
  );
  if (switchables.length > 0) {
    const anyOn = switchables.some((m) => isDeviceActive(m));
    const onCount = switchables.filter((m) => isDeviceActive(m)).length;
    return `
      <div class="control-group">
        <span class="state-readout">${anyOn ? `${onCount}/${switchables.length} ON` : 'ALL OFF'}</span>
      </div>
      <button class="toggle-btn ${anyOn ? 'is-on' : ''}" data-action="cluster-toggle" data-cluster-id="${cid}" data-on="${anyOn}" aria-label="Toggle all in ${escapeHtml(cluster.title)}"></button>
    `;
  }
  if (cluster.members.every((m) => isDeviceOffline(m))) {
    return `<span class="unresponsive-banner">⊘ All entities unresponsive / offline</span>`;
  }

  // Multi-sensor summary (e.g. Weather station)
  const parts = [];
  for (const m of cluster.members) {
    const s = m.state || {};
    if (m.effectiveType === 'temperature_sensor' && s.measuredTemperature !== undefined) {
      parts.push(`${s.measuredTemperature.toFixed(1)} °C`);
    } else if (m.effectiveType === 'illuminance_sensor' && s.illuminanceLux !== undefined) {
      parts.push(`${Math.round(s.illuminanceLux)} lx`);
    } else if (m.effectiveType === 'contact_sensor') {
      parts.push(s.contactOpen ? 'OPEN' : 'CLOSED');
    } else if (m.effectiveType === 'occupancy_sensor') {
      parts.push(s.motionDetected ? 'MOTION' : 'CLEAR');
    }
  }
  return `<span class="state-readout">${escapeHtml(parts.join(' · ') || `${cluster.members.length} entities`)}</span>`;
}

function renderClusterCardHtml(cluster, insideRoomSection) {
  const cid = escapeHtml(cluster.id);
  const expanded = state.expandedClusters.has(cluster.id);
  const memberKeys = cluster.members.map((m) => m.key);
  const selectedCount = memberKeys.filter((k) => state.selectedKeys.has(k)).length;
  const allSelected = selectedCount === memberKeys.length && memberKeys.length > 0;
  const bridgedCount = cluster.members.filter((m) => Boolean(m.bridged)).length;
  const offlineCount = cluster.members.filter((m) => isDeviceOffline(m)).length;
  const allOffline = offlineCount === cluster.members.length && cluster.members.length > 0;
  const allExcluded = cluster.members.every((m) => m.effectiveType === 'excluded');
  const active = !allOffline && cluster.members.some((m) => isDeviceActive(m));
  const primaryType = cluster.primary.effectiveType;
  const icon = TYPE_ICONS[primaryType] || TYPE_ICONS.light;

  const subMembers = cluster.hasParentGroup ? cluster.members.slice(1) : [];
  const activeSubKeys = subMembers.filter((m) => m.effectiveType !== 'excluded').map((m) => m.key);

  const entityRowsHtml = cluster.members
    .map((m, idx) => {
      const mSelected = state.selectedKeys.has(m.key);
      const mExcluded = m.effectiveType === 'excluded';
      const mOffline = isDeviceOffline(m);
      const isPrimary = idx === 0 && cluster.hasParentGroup;
      const optionsHtml = m.allowedTypes
        .map((t) => {
          const autoTag = t === m.detectedType ? ' (Auto)' : '';
          const sel = t === m.effectiveType ? 'selected' : '';
          return `<option value="${t}" ${sel}>${escapeHtml(TYPE_LABELS[t] || t)}${autoTag}</option>`;
        })
        .join('');
      const canUnhide = mExcluded && m.detectedType !== 'excluded';
      const hideBtn = mExcluded
        ? canUnhide
          ? `<button class="btn btn-hide-toggle is-hidden-state" data-action="quick-unhide" data-key="${escapeHtml(m.key)}" title="Unhide">${EYE_SVG}</button>`
          : ''
        : `<button class="btn btn-hide-toggle" data-action="quick-hide" data-key="${escapeHtml(m.key)}" title="Hide from Matter">${EYE_OFF_SVG}</button>`;

      return `
        <div class="cluster-entity-row ${isPrimary ? 'is-primary' : ''} ${mOffline ? 'is-unresponsive' : ''} ${mExcluded ? 'is-excluded' : ''} ${mSelected ? 'is-selected' : ''}">
          <div class="cluster-entity-top">
            <div class="cluster-entity-title">
              <input type="checkbox" class="device-select-cb" data-action="select-card" data-key="${escapeHtml(m.key)}" ${mSelected ? 'checked' : ''} />
              <span title="${escapeHtml(m.effectiveName)}">${escapeHtml(m.effectiveName)}</span>
              ${isPrimary ? '<span class="badge badge-custom">Primary</span>' : ''}
              ${mOffline ? `<span class="badge badge-danger">${m.defect ? 'Defect' : 'Offline'}</span>` : ''}
              ${m.bridged ? `<span class="badge badge-ep">EP #${m.bridged.endpointNumber ?? '?'}</span>` : '<span class="badge badge-off">Hidden</span>'}
            </div>
            <div style="display:flex;gap:5px;align-items:center">
              ${hideBtn}
              <button class="btn btn-sm btn-secondary" data-action="ungroup-one" data-key="${escapeHtml(m.key)}" title="Split this entity out into its own standalone card">Split</button>
              <button class="btn btn-sm btn-secondary" data-action="inspect" data-key="${escapeHtml(m.key)}">Details</button>
            </div>
          </div>
          <div class="device-controls">${buildDeviceControlsHtml(m)}</div>
          <div class="cluster-entity-bottom">
            <select class="reassign-select" data-action="quick-reassign" data-key="${escapeHtml(m.key)}">${optionsHtml}</select>
            <span class="device-meta">${escapeHtml(m.serial)}/${escapeHtml(m.channelId)}</span>
          </div>
        </div>`;
    })
    .join('');

  const clusterHideBtn = allExcluded
    ? `<button class="btn btn-hide-toggle is-hidden-state" data-action="cluster-unhide" data-cluster-id="${cid}" title="Unhide all entities in this cluster">${EYE_SVG}</button>`
    : `<button class="btn btn-hide-toggle" data-action="cluster-hide" data-cluster-id="${cid}" title="Hide all entities in this cluster">${EYE_OFF_SVG}</button>`;

  return `
    <article class="device-card device-cluster-card type-${escapeHtml(primaryType)} ${active ? 'is-active' : ''} ${allOffline ? 'is-unresponsive' : ''} ${allExcluded ? 'is-excluded' : ''} ${allSelected ? 'is-selected' : ''} ${expanded ? 'is-expanded' : ''}" data-cluster-id="${cid}">
      <div class="device-head">
        <div class="device-id-wrap">
          <label class="device-select-wrap" title="Select all ${cluster.members.length} entities in this device">
            <input type="checkbox" class="device-select-cb" data-action="select-cluster" data-cluster-id="${cid}" ${allSelected ? 'checked' : ''} />
          </label>
          <div class="device-icon">${icon}</div>
          <div style="min-width:0">
            <div class="device-name" title="${escapeHtml(cluster.title)}">${escapeHtml(cluster.title)}</div>
            <div class="device-meta">
              ${
                !insideRoomSection
                  ? cluster.room
                    ? `<span class="badge badge-room">${escapeHtml(cluster.room)}</span>`
                    : '<span class="badge badge-warn">Unassigned</span>'
                  : ''
              }
              ${offlineCount > 0 ? `<span class="badge badge-danger">${allOffline ? 'Offline' : `${offlineCount}/${cluster.members.length} offline`}</span>` : ''}
              <span class="badge badge-custom">${cluster.members.length} entities</span>
              <span class="badge ${bridgedCount > 0 ? 'badge-ep' : 'badge-off'}">${bridgedCount}/${cluster.members.length} bridged</span>
              ${cluster.isCustomGroup ? '<span class="badge badge-room">Custom Group</span>' : ''}
            </div>
          </div>
        </div>
        ${clusterHideBtn}
      </div>

      <div class="device-controls">
        ${buildClusterSummaryControlsHtml(cluster)}
      </div>

      <div class="device-footer">
        <button class="btn btn-sm btn-secondary cluster-expand-btn" data-action="toggle-cluster" data-cluster-id="${cid}">
          <span>${expanded ? 'Hide' : 'Show'} ${cluster.members.length} entities</span>
          <span class="chev">▾</span>
        </button>
        <div style="display:flex;gap:6px">
          ${
            activeSubKeys.length > 0
              ? `<button class="btn btn-sm btn-secondary" data-action="cluster-hide-subs" data-cluster-id="${cid}" title="Keep '${escapeHtml(cluster.primary.effectiveName)}' bridged and hide the ${activeSubKeys.length} individual sub-entities from Matter">Hide ${activeSubKeys.length} sub-spots</button>`
              : ''
          }
          <button class="btn btn-sm btn-secondary" data-action="cluster-ungroup" data-cluster-id="${cid}" title="Ungroup into standalone cards">Ungroup</button>
        </div>
      </div>

      <div class="cluster-drawer">
        <div class="cluster-drawer-head">
          <span>Click any entity to toggle, reassign Matter type, hide, split out, or inspect raw datapoints.</span>
          <button class="btn btn-sm btn-secondary" data-action="select-cluster-btn" data-cluster-id="${cid}">Select all ${cluster.members.length}</button>
        </div>
        <div class="cluster-entity-list">
          ${entityRowsHtml}
        </div>
      </div>
    </article>`;
}

const TYPE_SUBGROUPS = [
  { id: 'lights', label: 'Lights & Dimmers', icon: TYPE_ICONS.light, types: new Set(['light', 'dimmable_light']) },
  { id: 'power', label: 'Outlets, Switches & Appliances', icon: TYPE_ICONS.outlet, types: new Set(['outlet', 'switch', 'pump', 'fan']) },
  { id: 'covers', label: 'Blinds & Shutters', icon: TYPE_ICONS.window_covering, types: new Set(['window_covering']) },
  { id: 'climate', label: 'Climate & Heating', icon: TYPE_ICONS.thermostat, types: new Set(['thermostat']) },
  {
    id: 'sensors',
    label: 'Sensors',
    icon: TYPE_ICONS.temperature_sensor,
    types: new Set(['contact_sensor', 'temperature_sensor', 'occupancy_sensor', 'illuminance_sensor']),
  },
  { id: 'hidden', label: 'Hidden / Excluded', icon: TYPE_ICONS.excluded, types: new Set(['excluded']) },
];

function getClusterSubgroupId(cluster) {
  if (cluster.members.every((m) => m.effectiveType === 'excluded')) return 'hidden';
  const ref =
    cluster.primary.effectiveType !== 'excluded'
      ? cluster.primary
      : cluster.members.find((m) => m.effectiveType !== 'excluded') || cluster.primary;
  for (const sg of TYPE_SUBGROUPS) {
    if (sg.types.has(ref.effectiveType)) return sg.id;
  }
  return 'power';
}

function renderDevices() {
  const search = $('filter-search').value.trim().toLowerCase();
  const roomFilter = $('filter-room').value;
  const typeFilter = $('filter-type').value;
  const groupByRoom = $('filter-group-rooms').checked;
  const subgroupEl = $('filter-subgroup-type');
  const subgroupByType = Boolean(subgroupEl?.checked);
  if (subgroupEl) {
    subgroupEl.disabled = !groupByRoom;
    const wrap = $('wrap-subgroup-type');
    if (wrap) wrap.style.opacity = groupByRoom ? '1' : '0.45';
  }
  const clusterDevices = $('filter-cluster-devices').checked;
  const showHidden = $('filter-show-hidden').checked;
  const showAll = $('filter-show-all').checked;

  const hiddenActuatorCount = state.devices.filter(
    (d) => d.category !== 'non_actuator' && d.effectiveType === 'excluded',
  ).length;
  $('label-show-hidden').textContent = `Show hidden (${hiddenActuatorCount})`;

  // Step 1: Visibility filtering (before clustering, so hidden sub-entities respect "Show hidden")
  const visibleDevices = state.devices.filter((dev) => {
    if (!showAll && dev.category === 'non_actuator' && dev.effectiveType === 'excluded') {
      return false;
    }
    if (!showHidden && typeFilter !== 'excluded' && dev.effectiveType === 'excluded') {
      return false;
    }
    if (typeFilter && dev.effectiveType !== typeFilter) return false;
    return true;
  });

  // Step 2: Build clusters (so Hue sub-spots inherit their parent's room!)
  const allClusters = buildDeviceClusters(visibleDevices, clusterDevices);

  // Step 3: Filter clusters by Room and Search
  const filteredClusters = allClusters.filter((cluster) => {
    if (roomFilter === '__unassigned__') {
      if (cluster.room) return false;
    } else if (roomFilter && cluster.room !== roomFilter) {
      return false;
    }
    if (search) {
      const hay = [
        cluster.title,
        cluster.room,
        ...cluster.members.map(
          (d) =>
            `${d.effectiveName} ${d.defaultName} ${d.effectiveRoom} ${d.serial} ${d.channelId} ${d.functionName} ${d.functionId} ${d.override?.notes || ''}`,
        ),
      ]
        .join(' ')
        .toLowerCase();
      if (!hay.includes(search)) return false;
    }
    return true;
  });

  state.clustersById.clear();
  state.roomKeysMap.clear();
  state.subgroupKeysMap.clear();
  const flatVisibleKeys = [];
  for (const c of filteredClusters) {
    state.clustersById.set(c.id, c);
    for (const m of c.members) flatVisibleKeys.push(m.key);
  }
  state.lastVisibleKeys = flatVisibleKeys;

  const existingSet = new Set(state.devices.map((d) => d.key));
  for (const k of Array.from(state.selectedKeys)) {
    if (!existingSet.has(k)) state.selectedKeys.delete(k);
  }
  updateBatchBar();

  const container = $('devices-container');
  const empty = $('devices-empty');

  if (filteredClusters.length === 0) {
    container.innerHTML = '';
    empty.classList.remove('hidden');
    if (state.devices.length === 0) {
      $('devices-empty-title').textContent = 'No devices discovered yet';
      $('devices-empty-desc').textContent = 'Configure your SysAP 2.0 Local API connection to automatically load all free@home channels.';
    } else if (hiddenActuatorCount > 0 && !showHidden) {
      $('devices-empty-title').textContent = 'No visible devices match your filters';
      $('devices-empty-desc').textContent = `${hiddenActuatorCount} hidden device(s) are currently excluded. Enable "Show hidden" to view or restore them.`;
    } else {
      $('devices-empty-title').textContent = 'No channels match your filters';
      $('devices-empty-desc').textContent = 'Try clearing the search query or enabling "Show wall buttons & auxiliary".';
    }
    return;
  }

  empty.classList.add('hidden');

  if (!groupByRoom) {
    container.innerHTML = `<div class="devices-grid">${filteredClusters
      .map((c) => (c.isCluster ? renderClusterCardHtml(c, false) : renderSingleCardHtml(c.primary, false)))
      .join('')}</div>`;
    return;
  }

  // Group clusters into collapsible Room sections (named rooms sorted A-Z, Unassigned last)
  const byRoom = new Map();
  for (const c of filteredClusters) {
    const rKey = c.room || '__unassigned__';
    if (!byRoom.has(rKey)) byRoom.set(rKey, []);
    byRoom.get(rKey).push(c);
  }
  const sortedRoomKeys = Array.from(byRoom.keys()).sort((a, b) => {
    if (a === '__unassigned__') return 1;
    if (b === '__unassigned__') return -1;
    return a.localeCompare(b);
  });

  container.innerHTML = sortedRoomKeys
    .map((rKey) => {
      const roomClusters = byRoom.get(rKey);
      const isUnassigned = rKey === '__unassigned__';
      const label = isUnassigned ? 'Unassigned / No Room' : rKey;
      const roomKeys = roomClusters.flatMap((c) => c.members.map((m) => m.key));
      state.roomKeysMap.set(rKey, roomKeys);
      const roomSelectedAll = roomKeys.length > 0 && roomKeys.every((k) => state.selectedKeys.has(k));
      const collapsed = state.collapsedRooms.has(rKey);
      const activeCount = roomClusters.reduce(
        (acc, c) => acc + c.members.filter((m) => isDeviceActive(m)).length,
        0,
      );
      const offlineCount = roomClusters.reduce(
        (acc, c) => acc + c.members.filter((m) => isDeviceOffline(m)).length,
        0,
      );
      const bridgedInRoom = roomClusters.reduce(
        (acc, c) => acc + c.members.filter((m) => Boolean(m.bridged)).length,
        0,
      );

      let roomBodyHtml;
      if (subgroupByType) {
        const bySubgroup = new Map();
        for (const c of roomClusters) {
          const sgId = getClusterSubgroupId(c);
          if (!bySubgroup.has(sgId)) bySubgroup.set(sgId, []);
          bySubgroup.get(sgId).push(c);
        }
        const subgroupBlocks = TYPE_SUBGROUPS.filter((sg) => bySubgroup.has(sg.id))
          .map((sg) => {
            const sgClusters = bySubgroup.get(sg.id);
            const sgKey = `${rKey}::${sg.id}`;
            const sgKeys = sgClusters.flatMap((c) => c.members.map((m) => m.key));
            state.subgroupKeysMap.set(sgKey, sgKeys);
            const sgSelectedAll = sgKeys.length > 0 && sgKeys.every((k) => state.selectedKeys.has(k));
            const sgCollapsed = state.collapsedSubgroups.has(sgKey);
            const sgActive = sgClusters.reduce(
              (acc, c) => acc + c.members.filter((m) => isDeviceActive(m)).length,
              0,
            );
            const sgOffline = sgClusters.reduce(
              (acc, c) => acc + c.members.filter((m) => isDeviceOffline(m)).length,
              0,
            );
            const sgCardsHtml = sgClusters
              .map((c) => (c.isCluster ? renderClusterCardHtml(c, true) : renderSingleCardHtml(c.primary, true)))
              .join('');

            return `
              <div class="type-subgroup ${sgCollapsed ? 'is-collapsed' : ''}" data-subgroup-key="${escapeHtml(sgKey)}">
                <div class="type-subgroup-head">
                  <div class="type-subgroup-left">
                    <input type="checkbox" class="device-select-cb" data-action="select-subgroup" data-subgroup-key="${escapeHtml(sgKey)}" ${sgSelectedAll ? 'checked' : ''} title="Select all ${sgKeys.length} entities in ${escapeHtml(sg.label)}" />
                    <button class="type-subgroup-btn" data-action="toggle-subgroup" data-subgroup-key="${escapeHtml(sgKey)}">
                      <span class="chev">▾</span>
                      <span class="type-subgroup-icon">${sg.icon}</span>
                      <span>${escapeHtml(sg.label)}</span>
                    </button>
                  </div>
                  <div class="room-header-meta">
                    <span class="badge badge-room">${sgClusters.length}</span>
                    ${sgActive > 0 ? `<span class="badge badge-warn">${sgActive} active</span>` : ''}
                    ${sgOffline > 0 ? `<span class="badge badge-danger">${sgOffline} offline</span>` : ''}
                  </div>
                </div>
                <div class="devices-grid">${sgCardsHtml}</div>
              </div>`;
          })
          .join('');
        roomBodyHtml = `<div class="room-subgroups">${subgroupBlocks}</div>`;
      } else {
        const cardsHtml = roomClusters
          .map((c) => (c.isCluster ? renderClusterCardHtml(c, true) : renderSingleCardHtml(c.primary, true)))
          .join('');
        roomBodyHtml = `<div class="devices-grid">${cardsHtml}</div>`;
      }

      return `
        <section class="room-section ${isUnassigned ? 'is-unassigned' : ''} ${collapsed ? 'is-collapsed' : ''}" data-room-key="${escapeHtml(rKey)}">
          <div class="room-header">
            <div class="room-header-left">
              <input type="checkbox" class="device-select-cb" data-action="select-room" data-room-key="${escapeHtml(rKey)}" ${roomSelectedAll ? 'checked' : ''} title="Select all ${roomKeys.length} entities in ${escapeHtml(label)}" />
              <button class="room-toggle-btn" data-action="toggle-room" data-room-key="${escapeHtml(rKey)}">
                <span class="chev">▾</span>
                <span>${escapeHtml(label)}</span>
              </button>
            </div>
            <div class="room-header-meta">
              <span class="badge badge-room">${roomClusters.length} device${roomClusters.length === 1 ? '' : 's'} · ${roomKeys.length} entit${roomKeys.length === 1 ? 'y' : 'ies'}</span>
              <span class="badge ${bridgedInRoom > 0 ? 'badge-ep' : 'badge-off'}">${bridgedInRoom} bridged</span>
              ${activeCount > 0 ? `<span class="badge badge-warn">${activeCount} active</span>` : ''}
              ${offlineCount > 0 ? `<span class="badge badge-danger">${offlineCount} offline</span>` : ''}
              ${
                bridgedInRoom > 0
                  ? `<button class="btn btn-sm btn-secondary" data-action="hide-room" data-room-key="${escapeHtml(rKey)}" title="Hide all visible devices in ${escapeHtml(label)} from Matter">Hide room</button>`
                  : ''
              }
            </div>
          </div>
          ${roomBodyHtml}
        </section>`;
    })
    .join('');
}

// Device interactions (delegated)
async function runBatchAction(channelKeys, action, extra = {}) {
  if (!channelKeys.length) return;
  const res = await api('/api/devices/overrides/batch', {
    method: 'POST',
    body: JSON.stringify({ channelKeys, action, ...extra }),
  });
  state.devices = res.devices;
  state.rooms = Array.from(new Set(state.devices.map((d) => d.effectiveRoom).filter(Boolean))).sort();
  state.selectedKeys.clear();
  state.lastCheckedKey = null;
  renderRoomFilter();
  renderDevices();
  floorplan?.render();
  const skipNote = res.skipped?.length ? ` (${res.skipped.length} incompatible skipped)` : '';
  if (action === 'hide') {
    toast(`Hidden ${res.updatedCount} device${res.updatedCount === 1 ? '' : 's'} from Matter`, 'ok');
  } else if (action === 'unhide') {
    toast(`Restored ${res.updatedCount} device${res.updatedCount === 1 ? '' : 's'} to Matter`, 'ok');
  } else if (action === 'reassign') {
    toast(`Reassigned ${res.updatedCount} device${res.updatedCount === 1 ? '' : 's'} → ${TYPE_LABELS[extra.matterType] || extra.matterType}${skipNote}`, 'ok');
  } else if (action === 'setRoom') {
    toast(
      extra.customRoom
        ? `Moved ${res.updatedCount} device${res.updatedCount === 1 ? '' : 's'} to "${extra.customRoom}"`
        : `Reset room override on ${res.updatedCount} device${res.updatedCount === 1 ? '' : 's'}`,
      'ok',
    );
  } else if (action === 'setGroup') {
    toast(`Grouped ${res.updatedCount} entities into "${extra.customGroup}"`, 'ok');
  } else if (action === 'ungroup') {
    toast(`Ungrouped ${res.updatedCount} entit${res.updatedCount === 1 ? 'y' : 'ies'} into standalone cards`, 'info');
  } else {
    toast(`Updated ${res.updatedCount} device${res.updatedCount === 1 ? '' : 's'}`, 'ok');
  }
}

function initDeviceEvents() {
  const container = $('devices-container');

  container.addEventListener('click', async (e) => {
    const roomCb = e.target.closest('input[data-action="select-room"]');
    if (roomCb) {
      const rKey = roomCb.dataset.roomKey;
      const keys = state.roomKeysMap.get(rKey) || [];
      keys.forEach((k) => {
        if (roomCb.checked) state.selectedKeys.add(k);
        else state.selectedKeys.delete(k);
      });
      renderDevices();
      return;
    }

    const subgroupCb = e.target.closest('input[data-action="select-subgroup"]');
    if (subgroupCb) {
      const sgKey = subgroupCb.dataset.subgroupKey;
      const keys = state.subgroupKeysMap.get(sgKey) || [];
      keys.forEach((k) => {
        if (subgroupCb.checked) state.selectedKeys.add(k);
        else state.selectedKeys.delete(k);
      });
      renderDevices();
      return;
    }

    const clusterCb = e.target.closest('input[data-action="select-cluster"]');
    if (clusterCb) {
      const cluster = state.clustersById.get(clusterCb.dataset.clusterId);
      if (cluster) {
        cluster.members.forEach((m) => {
          if (clusterCb.checked) state.selectedKeys.add(m.key);
          else state.selectedKeys.delete(m.key);
        });
        renderDevices();
      }
      return;
    }

    const cb = e.target.closest('input[data-action="select-card"]');
    if (cb) {
      const key = cb.dataset.key;
      const checked = cb.checked;
      if (e.shiftKey && state.lastCheckedKey && state.lastVisibleKeys.includes(state.lastCheckedKey)) {
        const a = state.lastVisibleKeys.indexOf(state.lastCheckedKey);
        const b = state.lastVisibleKeys.indexOf(key);
        if (a !== -1 && b !== -1) {
          const [start, end] = a < b ? [a, b] : [b, a];
          for (let i = start; i <= end; i++) {
            if (checked) state.selectedKeys.add(state.lastVisibleKeys[i]);
            else state.selectedKeys.delete(state.lastVisibleKeys[i]);
          }
          renderDevices();
          return;
        }
      }
      if (checked) state.selectedKeys.add(key);
      else state.selectedKeys.delete(key);
      state.lastCheckedKey = key;
      const card = cb.closest('.device-card, .cluster-entity-row');
      if (card) card.classList.toggle('is-selected', checked);
      updateBatchBar();
      return;
    }

    const btn = e.target.closest('[data-action]');
    if (!btn) return;
    const action = btn.dataset.action;

    // Room & cluster-level actions
    try {
      if (action === 'toggle-room') {
        const rKey = btn.dataset.roomKey;
        if (state.collapsedRooms.has(rKey)) state.collapsedRooms.delete(rKey);
        else state.collapsedRooms.add(rKey);
        renderDevices();
        return;
      }
      if (action === 'toggle-subgroup') {
        const sgKey = btn.dataset.subgroupKey;
        if (state.collapsedSubgroups.has(sgKey)) state.collapsedSubgroups.delete(sgKey);
        else state.collapsedSubgroups.add(sgKey);
        renderDevices();
        return;
      }
      if (action === 'hide-room') {
        const keys = state.roomKeysMap.get(btn.dataset.roomKey) || [];
        if (keys.length) await runBatchAction(keys, 'hide');
        return;
      }
      if (action === 'toggle-cluster') {
        const cid = btn.dataset.clusterId;
        if (state.expandedClusters.has(cid)) state.expandedClusters.delete(cid);
        else state.expandedClusters.add(cid);
        renderDevices();
        return;
      }
      if (action === 'select-cluster-btn') {
        const cluster = state.clustersById.get(btn.dataset.clusterId);
        if (cluster) {
          cluster.members.forEach((m) => state.selectedKeys.add(m.key));
          renderDevices();
        }
        return;
      }
      if (action === 'cluster-hide') {
        const cluster = state.clustersById.get(btn.dataset.clusterId);
        if (cluster) await runBatchAction(cluster.members.map((m) => m.key), 'hide');
        return;
      }
      if (action === 'cluster-unhide') {
        const cluster = state.clustersById.get(btn.dataset.clusterId);
        if (cluster) await runBatchAction(cluster.members.map((m) => m.key), 'unhide');
        return;
      }
      if (action === 'cluster-hide-subs') {
        const cluster = state.clustersById.get(btn.dataset.clusterId);
        if (cluster && cluster.hasParentGroup) {
          const subKeys = cluster.members.slice(1).map((m) => m.key);
          await runBatchAction(subKeys, 'hide');
        }
        return;
      }
      if (action === 'cluster-ungroup') {
        const cluster = state.clustersById.get(btn.dataset.clusterId);
        if (cluster) {
          state.expandedClusters.delete(cluster.id);
          await runBatchAction(cluster.members.map((m) => m.key), 'ungroup');
        }
        return;
      }
      if (action === 'cluster-toggle') {
        const cluster = state.clustersById.get(btn.dataset.clusterId);
        if (cluster) {
          const nextOn = btn.dataset.on !== 'true';
          const targets = cluster.members.filter(
            (m) =>
              m.effectiveType !== 'excluded' &&
              !isDeviceOffline(m) &&
              ['light', 'dimmable_light', 'outlet', 'switch', 'pump', 'fan'].includes(m.effectiveType),
          );
          if (!targets.length) {
            toast(`All entities in "${cluster.title}" are currently unresponsive / offline`, 'err');
            return;
          }
          await Promise.all(
            targets.map((m) =>
              api('/api/devices/command', {
                method: 'POST',
                body: JSON.stringify({ channelKey: m.key, action: 'onOff', value: nextOn }),
              }),
            ),
          );
        }
        return;
      }
    } catch (err) {
      toast(err.message, 'err');
      return;
    }

    const key = btn.dataset.key;
    const dev = state.devices.find((d) => d.key === key);
    if (!dev) return;

    try {
      if (action === 'quick-hide') {
        await runBatchAction([key], 'hide');
      } else if (action === 'quick-unhide') {
        await runBatchAction([key], 'unhide');
      } else if (action === 'ungroup-one') {
        await runBatchAction([key], 'ungroup');
      } else if (action === 'toggle-onoff') {
        const nextOn = btn.dataset.on !== 'true';
        await api('/api/devices/command', {
          method: 'POST',
          body: JSON.stringify({ channelKey: key, action: 'onOff', value: nextOn }),
        });
      } else if (action === 'blind-pos') {
        const uiVal = Number(btn.dataset.val);
        const fahVal = dev.override?.invertPosition ? 100 - uiVal : uiVal;
        await api('/api/devices/command', {
          method: 'POST',
          body: JSON.stringify({ channelKey: key, action: 'blindPosition', value: fahVal }),
        });
      } else if (action === 'blind-stop') {
        await api('/api/devices/command', {
          method: 'POST',
          body: JSON.stringify({ channelKey: key, action: 'stopBlind' }),
        });
      } else if (action === 'temp-step') {
        await api('/api/devices/command', {
          method: 'POST',
          body: JSON.stringify({ channelKey: key, action: 'thermostatSetpoint', value: Number(btn.dataset.val) }),
        });
      } else if (action === 'toggle-thermostat') {
        const nextOn = btn.dataset.on !== 'true';
        await api('/api/devices/command', {
          method: 'POST',
          body: JSON.stringify({ channelKey: key, action: 'thermostatEnabled', value: nextOn }),
        });
      } else if (action === 'inspect') {
        openDeviceModal(dev);
      }
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  container.addEventListener('change', async (e) => {
    const el = e.target.closest('[data-action]');
    if (!el) return;
    const action = el.dataset.action;
    const key = el.dataset.key;
    const dev = state.devices.find((d) => d.key === key);
    if (!dev) return;

    try {
      if (action === 'quick-reassign') {
        const newType = el.value;
        const nextOverride = { ...(dev.override || {}) };
        if (newType === dev.detectedType) {
          delete nextOverride.matterType;
        } else {
          nextOverride.matterType = newType;
        }
        const hasAny = Object.keys(nextOverride).length > 0;
        const res = await api('/api/devices/override', {
          method: 'POST',
          body: JSON.stringify({ channelKey: key, override: hasAny ? nextOverride : null }),
        });
        state.devices = res.devices;
        state.rooms = Array.from(new Set(state.devices.map((d) => d.effectiveRoom).filter(Boolean))).sort();
        renderRoomFilter();
        renderDevices();
        floorplan?.render();
        toast(`Reassigned "${dev.effectiveName}" → ${TYPE_LABELS[newType] || newType}`, 'ok');
      } else if (action === 'slider-brightness') {
        await api('/api/devices/command', {
          method: 'POST',
          body: JSON.stringify({ channelKey: key, action: 'brightness', value: Number(el.value) }),
        });
      } else if (action === 'slider-blind') {
        const uiVal = Number(el.value);
        const fahVal = dev.override?.invertPosition ? 100 - uiVal : uiVal;
        await api('/api/devices/command', {
          method: 'POST',
          body: JSON.stringify({ channelKey: key, action: 'blindPosition', value: fahVal }),
        });
      }
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  [
    'filter-search',
    'filter-room',
    'filter-type',
    'filter-group-rooms',
    'filter-subgroup-type',
    'filter-cluster-devices',
    'filter-show-hidden',
    'filter-show-all',
  ].forEach((id) => {
    $(id).addEventListener('input', renderDevices);
    $(id).addEventListener('change', renderDevices);
  });

  $('btn-select-visible').addEventListener('click', () => {
    const allSelected =
      state.lastVisibleKeys.length > 0 && state.lastVisibleKeys.every((k) => state.selectedKeys.has(k));
    if (allSelected) {
      state.lastVisibleKeys.forEach((k) => state.selectedKeys.delete(k));
    } else {
      state.lastVisibleKeys.forEach((k) => state.selectedKeys.add(k));
    }
    renderDevices();
  });

  $('btn-select-unassigned').addEventListener('click', () => {
    const keys = state.devices
      .filter((d) => !d.effectiveRoom && d.category !== 'non_actuator' && d.effectiveType !== 'excluded')
      .map((d) => d.key);
    keys.forEach((k) => state.selectedKeys.add(k));
    if (keys.length) {
      $('filter-room').value = '__unassigned__';
      renderDevices();
      toast(`Selected ${keys.length} unassigned device${keys.length === 1 ? '' : 's'} — click "Hide from Matter" to exclude them`, 'info');
    }
  });

  $('btn-batch-hide').addEventListener('click', async () => {
    try {
      await runBatchAction(Array.from(state.selectedKeys), 'hide');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-batch-unhide').addEventListener('click', async () => {
    try {
      await runBatchAction(Array.from(state.selectedKeys), 'unhide');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-batch-room').addEventListener('click', async () => {
    try {
      const roomName = $('batch-room-input').value.trim();
      await runBatchAction(Array.from(state.selectedKeys), 'setRoom', { customRoom: roomName });
      $('batch-room-input').value = '';
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-batch-group').addEventListener('click', async () => {
    const keys = Array.from(state.selectedKeys);
    if (!keys.length) return;
    const firstDev = state.devices.find((d) => d.key === keys[0]);
    const suggested = firstDev ? extractSeriesInfo(firstDev.effectiveName).displayStem : '';
    const groupName = prompt('Enter device cluster / group name (e.g. "Living Room Spots"):', suggested);
    if (!groupName || !groupName.trim()) return;
    try {
      await runBatchAction(keys, 'setGroup', { customGroup: groupName.trim() });
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-batch-ungroup').addEventListener('click', async () => {
    try {
      await runBatchAction(Array.from(state.selectedKeys), 'ungroup');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-batch-reassign').addEventListener('click', async () => {
    try {
      const targetType = $('batch-reassign-type').value;
      await runBatchAction(Array.from(state.selectedKeys), 'reassign', { matterType: targetType });
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-batch-clear').addEventListener('click', () => {
    state.selectedKeys.clear();
    state.lastCheckedKey = null;
    renderDevices();
  });
}

// Device Modal
function openDeviceModal(dev) {
  $('edit-channel-key').value = dev.key;
  $('modal-title').textContent = dev.effectiveName;
  const subParts = [
    `${dev.serial}/${dev.channelId}`,
    `${dev.functionName} (0x${dev.functionId})`,
    `Detected: ${TYPE_LABELS[dev.detectedType] || dev.detectedType}`,
  ];
  if (dev.selectedIconLabel) {
    subParts.push(`SysAP Icon: ${dev.selectedIconLabel} (0x${dev.selectedIcon})`);
  }
  if (isDeviceOffline(dev)) {
    subParts.push(dev.defect ? 'STATUS: DEFECT' : 'STATUS: UNRESPONSIVE / OFFLINE');
  }
  $('modal-subtitle').textContent = subParts.join(' · ');

  const sel = $('edit-matter-type');
  sel.innerHTML = dev.allowedTypes
    .map((t) => {
      const autoTag = t === dev.detectedType ? ' (Auto-detected)' : '';
      return `<option value="${t}" ${t === dev.effectiveType ? 'selected' : ''}>${escapeHtml(TYPE_LABELS[t] || t)}${autoTag}</option>`;
    })
    .join('');

  $('edit-custom-name').value = dev.override?.customName || '';
  $('edit-custom-room').value = dev.override?.customRoom || '';
  $('edit-custom-group').value = dev.override?.customGroup || '';
  if ($('edit-sync-name-sysap')) $('edit-sync-name-sysap').checked = true;
  $('edit-ungrouped').checked = Boolean(dev.override?.ungrouped);
  $('edit-notes').value = dev.override?.notes || '';
  $('edit-invert-position').checked = Boolean(dev.override?.invertPosition);
  $('edit-invert-contact').checked = Boolean(dev.override?.invertContact);
  $('wrap-invert-pos').classList.toggle('hidden', !dev.allowedTypes.includes('window_covering'));
  $('wrap-invert-contact').classList.toggle('hidden', !dev.allowedTypes.includes('contact_sensor'));

  $('modal-dp-tbody').innerHTML = (dev.datapoints || [])
    .map(
      (dp) => `
    <tr>
      <td>${escapeHtml(dp.id)}</td>
      <td><span class="badge ${dp.direction === 'input' ? 'badge-custom' : 'badge-ep'}">${dp.direction}</span></td>
      <td>${dp.pairingId}</td>
      <td>${escapeHtml(dp.pairingName)}</td>
      <td><strong>${escapeHtml(dp.value === '' ? '—' : dp.value)}</strong></td>
    </tr>`,
    )
    .join('');

  $('device-modal').classList.remove('hidden');
}

function closeDeviceModal() {
  $('device-modal').classList.add('hidden');
}

function initModal() {
  $('btn-modal-close').addEventListener('click', closeDeviceModal);
  $('device-modal').addEventListener('click', (e) => {
    if (e.target === $('device-modal')) closeDeviceModal();
  });

  $('form-device-edit').addEventListener('submit', async (e) => {
    e.preventDefault();
    const key = $('edit-channel-key').value;
    const dev = state.devices.find((d) => d.key === key);
    if (!dev) return;

    const chosenType = $('edit-matter-type').value;
    const override = {};
    if (chosenType !== dev.detectedType) override.matterType = chosenType;
    const customName = $('edit-custom-name').value.trim();
    if (customName) override.customName = customName;
    const customRoom = $('edit-custom-room').value.trim();
    if (customRoom) override.customRoom = customRoom;
    const customGroup = $('edit-custom-group').value.trim();
    if ($('edit-ungrouped').checked) {
      override.ungrouped = true;
    } else if (customGroup) {
      override.customGroup = customGroup;
    }
    const notes = $('edit-notes').value.trim();
    if (notes) override.notes = notes;
    if ($('edit-invert-position').checked) override.invertPosition = true;
    if ($('edit-invert-contact').checked) override.invertContact = true;

    try {
      const syncNameToSysAp = Boolean($('edit-sync-name-sysap')?.checked);
      const res = await api('/api/devices/override', {
        method: 'POST',
        body: JSON.stringify({
          channelKey: key,
          override: Object.keys(override).length ? override : null,
          syncNameToSysAp,
        }),
      });
      state.devices = res.devices;
      state.rooms = Array.from(new Set(state.devices.map((d) => d.effectiveRoom).filter(Boolean))).sort();
      renderRoomFilter();
      renderDevices();
      floorplan?.render();
      closeDeviceModal();
      if (res.syncedNameToSysAp) {
        toast('Saved & synced name back to free@home SysAP and Matter', 'ok');
      } else if (res.sysapSyncWarning) {
        toast(`Saved in Matter Bridge (SysAP name sync failed: ${res.sysapSyncWarning})`, 'info');
      } else {
        toast('Saved device configuration and synced to Matter', 'ok');
      }
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-reset-override').addEventListener('click', async () => {
    const key = $('edit-channel-key').value;
    try {
      const res = await api('/api/devices/override', {
        method: 'POST',
        body: JSON.stringify({ channelKey: key, override: null }),
      });
      state.devices = res.devices;
      state.rooms = Array.from(new Set(state.devices.map((d) => d.effectiveRoom).filter(Boolean))).sort();
      renderRoomFilter();
      renderDevices();
      floorplan?.render();
      closeDeviceModal();
      toast('Reset device to auto-detected defaults', 'info');
    } catch (err) {
      toast(err.message, 'err');
    }
  });
}

// SysAP & Matter Forms
function initForms() {
  $('input-sysap-protocol').addEventListener('change', (e) => {
    const portInput = $('input-sysap-port');
    if (e.target.value === 'https' && portInput.value === '80') portInput.value = '443';
    if (e.target.value === 'http' && portInput.value === '443') portInput.value = '80';
  });

  const collectSysApForm = () => ({
    host: $('input-sysap-host').value.trim(),
    protocol: $('input-sysap-protocol').value,
    port: Number($('input-sysap-port').value),
    username: $('input-sysap-username').value.trim(),
    password: $('input-sysap-password').value,
    pollFallbackSeconds: Number($('input-sysap-poll').value) || 300,
    rejectUnauthorized: $('input-sysap-tls').checked,
  });

  $('btn-test-sysap').addEventListener('click', async () => {
    const box = $('sysap-test-result');
    box.className = 'test-result';
    box.textContent = 'Testing SysAP Local API connection...';
    try {
      const res = await api('/api/sysap/test', {
        method: 'POST',
        body: JSON.stringify(collectSysApForm()),
      });
      box.className = 'test-result ok';
      box.innerHTML = `<strong>Connected!</strong> "${escapeHtml(res.sysapName)}" — found <strong>${res.totalChannels}</strong> channels (${res.supportedChannels} controllable/sensors) in ${res.latencyMs}ms.`;
    } catch (err) {
      box.className = 'test-result err';
      box.innerHTML = `<strong>Connection failed:</strong> ${escapeHtml(err.message)}`;
    }
  });

  $('form-sysap').addEventListener('submit', async (e) => {
    e.preventDefault();
    try {
      const res = await api('/api/sysap/config', {
        method: 'PUT',
        body: JSON.stringify(collectSysApForm()),
      });
      $('input-sysap-password').value = '';
      renderStatus(res.status);
      await loadDevices();
      toast('SysAP saved and devices discovered!', 'ok');
      switchTab('devices');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-rediscover').addEventListener('click', async () => {
    try {
      const res = await api('/api/sysap/rediscover', { method: 'POST' });
      await loadDevices();
      toast(`Re-discovered ${res.discovered} channels (${res.bridged} bridged to Matter)`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-open-window').addEventListener('click', async () => {
    try {
      const res = await api('/api/matter/commission', {
        method: 'POST',
        body: JSON.stringify({ timeoutSeconds: 300 }),
      });
      if (res.status) renderStatus(res.status);
      if (res.qrSvg) $('matter-qr-box').innerHTML = res.qrSvg;
      $('matter-manual-code').textContent = formatManualCode(res.manualPairingCode);
      $('matter-qr-code').textContent = res.qrPairingCode;
      toast('Matter commissioning window opened for 5 minutes!', 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-close-window')?.addEventListener('click', async () => {
    try {
      const res = await api('/api/matter/commission/close', { method: 'POST' });
      if (res.status) renderStatus(res.status);
      toast(res.closed ? 'Matter commissioning window closed.' : 'No active multi-admin window to close.', 'info');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  const handleReannounce = async () => {
    try {
      const res = await api('/api/matter/reannounce', { method: 'POST' });
      if (res.status) renderStatus(res.status);
      toast(`Operational mDNS re-announced (#${res.announceCount}) with TTL=255!`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  };
  $('btn-reannounce-mdns')?.addEventListener('click', handleReannounce);
  $('btn-banner-reannounce')?.addEventListener('click', handleReannounce);

  $('btn-copy-manual').addEventListener('click', () => {
    const code = state.status?.matter?.manualPairingCode;
    if (!code) return;
    navigator.clipboard?.writeText(code).then(() => toast('Copied 11-digit pairing code', 'ok'));
  });

  $('btn-copy-qr').addEventListener('click', () => {
    const code = state.status?.matter?.qrPairingCode;
    if (!code) return;
    navigator.clipboard?.writeText(code).then(() => toast('Copied QR payload', 'ok'));
  });

  $('form-matter-config').addEventListener('submit', async (e) => {
    e.preventDefault();
    try {
      const res = await api('/api/matter/config', {
        method: 'PUT',
        body: JSON.stringify({
          bridgeName: $('input-matter-name').value.trim(),
          port: Number($('input-matter-port').value),
        }),
      });
      renderStatus(res.status);
      toast('Matter Bridge settings saved and restarted', 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('btn-factory-reset').addEventListener('click', async () => {
    const typed = prompt('Type RESET to erase all paired Matter fabrics (Apple Home / HA) and start fresh:');
    if (typed !== 'RESET') return;
    try {
      const res = await api('/api/matter/factory-reset', {
        method: 'POST',
        body: JSON.stringify({ confirm: 'RESET' }),
      });
      renderStatus(res.status);
      toast('Matter fabrics reset — ready to pair fresh', 'info');
    } catch (err) {
      toast(err.message, 'err');
    }
  });
}

// MCP Server & Access Tokens
function getMcpBaseOrigin() {
  const origin = window.location.origin;
  if (origin && origin !== 'null' && !origin.includes('localhost') && !origin.includes('127.0.0.1')) {
    return origin;
  }
  const ip = state.status?.network?.ipv4?.[0];
  const port = state.status?.config?.web?.port || window.location.port || 8080;
  return ip ? `http://${ip}:${port}` : origin;
}

function maskSecretToken(tok) {
  if (!tok) return '—';
  if (tok.length <= 16) return '••••••••••••';
  return `${tok.slice(0, 12)}••••••••••••••••${tok.slice(-4)}`;
}

function getSelectedActiveMcpToken() {
  const tokens = state.mcp?.tokens || [];
  const active = tokens.filter((t) => !t.revokedAt && t.tokenValue);
  if (!active.length) return null;
  return active.find((t) => t.id === state.mcpSelectedTokenId) || active[0];
}

function buildMcpSnippet(kind, baseUrl, tokenObj) {
  const stdUrl = `${baseUrl}/mcp`;
  const tok = tokenObj?.tokenValue || '<CREATE_TOKEN_FIRST>';
  const shownTok = state.mcpRevealSecrets || !tokenObj ? tok : `${tok.slice(0, 12)}...<COPY_TO_USE>`;
  const privUrl = `${baseUrl}/mcp/t/${shownTok}`;

  if (kind === 'header') {
    return JSON.stringify(
      {
        mcpServers: {
          freeathome: {
            url: stdUrl,
            headers: {
              Authorization: `Bearer ${shownTok}`,
            },
          },
        },
      },
      null,
      2,
    );
  }
  if (kind === 'private') {
    return JSON.stringify(
      {
        mcpServers: {
          freeathome: {
            url: privUrl,
          },
        },
      },
      null,
      2,
    );
  }
  if (kind === 'cli') {
    return `# Using Bearer Header (recommended)\nagy mcp add --type http -H "Authorization: Bearer ${shownTok}" freeathome "${stdUrl}"\n\n# Or using Private Token URL\nagy mcp add --type http freeathome "${privUrl}"`;
  }
  return `curl -sS -X POST "${stdUrl}" \\\n  -H "Content-Type: application/json" \\\n  -H "Authorization: Bearer ${shownTok}" \\\n  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}'`;
}

function buildMcpSnippetReal(kind, baseUrl, tokenObj) {
  const prev = state.mcpRevealSecrets;
  state.mcpRevealSecrets = true;
  const out = buildMcpSnippet(kind, baseUrl, tokenObj);
  state.mcpRevealSecrets = prev;
  return out;
}

function copyText(text, label) {
  if (!text) return;
  if (navigator.clipboard?.writeText) {
    navigator.clipboard.writeText(text).then(
      () => toast(`Copied ${label}`, 'ok'),
      () => fallbackCopy(text, label),
    );
  } else {
    fallbackCopy(text, label);
  }
}

function fallbackCopy(text, label) {
  const ta = document.createElement('textarea');
  ta.value = text;
  ta.style.position = 'fixed';
  ta.style.opacity = '0';
  document.body.appendChild(ta);
  ta.select();
  try {
    document.execCommand('copy');
    toast(`Copied ${label}`, 'ok');
  } catch {
    toast('Clipboard copy failed — select and copy manually', 'err');
  }
  ta.remove();
}

function renderMcp() {
  const data = state.mcp;
  if (!data) return;

  const baseUrl = getMcpBaseOrigin();
  const stdUrl = `${baseUrl}/mcp`;
  const activeTokens = (data.tokens || []).filter((t) => !t.revokedAt);
  const selTok = getSelectedActiveMcpToken();
  if (selTok) state.mcpSelectedTokenId = selTok.id;

  const chip = $('mcp-status-chip');
  if (!data.enabled) {
    chip.textContent = 'Disabled';
    chip.className = 'chip chip-warn';
  } else if (data.requireAuth) {
    chip.textContent = 'Active · Token Auth';
    chip.className = 'chip chip-online';
  } else {
    chip.textContent = 'Active · Open LAN';
    chip.className = 'chip chip-warn';
  }

  $('mcp-toggle-enabled').checked = Boolean(data.enabled);
  $('mcp-toggle-auth').checked = Boolean(data.requireAuth);
  $('mcp-toggle-reveal').checked = Boolean(state.mcpRevealSecrets);

  $('mcp-standard-url').textContent = stdUrl;
  $('mcp-tokens-count-chip').textContent = `${activeTokens.length} Active`;
  $('mcp-protocol-ver').textContent = data.protocolVersion || '2025-03-26';
  $('mcp-tools-count-chip').textContent = `${(data.tools || []).length} Tools`;

  const selWrap = $('mcp-active-selector-wrap');
  const selEl = $('mcp-selected-token');
  if (activeTokens.length > 1) {
    selWrap.classList.remove('hidden');
    selEl.innerHTML = activeTokens
      .map((t) => `<option value="${escapeHtml(t.id)}" ${t.id === state.mcpSelectedTokenId ? 'selected' : ''}>${escapeHtml(t.name)} (${escapeHtml(t.tokenPrefix)}…)</option>`)
      .join('');
  } else {
    selWrap.classList.add('hidden');
  }

  if (selTok) {
    const shownTok = state.mcpRevealSecrets ? selTok.tokenValue : maskSecretToken(selTok.tokenValue);
    $('mcp-private-url').textContent = `${baseUrl}/mcp/t/${shownTok}`;
    $('mcp-active-token').textContent = shownTok;
    $('btn-copy-mcp-private-url').disabled = false;
    $('btn-copy-mcp-token').disabled = false;
  } else {
    $('mcp-private-url').textContent = 'No active token — create one on the right →';
    $('mcp-active-token').textContent = 'No active token';
    $('btn-copy-mcp-private-url').disabled = true;
    $('btn-copy-mcp-token').disabled = true;
  }

  document.querySelectorAll('[data-mcp-snippet]').forEach((b) => {
    b.classList.toggle('active', b.dataset.mcpSnippet === state.mcpSnippetTab);
  });
  $('mcp-snippet-code').textContent = buildMcpSnippet(state.mcpSnippetTab, baseUrl, selTok);

  // Tokens list
  const listEl = $('mcp-tokens-list');
  if (!data.tokens?.length) {
    listEl.innerHTML = '<div class="fp-insp-empty">No MCP access tokens created yet.</div>';
  } else {
    listEl.innerHTML = data.tokens
      .map((t) => {
        const revoked = Boolean(t.revokedAt);
        const displayVal = revoked
          ? `${t.tokenPrefix}•••• (revoked)`
          : state.mcpRevealSecrets
            ? t.tokenValue
            : maskSecretToken(t.tokenValue);
        return `
          <div class="mcp-token-row ${revoked ? 'is-revoked' : ''}">
            <div class="mcp-token-top">
              <div class="mcp-token-title">
                <span>${escapeHtml(t.name)}</span>
                <span class="badge ${revoked ? 'badge-warn' : 'badge-ep'}">${revoked ? 'Revoked' : 'Active'}</span>
              </div>
              <div class="mcp-token-actions">
                ${
                  !revoked
                    ? `
                      <button class="btn btn-sm btn-secondary" data-mcp-action="copy-token" data-id="${escapeHtml(t.id)}">Copy Token</button>
                      <button class="btn btn-sm btn-secondary" data-mcp-action="copy-url" data-id="${escapeHtml(t.id)}">Copy URL</button>
                      <button class="btn btn-sm btn-secondary" data-mcp-action="rotate" data-id="${escapeHtml(t.id)}" title="Revoke this token and issue a fresh replacement">Rotate</button>
                      <button class="btn btn-sm btn-danger-outline" data-mcp-action="revoke" data-id="${escapeHtml(t.id)}">Revoke</button>
                    `
                    : `<button class="btn btn-sm btn-danger-outline" data-mcp-action="delete" data-id="${escapeHtml(t.id)}">Delete</button>`
                }
              </div>
            </div>
            <div class="mcp-token-meta">
              <span>${escapeHtml(displayVal)}</span>
            </div>
            <div class="mcp-token-meta">
              <span>Created: ${escapeHtml(new Date(t.createdAt).toLocaleString())}</span>
              <span>Last used: ${t.lastUsedAt ? escapeHtml(new Date(t.lastUsedAt).toLocaleString()) : 'Never'}</span>
              <span>Requests: ${t.requestCount || 0}</span>
              ${revoked ? `<span>Revoked: ${escapeHtml(new Date(t.revokedAt).toLocaleString())}</span>` : ''}
            </div>
          </div>`;
      })
      .join('');
  }

  // Exposed tools list
  const toolsEl = $('mcp-tools-list');
  toolsEl.innerHTML = (data.tools || [])
    .map(
      (tool) => `
      <div class="mcp-tool-item">
        <code>${escapeHtml(tool.name)}</code>
        <span>${escapeHtml(tool.description)}</span>
      </div>`,
    )
    .join('');
}

async function loadMcp() {
  state.mcp = await api('/api/mcp');
  renderMcp();
}

function initMcpTab() {
  $('mcp-toggle-enabled').addEventListener('change', async (e) => {
    try {
      await api('/api/mcp/config', { method: 'PUT', body: JSON.stringify({ enabled: e.target.checked }) });
      await loadMcp();
      toast(`MCP server ${e.target.checked ? 'enabled' : 'disabled'}`, 'info');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('mcp-toggle-auth').addEventListener('change', async (e) => {
    try {
      await api('/api/mcp/config', { method: 'PUT', body: JSON.stringify({ requireAuth: e.target.checked }) });
      await loadMcp();
      toast(`MCP token authentication ${e.target.checked ? 'required' : 'disabled (open LAN)'}`, 'info');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('mcp-toggle-reveal').addEventListener('change', (e) => {
    state.mcpRevealSecrets = e.target.checked;
    renderMcp();
  });

  $('mcp-selected-token').addEventListener('change', (e) => {
    state.mcpSelectedTokenId = e.target.value;
    renderMcp();
  });

  $('btn-copy-mcp-url').addEventListener('click', () => {
    copyText(`${getMcpBaseOrigin()}/mcp`, 'MCP Endpoint URL');
  });

  $('btn-copy-mcp-private-url').addEventListener('click', () => {
    const tok = getSelectedActiveMcpToken();
    if (!tok) return;
    copyText(`${getMcpBaseOrigin()}/mcp/t/${tok.tokenValue}`, `Private MCP URL (${tok.name})`);
  });

  $('btn-copy-mcp-token').addEventListener('click', () => {
    const tok = getSelectedActiveMcpToken();
    if (!tok) return;
    copyText(tok.tokenValue, `Access Token (${tok.name})`);
  });

  $('mcp-snippet-tabs').addEventListener('click', (e) => {
    const btn = e.target.closest('[data-mcp-snippet]');
    if (!btn) return;
    state.mcpSnippetTab = btn.dataset.mcpSnippet;
    renderMcp();
  });

  $('btn-copy-mcp-snippet').addEventListener('click', () => {
    const tok = getSelectedActiveMcpToken();
    const real = buildMcpSnippetReal(state.mcpSnippetTab, getMcpBaseOrigin(), tok);
    copyText(real, 'MCP config snippet');
  });

  $('form-mcp-create-token').addEventListener('submit', async (e) => {
    e.preventDefault();
    const input = $('input-mcp-token-name');
    const name = input.value.trim();
    if (!name) return;
    try {
      const res = await api('/api/mcp/tokens', { method: 'POST', body: JSON.stringify({ name }) });
      input.value = '';
      state.mcpSelectedTokenId = res.token.id;
      await loadMcp();
      toast(`Created access token "${res.token.name}"`, 'ok');
    } catch (err) {
      toast(err.message, 'err');
    }
  });

  $('mcp-tokens-list').addEventListener('click', async (e) => {
    const btn = e.target.closest('[data-mcp-action]');
    if (!btn) return;
    const action = btn.dataset.mcpAction;
    const id = btn.dataset.id;
    const tok = (state.mcp?.tokens || []).find((t) => t.id === id);

    try {
      if (action === 'copy-token' && tok?.tokenValue) {
        copyText(tok.tokenValue, `Access Token (${tok.name})`);
      } else if (action === 'copy-url' && tok?.tokenValue) {
        copyText(`${getMcpBaseOrigin()}/mcp/t/${tok.tokenValue}`, `Private MCP URL (${tok.name})`);
      } else if (action === 'revoke') {
        if (!confirm(`Revoke access token "${tok?.name || id}"? Any client using it will immediately receive HTTP 401 Unauthorized.`)) {
          return;
        }
        await api('/api/mcp/tokens/revoke', { method: 'POST', body: JSON.stringify({ id }) });
        await loadMcp();
        toast(`Revoked token "${tok?.name || id}"`, 'info');
      } else if (action === 'rotate') {
        if (!confirm(`Rotate "${tok?.name || id}"? The old token will be revoked immediately and a fresh replacement will be generated.`)) {
          return;
        }
        const res = await api('/api/mcp/tokens/rotate', { method: 'POST', body: JSON.stringify({ id }) });
        state.mcpSelectedTokenId = res.token.id;
        await loadMcp();
        toast(`Rotated token "${res.token.name}" — copy the new key`, 'ok');
      } else if (action === 'delete') {
        await api('/api/mcp/tokens', { method: 'DELETE', body: JSON.stringify({ id }) });
        await loadMcp();
        toast('Deleted revoked token record', 'info');
      }
    } catch (err) {
      toast(err.message, 'err');
    }
  });
}

// Logs
function matchesLogFilter(entry) {
  const comp = $('log-filter-component').value.toLowerCase();
  const q = $('log-filter-search').value.trim().toLowerCase();
  if (comp && !entry.component.toLowerCase().includes(comp)) return false;
  if (q) {
    const hay = `${entry.component} ${entry.message} ${entry.meta ? JSON.stringify(entry.meta) : ''}`.toLowerCase();
    if (!hay.includes(q)) return false;
  }
  return true;
}

function createLogElement(entry) {
  const div = document.createElement('div');
  div.className = 'log-line';
  const ts = entry.timestamp ? entry.timestamp.slice(11, 23) : '';
  const metaHtml = entry.meta ? `<span class="log-meta">${escapeHtml(JSON.stringify(entry.meta))}</span>` : '';
  div.innerHTML = `
    <span class="log-ts">${escapeHtml(ts)}</span>
    <span class="log-lvl log-lvl-${escapeHtml(entry.level)}">${escapeHtml(entry.level.toUpperCase())}</span>
    <span class="log-comp">[${escapeHtml(entry.component)}]</span>
    <span class="log-msg">${escapeHtml(entry.message)}</span>
    ${metaHtml}
  `;
  return div;
}

function renderAllLogs() {
  const vp = $('logs-viewport');
  vp.innerHTML = '';
  const frag = document.createDocumentFragment();
  for (const entry of state.logs) {
    if (matchesLogFilter(entry)) frag.appendChild(createLogElement(entry));
  }
  vp.appendChild(frag);
  $('tab-badge-logs').textContent = String(state.logs.length);
  scrollLogsToBottom();
}

function appendLog(entry) {
  state.logs.push(entry);
  if (state.logs.length > 2000) state.logs.shift();
  $('tab-badge-logs').textContent = String(state.logs.length);
  if (matchesLogFilter(entry)) {
    const vp = $('logs-viewport');
    vp.appendChild(createLogElement(entry));
    while (vp.children.length > 1200) vp.removeChild(vp.firstChild);
    scrollLogsToBottom();
  }
}

function scrollLogsToBottom() {
  if (!$('log-autoscroll').checked) return;
  const vp = $('logs-viewport');
  vp.scrollTop = vp.scrollHeight;
}

function initLogs() {
  $('log-server-level').addEventListener('change', async (e) => {
    try {
      await api('/api/logs/level', {
        method: 'PUT',
        body: JSON.stringify({ level: e.target.value }),
      });
      toast(`Log level set to ${e.target.value.toUpperCase()}`, 'info');
    } catch (err) {
      toast(err.message, 'err');
    }
  });
  $('log-filter-component').addEventListener('change', renderAllLogs);
  $('log-filter-search').addEventListener('input', renderAllLogs);
  $('btn-clear-logs').addEventListener('click', async () => {
    await api('/api/logs', { method: 'DELETE' });
    state.logs = [];
    renderAllLogs();
  });
}

// Data Loading & Live SSE
async function loadStatus() {
  const data = await api('/api/status');
  renderStatus(data);
}

async function loadDevices() {
  const data = await api('/api/devices');
  state.devices = data.devices || [];
  state.rooms = data.rooms || [];
  renderRoomFilter();
  renderDevices();
  floorplan?.render();
}

async function loadLogs() {
  const data = await api('/api/logs?limit=500');
  state.logs = data.entries || [];
  renderAllLogs();
}

function connectSse() {
  const es = new EventSource('/api/events');
  es.addEventListener('status', (ev) => {
    try {
      renderStatus(JSON.parse(ev.data));
    } catch {}
  });
  es.addEventListener('log', (ev) => {
    try {
      appendLog(JSON.parse(ev.data));
    } catch {}
  });
  es.addEventListener('state', (ev) => {
    try {
      const payload = JSON.parse(ev.data);
      const dev = state.devices.find((d) => d.key === payload.channelKey);
      if (dev) {
        dev.state = payload.state;
        const dp = (dev.datapoints || []).find((x) => x.id === payload.dpId);
        if (dp) dp.value = payload.rawValue;
        renderDevices();
        floorplan?.render();
      }
    } catch {}
  });
  es.addEventListener('reachability', (ev) => {
    try {
      const payload = JSON.parse(ev.data);
      const dev = state.devices.find((d) => d.key === payload.channelKey);
      if (dev) {
        dev.unresponsive = Boolean(payload.unresponsive);
        dev.defect = Boolean(payload.defect);
        dev.reachable = Boolean(payload.reachable);
        if (dev.bridged) dev.bridged.reachable = Boolean(payload.reachable);
        renderDevices();
        floorplan?.render();
      }
    } catch {}
  });
  es.addEventListener('devices', () => {
    loadDevices().catch(() => {});
  });
  es.addEventListener('floorplan', (ev) => {
    try {
      floorplan?.setPayload(JSON.parse(ev.data));
    } catch {}
  });
}

async function main() {
  floorplan = createFloorplanController({
    state,
    api,
    toast,
    escapeHtml,
    isDeviceActive,
    buildDeviceClusters,
    buildDeviceControlsHtml,
    buildClusterSummaryControlsHtml,
    openDeviceModal,
    TYPE_ICONS,
    TYPE_LABELS,
  });

  initTheme();
  initTabs();
  initDeviceEvents();
  floorplan.init();
  initModal();
  initForms();
  initMcpTab();
  initLogs();

  await Promise.all([loadStatus(), loadDevices(), loadLogs(), floorplan.load(), loadMcp()]);
  connectSse();
}

main().catch((err) => {
  console.error(err);
  toast(`Initialization error: ${err.message}`, 'err');
});
__FAH_MATTER_EOF_PUBLIC_APP_JS__
  cat <<'__FAH_MATTER_EOF_PUBLIC_FLOORPLAN_JS__' >"${APP_DIR}/public/floorplan.js"
// Interactive 2D & 3D Multilayer Architectural Floorplan + Multipage 2D CAD Uploader
// Renders either the built-in blueprint or any uploaded multipage 2D CAD (.dxf / .svg / .json) from /api/floorplan.

const STORAGE_KEY_PREFS = 'fah-floorplan-prefs-v2';

const ROOM_NAME_ALIASES = {
  living_room: ['living room', 'wohnzimmer', 'wohnraum', 'lounge'],
  kitchen: ['kitchen', 'küche', 'kueche'],
  hallway: ['hallway', 'vorraum', 'gang', 'flur', 'corridor'],
  bathroom: ['bathroom', 'bad', 'badezimmer', 'wc'],
  bedroom: ['bedroom', 'schlafzimmer'],
  office: ['office', 'arbeitszimmer', 'büro', 'buero', 'study'],
  landing: ['landing', 'stiegenaufgang', 'treppenhaus', 'galerie'],
};

function loadStoredPrefs(fallback) {
  try {
    const raw = localStorage.getItem(STORAGE_KEY_PREFS);
    if (!raw) return { ...fallback };
    return { ...fallback, ...JSON.parse(raw) };
  } catch {
    return { ...fallback };
  }
}

function pointsToSvgString(pts) {
  if (!Array.isArray(pts)) return String(pts || '');
  return pts.map((p) => `${p[0]},${p[1]}`).join(' ');
}

export function createFloorplanController(deps) {
  const {
    state,
    api,
    toast,
    escapeHtml,
    isDeviceActive,
    buildDeviceClusters,
    buildDeviceControlsHtml,
    buildClusterSummaryControlsHtml,
    openDeviceModal,
    TYPE_ICONS,
    TYPE_LABELS,
  } = deps;

  const fp = {
    doc: null,
    hasCustom: false,
    prefs: loadStoredPrefs({
      viewMode: '2d', // '2d' | '3d'
      activeFloor: 'all', // 'all' | floor.id
      showDimensions: true,
      showOffPins: true,
      rotX: 54,
      rotZ: -32,
      layerSpread: 135,
    }),
    selectedSlotId: null, // room.id or '__active__'
    dragging: false,
    dragStartX: 0,
    dragStartY: 0,
    dragOriginRotZ: -32,
    dragOriginRotX: 54,
    slotData: new Map(),
    unmappedClusters: [],
    activeClustersAll: [],
    clustersById: new Map(),
    // CAD Upload Modal draft state
    uploadFiles: [], // [{ name, content }]
    draftDoc: null,
    draftDiag: null,
  };

  function savePrefs() {
    try {
      localStorage.setItem(STORAGE_KEY_PREFS, JSON.stringify(fp.prefs));
    } catch {}
  }

  function getFloors() {
    return fp.doc?.floors || [];
  }

  function getAllSlots() {
    return getFloors().flatMap((f) => (f.rooms || []).map((r) => ({ ...r, floorId: f.id, floorName: f.name })));
  }

  function getSlotRoomName(slot) {
    if (!slot) return '';
    return fp.doc?.roomBindings?.[slot.id] || slot.defaultRoom || slot.archLabel || slot.id;
  }

  function getSvgViewBox(doc = fp.doc) {
    if (!doc || !doc.bounds) return '-88 -54 976 700';
    const b = doc.bounds;
    const w = Math.max(200, (b.maxX - b.minX) || b.widthCm || 800);
    const h = Math.max(200, (b.maxY - b.minY) || b.heightCm || 600);
    const padX = Math.max(66, Math.round(w * 0.11));
    const padTop = Math.max(54, Math.round(h * 0.06));
    const padBot = Math.max(46, Math.round(h * 0.05));
    return `${Math.round(b.minX - padX)} ${Math.round(b.minY - padTop)} ${Math.round(w + padX * 2)} ${Math.round(h + padTop + padBot)}`;
  }

  function isSwitchableType(t) {
    return ['light', 'dimmable_light', 'outlet', 'switch', 'pump', 'fan'].includes(t);
  }

  function isLightType(t) {
    return t === 'light' || t === 'dimmable_light';
  }

  function clusterPrimaryActive(cluster) {
    if (cluster.hasParentGroup && cluster.primary.effectiveType !== 'excluded') {
      return isDeviceActive(cluster.primary);
    }
    return cluster.members.some((m) => m.effectiveType !== 'excluded' && isDeviceActive(m));
  }

  function clusterBrightness(cluster) {
    const dev = cluster.primary;
    const s = dev.state || {};
    if (!clusterPrimaryActive(cluster)) return 0;
    if (dev.effectiveType === 'dimmable_light') {
      return s.brightness !== undefined && s.brightness > 0 ? s.brightness : 100;
    }
    return 100;
  }

  function getClusterCategory(cluster) {
    const t = cluster.primary.effectiveType;
    if (isLightType(t)) return 'light';
    if (['outlet', 'switch', 'pump', 'fan'].includes(t)) return 'power';
    if (t === 'window_covering') return 'blind';
    if (t === 'thermostat') return 'climate';
    return 'sensor';
  }

  function setFloorplanPayload(payload) {
    if (!payload || !payload.floorplan) return;
    fp.doc = payload.floorplan;
    fp.hasCustom = Boolean(payload.hasCustom);

    const floors = getFloors();
    const validFloorIds = new Set(floors.map((f) => f.id));
    if (fp.prefs.activeFloor !== 'all' && !validFloorIds.has(fp.prefs.activeFloor)) {
      fp.prefs.activeFloor = 'all';
    }

    const slots = getAllSlots();
    const validSlotIds = new Set(slots.map((s) => s.id));
    if (fp.selectedSlotId !== '__active__' && (!fp.selectedSlotId || !validSlotIds.has(fp.selectedSlotId))) {
      const preferred = slots.find((s) => s.id === 'living_room') || slots[0];
      fp.selectedSlotId = preferred ? preferred.id : '__active__';
    }
    render();
  }

  async function loadFloorplan() {
    const payload = await api('/api/floorplan');
    setFloorplanPayload(payload);
  }

  function computeRoomData() {
    fp.slotData.clear();
    fp.unmappedClusters = [];
    fp.activeClustersAll = [];
    fp.clustersById.clear();

    const slots = getAllSlots();
    const visibleDevices = state.devices.filter(
      (d) => d.effectiveType !== 'excluded' && !(d.category === 'non_actuator' && d.effectiveType === 'excluded'),
    );
    const clusters = buildDeviceClusters(visibleDevices, true);

    for (const c of clusters) {
      fp.clustersById.set(c.id, c);
    }

    const exactLookup = new Map();
    const aliasLookup = new Map();

    for (const slot of slots) {
      const boundName = getSlotRoomName(slot).trim();
      const boundLow = boundName.toLowerCase();
      if (boundLow && !exactLookup.has(boundLow)) exactLookup.set(boundLow, slot.id);

      for (const aliases of Object.values(ROOM_NAME_ALIASES)) {
        if (aliases.includes(boundLow)) {
          for (const a of aliases) {
            if (!aliasLookup.has(a)) aliasLookup.set(a, slot.id);
          }
        }
      }

      fp.slotData.set(slot.id, {
        slot,
        roomName: boundName,
        clusters: [],
        activeSwitchables: [],
        inactiveSwitchables: [],
        blinds: [],
        thermostats: [],
        sensors: [],
        activeLightCount: 0,
        activePowerCount: 0,
        maxLightBrightness: 0,
        measuredTemp: null,
        targetTemp: null,
        heatingOn: false,
      });
    }

    const matchSlotForCluster = (cluster) => {
      const rNorm = (cluster.room || '').trim().toLowerCase();
      if (rNorm && exactLookup.has(rNorm)) return exactLookup.get(rNorm);
      if (rNorm && aliasLookup.has(rNorm)) return aliasLookup.get(rNorm);

      if (!rNorm) {
        const titleNorm = (cluster.title || '').trim().toLowerCase();
        if (exactLookup.has(titleNorm)) return exactLookup.get(titleNorm);
        if (aliasLookup.has(titleNorm)) return aliasLookup.get(titleNorm);

        const fNorm = (cluster.primary.floorName || '').trim().toLowerCase();
        const matchingFloor = getFloors().find((f) => f.name.toLowerCase() === fNorm && f.rooms.length === 1);
        if (matchingFloor) return matchingFloor.rooms[0].id;
      }
      return null;
    };

    for (const cluster of clusters) {
      const slotId = matchSlotForCluster(cluster);
      const cat = getClusterCategory(cluster);
      const active =
        cat === 'light' || cat === 'power'
          ? clusterPrimaryActive(cluster)
          : cat === 'sensor' && cluster.members.some((m) => isDeviceActive(m));

      if ((cat === 'light' || cat === 'power') && active) {
        fp.activeClustersAll.push({ cluster, slotId });
      }

      if (!slotId || !fp.slotData.has(slotId)) {
        fp.unmappedClusters.push(cluster);
        continue;
      }

      const bucket = fp.slotData.get(slotId);
      bucket.clusters.push(cluster);

      if (cat === 'light' || cat === 'power') {
        if (active) {
          bucket.activeSwitchables.push(cluster);
          if (cat === 'light') {
            bucket.activeLightCount += 1;
            bucket.maxLightBrightness = Math.max(bucket.maxLightBrightness, clusterBrightness(cluster));
          } else {
            bucket.activePowerCount += 1;
          }
        } else {
          bucket.inactiveSwitchables.push(cluster);
        }
      } else if (cat === 'blind') {
        bucket.blinds.push(cluster);
      } else if (cat === 'climate') {
        bucket.thermostats.push(cluster);
        const s = cluster.primary.state || {};
        if (s.measuredTemperature !== undefined && bucket.measuredTemp === null) {
          bucket.measuredTemp = s.measuredTemperature;
        }
        if (s.targetTemperature !== undefined && bucket.targetTemp === null) {
          bucket.targetTemp = s.targetTemperature;
        }
        if (s.thermostatEnabled !== false) bucket.heatingOn = true;
      } else {
        bucket.sensors.push(cluster);
        for (const m of cluster.members) {
          if (m.effectiveType === 'temperature_sensor' && m.state?.measuredTemperature !== undefined && bucket.measuredTemp === null) {
            bucket.measuredTemp = m.state.measuredTemperature;
          }
        }
      }
    }

    const badge = document.getElementById('tab-badge-floorplan');
    if (badge) {
      const totalOn = fp.activeClustersAll.length;
      badge.textContent = `${totalOn} on`;
      badge.classList.toggle('is-lit', totalOn > 0);
    }
  }

  function shortPinLabel(name, roomName) {
    let s = String(name || '').trim();
    s = s.replace(/[Ⓐ-Ⓩ]\s*/g, '').trim();
    if (roomName) {
      const re = new RegExp(`^${roomName.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}[\\s|:-]+`, 'i');
      const stripped = s.replace(re, '').trim();
      if (stripped.length >= 2) s = stripped;
    }
    if (s.length > 16) s = s.slice(0, 15) + '…';
    return s || name;
  }

  function renderBlindWallBars(blinds, archKind) {
    const south = [];
    const west = [];
    for (const c of blinds) {
      const n = c.title.toLowerCase();
      const rawPos = c.primary.state?.position ?? 0;
      const pos = c.primary.override?.invertPosition ? 100 - rawPos : rawPos;
      if (n.includes('süd') || n.includes('sued') || n.includes('south')) {
        south.push({ title: c.title, pos });
      } else if (n.includes('west')) {
        west.push({ title: c.title, pos });
      }
    }
    const out = [];
    const ySouth = archKind === 'gal' ? 865 : 870;
    const xWest = archKind === 'gal' ? 28 : 8;

    if (south.length) {
      const segW = 480 / south.length;
      south.forEach((b, idx) => {
        const x = 104 + idx * segW;
        const closed = b.pos > 15;
        out.push(`
          <g class="fp-blind-bar ${closed ? 'is-closed' : 'is-open'}">
            <rect x="${x + 6}" y="${ySouth}" width="${segW - 12}" height="12" rx="4" />
            <title>${escapeHtml(b.title)}: ${b.pos}% closed</title>
          </g>`);
      });
    }
    if (west.length) {
      const topY = archKind === 'gal' ? 626 : 498;
      const totalH = archKind === 'gal' ? 222 : 284;
      const segH = totalH / west.length;
      west.forEach((b, idx) => {
        const y = topY + idx * segH;
        const closed = b.pos > 15;
        out.push(`
          <g class="fp-blind-bar ${closed ? 'is-closed' : 'is-open'}">
            <rect x="${xWest}" y="${y + 5}" width="12" height="${segH - 10}" rx="4" />
            <title>${escapeHtml(b.title)}: ${b.pos}% closed</title>
          </g>`);
      });
    }
    return out.join('');
  }

  function renderBuiltInArchSvg(archKind) {
    const parts = [];
    if (archKind === 'gf') {
      parts.push(`<path class="fp-wall-outer" d="M 0 0 H 800 V 600 H 0 Z M 30 30 V 570 H 770 V 30 Z" fill-rule="evenodd" />`);
      parts.push(`<rect x="450" y="30" width="12" height="330" class="fp-wall-inner" />`);
      parts.push(`<rect x="30" y="360" width="740" height="12" class="fp-wall-inner" />`);
      parts.push(`<rect x="540" y="372" width="12" height="198" class="fp-wall-inner" />`);

      // Staircase in Hallway
      parts.push(`<rect x="40" y="384" width="180" height="96" class="fp-stair-bg" />`);
      for (let sx = 64; sx <= 200; sx += 24) {
        parts.push(`<line x1="${sx}" y1="384" x2="${sx}" y2="480" class="fp-stair-step" />`);
      }
      parts.push(`<line x1="56" y1="432" x2="206" y2="432" class="fp-stair-arrow" />`);
      parts.push(`<polyline points="194,422 206,432 194,442" class="fp-stair-arrow" />`);

      // Doorways
      parts.push(`<rect x="260" y="358" width="70" height="16" class="fp-door-gap" />`);
      parts.push(`<rect x="480" y="358" width="60" height="16" class="fp-door-gap" />`);
      parts.push(`<rect x="538" y="420" width="16" height="60" class="fp-door-gap" />`);

      // Exterior windows
      parts.push(`<rect x="120" y="6" width="220" height="18" class="fp-window" />`);
      parts.push(`<rect x="540" y="6" width="150" height="18" class="fp-window" />`);
      parts.push(`<rect x="6" y="110" width="18" height="170" class="fp-window" />`);
    } else if (archKind === 'uf') {
      parts.push(`<path class="fp-wall-outer" d="M 0 0 H 800 V 600 H 0 Z M 30 30 V 570 H 770 V 30 Z" fill-rule="evenodd" />`);
      parts.push(`<rect x="450" y="30" width="12" height="330" class="fp-wall-inner" />`);
      parts.push(`<rect x="30" y="360" width="740" height="12" class="fp-wall-inner" />`);

      // Stair arrival
      parts.push(`<rect x="40" y="384" width="180" height="96" class="fp-stair-bg" />`);
      for (let sx = 64; sx <= 200; sx += 24) {
        parts.push(`<line x1="${sx}" y1="384" x2="${sx}" y2="480" class="fp-stair-step" />`);
      }
      parts.push(`<line x1="206" y1="432" x2="56" y2="432" class="fp-stair-arrow" />`);
      parts.push(`<polyline points="68,422 56,432 68,442" class="fp-stair-arrow" />`);

      // Doorways
      parts.push(`<rect x="260" y="358" width="70" height="16" class="fp-door-gap" />`);
      parts.push(`<rect x="540" y="358" width="70" height="16" class="fp-door-gap" />`);

      // Exterior windows
      parts.push(`<rect x="120" y="6" width="220" height="18" class="fp-window" />`);
      parts.push(`<rect x="540" y="6" width="150" height="18" class="fp-window" />`);
    }
    return parts.join('');
  }

  function renderCustomCadArchSvg(floor, bounds) {
    const parts = [];
    // Faint outer envelope reference so 3D multilayer plates read clearly
    if (bounds) {
      parts.push(
        `<rect x="${bounds.minX}" y="${bounds.minY}" width="${bounds.widthCm}" height="${bounds.heightCm}" class="fp-void-envelope" />`,
      );
    }
    for (const wp of floor.wallPolys || []) {
      const ptsStr = pointsToSvgString(wp.points);
      const cls = `fp-cad-poly fp-cad-kind-${escapeHtml(wp.kind || 'inner')}`;
      if (wp.closed) {
        parts.push(`<polygon points="${ptsStr}" class="${cls}" />`);
      } else {
        parts.push(`<polyline points="${ptsStr}" class="${cls}" />`);
      }
    }
    for (const ws of floor.wallSegments || []) {
      const cls = `fp-cad-seg fp-cad-kind-${escapeHtml(ws.kind || 'inner')}`;
      parts.push(`<line x1="${ws.x1}" y1="${ws.y1}" x2="${ws.x2}" y2="${ws.y2}" class="${cls}" />`);
    }
    for (const tn of floor.textNotes || []) {
      parts.push(`<text x="${tn.x}" y="${tn.y}" class="fp-arch-note">${escapeHtml(tn.text)}</text>`);
    }
    return parts.join('');
  }

  function renderOuterDimsSvg(bounds) {
    if (!bounds) return '';
    const minX = bounds.minX || 0;
    const minY = bounds.minY || 0;
    const w = bounds.widthCm || (bounds.maxX - minX) || 800;
    const h = bounds.heightCm || (bounds.maxY - minY) || 600;
    const maxX = minX + w;
    const maxY = minY + h;
    const midX = minX + w / 2;
    const midY = minY + h / 2;

    return `
      <g class="fp-dims-outer">
        <line x1="${minX}" y1="${minY - 26}" x2="${maxX}" y2="${minY - 26}" />
        <line x1="${minX}" y1="${minY - 34}" x2="${minX}" y2="${minY - 18}" />
        <line x1="${maxX}" y1="${minY - 34}" x2="${maxX}" y2="${minY - 18}" />
        <text x="${midX}" y="${minY - 33}">${Math.round(w)} cm (außen)</text>

        <line x1="${minX - 30}" y1="${minY}" x2="${minX - 30}" y2="${maxY}" />
        <line x1="${minX - 38}" y1="${minY}" x2="${minX - 22}" y2="${minY}" />
        <line x1="${minX - 38}" y1="${maxY}" x2="${minX - 22}" y2="${maxY}" />
        <text x="${minX - 44}" y="${midY}" transform="rotate(-90 ${minX - 44} ${midY})">${Math.round(h)} cm</text>

        <line x1="${maxX + 30}" y1="${minY}" x2="${maxX + 30}" y2="${maxY}" />
        <line x1="${maxX + 22}" y1="${minY}" x2="${maxX + 38}" y2="${minY}" />
        <line x1="${maxX + 22}" y1="${maxY}" x2="${maxX + 38}" y2="${maxY}" />
        <text x="${maxX + 46}" y="${midY}" transform="rotate(90 ${maxX + 46} ${midY})">${Math.round(h)} cm</text>

        <g class="fp-compass" transform="translate(${minX - 42}, ${minY - 28})">
          <circle cx="0" cy="0" r="14" />
          <polygon points="0,-10 4,4 0,1 -4,4" />
          <text x="0" y="12">N</text>
        </g>
      </g>
    `;
  }

  function renderRoomPinsSvg(room, data) {
    if (!data) return '';
    const switchables = fp.prefs.showOffPins
      ? [...data.activeSwitchables, ...data.inactiveSwitchables]
      : [...data.activeSwitchables];
    if (!switchables.length) return '';

    const box = room.pinsBox || { x: room.labelPos[0] - 60, y: room.labelPos[1] + 24, w: 140, h: 48 };
    const maxPins = box.w > 400 ? 8 : box.w > 220 ? 5 : 3;
    const shown = switchables.slice(0, maxPins);
    const overflow = switchables.length - shown.length;

    const pillH = 26;
    const gap = 8;
    const cols = box.w > 460 ? 3 : box.w > 260 ? 2 : 1;
    const pillW = Math.min(182, Math.max(76, Math.floor((box.w - gap * (cols - 1)) / cols)));

    const out = [];
    shown.forEach((cluster, idx) => {
      const col = idx % cols;
      const row = Math.floor(idx / cols);
      const x = box.x + col * (pillW + gap);
      const y = box.y + row * (pillH + gap);
      if (y + pillH > box.y + box.h + 18) return;

      const offline = Boolean(cluster.primary.unresponsive || cluster.primary.defect || cluster.primary.reachable === false);
      const isOn = !offline && clusterPrimaryActive(cluster);
      const cat = getClusterCategory(cluster);
      const bright = clusterBrightness(cluster);
      const label = shortPinLabel(cluster.title, data.roomName);
      const sub = offline ? ' (offl.)' : isOn && cluster.primary.effectiveType === 'dimmable_light' && bright < 100 ? ` ${bright}%` : '';

      out.push(`
        <g class="fp-pin ${offline ? 'is-unresponsive' : isOn ? 'is-on' : 'is-off'} fp-pin-${cat}"
           data-fp-action="toggle-pin"
           data-cluster-id="${escapeHtml(cluster.id)}"
           role="button"
           tabindex="0">
          <title>${escapeHtml(cluster.title)} — ${offline ? 'UNRESPONSIVE / OFFLINE (No Power)' : isOn ? 'ON (click to turn OFF)' : 'OFF (click to turn ON)'}</title>
          <rect x="${x}" y="${y}" width="${pillW}" height="${pillH}" rx="13" />
          <circle cx="${x + 13}" cy="${y + pillH / 2}" r="4.8" class="fp-pin-dot" />
          <text x="${x + 24}" y="${y + 17.5}">${escapeHtml(label + sub)}</text>
        </g>
      `);
    });

    if (overflow > 0) {
      out.push(`
        <g class="fp-pin-more">
          <text x="${box.x + 4}" y="${box.y + box.h + 6}">+${overflow} more (click room)</text>
        </g>
      `);
    }

    return out.join('');
  }

  function renderFloorSvg(floor, doc = fp.doc, previewOnly = false) {
    const showDims = !previewOnly && fp.prefs.showDimensions;
    const viewBox = getSvgViewBox(doc);
    const roomPolys = [];
    const roomOverlays = [];
    const roomDimLines = [];

    for (const room of floor.rooms || []) {
      const data = previewOnly ? null : fp.slotData.get(room.id);
      const roomName = data ? data.roomName : doc.roomBindings?.[room.id] || room.defaultRoom;
      const selected = !previewOnly && fp.selectedSlotId === room.id;
      const hasLightOn = Boolean(data && data.activeLightCount > 0);
      const hasPowerOn = Boolean(data && data.activePowerCount > 0);
      const anyOn = hasLightOn || hasPowerOn;
      const glowOpacity = hasLightOn
        ? (0.16 + (data.maxLightBrightness / 100) * 0.24).toFixed(2)
        : hasPowerOn
          ? '0.18'
          : '0';

      const classes = [
        'fp-room-poly',
        selected ? 'is-selected' : '',
        hasLightOn ? 'is-lit-warm' : hasPowerOn ? 'is-lit-cool' : 'is-dark',
      ]
        .filter(Boolean)
        .join(' ');

      roomPolys.push(`
        <polygon
          class="${classes}"
          points="${pointsToSvgString(room.points)}"
          ${previewOnly ? '' : `data-fp-action="select-room" data-slot-id="${escapeHtml(room.id)}"`}
          style="${anyOn ? `--room-glow-op:${glowOpacity}` : ''}"
        >
          <title>${escapeHtml(roomName)}${room.dimsLabel ? ` (${room.dimsLabel})` : ''}</title>
        </polygon>
      `);

      if (showDims && room.dimLines) {
        for (const dl of room.dimLines) {
          const vertical = Math.abs(dl.x1 - dl.x2) < 1;
          const mx = (dl.x1 + dl.x2) / 2;
          const my = (dl.y1 + dl.y2) / 2;
          roomDimLines.push(`
            <g class="fp-dim-inner">
              <line x1="${dl.x1}" y1="${dl.y1}" x2="${dl.x2}" y2="${dl.y2}" />
              <text x="${mx}" y="${my - 4}" ${vertical ? `transform="rotate(-90 ${mx} ${my})"` : ''}>${escapeHtml(dl.text)}</text>
            </g>
          `);
        }
      }

      const [lx, ly] = room.labelPos || [0, 0];
      const tempText = data && data.measuredTemp !== null ? `${data.measuredTemp.toFixed(1)}°C` : '';
      const totalSw = data ? data.activeSwitchables.length + data.inactiveSwitchables.length : 0;
      const statusBadge = previewOnly
        ? `${room.areaM2.toFixed(1)} m²`
        : data.activeSwitchables.length > 0
          ? `${data.activeSwitchables.length}/${totalSw} ON`
          : totalSw > 0
            ? `${totalSw} off`
            : data.thermostats.length
              ? 'Climate'
              : '—';

      roomOverlays.push(`
        <g class="fp-room-meta" pointer-events="none">
          <text x="${lx}" y="${ly}" class="fp-room-title ${selected ? 'is-selected' : ''}">${escapeHtml(roomName)}</text>
          <text x="${lx}" y="${ly + 19}" class="fp-room-sub">
            ${previewOnly ? `${room.areaM2.toFixed(1)} m²${room.dimsLabel ? ` · ${room.dimsLabel}` : ''}` : `${room.areaM2.toFixed(1)} m²${tempText ? ` · ${tempText}${data.heatingOn ? ' 🔥' : ''}` : ''} · ${statusBadge}`}
          </text>
        </g>
      `);

      if (!previewOnly && data) {
        roomOverlays.push(renderRoomPinsSvg(room, data));
      }
    }

    const archSvg = floor.useBuiltInArch
      ? renderBuiltInArchSvg(floor.useBuiltInArch)
      : renderCustomCadArchSvg(floor, doc?.bounds);

    const outerDimsSvg = showDims ? renderOuterDimsSvg(doc?.bounds) : '';

    return `
      <svg class="fp-svg" viewBox="${viewBox}" xmlns="http://www.w3.org/2000/svg" role="img" aria-label="${escapeHtml(floor.name)} floorplan">
        <g class="fp-layer-rooms">${roomPolys.join('')}</g>
        <g class="fp-layer-arch">${archSvg}${outerDimsSvg}</g>
        <g class="fp-layer-dims">${roomDimLines.join('')}</g>
        <g class="fp-layer-overlays">${roomOverlays.join('')}</g>
      </svg>
    `;
  }

  function renderFloorPills() {
    const host = document.getElementById('fp-floor-pills');
    if (!host) return;
    const floors = getFloors();
    const activeFloor = fp.prefs.activeFloor;
    host.innerHTML = `
      <button class="fp-seg-btn ${activeFloor === 'all' ? 'active' : ''}" data-fp-floor="all">All Floors (${floors.length})</button>
      ${floors
        .map(
          (f) =>
            `<button class="fp-seg-btn ${activeFloor === f.id ? 'active' : ''}" data-fp-floor="${escapeHtml(f.id)}">${escapeHtml(f.name)} (${escapeHtml(f.elevation)})</button>`,
        )
        .join('')}
    `;

    const sourcePill = document.getElementById('fp-source-badge');
    if (sourcePill && fp.doc) {
      sourcePill.textContent = fp.hasCustom
        ? `CAD: ${fp.doc.sourceFileName || fp.doc.source.toUpperCase()}`
        : 'Sample Blueprint (800 × 600 cm)';
      sourcePill.className = `chip ${fp.hasCustom ? 'chip-online' : ''}`;
    }
  }

  function renderSummaryStrip() {
    const el = document.getElementById('fp-summary-strip');
    if (!el) return;

    let lightsOn = 0;
    let lightsTotal = 0;
    let powerOn = 0;
    let powerTotal = 0;
    let blindsClosed = 0;
    let blindsTotal = 0;
    const temps = [];

    for (const data of fp.slotData.values()) {
      for (const c of [...data.activeSwitchables, ...data.inactiveSwitchables]) {
        const cat = getClusterCategory(c);
        const on = clusterPrimaryActive(c);
        if (cat === 'light') {
          lightsTotal++;
          if (on) lightsOn++;
        } else {
          powerTotal++;
          if (on) powerOn++;
        }
      }
      for (const b of data.blinds) {
        blindsTotal++;
        const rawPos = b.primary.state?.position ?? 0;
        const pos = b.primary.override?.invertPosition ? 100 - rawPos : rawPos;
        if (pos > 50) blindsClosed++;
      }
      if (data.measuredTemp !== null) temps.push(data.measuredTemp);
    }
    const avgTemp = temps.length ? (temps.reduce((a, b) => a + b, 0) / temps.length).toFixed(1) : '—';

    el.innerHTML = `
      <button class="fp-stat-pill ${lightsOn > 0 ? 'is-warm' : ''} ${fp.selectedSlotId === '__active__' ? 'is-selected' : ''}" data-fp-action="select-active-all" title="Show all active devices across all floors">
        <span class="fp-stat-dot warm"></span>
        <span>Lights: <strong>${lightsOn}</strong> / ${lightsTotal} on</span>
      </button>
      <button class="fp-stat-pill ${powerOn > 0 ? 'is-cool' : ''}" data-fp-action="select-active-all" title="Show all active plugs, pumps &amp; switches">
        <span class="fp-stat-dot cool"></span>
        <span>Switches &amp; Pumps: <strong>${powerOn}</strong> / ${powerTotal} on</span>
      </button>
      <div class="fp-stat-pill">
        <span class="fp-stat-dot slate"></span>
        <span>Blinds: <strong>${blindsClosed}</strong>/${blindsTotal} closed</span>
      </div>
      <div class="fp-stat-pill">
        <span class="fp-stat-dot accent"></span>
        <span>Avg Indoor: <strong>${avgTemp}${avgTemp === '—' ? '' : '°C'}</strong></span>
      </div>
    `;
  }

  function renderStage() {
    const stageEl = document.getElementById('fp-stage');
    if (!stageEl || !fp.doc) return;

    const floors = getFloors();
    const mode = fp.prefs.viewMode;
    const activeFloor = fp.prefs.activeFloor;

    const controls3d = document.getElementById('fp-3d-controls');
    if (controls3d) controls3d.classList.toggle('hidden', mode !== '3d');

    document.querySelectorAll('[data-fp-mode]').forEach((b) => {
      b.classList.toggle('active', b.dataset.fpMode === mode);
    });

    if (mode === '2d') {
      const floorsToShow = activeFloor === 'all' ? floors : floors.filter((f) => f.id === activeFloor);
      stageEl.className = `fp-stage fp-stage-2d ${floorsToShow.length === 1 ? 'is-single' : 'is-multi'}`;
      stageEl.innerHTML = floorsToShow
        .map((floor) => {
          const floorActiveCount = (floor.rooms || []).reduce(
            (sum, r) => sum + (fp.slotData.get(r.id)?.activeSwitchables.length || 0),
            0,
          );
          return `
            <div class="fp-floor-card ${floorActiveCount > 0 ? 'has-active' : ''}" data-floor-id="${escapeHtml(floor.id)}">
              <div class="fp-floor-card-head">
                <div class="fp-floor-title-wrap">
                  <span class="fp-floor-elev">${escapeHtml(floor.elevation)}</span>
                  <h3>${escapeHtml(floor.name)}</h3>
                </div>
                <div class="fp-floor-card-badges">
                  ${
                    floorActiveCount > 0
                      ? `<span class="badge badge-warn">${floorActiveCount} active</span>`
                      : '<span class="badge badge-off">All off</span>'
                  }
                  ${
                    activeFloor === 'all' && floors.length > 1
                      ? `<button class="btn btn-sm btn-secondary" data-fp-action="focus-floor" data-floor-id="${escapeHtml(floor.id)}">Focus</button>`
                      : floors.length > 1
                        ? `<button class="btn btn-sm btn-secondary" data-fp-action="focus-floor" data-floor-id="all">All Floors</button>`
                        : ''
                  }
                </div>
              </div>
              <div class="fp-svg-wrap">${renderFloorSvg(floor)}</div>
            </div>
          `;
        })
        .join('');
    } else {
      const spread = Number(fp.prefs.layerSpread) || 135;
      const midIndex = (floors.length - 1) / 2;
      stageEl.className = 'fp-stage fp-stage-3d';
      stageEl.innerHTML = `
        <div class="fp-3d-viewport" id="fp-3d-viewport">
          <div class="fp-3d-hint">Drag to orbit · Click any floor badge to solo · Click a room or glowing pin to control</div>
          <div class="fp-3d-scene" id="fp-3d-scene"
               style="transform: rotateX(${fp.prefs.rotX}deg) rotateZ(${fp.prefs.rotZ}deg);">
            ${floors
              .map((floor, idx) => {
                const floorActiveCount = (floor.rooms || []).reduce(
                  (sum, r) => sum + (fp.slotData.get(r.id)?.activeSwitchables.length || 0),
                  0,
                );
                const isFocused = activeFloor === 'all' || activeFloor === floor.id;
                const zOffset = Math.round((idx - midIndex) * spread);
                return `
                  <div class="fp-3d-plate fp-3d-plate-lvl-${idx % 4} ${isFocused ? 'is-focused' : 'is-dimmed'} ${floorActiveCount > 0 ? 'has-active' : ''}"
                       style="transform: translateZ(${zOffset}px);"
                       data-floor-id="${escapeHtml(floor.id)}"
                       data-plate-idx="${idx}">
                    <button class="fp-3d-label" data-fp-action="toggle-floor-solo" data-floor-id="${escapeHtml(floor.id)}" title="Click to focus / show all floors">
                      <span class="fp-3d-elev">${escapeHtml(floor.elevation)}</span>
                      <strong>${escapeHtml(floor.name)}</strong>
                      ${floorActiveCount > 0 ? `<span class="fp-3d-dot">${floorActiveCount}</span>` : ''}
                    </button>
                    <div class="fp-3d-svg-host">${renderFloorSvg(floor)}</div>
                  </div>
                `;
              })
              .join('')}
          </div>
        </div>
      `;
    }
  }

  function renderInspectorClusterRow(cluster) {
    const offline = Boolean(cluster.primary.unresponsive || cluster.primary.defect || cluster.primary.reachable === false);
    const isSw = isSwitchableType(cluster.primary.effectiveType);
    const active = !offline && (isSw ? clusterPrimaryActive(cluster) : cluster.members.some((m) => isDeviceActive(m)));
    const icon = TYPE_ICONS[cluster.primary.effectiveType] || TYPE_ICONS.light;
    const controlsHtml = cluster.isCluster
      ? buildClusterSummaryControlsHtml(cluster)
      : buildDeviceControlsHtml(cluster.primary);

    return `
      <div class="fp-insp-device ${offline ? 'is-unresponsive' : active ? 'is-active' : 'is-off'} type-${escapeHtml(cluster.primary.effectiveType)}">
        <div class="fp-insp-device-top">
          <div class="fp-insp-device-id">
            <span class="fp-insp-icon">${icon}</span>
            <div style="min-width:0">
              <div class="fp-insp-name" title="${escapeHtml(cluster.title)}">${escapeHtml(cluster.title)}</div>
              <div class="fp-insp-meta">
                <span>${escapeHtml(TYPE_LABELS[cluster.primary.effectiveType] || cluster.primary.effectiveType)}</span>
                ${offline ? '<span class="badge badge-danger">Offline</span>' : ''}
                ${cluster.isCluster ? `<span class="badge badge-custom">${cluster.members.length} entities</span>` : ''}
              </div>
            </div>
          </div>
          <button class="btn btn-sm btn-secondary" data-action="inspect" data-key="${escapeHtml(cluster.primary.key)}" title="Device details &amp; reassignment">⋯</button>
        </div>
        <div class="device-controls">${controlsHtml}</div>
      </div>
    `;
  }

  function renderUnmappedDrawerHtml() {
    if (!fp.unmappedClusters.length) return '';
    return `
      <details class="fp-unmapped-drawer">
        <summary>Unassigned / Other Devices (${fp.unmappedClusters.length})</summary>
        <div class="fp-insp-list" style="margin-top:10px">
          ${fp.unmappedClusters.map(renderInspectorClusterRow).join('')}
        </div>
      </details>
    `;
  }

  function renderInspector() {
    const el = document.getElementById('fp-inspector');
    if (!el || !fp.doc) return;

    if (fp.selectedSlotId === '__active__') {
      const items = fp.activeClustersAll;
      el.innerHTML = `
        <div class="fp-insp-head">
          <div>
            <span class="fp-floor-elev">Whole Home</span>
            <h2>Active Devices (${items.length})</h2>
            <p class="muted">Every light, plug, pump or switch currently turned ON across all floors.</p>
          </div>
        </div>
        ${
          items.length === 0
            ? '<div class="fp-insp-empty">All lights &amp; switches are currently OFF.</div>'
            : `<div class="fp-insp-section">
                <div class="fp-insp-list">
                  ${items
                    .map(({ cluster, slotId }) => {
                      const d = slotId ? fp.slotData.get(slotId) : null;
                      return `
                        <div class="fp-insp-active-wrap">
                          <div class="fp-insp-room-tag">${escapeHtml(d ? d.roomName : 'Unassigned')}</div>
                          ${renderInspectorClusterRow(cluster)}
                        </div>`;
                    })
                    .join('')}
                </div>
              </div>`
        }
        ${renderUnmappedDrawerHtml()}
      `;
      return;
    }

    const firstSlot = getAllSlots()[0];
    const data = fp.slotData.get(fp.selectedSlotId) || (firstSlot ? fp.slotData.get(firstSlot.id) : null);
    if (!data) {
      el.innerHTML = `
        <div class="fp-insp-empty">
          No rooms defined in this floorplan yet. Upload a multipage 2D CAD file with closed room polygons or reset to the default blueprint.
        </div>
        ${renderUnmappedDrawerHtml()}
      `;
      return;
    }

    const slot = data.slot;
    const floorObj = getFloors().find((f) => f.id === slot.floorId);

    const roomChoices = Array.from(
      new Set([data.roomName, slot.defaultRoom, ...state.rooms].filter(Boolean)),
    ).sort();

    const allLights = [...data.activeSwitchables, ...data.inactiveSwitchables].filter(
      (c) => getClusterCategory(c) === 'light',
    );
    const anyLightOn = data.activeLightCount > 0;

    el.innerHTML = `
      <div class="fp-insp-head">
        <div>
          <div class="fp-insp-kicker">
            <span class="fp-floor-elev">${escapeHtml(floorObj?.name || '')} · ${escapeHtml(floorObj?.elevation || '')}</span>
            <span class="badge badge-room">${escapeHtml(slot.dimsLabel || '')}${slot.dimsLabel ? ' · ' : ''}${slot.areaM2.toFixed(1)} m²</span>
          </div>
          <h2>${escapeHtml(data.roomName)}</h2>
        </div>
        ${
          allLights.length > 0
            ? `<button class="btn btn-sm ${anyLightOn ? 'btn-danger-outline' : 'btn-primary'}"
                       data-fp-action="room-lights-toggle"
                       data-slot-id="${escapeHtml(slot.id)}"
                       data-next-on="${!anyLightOn}">
                 ${anyLightOn ? 'All Lights Off' : 'All Lights On'}
               </button>`
            : ''
        }
      </div>

      <div class="fp-insp-binding">
        <label>
          <span>Linked SysAP Room (saved on server)</span>
          <select data-fp-action="rebind-slot" data-slot-id="${escapeHtml(slot.id)}">
            ${roomChoices
              .map((r) => `<option value="${escapeHtml(r)}" ${r === data.roomName ? 'selected' : ''}>${escapeHtml(r)}</option>`)
              .join('')}
          </select>
        </label>
      </div>

      ${
        data.clusters.length === 0
          ? `<div class="fp-insp-empty">No controllable free@home devices assigned to <strong>${escapeHtml(data.roomName)}</strong> yet.</div>`
          : `
            ${
              data.activeSwitchables.length > 0
                ? `<div class="fp-insp-section">
                     <div class="fp-insp-sec-title is-on">Active / On (${data.activeSwitchables.length})</div>
                     <div class="fp-insp-list">${data.activeSwitchables.map(renderInspectorClusterRow).join('')}</div>
                   </div>`
                : ''
            }
            ${
              data.inactiveSwitchables.length > 0
                ? `<div class="fp-insp-section">
                     <div class="fp-insp-sec-title">Inactive / Off (${data.inactiveSwitchables.length})</div>
                     <div class="fp-insp-list">${data.inactiveSwitchables.map(renderInspectorClusterRow).join('')}</div>
                   </div>`
                : ''
            }
            ${
              data.thermostats.length > 0
                ? `<div class="fp-insp-section">
                     <div class="fp-insp-sec-title">Climate &amp; Heating (${data.thermostats.length})</div>
                     <div class="fp-insp-list">${data.thermostats.map(renderInspectorClusterRow).join('')}</div>
                   </div>`
                : ''
            }
            ${
              data.blinds.length > 0
                ? `<div class="fp-insp-section">
                     <div class="fp-insp-sec-title">Blinds &amp; Shutters (${data.blinds.length})</div>
                     <div class="fp-insp-list">${data.blinds.map(renderInspectorClusterRow).join('')}</div>
                   </div>`
                : ''
            }
            ${
              data.sensors.length > 0
                ? `<div class="fp-insp-section">
                     <div class="fp-insp-sec-title">Sensors (${data.sensors.length})</div>
                     <div class="fp-insp-list">${data.sensors.map(renderInspectorClusterRow).join('')}</div>
                   </div>`
                : ''
            }
          `
      }

      ${renderUnmappedDrawerHtml()}
    `;
  }

  // ============================================================================
  // Multipage 2D CAD Upload Modal (DXF / SVG / JSON)
  // ============================================================================

  function openCadModal() {
    fp.uploadFiles = [];
    fp.draftDoc = null;
    fp.draftDiag = null;
    const modal = document.getElementById('cad-upload-modal');
    if (!modal) return;
    const fileInput = document.getElementById('cad-file-input');
    if (fileInput) fileInput.value = '';
    const resetBtn = document.getElementById('btn-cad-reset-default');
    if (resetBtn) resetBtn.classList.toggle('hidden', !fp.hasCustom);
    renderCadPreview();
    modal.classList.remove('hidden');
  }

  function closeCadModal() {
    const modal = document.getElementById('cad-upload-modal');
    if (modal) modal.classList.add('hidden');
  }

  async function parseDraftFiles() {
    if (!fp.uploadFiles.length) return;
    const splitMode = document.getElementById('cad-split-mode')?.value || 'auto';
    const unitScale = document.getElementById('cad-unit-scale')?.value || 'auto';
    const statusEl = document.getElementById('cad-parse-status');
    if (statusEl) {
      statusEl.className = 'test-result';
      statusEl.textContent = `Parsing ${fp.uploadFiles.length} CAD file(s)...`;
    }
    try {
      const res = await api('/api/floorplan/parse', {
        method: 'POST',
        body: JSON.stringify({
          files: fp.uploadFiles,
          options: { splitMode, unitScale },
        }),
      });
      fp.draftDoc = res.floorplan;
      fp.draftDiag = res.diagnostics;
      renderCadPreview();
    } catch (err) {
      fp.draftDoc = null;
      fp.draftDiag = null;
      renderCadPreview(err.message);
    }
  }

  function renderCadPreview(errorMsg = '') {
    const statusEl = document.getElementById('cad-parse-status');
    const previewWrap = document.getElementById('cad-preview-wrap');
    const applyBtn = document.getElementById('btn-cad-apply');
    const filesHint = document.getElementById('cad-selected-files');

    if (filesHint) {
      filesHint.textContent = fp.uploadFiles.length
        ? fp.uploadFiles.map((f) => f.name).join(' · ')
        : 'Drop a multipage .dxf, multiple .dxf/.svg files (one per floor), or a .json floorplan here';
    }

    if (errorMsg) {
      if (statusEl) {
        statusEl.className = 'test-result err';
        statusEl.innerHTML = `<strong>CAD Parse Error:</strong> ${escapeHtml(errorMsg)}`;
      }
      if (previewWrap) previewWrap.classList.add('hidden');
      if (applyBtn) applyBtn.disabled = true;
      return;
    }

    if (!fp.draftDoc || !fp.draftDiag) {
      if (statusEl) statusEl.className = 'test-result hidden';
      if (previewWrap) previewWrap.classList.add('hidden');
      if (applyBtn) applyBtn.disabled = true;
      return;
    }

    const d = fp.draftDiag;
    const doc = fp.draftDoc;

    if (statusEl) {
      const warnHtml = d.warnings?.length
        ? `<ul class="cad-warn-list">${d.warnings.map((w) => `<li>${escapeHtml(w)}</li>`).join('')}</ul>`
        : '';
      statusEl.className = 'test-result ok';
      statusEl.innerHTML = `
        <strong>Parsed ${escapeHtml(d.splitStrategy)}</strong> —
        <strong>${d.floorCount}</strong> floor${d.floorCount === 1 ? '' : 's'},
        <strong>${d.roomCount}</strong> room${d.roomCount === 1 ? '' : 's'},
        <strong>${d.wallCount}</strong> CAD wall/line element${d.wallCount === 1 ? '' : 's'}
        · Bounds: <strong>${Math.round(doc.bounds.widthCm)} × ${Math.round(doc.bounds.heightCm)} cm</strong>
        · Units: ${escapeHtml(d.detectedUnits)}
        ${warnHtml}
      `;
    }

    if (previewWrap) {
      previewWrap.classList.remove('hidden');
      const sysapRooms = Array.from(new Set(state.rooms)).sort();

      previewWrap.innerHTML = `
        <div class="cad-preview-grid">
          ${doc.floors
            .map(
              (fl, idx) => `
            <div class="cad-preview-card">
              <div class="cad-preview-head">
                <input type="text" class="cad-floor-name" data-cad-floor-idx="${idx}" value="${escapeHtml(fl.name)}" aria-label="Floor name" />
                <label class="cad-elev-input">
                  <span>Elev (m)</span>
                  <input type="number" step="0.5" class="cad-floor-elev" data-cad-floor-idx="${idx}" value="${fl.elevationMeters}" />
                </label>
              </div>
              <div class="cad-preview-svg">${renderFloorSvg(fl, doc, true)}</div>
              <div class="cad-preview-rooms">
                ${
                  fl.rooms.length === 0
                    ? '<div class="muted" style="font-size:12px">No rooms detected on this page</div>'
                    : fl.rooms
                        .map((rm) => {
                          const bound = doc.roomBindings[rm.id] || rm.defaultRoom;
                          const opts = Array.from(new Set([bound, rm.defaultRoom, ...sysapRooms].filter(Boolean))).sort();
                          return `
                            <div class="cad-room-map-row">
                              <span class="cad-room-label" title="${escapeHtml(rm.dimsLabel || '')}">${escapeHtml(rm.archLabel || rm.defaultRoom)} <em>(${rm.areaM2.toFixed(1)} m²)</em></span>
                              <select class="cad-room-select" data-cad-room-id="${escapeHtml(rm.id)}">
                                ${opts
                                  .map((o) => `<option value="${escapeHtml(o)}" ${o === bound ? 'selected' : ''}>${escapeHtml(o)}</option>`)
                                  .join('')}
                              </select>
                            </div>`;
                        })
                        .join('')
                }
              </div>
            </div>
          `,
            )
            .join('')}
        </div>
      `;
    }

    if (applyBtn) applyBtn.disabled = false;
  }

  async function handleCadFileList(fileList) {
    const files = Array.from(fileList || []);
    if (!files.length) return;
    const loaded = [];
    for (const file of files) {
      if (file.size > 10 * 1024 * 1024) {
        toast(`File "${file.name}" exceeds 10 MB limit`, 'err');
        return;
      }
      const content = await file.text();
      loaded.push({ name: file.name, content });
    }
    fp.uploadFiles = loaded;
    await parseDraftFiles();
  }

  async function toggleCluster(cluster, explicitNextOn) {
    const primaryOffline = Boolean(cluster.primary.unresponsive || cluster.primary.defect || cluster.primary.reachable === false);
    if (cluster.hasParentGroup && cluster.primary.effectiveType !== 'excluded') {
      if (primaryOffline) {
        toast(`"${cluster.title}" is currently unresponsive / offline (no power)`, 'err');
        return;
      }
      const isOn = clusterPrimaryActive(cluster);
      const nextOn = explicitNextOn !== undefined ? explicitNextOn : !isOn;
      await api('/api/devices/command', {
        method: 'POST',
        body: JSON.stringify({ channelKey: cluster.primary.key, action: 'onOff', value: nextOn }),
      });
      return;
    }
    const targets = cluster.members.filter(
      (m) =>
        m.effectiveType !== 'excluded' &&
        !(m.unresponsive || m.defect || m.reachable === false) &&
        isSwitchableType(m.effectiveType),
    );
    if (!targets.length) {
      toast(`"${cluster.title}" is currently unresponsive / offline (no power)`, 'err');
      return;
    }
    const isOn = clusterPrimaryActive(cluster);
    const nextOn = explicitNextOn !== undefined ? explicitNextOn : !isOn;
    await Promise.all(
      targets.map((m) =>
        api('/api/devices/command', {
          method: 'POST',
          body: JSON.stringify({ channelKey: m.key, action: 'onOff', value: nextOn }),
        }),
      ),
    );
  }

  function render() {
    if (!fp.doc) return;
    computeRoomData();
    if (state.activeTab !== 'floorplan') return;
    renderFloorPills();
    renderSummaryStrip();
    renderStage();
    renderInspector();
  }

  function initEvents() {
    const panel = document.getElementById('panel-floorplan');
    if (!panel) return;

    const cbDims = document.getElementById('fp-toggle-dims');
    const cbOff = document.getElementById('fp-toggle-off');
    const spreadSlider = document.getElementById('fp-3d-spread');
    if (cbDims) cbDims.checked = fp.prefs.showDimensions;
    if (cbOff) cbOff.checked = fp.prefs.showOffPins;
    if (spreadSlider) spreadSlider.value = String(fp.prefs.layerSpread);

    panel.addEventListener('click', async (e) => {
      const modeBtn = e.target.closest('[data-fp-mode]');
      if (modeBtn) {
        fp.prefs.viewMode = modeBtn.dataset.fpMode;
        savePrefs();
        render();
        return;
      }

      const floorBtn = e.target.closest('[data-fp-floor]');
      if (floorBtn) {
        fp.prefs.activeFloor = floorBtn.dataset.fpFloor;
        savePrefs();
        render();
        return;
      }

      const camBtn = e.target.closest('[data-fp-cam]');
      if (camBtn) {
        const preset = camBtn.dataset.fpCam;
        if (preset === 'iso') {
          fp.prefs.rotX = 54;
          fp.prefs.rotZ = -32;
        } else if (preset === 'front') {
          fp.prefs.rotX = 62;
          fp.prefs.rotZ = 0;
        } else if (preset === 'right') {
          fp.prefs.rotX = 52;
          fp.prefs.rotZ = 34;
        } else if (preset === 'top') {
          fp.prefs.rotX = 28;
          fp.prefs.rotZ = -12;
        }
        savePrefs();
        const scene = document.getElementById('fp-3d-scene');
        if (scene) scene.style.transform = `rotateX(${fp.prefs.rotX}deg) rotateZ(${fp.prefs.rotZ}deg)`;
        return;
      }

      const fpActEl = e.target.closest('[data-fp-action]');
      if (fpActEl) {
        const act = fpActEl.dataset.fpAction;
        try {
          if (act === 'open-cad-modal') {
            openCadModal();
            return;
          }
          if (act === 'toggle-pin') {
            e.stopPropagation();
            const cluster = fp.clustersById.get(fpActEl.dataset.clusterId);
            if (cluster) await toggleCluster(cluster);
            return;
          }
          if (act === 'select-room') {
            fp.selectedSlotId = fpActEl.dataset.slotId;
            render();
            return;
          }
          if (act === 'select-active-all') {
            fp.selectedSlotId = '__active__';
            render();
            return;
          }
          if (act === 'focus-floor') {
            fp.prefs.activeFloor = fpActEl.dataset.floorId;
            savePrefs();
            render();
            return;
          }
          if (act === 'toggle-floor-solo') {
            const fid = fpActEl.dataset.floorId;
            fp.prefs.activeFloor = fp.prefs.activeFloor === fid ? 'all' : fid;
            savePrefs();
            render();
            return;
          }
          if (act === 'room-lights-toggle') {
            const data = fp.slotData.get(fpActEl.dataset.slotId);
            const nextOn = fpActEl.dataset.nextOn === 'true';
            if (data) {
              const lights = [...data.activeSwitchables, ...data.inactiveSwitchables].filter(
                (c) => getClusterCategory(c) === 'light',
              );
              await Promise.all(lights.map((c) => toggleCluster(c, nextOn)));
            }
            return;
          }
        } catch (err) {
          toast(err.message, 'err');
          return;
        }
      }

      const btn = e.target.closest('[data-action]');
      if (!btn) return;
      const action = btn.dataset.action;

      try {
        if (action === 'cluster-toggle') {
          const cluster = fp.clustersById.get(btn.dataset.clusterId);
          if (cluster) await toggleCluster(cluster, btn.dataset.on !== 'true');
          return;
        }
        const key = btn.dataset.key;
        const dev = state.devices.find((d) => d.key === key);
        if (!dev) return;

        if (action === 'toggle-onoff') {
          await api('/api/devices/command', {
            method: 'POST',
            body: JSON.stringify({ channelKey: key, action: 'onOff', value: btn.dataset.on !== 'true' }),
          });
        } else if (action === 'blind-pos') {
          const uiVal = Number(btn.dataset.val);
          const fahVal = dev.override?.invertPosition ? 100 - uiVal : uiVal;
          await api('/api/devices/command', {
            method: 'POST',
            body: JSON.stringify({ channelKey: key, action: 'blindPosition', value: fahVal }),
          });
        } else if (action === 'blind-stop') {
          await api('/api/devices/command', {
            method: 'POST',
            body: JSON.stringify({ channelKey: key, action: 'stopBlind' }),
          });
        } else if (action === 'temp-step') {
          await api('/api/devices/command', {
            method: 'POST',
            body: JSON.stringify({ channelKey: key, action: 'thermostatSetpoint', value: Number(btn.dataset.val) }),
          });
        } else if (action === 'toggle-thermostat') {
          await api('/api/devices/command', {
            method: 'POST',
            body: JSON.stringify({ channelKey: key, action: 'thermostatEnabled', value: btn.dataset.on !== 'true' }),
          });
        } else if (action === 'inspect') {
          openDeviceModal(dev);
        }
      } catch (err) {
        toast(err.message, 'err');
      }
    });

    panel.addEventListener('change', async (e) => {
      if (e.target.id === 'fp-toggle-dims') {
        fp.prefs.showDimensions = e.target.checked;
        savePrefs();
        render();
        return;
      }
      if (e.target.id === 'fp-toggle-off') {
        fp.prefs.showOffPins = e.target.checked;
        savePrefs();
        render();
        return;
      }
      const rebind = e.target.closest('[data-fp-action="rebind-slot"]');
      if (rebind) {
        try {
          const res = await api('/api/floorplan/bindings', {
            method: 'PUT',
            body: JSON.stringify({ roomBindings: { [rebind.dataset.slotId]: rebind.value } }),
          });
          setFloorplanPayload(res);
          toast(`Linked floorplan room to "${rebind.value}"`, 'ok');
        } catch (err) {
          toast(err.message, 'err');
        }
        return;
      }

      const el = e.target.closest('[data-action]');
      if (!el) return;
      const key = el.dataset.key;
      const dev = state.devices.find((d) => d.key === key);
      if (!dev) return;

      try {
        if (el.dataset.action === 'slider-brightness') {
          await api('/api/devices/command', {
            method: 'POST',
            body: JSON.stringify({ channelKey: key, action: 'brightness', value: Number(el.value) }),
          });
        } else if (el.dataset.action === 'slider-blind') {
          const uiVal = Number(el.value);
          const fahVal = dev.override?.invertPosition ? 100 - uiVal : uiVal;
          await api('/api/devices/command', {
            method: 'POST',
            body: JSON.stringify({ channelKey: key, action: 'blindPosition', value: fahVal }),
          });
        }
      } catch (err) {
        toast(err.message, 'err');
      }
    });

    panel.addEventListener('input', (e) => {
      if (e.target.id === 'fp-3d-spread') {
        fp.prefs.layerSpread = Number(e.target.value);
        savePrefs();
        const plates = document.querySelectorAll('.fp-3d-plate');
        const mid = (plates.length - 1) / 2;
        plates.forEach((plate, idx) => {
          plate.style.transform = `translateZ(${Math.round((idx - mid) * fp.prefs.layerSpread)}px)`;
        });
      }
    });

    // 3D Orbit Drag
    panel.addEventListener('pointerdown', (e) => {
      if (fp.prefs.viewMode !== '3d') return;
      if (!e.target.closest('#fp-3d-viewport')) return;
      if (e.target.closest('button, [data-fp-action="toggle-pin"]')) return;
      fp.dragging = true;
      fp.dragStartX = e.clientX;
      fp.dragStartY = e.clientY;
      fp.dragOriginRotZ = fp.prefs.rotZ;
      fp.dragOriginRotX = fp.prefs.rotX;
    });

    window.addEventListener('pointermove', (e) => {
      if (!fp.dragging) return;
      const dx = e.clientX - fp.dragStartX;
      const dy = e.clientY - fp.dragStartY;
      if (Math.abs(dx) < 3 && Math.abs(dy) < 3) return;
      fp.prefs.rotZ = Math.max(-75, Math.min(75, fp.dragOriginRotZ - dx * 0.35));
      fp.prefs.rotX = Math.max(22, Math.min(76, fp.dragOriginRotX - dy * 0.25));
      const scene = document.getElementById('fp-3d-scene');
      if (scene) {
        scene.style.transform = `rotateX(${fp.prefs.rotX.toFixed(1)}deg) rotateZ(${fp.prefs.rotZ.toFixed(1)}deg)`;
      }
    });

    window.addEventListener('pointerup', () => {
      if (!fp.dragging) return;
      fp.dragging = false;
      savePrefs();
    });

    // CAD Upload Modal Events
    const modal = document.getElementById('cad-upload-modal');
    if (modal) {
      document.getElementById('btn-cad-modal-close')?.addEventListener('click', closeCadModal);
      document.getElementById('btn-cad-cancel')?.addEventListener('click', closeCadModal);
      modal.addEventListener('click', (e) => {
        if (e.target === modal) closeCadModal();
      });

      const dropzone = document.getElementById('cad-dropzone');
      const fileInput = document.getElementById('cad-file-input');
      if (fileInput) {
        fileInput.addEventListener('change', (e) => handleCadFileList(e.target.files));
      }
      if (dropzone) {
        dropzone.addEventListener('dragover', (e) => {
          e.preventDefault();
          dropzone.classList.add('is-dragover');
        });
        dropzone.addEventListener('dragleave', () => dropzone.classList.remove('is-dragover'));
        dropzone.addEventListener('drop', (e) => {
          e.preventDefault();
          dropzone.classList.remove('is-dragover');
          handleCadFileList(e.dataTransfer?.files);
        });
      }

      document.getElementById('cad-split-mode')?.addEventListener('change', parseDraftFiles);
      document.getElementById('cad-unit-scale')?.addEventListener('change', parseDraftFiles);

      // Inline editing of draft floor names, elevations, and room bindings in preview
      modal.addEventListener('input', (e) => {
        if (!fp.draftDoc) return;
        const nameIn = e.target.closest('.cad-floor-name');
        if (nameIn) {
          const idx = Number(nameIn.dataset.cadFloorIdx);
          if (fp.draftDoc.floors[idx]) fp.draftDoc.floors[idx].name = nameIn.value;
          return;
        }
        const elevIn = e.target.closest('.cad-floor-elev');
        if (elevIn) {
          const idx = Number(elevIn.dataset.cadFloorIdx);
          const v = Number.parseFloat(elevIn.value);
          if (fp.draftDoc.floors[idx] && Number.isFinite(v)) {
            fp.draftDoc.floors[idx].elevationMeters = v;
          }
        }
      });

      modal.addEventListener('change', (e) => {
        if (!fp.draftDoc) return;
        const sel = e.target.closest('.cad-room-select');
        if (sel) {
          fp.draftDoc.roomBindings[sel.dataset.cadRoomId] = sel.value;
        }
      });

      document.getElementById('btn-cad-apply')?.addEventListener('click', async () => {
        if (!fp.draftDoc) return;
        try {
          const res = await api('/api/floorplan', {
            method: 'PUT',
            body: JSON.stringify({ floorplan: fp.draftDoc }),
          });
          setFloorplanPayload(res);
          closeCadModal();
          toast(`Floorplan updated from "${fp.draftDoc.sourceFileName || '2D CAD'}" (${res.floorplan.floors.length} floors)!`, 'ok');
        } catch (err) {
          toast(err.message, 'err');
        }
      });

      document.getElementById('btn-cad-sync-sysap')?.addEventListener('click', async () => {
        try {
          const res = await api('/api/floorplan/sync-sysap', { method: 'POST' });
          fp.uploadFiles = [];
          fp.draftDoc = res.floorplan;
          fp.draftDiag = res.diagnostics;
          renderCadPreview();
          toast('Generated multi-floor schematic from live SysAP REST floors — review & click Apply', 'info');
        } catch (err) {
          toast(err.message, 'err');
        }
      });

      document.getElementById('btn-cad-reset-default')?.addEventListener('click', async () => {
        if (!confirm('Reset floorplan back to the built-in 3-floor architectural blueprint?')) return;
        try {
          const res = await api('/api/floorplan', { method: 'DELETE' });
          setFloorplanPayload(res);
          closeCadModal();
          toast('Restored built-in 3-floor blueprint', 'info');
        } catch (err) {
          toast(err.message, 'err');
        }
      });
    }
  }

  return {
    init: initEvents,
    load: loadFloorplan,
    setPayload: setFloorplanPayload,
    render,
  };
}
__FAH_MATTER_EOF_PUBLIC_FLOORPLAN_JS__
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
  chmod 0750 "${CONF_DIR}" "${DATA_DIR}" "${DATA_DIR}/matter" "${LOG_DIR}"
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

  if [[ -n "${SYSAP_ENV_FILE}" && -f "${SYSAP_ENV_FILE}" ]]; then
    # shellcheck disable=SC1090
    source "${SYSAP_ENV_FILE}"
    sysap_host="${SYSAP_HOST:-}"
    sysap_proto="${SYSAP_PROTOCOL:-http}"
    sysap_port="${SYSAP_PORT:-80}"
    sysap_user="${SYSAP_USERNAME:-}"
    sysap_pass="${SYSAP_PASSWORD:-}"
  fi

  msg_info "Seeding initial ${CONF_DIR}/config.json..."
  SEED_HOST="${sysap_host}" \
  SEED_PROTO="${sysap_proto}" \
  SEED_PORT="${sysap_port}" \
  SEED_USER="${sysap_user}" \
  SEED_PASS="${sysap_pass}" \
  WEB_PORT="${WEB_PORT}" \
  MATTER_PORT="${MATTER_PORT}" \
  BRIDGE_NAME="${BRIDGE_NAME}" \
  node -e '
    const crypto = require("node:crypto");
    const fs = require("node:fs");
    const invalid = new Set([0,11111111,22222222,33333333,44444444,55555555,66666666,77777777,88888888,99999999,12345678,87654321]);
    let passcode = 20202027;
    for (let i = 0; i < 50; i++) {
      const c = crypto.randomInt(1, 99999999);
      if (!invalid.has(c)) { passcode = c; break; }
    }
    const cfg = {
      version: 1,
      sysap: {
        host: process.env.SEED_HOST || "",
        protocol: process.env.SEED_PROTO === "https" ? "https" : "http",
        port: Number(process.env.SEED_PORT || 80),
        username: process.env.SEED_USER || "",
        password: process.env.SEED_PASS || "",
        sysapUuid: "00000000-0000-0000-0000-000000000000",
        rejectUnauthorized: false,
        pollFallbackSeconds: 300
      },
      matter: {
        port: Number(process.env.MATTER_PORT || 5540),
        passcode,
        discriminator: crypto.randomInt(0, 4096),
        bridgeName: process.env.BRIDGE_NAME || "free@home Matter Bridge",
        vendorName: "free@home Open Bridge",
        productName: "free@home Matter Bridge",
        vendorId: 65521,
        productId: 32769,
        serialNumber: "FAH-" + crypto.randomBytes(4).toString("hex").toUpperCase(),
        storagePath: "/var/lib/matterbridge-freeathome/matter",
        networkInterface: ""
      },
      web: {
        host: "0.0.0.0",
        port: Number(process.env.WEB_PORT || 8080)
      },
      logging: {
        level: "info",
        maxMemoryEntries: 2000,
        logFilePath: "/var/log/matterbridge-freeathome/bridge.jsonl"
      },
      overrides: {}
    };
    fs.writeFileSync("/etc/matterbridge-freeathome/config.json", JSON.stringify(cfg, null, 2) + "\n", { mode: 0o600 });
  '

  chown "${APP_USER}:${APP_USER}" "${CONF_DIR}/config.json"
  chmod 0600 "${CONF_DIR}/config.json"
  msg_ok "Initialized ${CONF_DIR}/config.json."
}

install_systemd_service() {
  msg_info "Installing ${APP_NAME}.service..."
  cat <<EOF >/etc/systemd/system/${APP_NAME}.service
[Unit]
Description=free@home Matter Bridge & Web UI
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${APP_USER}
Group=${APP_USER}
WorkingDirectory=${APP_DIR}
Environment=NODE_ENV=production
Environment=CONFIG_PATH=${CONF_DIR}/config.json
Environment=DATA_DIR=${DATA_DIR}
Environment=MATTER_STORAGE_PATH=${DATA_DIR}/matter
Environment=LOG_FILE=${LOG_DIR}/bridge.jsonl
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
systemctl restart matterbridge-freeathome.service
echo "✓ matterbridge-freeathome updated and restarted."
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
