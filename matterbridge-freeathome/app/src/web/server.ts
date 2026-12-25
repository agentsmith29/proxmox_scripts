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
