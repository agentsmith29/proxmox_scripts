import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { describe, it } from 'node:test';
import { WebSocketServer } from 'ws';
import { bootstrap } from '../src/index.js';
import {
  computeFacadeIncidence,
  computePolygonSides,
  dateAtLocalMinute,
  evaluateCurve,
  generatePresetCurves,
  getSolarPosition,
  getSunDaySummary,
} from '../src/solar/sun.js';
import { classifyWmoCode, parseGoogleMapsCoords } from '../src/weather/provider.js';

const MOCK_UUID = '11111111-2222-3333-4444-555555555555';
const MOCK_USER = 'test-uuid';
const MOCK_PASS = 'test-pass';

function buildMockSysApConfig() {
  return {
    [MOCK_UUID]: {
      sysapName: 'Mock Sonnenfolger SysAP',
      floorplan: {
        floors: {
          '02': { name: 'Obergeschoss', rooms: { '01': { name: 'Wohnzimmer' } } },
          '04': { name: 'Dachgeschoss', rooms: { '06': { name: 'Studio' } } },
        },
      },
      devices: {
        '7EB100000001': {
          displayName: 'Weather station',
          channels: {
            ch0000: {
              displayName: 'Brightness sensor',
              functionID: '0041',
              outputs: { odp0001: { pairingID: 1027, value: '45000' } },
            },
            ch0002: {
              displayName: 'Temperature sensor',
              functionID: '0043',
              outputs: {
                odp0000: { pairingID: 38, value: '0' },
                odp0001: { pairingID: 1024, value: '26.4' },
              },
            },
            ch0003: {
              displayName: 'Wind sensor',
              functionID: '0044',
              outputs: {
                odp0000: { pairingID: 37, value: '0' },
                odp0003: { pairingID: 1028, value: '2.1' },
              },
            },
          },
        },
        ABB700000001: {
          displayName: 'Blind Actuator 4-gang',
          channels: {
            ch0001: {
              displayName: 'Dachfenster',
              functionID: '0062',
              floor: '04',
              room: '06',
              inputs: {
                idp0000: { pairingID: 32, value: '0' },
                idp0002: { pairingID: 35, value: '0' },
              },
              outputs: {
                odp0001: { pairingID: 289, value: '0' },
              },
            },
            ch0002: {
              displayName: 'Wohnzimmer Süden 1',
              functionID: '0009',
              floor: '02',
              room: '01',
              inputs: {
                idp0000: { pairingID: 32, value: '0' },
                idp0001: { pairingID: 33, value: '0' },
                idp0002: { pairingID: 35, value: '0' },
                idp0003: { pairingID: 36, value: '0' },
              },
              outputs: {
                odp0001: { pairingID: 289, value: '0' },
                odp0002: { pairingID: 290, value: '0' },
              },
            },
            ch0003: {
              displayName: 'Wohnzimmer Süden 2',
              functionID: '0009',
              floor: '02',
              room: '01',
              inputs: {
                idp0000: { pairingID: 32, value: '0' },
                idp0002: { pairingID: 35, value: '0' },
                idp0003: { pairingID: 36, value: '0' },
              },
              outputs: {
                odp0001: { pairingID: 289, value: '0' },
                odp0002: { pairingID: 290, value: '0' },
              },
            },
          },
        },
      },
    },
  };
}

