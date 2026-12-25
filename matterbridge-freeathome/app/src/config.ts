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
