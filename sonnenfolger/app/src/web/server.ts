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
