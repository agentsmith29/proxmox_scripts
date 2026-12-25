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