describe('Solar Physics, House Polygon Geometry & 0-24h Curves', () => {
  it('computes accurate solar azimuth, elevation, and solstice bounds for Vienna (48.21N, 16.37E)', () => {
    const summerNoon = getSolarPosition(dateAtLocalMinute('2026-06-21', 780, 'Europe/Vienna'), 48.2082, 16.3738, 'Europe/Vienna');
    assert.ok(summerNoon.elevationDeg > 63 && summerNoon.elevationDeg < 67, `Expected ~65.2 deg, got ${summerNoon.elevationDeg}`);
    assert.ok(summerNoon.azimuthDeg > 170 && summerNoon.azimuthDeg < 190);
    assert.ok(summerNoon.clearSkyDniWm2 > 750);

    const winterNoon = getSolarPosition(dateAtLocalMinute('2026-12-21', 720, 'Europe/Vienna'), 48.2082, 16.3738, 'Europe/Vienna');
    assert.ok(winterNoon.elevationDeg > 17 && winterNoon.elevationDeg < 20, `Expected ~18.4 deg, got ${winterNoon.elevationDeg}`);

    const summary = getSunDaySummary('2026-06-21', 48.2082, 16.3738, 'Europe/Vienna');
    assert.ok(summary.sunriseMinute !== null && summary.sunriseMinute < 330);
    assert.ok(summary.sunsetMinute !== null && summary.sunsetMinute > 1230);
  });

  it('computes identical outward facade normals for both CW and CCW house polygons (and arbitrary L-shapes)', () => {
    const rectCw = [
      { lat: 48.2083, lng: 16.3737 }, // NW
      { lat: 48.2083, lng: 16.3739 }, // NE -> North wall faces 0 deg
      { lat: 48.2081, lng: 16.3739 }, // SE -> East wall faces 90 deg
      { lat: 48.2081, lng: 16.3737 }, // SW -> South wall faces 180 deg, West wall faces 270 deg
    ];
    const rectCcw = [...rectCw].reverse();

    const cwSides = computePolygonSides(rectCw);
    const ccwSides = computePolygonSides(rectCcw);
    assert.equal(cwSides.length, 4);
    assert.equal(ccwSides.length, 4);

    // Check North, East, South, West outward azimuths on CW polygon
    const cwAz = cwSides.map((s) => Math.round(s.outwardAzimuthDeg) % 360);
    assert.deepEqual(cwAz, [0, 90, 180, 270]);

    // CCW polygon must produce the EXACT same set of outward azimuths
    const ccwSet = new Set(ccwSides.map((s) => Math.round(s.outwardAzimuthDeg) % 360));
    assert.deepEqual(Array.from(ccwSet).sort((a, b) => a - b), [0, 90, 180, 270]);

    // L-shaped 6-vertex house
    const lShape = [
      { lat: 48.2084, lng: 16.3737 },
      { lat: 48.2084, lng: 16.374 },
      { lat: 48.2082, lng: 16.374 },
      { lat: 48.2082, lng: 16.37385 },
      { lat: 48.2081, lng: 16.37385 },
      { lat: 48.2081, lng: 16.3737 },
    ];
    assert.equal(computePolygonSides(lShape).length, 6);
  });

  it('computes 3D angle of incidence, Raffstore cut-off slat tilt, and 0-24h curve interpolation without overshoot', () => {
    const sun = getSolarPosition(dateAtLocalMinute('2026-06-21', 780, 'Europe/Vienna'), 48.2082, 16.3738, 'Europe/Vienna');
    const southInc = computeFacadeIncidence({ sun, facadeAzimuthDeg: 180, slatRatio: 0.85 });
    const northInc = computeFacadeIncidence({ sun, facadeAzimuthDeg: 0, slatRatio: 0.85 });

    assert.equal(southInc.isSunOnFacade, true);
    assert.equal(northInc.isSunOnFacade, false);
    assert.ok(southInc.effectiveIrradianceWm2 > 200);
    assert.ok(southInc.cutoffSlatPct >= 0 && southInc.cutoffSlatPct <= 100);

    // Linear, Step, Smooth curve tests
    const pts = [
      { minute: 0, value: 100 },
      { minute: 480, value: 0 },
      { minute: 720, value: 80 },
      { minute: 1440, value: 100 },
    ];
    assert.equal(evaluateCurve({ interpolation: 'linear', points: pts }, 600), 40);
    assert.equal(evaluateCurve({ interpolation: 'step', points: pts }, 600), 0);
    assert.equal(evaluateCurve({ interpolation: 'step', points: pts }, 720), 80);
    const smoothMid = evaluateCurve({ interpolation: 'smooth', points: pts }, 600);
    assert.ok(smoothMid >= 0 && smoothMid <= 80, `Smooth spline must not overshoot: got ${smoothMid}`);

    const preset = generatePresetCurves('winter_slat_track', { azimuthDeg: 180, fovHalfDeg: 82, minElevationDeg: 5, slatRatio: 0.85 }, 48.2082, 16.3738, '2026-12-21', 'Europe/Vienna');
    assert.equal(preset.positionCurve.points[0].value, 100);
    assert.ok(preset.slatCurve.points.length >= 4);
  });

  it('classifies weather conditions and parses Google Maps URL coordinates', () => {
    assert.equal(classifyWmoCode(0, 5, 650, 20000).condition, 'sunny');
    assert.equal(classifyWmoCode(45, 90, 20, 400).condition, 'foggy');
    assert.equal(classifyWmoCode(63, 100, 30, 8000).condition, 'rainy');
    assert.equal(classifyWmoCode(95, 100, 10, 5000).condition, 'stormy');

    const coords = parseGoogleMapsCoords('https://www.google.com/maps/@48.208212,16.373811,19z');
    assert.deepEqual(coords, { lat: 48.208212, lng: 16.373811 });
  });
});

