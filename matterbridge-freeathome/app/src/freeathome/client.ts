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