describe('Full End-to-End Sonnenfolger Integration (Mock SysAP + Engine + REST API)', () => {
  it('discovers blinds & slat capabilities, configures polygon & 24h curve, executes PUTs, respects manual overrides & wind alarm', async () => {
    const receivedPuts: Array<{ url: string; body: string }> = [];
    const expectedAuth = `Basic ${Buffer.from(`${MOCK_USER}:${MOCK_PASS}`).toString('base64')}`;

    const mockServer = http.createServer((req, res) => {
      if (req.headers.authorization !== expectedAuth) {
        res.writeHead(401);
        res.end('Unauthorized');
        return;
      }
      if (req.method === 'GET' && req.url === '/fhapi/v1/api/rest/configuration') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify(buildMockSysApConfig()));
        return;
      }
      if (req.method === 'PUT' && req.url?.startsWith('/fhapi/v1/api/rest/datapoint/')) {
        const chunks: Buffer[] = [];
        req.on('data', (c: Buffer) => chunks.push(c));
        req.on('end', () => {
          receivedPuts.push({ url: req.url!, body: Buffer.concat(chunks).toString('utf-8') });
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ result: 'OK' }));
        });
        return;
      }
      res.writeHead(404);
      res.end();
    });

    const wss = new WebSocketServer({ noServer: true });
    const wsClients = new Set<import('ws').WebSocket>();
    mockServer.on('upgrade', (req, sock, head) => {
      if (req.url === '/fhapi/v1/api/ws' && req.headers.authorization === expectedAuth) {
        wss.handleUpgrade(req, sock, head, (ws) => {
          wsClients.add(ws);
          ws.on('close', () => wsClients.delete(ws));
        });
      } else {
        sock.destroy();
      }
    });

    await new Promise<void>((r) => mockServer.listen(0, '127.0.0.1', () => r()));
    const mockPort = (mockServer.address() as any).port;

    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'sf-e2e-'));
    const prevWebPort = process.env.WEB_PORT;
    const prevWebHost = process.env.WEB_HOST;
    process.env.WEB_PORT = '0';
    process.env.WEB_HOST = '127.0.0.1';

    const app = await bootstrap({ dataDir: tmpDir, skipInitialWeatherFetch: true });
    const httpPort = ((app.webServer.server as any).address() as any).port;
    const baseUrl = `http://127.0.0.1:${httpPort}`;

    try {
      // 1. Configure SysAP
      const saveSysAp = await (
        await fetch(`${baseUrl}/api/sysap/config`, {
          method: 'PUT',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            host: '127.0.0.1',
            protocol: 'http',
            port: mockPort,
            username: MOCK_USER,
            password: MOCK_PASS,
          }),
        })
      ).json();
      assert.equal(saveSysAp.sysap.blindCount, 3);
      assert.equal(saveSysAp.sysap.slatBlindCount, 2);
      assert.equal(saveSysAp.sysap.hasLocalWeatherStation, true);

      const roof = saveSysAp.blinds.find((b: any) => b.key === 'ABB700000001/ch0001');
      const raff = saveSysAp.blinds.find((b: any) => b.key === 'ABB700000001/ch0002');
      assert.equal(roof.supportsSlatTilt, false);
      assert.equal(raff.supportsSlatTilt, true);

      // 2. Save arbitrary house polygon
      const geoRes = await (
        await fetch(`${baseUrl}/api/house/geometry`, {
          method: 'PUT',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            polygon: [
              { lat: 48.2083, lng: 16.3737 },
              { lat: 48.2083, lng: 16.3739 },
              { lat: 48.2081, lng: 16.3739 },
              { lat: 48.2081, lng: 16.3737 },
            ],
          }),
        })
      ).json();
      assert.equal(geoRes.config.sides.length, 4);

      const southSide = geoRes.config.sides.find((s: any) => Math.abs(s.azimuthDeg - 180) < 5);
      assert.ok(southSide, 'Expected South facade side at ~180 deg');

      // 3. Assign multiple blinds (2 Raffstores + 1 non-slat Roof window) to South side with custom 24h curve (Pos=100%, Slat=40% all day)
      const updated = await (
        await fetch(`${baseUrl}/api/sides/${encodeURIComponent(southSide.id)}`, {
          method: 'PUT',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            name: 'Südfassade',
            blindKeys: ['ABB700000001/ch0001', 'ABB700000001/ch0002', 'ABB700000001/ch0003'],
            seasons: {
              ...southSide.seasons,
              winter: {
                ...southSide.seasons.winter,
                mode: 'custom_24h',
                respectWeather: false,
                positionCurve: { interpolation: 'linear', points: [{ minute: 0, value: 100 }, { minute: 1440, value: 100 }] },
                slatCurve: { interpolation: 'linear', points: [{ minute: 0, value: 40 }, { minute: 1440, value: 40 }] },
              },
            },
          }),
        })
      ).json();
      assert.equal(updated.config.sides.find((s: any) => s.id === southSide.id).blindKeys.length, 3);

      // Force winter mode & apply live
      await fetch(`${baseUrl}/api/automation/config`, {
        method: 'PUT',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ enabled: true, dryRun: false, seasonMode: 'winter' }),
      });

      const evalRes = await (
        await fetch(`${baseUrl}/api/automation/evaluate`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ forceApply: true }),
        })
      ).json();
      assert.equal(evalRes.ok, true);
      assert.equal(evalRes.evaluation.appliedCount, 3);

      // Verify Raffstore got BOTH position=100 (idp0002) AND slat=40 (idp0003), while Dachfenster got ONLY position=100 (idp0002)!
      assert.ok(receivedPuts.some((p) => p.url.endsWith('ABB700000001.ch0002.idp0002') && p.body === '100'));
      assert.ok(receivedPuts.some((p) => p.url.endsWith('ABB700000001.ch0002.idp0003') && p.body === '40'));
      assert.ok(receivedPuts.some((p) => p.url.endsWith('ABB700000001.ch0001.idp0002') && p.body === '100'));
      assert.ok(!receivedPuts.some((p) => p.url.includes('ABB700000001.ch0001.idp0003')));

      // 3b. Verify 60-minute minimum blind update interval blocks rapid micro-adjustments on normal auto evaluations!
      const putsBeforeCooldown = receivedPuts.length;
      await fetch(`${baseUrl}/api/sides/${encodeURIComponent(southSide.id)}`, {
        method: 'PUT',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          seasons: {
            ...southSide.seasons,
            winter: {
              ...southSide.seasons.winter,
              mode: 'custom_24h',
              respectWeather: false,
              positionCurve: { interpolation: 'linear', points: [{ minute: 0, value: 80 }, { minute: 1440, value: 80 }] },
              slatCurve: { interpolation: 'linear', points: [{ minute: 0, value: 65 }, { minute: 1440, value: 65 }] },
            },
          },
        }),
      });
      const cooldownEval = await (
        await fetch(`${baseUrl}/api/automation/evaluate`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ forceApply: false }),
        })
      ).json();
      assert.equal(cooldownEval.evaluation.appliedCount, 0);
      assert.equal(receivedPuts.length, putsBeforeCooldown, '60-min update throttle must prevent extra SysAP PUTs');
      const throttledSide = cooldownEval.evaluation.sides.find((s: any) => s.sideId === southSide.id);
      const throttledBlind = throttledSide.blinds[0];
      assert.equal(throttledBlind.action, 'skip_cooldown');
      assert.ok(throttledBlind.nextUpdateAt);

      // 3c. Verify Test Mode endpoint simulates arbitrary date/time + weather without moving real blinds
      const testEval = await (
        await fetch(`${baseUrl}/api/test/evaluate`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            dateIso: '2026-06-21',
            minuteOfDay: 780, // 13:00 summer solstice
            weatherOverride: 'sunny',
            applyToBlinds: false,
          }),
        })
      ).json();
      assert.equal(testEval.ok, true);
      assert.equal(testEval.evaluation.dateIso, '2026-06-21');
      assert.equal(testEval.evaluation.minuteOfDay, 780);
      assert.ok(testEval.evaluation.sun.elevationDeg > 60);
      assert.equal(testEval.evaluation.appliedCount, 0);
      assert.equal(receivedPuts.length, putsBeforeCooldown);

      // 4. Verify 24h simulation endpoint returns 97 15-min points
      const sim = await (await fetch(`${baseUrl}/api/simulate?date=2026-06-21&season=summer&weather=sunny`)).json();
      assert.equal(sim.points.length, 97);
      assert.ok(sim.points[48].sides[southSide.id]);

      // 5. Trigger Wind Alarm via live WebSocket -> must bypass 60-min throttle and force-retract blinds to 0%!
      await new Promise((r) => setTimeout(r, 120));
      assert.ok(wsClients.size >= 1);
      for (const c of wsClients) {
        c.send(JSON.stringify({ [MOCK_UUID]: { datapoints: { '7EB100000001/ch0003/odp0000': '1' } } }));
      }
      await new Promise((r) => setTimeout(r, 100));

      const windEval = await (
        await fetch(`${baseUrl}/api/automation/evaluate`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ forceApply: false }),
        })
      ).json();
      assert.equal(windEval.evaluation.safetyAlert.windAlarm, true);
      assert.ok(receivedPuts.some((p) => p.url.endsWith('ABB700000001.ch0002.idp0002') && p.body === '0'));
    } finally {
      await app.shutdown();
      for (const c of wsClients) c.terminate();
      wss.close();
      await new Promise<void>((r) => mockServer.close(() => r()));
      fs.rmSync(tmpDir, { recursive: true, force: true });
      if (prevWebPort === undefined) delete process.env.WEB_PORT;
      else process.env.WEB_PORT = prevWebPort;
      if (prevWebHost === undefined) delete process.env.WEB_HOST;
      else process.env.WEB_HOST = prevWebHost;
    }
  });
});
