import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { describe, it } from 'node:test';
import { WebSocketServer } from 'ws';
import { ConfigStore, generateValidMatterPasscode, isValidMatterPasscode } from '../src/config.js';
import { exportFloorplanToDxf, parseUploadedCad } from '../src/floorplan/cad.js';
import { createBuiltinFloorplan } from '../src/floorplan/store.js';
import { parseConfigurationTree } from '../src/freeathome/catalog.js';
import type { RawConfigurationResponse } from '../src/freeathome/types.js';
import { bootstrap } from '../src/index.js';
import { StructuredLogger, redactMeta } from '../src/logger.js';

const MOCK_SYSAP_UUID = '11111111-2222-3333-4444-555555555555';
const MOCK_USER = '680b1f84-aaaa-bbbb-cccc-1234567890ab';
const MOCK_PASS = 'super-secret-sysap-pass';

function buildMockConfiguration(): RawConfigurationResponse {
  return {
    [MOCK_SYSAP_UUID]: {
      sysapName: 'Test House SysAP 2.0',
      floorplan: {
        floors: {
          '01': {
            name: 'Ground Floor',
            rooms: {
              '01': { name: 'Living Room' },
              '02': { name: 'Garden' },
              '03': { name: 'Utility' },
            },
          },
        },
      },
      devices: {
        ABB700000001: {
          displayName: 'Ceiling Switch',
          floor: '01',
          room: '01',
          channels: {
            ch0000: {
              displayName: 'Wall Rocker',
              functionID: '0000',
              outputs: {
                odp0000: { pairingID: 1, value: '0' },
              },
            },
            // Non-standard dp indices (idp0002 / odp0004) to prove ZERO hard-coding!
            ch0003: {
              displayName: 'Ceiling Light',
              functionID: '0007',
              inputs: {
                idp0002: { pairingID: 1, value: '0' },
              },
              outputs: {
                odp0004: { pairingID: 256, value: '0' },
              },
            },
            ch0004: {
              displayName: 'Pond Circuit',
              functionID: '0007',
              floor: '01',
              room: '02',
              inputs: {
                idp0000: { pairingID: 1, value: '0' },
              },
              outputs: {
                odp0000: { pairingID: 256, value: '0' },
              },
            },
            ch0005: {
              displayName: 'Exhaust Circuit',
              functionID: '0007',
              floor: '01',
              room: '03',
              inputs: {
                idp0000: { pairingID: 1, value: '0' },
              },
              outputs: {
                odp0000: { pairingID: 256, value: '0' },
              },
            },
          },
        },
        ABB700000002: {
          displayName: 'Dining Dimmer',
          floor: '01',
          room: '01',
          channels: {
            ch0000: {
              displayName: 'Dining Table',
              functionID: '0012',
              inputs: {
                idp0000: { pairingID: 1, value: '1' },
                idp0002: { pairingID: 17, value: '75' },
              },
              outputs: {
                odp0000: { pairingID: 256, value: '1' },
                odp0001: { pairingID: 272, value: '75' },
              },
            },
          },
        },
        ABB700000003: {
          displayName: 'Patio Blind',
          floor: '01',
          room: '01',
          channels: {
            ch0000: {
              displayName: 'Patio Blind',
              functionID: '0061',
              inputs: {
                idp0000: { pairingID: 32, value: '0' },
                idp0001: { pairingID: 33, value: '0' },
                idp0002: { pairingID: 35, value: '20' },
                idp0003: { pairingID: 36, value: '50' },
              },
              outputs: {
                odp0001: { pairingID: 289, value: '20' },
                odp0002: { pairingID: 292, value: '50' },
              },
            },
          },
        },
        ABB700000004: {
          displayName: 'Living Room Thermostat',
          floor: '01',
          room: '01',
          channels: {
            ch0000: {
              displayName: 'Thermostat',
              functionID: '0023',
              inputs: {
                idp0010: { pairingID: 320, value: '21.5' },
                idp0012: { pairingID: 66, value: '1' },
              },
              outputs: {
                odp0000: { pairingID: 305, value: '40' },
                odp0006: { pairingID: 51, value: '21.5' },
                odp0008: { pairingID: 308, value: '1' },
                odp0010: { pairingID: 304, value: '20.8' },
              },
            },
            ch0001: {
              displayName: 'Underfloor Valve',
              functionID: '0027',
              inputs: {
                idp0000: { pairingID: 48, value: '0' },
              },
              outputs: {
                odp0000: { pairingID: 305, value: '0' },
              },
            },
          },
        },
        ABB700000005: {
          displayName: 'Sensors Pack',
          floor: '01',
          room: '02',
          channels: {
            ch0000: {
              displayName: 'Patio Door',
              functionID: '000F',
              outputs: { odp0000: { pairingID: 53, value: '0' } },
            },
            ch0001: {
              displayName: 'Hall Motion',
              functionID: '0011',
              outputs: { odp0000: { pairingID: 6, value: '0' } },
            },
            ch0002: {
              displayName: 'Outdoor Temp',
              functionID: '0043',
              outputs: { odp0000: { pairingID: 1018, value: '14.2' } },
            },
            ch0003: {
              displayName: 'Outdoor Lux',
              functionID: '0041',
              outputs: { odp0000: { pairingID: 1027, value: '1250' } },
            },
          },
        },
      },
    },
  };
}

describe('free@home Catalog & Dynamic Binding', () => {
  it('auto-discovers rooms, FIDs, non-standard datapoint indices, and allowed reassignment types', () => {
    const parsed = parseConfigurationTree(buildMockConfiguration());
    assert.equal(parsed.sysapUuid, MOCK_SYSAP_UUID);
    assert.equal(parsed.sysapName, 'Test House SysAP 2.0');
    assert.equal(parsed.channels.length, 12);

    const valve = parsed.channels.find((c) => c.key === 'ABB700000004/ch0001');
    assert.ok(valve);
    assert.equal(valve.functionName, 'FID_HEATING_ACTUATOR');
    assert.equal(valve.category, 'non_actuator');
    assert.equal(valve.detectedType, 'excluded');
    assert.equal(valve.bindings.valveInput, 'idp0000');
    assert.equal(valve.bindings.valveOutput, 'odp0000');
    assert.ok(valve.allowedTypes.includes('pump'));
    assert.ok(valve.allowedTypes.includes('switch'));

    const wallRocker = parsed.channels.find((c) => c.key === 'ABB700000001/ch0000');
    assert.ok(wallRocker);
    assert.equal(wallRocker.category, 'non_actuator');
    assert.equal(wallRocker.detectedType, 'excluded');

    const ceiling = parsed.channels.find((c) => c.key === 'ABB700000001/ch0003');
    assert.ok(ceiling);
    assert.equal(ceiling.roomName, 'Living Room');
    assert.equal(ceiling.detectedType, 'light');
    assert.equal(ceiling.bindings.switchInput, 'idp0002');
    assert.equal(ceiling.bindings.switchOutput, 'odp0004');
    assert.ok(ceiling.allowedTypes.includes('outlet'));
    assert.ok(ceiling.allowedTypes.includes('pump'));
    assert.ok(ceiling.allowedTypes.includes('fan'));
    assert.ok(ceiling.allowedTypes.includes('excluded'));

    const dimmer = parsed.channels.find((c) => c.key === 'ABB700000002/ch0000');
    assert.ok(dimmer);
    assert.equal(dimmer.detectedType, 'dimmable_light');
    assert.equal(parsed.initialStates.get(dimmer.key)?.brightness, 75);

    const blind = parsed.channels.find((c) => c.key === 'ABB700000003/ch0000');
    assert.ok(blind);
    assert.equal(blind.detectedType, 'window_covering');
    assert.equal(blind.bindings.blindPositionInput, 'idp0002');
    assert.equal(blind.bindings.slatPositionInput, 'idp0003');
    assert.equal(parsed.initialStates.get(blind.key)?.position, 20);
    assert.equal(parsed.initialStates.get(blind.key)?.slatPosition, 50);

    const rtc = parsed.channels.find((c) => c.key === 'ABB700000004/ch0000');
    assert.ok(rtc);
    assert.equal(rtc.detectedType, 'thermostat');
    assert.equal(parsed.initialStates.get(rtc.key)?.measuredTemperature, 20.8);
    assert.equal(parsed.initialStates.get(rtc.key)?.targetTemperature, 21.5);
  });

  it('auto-classifies switch actuators from free@home selectedIcon and parses unresponsive/defect flags', () => {
    const cfg: RawConfigurationResponse = {
      [MOCK_SYSAP_UUID]: {
        sysapName: 'Icon & Reachability Test SysAP',
        floorplan: {
          floors: {
            '01': {
              name: 'OG',
              rooms: { '01': { name: 'Küche' } },
            },
          },
        },
        devices: {
          ABB700009999: {
            displayName: 'Multi Switch Actuator',
            floor: '01',
            room: '01',
            channels: {
              ch0000: {
                displayName: 'Lamp Circuit',
                functionID: '0007',
                selectedIcon: '01',
                inputs: { idp0000: { pairingID: 1, value: '0' } },
                outputs: { odp0000: { pairingID: 256, value: '0' } },
              },
              ch0001: {
                displayName: 'Mikrowelle',
                functionID: '0007',
                selectedIcon: '0b',
                inputs: { idp0000: { pairingID: 1, value: '0' } },
                outputs: { odp0000: { pairingID: 256, value: '0' } },
              },
              ch0002: {
                displayName: 'Pumpe',
                functionID: '0007',
                selectedIcon: '148',
                inputs: { idp0000: { pairingID: 1, value: '0' } },
                outputs: { odp0000: { pairingID: 256, value: '0' } },
              },
              ch0003: {
                displayName: 'Küche Hood',
                functionID: '006E',
                selectedIcon: 'f5',
                inputs: { idp0000: { pairingID: 1, value: '0' } },
                outputs: { odp0000: { pairingID: 256, value: '0' } },
              },
            },
          },
          BEED00000001: {
            displayName: 'Terrasse Hue',
            interface: 'hue',
            floor: '01',
            room: '01',
            unresponsive: true,
            channels: {
              ch0000: {
                displayName: 'Terrasse',
                functionID: '0012',
                selectedIcon: '6a',
                inputs: {
                  idp0000: { pairingID: 1, value: '0' },
                  idp0002: { pairingID: 17, value: '0' },
                },
                outputs: {
                  odp0000: { pairingID: 256, value: '0' },
                  odp0001: { pairingID: 272, value: '0' },
                },
              },
            },
          },
          BEED00000002: {
            displayName: 'Defect Light',
            floor: '01',
            room: '01',
            defect: true,
            channels: {
              ch0000: {
                displayName: 'Broken Lamp',
                functionID: '0007',
                inputs: { idp0000: { pairingID: 1, value: '0' } },
                outputs: { odp0000: { pairingID: 256, value: '0' } },
              },
            },
          },
        },
      },
    };

    const parsed = parseConfigurationTree(cfg);
    const byKey = new Map(parsed.channels.map((c) => [c.key, c]));

    assert.equal(byKey.get('ABB700009999/ch0000')?.detectedType, 'light');
    assert.equal(byKey.get('ABB700009999/ch0000')?.selectedIconLabel, 'Lamp / Light');

    assert.equal(byKey.get('ABB700009999/ch0001')?.detectedType, 'outlet');
    assert.equal(byKey.get('ABB700009999/ch0001')?.selectedIconLabel, 'Switched Outlet / Appliance');

    assert.equal(byKey.get('ABB700009999/ch0002')?.detectedType, 'pump');
    assert.equal(byKey.get('ABB700009999/ch0002')?.selectedIconLabel, 'Pump');

    assert.equal(byKey.get('ABB700009999/ch0003')?.detectedType, 'fan');
    assert.equal(byKey.get('ABB700009999/ch0003')?.selectedIconLabel, 'Extractor Hood / Fan');

    const terrasse = byKey.get('BEED00000001/ch0000');
    assert.ok(terrasse);
    assert.equal(terrasse.detectedType, 'dimmable_light');
    assert.equal(terrasse.unresponsive, true);
    assert.equal(terrasse.defect, false);

    const broken = byKey.get('BEED00000002/ch0000');
    assert.ok(broken);
    assert.equal(broken.defect, true);
    assert.equal(broken.unresponsive, false);
  });
});

describe('Logger & Config Security', () => {
  it('redacts secrets and filters log entries accurately', () => {
    const redacted = redactMeta({
      host: '192.168.50.50',
      password: 'secret',
      nested: { authorization: 'Basic abc123' },
    }) as any;
    assert.equal(redacted.password, '[REDACTED]');
    assert.equal(redacted.nested.authorization, '[REDACTED]');
    assert.equal(redacted.host, '192.168.50.50');

    const logger = new StructuredLogger({ level: 'info', maxEntries: 50 });
    assert.equal(logger.debug('test', 'hidden debug'), null);
    logger.info('freeathome.ws', 'event one', { password: 'nope', dp: 'odp0000' });
    logger.warn('matter.bridge', 'warning two');

    const filtered = logger.getEntries({ component: 'freeathome' });
    assert.equal(filtered.length, 1);
    assert.equal((filtered[0].meta as any).password, '[REDACTED]');

    logger.setLevel('debug');
    assert.ok(logger.debug('test', 'now visible'));
  });

  it('generates valid Matter passcodes and masks passwords in public config', () => {
    for (let i = 0; i < 20; i++) {
      assert.ok(isValidMatterPasscode(generateValidMatterPasscode()));
    }
    assert.equal(isValidMatterPasscode(12345678), false);
    assert.equal(isValidMatterPasscode(11111111), false);

    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'fah-cfg-'));
    try {
      const store = new ConfigStore({ dataDir: tmpDir });
      store.updateSysAp({ host: '192.168.50.50', username: MOCK_USER, password: MOCK_PASS });
      const pub = store.getPublic();
      assert.equal(pub.sysap.hasPassword, true);
      assert.equal('password' in pub.sysap, false);
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });
});

describe('Full End-to-End Integration (Mock SysAP + Real @matter/main Bridge + HTTP Web API)', () => {
  it('discovers devices, mounts Matter endpoints, reassigns Light -> Pump/Fan/Excluded, syncs WS events & REST PUTs', async () => {
    const receivedPuts: Array<{ url: string; body: string }> = [];
    const renamedChannels: Record<string, string> = {};
    const expectedAuth = `Basic ${Buffer.from(`${MOCK_USER}:${MOCK_PASS}`).toString('base64')}`;

    const mockServer = http.createServer((req, res) => {
      if (req.headers.authorization !== expectedAuth) {
        res.writeHead(401, { 'Content-Type': 'text/plain' });
        res.end('Unauthorized');
        return;
      }

      if (req.method === 'GET' && req.url === '/fhapi/v1/api/rest/configuration') {
        const cfg = buildMockConfiguration();
        for (const [k, name] of Object.entries(renamedChannels)) {
          const [serial, chId] = k.split('.');
          const ch = cfg[MOCK_SYSAP_UUID]?.devices?.[serial]?.channels?.[chId];
          if (ch) ch.displayName = name;
        }
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify(cfg));
        return;
      }

      if (req.method === 'GET' && req.url === '/fhapi/v1/api/rest/pairings') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(
          JSON.stringify([{ sensor: 'ABB700000001/ch0000', actuator: 'ABB700000001/ch0003' }]),
        );
        return;
      }

      if (req.method === 'POST' && (req.url?.startsWith('/fhapi/v1/api/rest/device/') || req.url?.startsWith('/fhapi/v1/api/rest/channel/'))) {
        const chunks: Buffer[] = [];
        req.on('data', (c: Buffer) => chunks.push(c));
        req.on('end', () => {
          const body = Buffer.concat(chunks).toString('utf-8');
          receivedPuts.push({ url: req.url!, body });
          if (req.url?.startsWith('/fhapi/v1/api/rest/channel/')) {
            try {
              const parsedBody = JSON.parse(body);
              const chSegment = req.url.split('/').pop();
              if (chSegment && typeof parsedBody.displayName === 'string') {
                renamedChannels[chSegment] = parsedBody.displayName;
              }
            } catch {
              // ignore non-json
            }
          }
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ result: 'OK' }));
        });
        return;
      }

      if (req.method === 'PUT' && req.url?.startsWith('/fhapi/v1/api/rest/datapoint/')) {
        const chunks: Buffer[] = [];
        req.on('data', (c: Buffer) => chunks.push(c));
        req.on('end', () => {
          const body = Buffer.concat(chunks).toString('utf-8');
          receivedPuts.push({ url: req.url!, body });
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
    mockServer.on('upgrade', (req, socket, head) => {
      if (req.url === '/fhapi/v1/api/ws' && req.headers.authorization === expectedAuth) {
        wss.handleUpgrade(req, socket, head, (ws) => {
          wsClients.add(ws);
          ws.on('close', () => wsClients.delete(ws));
        });
      } else {
        socket.write('HTTP/1.1 401 Unauthorized\r\n\r\n');
        socket.destroy();
      }
    });

    await new Promise<void>((resolve) => mockServer.listen(0, '127.0.0.1', () => resolve()));
    const mockPort = (mockServer.address() as any).port;

    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'fah-e2e-'));
    const prevWebPort = process.env.WEB_PORT;
    const prevMatterPort = process.env.MATTER_PORT;
    const prevWebHost = process.env.WEB_HOST;
    process.env.WEB_PORT = '0';
    process.env.WEB_HOST = '127.0.0.1';
    process.env.MATTER_PORT = String(45000 + Math.floor(Math.random() * 10000));

    const app = await bootstrap({ dataDir: tmpDir });
    // Read actual bound HTTP port via server address
    const httpPort = ((app.webServer as any).server.address() as any).port;
    const baseUrl = `http://127.0.0.1:${httpPort}`;

    try {
      // 1. Health check & unconfigured initial state
      const health = await (await fetch(`${baseUrl}/healthz`)).json();
      assert.equal(health.ok, true);
      assert.equal(health.matterRunning, true);
      assert.equal(health.sysapStatus, 'unconfigured');

      // 2. Test wrong credentials fail with 502/error
      const badTest = await fetch(`${baseUrl}/api/sysap/test`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          host: '127.0.0.1',
          protocol: 'http',
          port: mockPort,
          username: MOCK_USER,
          password: 'wrong-password',
        }),
      });
      assert.equal(badTest.status, 502);

      // 3. Test valid credentials
      const goodTestRes = await fetch(`${baseUrl}/api/sysap/test`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          host: '127.0.0.1',
          protocol: 'http',
          port: mockPort,
          username: MOCK_USER,
          password: MOCK_PASS,
        }),
      });
      assert.equal(goodTestRes.status, 200);
      const goodTest = await goodTestRes.json();
      assert.equal(goodTest.ok, true);
      assert.equal(goodTest.sysapName, 'Test House SysAP 2.0');
      assert.equal(goodTest.totalChannels, 12);
      assert.equal(goodTest.supportedChannels, 10);

      // 4. Save SysAP config -> triggers live discovery, WebSocket connection & Matter Bridge mount
      const saveRes = await fetch(`${baseUrl}/api/sysap/config`, {
        method: 'PUT',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          host: '127.0.0.1',
          protocol: 'http',
          port: mockPort,
          username: MOCK_USER,
          password: MOCK_PASS,
        }),
      });
      assert.equal(saveRes.status, 200);
      const saved = await saveRes.json();
      assert.equal(saved.status.matter.bridgedCount, 10);
      assert.match(saved.status.matter.qrPairingCode, /^MT:/);
      assert.equal(saved.status.matter.manualPairingCode.length, 11);
      assert.ok(saved.status.matter.qrSvg.includes('<svg'));

      // 5. Reassign a "light switch" (Pond Circuit) -> pump, Exhaust Circuit -> fan, Outdoor Lux -> excluded
      const reassignPump = await (
        await fetch(`${baseUrl}/api/devices/override`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            channelKey: 'ABB700000001/ch0004',
            override: { matterType: 'pump', customName: 'Garden Pond Pump', notes: 'Circulation pump' },
          }),
        })
      ).json();
      assert.equal(reassignPump.ok, true);
      const pumpDev = reassignPump.devices.find((d: any) => d.key === 'ABB700000001/ch0004');
      assert.equal(pumpDev.effectiveType, 'pump');
      assert.equal(pumpDev.effectiveName, 'Garden Pond Pump');
      assert.equal(pumpDev.bridged.matterType, 'pump');
      assert.ok(pumpDev.bridged.endpointId.endsWith('_pump'));

      const reassignFan = await (
        await fetch(`${baseUrl}/api/devices/override`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            channelKey: 'ABB700000001/ch0005',
            override: { matterType: 'fan', customName: 'Utility Fan' },
          }),
        })
      ).json();
      assert.equal(reassignFan.ok, true);
      assert.equal(
        reassignFan.devices.find((d: any) => d.key === 'ABB700000001/ch0005').bridged.matterType,
        'fan',
      );

      const excludeLux = await (
        await fetch(`${baseUrl}/api/devices/override`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            channelKey: 'ABB700000005/ch0003',
            override: { matterType: 'excluded' },
          }),
        })
      ).json();
      assert.equal(excludeLux.matter.bridgedCount, 9);
      assert.equal(
        excludeLux.devices.find((d: any) => d.key === 'ABB700000005/ch0003').bridged,
        null,
      );

      // 5b. Batch hide, batch unhide (preserving exact EP #!), and batch reassign (with incompatible skip)
      const motionEpBeforeHide = excludeLux.devices.find((d: any) => d.key === 'ABB700000005/ch0001').bridged.endpointNumber;
      const tempEpBeforeHide = excludeLux.devices.find((d: any) => d.key === 'ABB700000005/ch0002').bridged.endpointNumber;
      const pumpEpBeforeReassign = excludeLux.devices.find((d: any) => d.key === 'ABB700000001/ch0004').bridged.endpointNumber;

      const batchHide = await (
        await fetch(`${baseUrl}/api/devices/overrides/batch`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            channelKeys: ['ABB700000005/ch0001', 'ABB700000005/ch0002'],
            action: 'hide',
          }),
        })
      ).json();
      assert.equal(batchHide.ok, true);
      assert.equal(batchHide.updatedCount, 2);
      assert.equal(batchHide.matter.bridgedCount, 7);

      const batchUnhide = await (
        await fetch(`${baseUrl}/api/devices/overrides/batch`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            channelKeys: ['ABB700000005/ch0001', 'ABB700000005/ch0002'],
            action: 'unhide',
          }),
        })
      ).json();
      assert.equal(batchUnhide.ok, true);
      assert.equal(batchUnhide.updatedCount, 2);
      assert.equal(batchUnhide.matter.bridgedCount, 9);
      assert.equal(
        batchUnhide.devices.find((d: any) => d.key === 'ABB700000005/ch0001').effectiveType,
        'occupancy_sensor',
      );
      assert.equal(
        batchUnhide.devices.find((d: any) => d.key === 'ABB700000005/ch0001').bridged.endpointNumber,
        motionEpBeforeHide,
        'Hide + Unhide must preserve the original Matter endpoint number',
      );
      assert.equal(
        batchUnhide.devices.find((d: any) => d.key === 'ABB700000005/ch0002').effectiveType,
        'temperature_sensor',
      );
      assert.equal(
        batchUnhide.devices.find((d: any) => d.key === 'ABB700000005/ch0002').bridged.endpointNumber,
        tempEpBeforeHide,
        'Hide + Unhide must preserve the original Matter endpoint number',
      );

      // Batch reassign: Pond Circuit (pump -> outlet, same OnOffPlugInUnit cluster!) succeeds WITHOUT incrementing EP #,
      // and Patio Blind (window_covering -> outlet) is skipped safely
      const batchReassign = await (
        await fetch(`${baseUrl}/api/devices/overrides/batch`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            channelKeys: ['ABB700000001/ch0004', 'ABB700000003/ch0000'],
            action: 'reassign',
            matterType: 'outlet',
          }),
        })
      ).json();
      assert.equal(batchReassign.ok, true);
      assert.equal(batchReassign.updatedCount, 1);
      assert.deepEqual(batchReassign.skipped, ['ABB700000003/ch0000']);
      const pondAfterOutlet = batchReassign.devices.find((d: any) => d.key === 'ABB700000001/ch0004');
      assert.equal(pondAfterOutlet.effectiveType, 'outlet');
      assert.equal(
        pondAfterOutlet.bridged.endpointNumber,
        pumpEpBeforeReassign,
        'Switching pump <-> outlet <-> switch must preserve the Matter endpoint number',
      );
      // Preserves customName on Pond Circuit
      assert.equal(pondAfterOutlet.effectiveName, 'Garden Pond Pump');

      // Batch move to room, custom group, and ungroup
      const batchRoom = await (
        await fetch(`${baseUrl}/api/devices/overrides/batch`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            channelKeys: ['ABB700000001/ch0004', 'ABB700000001/ch0005'],
            action: 'setRoom',
            customRoom: 'Backyard',
          }),
        })
      ).json();
      assert.equal(batchRoom.ok, true);
      assert.equal(
        batchRoom.devices.find((d: any) => d.key === 'ABB700000001/ch0004').effectiveRoom,
        'Backyard',
      );

      const batchGroup = await (
        await fetch(`${baseUrl}/api/devices/overrides/batch`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            channelKeys: ['ABB700000001/ch0004', 'ABB700000001/ch0005'],
            action: 'setGroup',
            customGroup: 'Backyard Pumps',
          }),
        })
      ).json();
      assert.equal(batchGroup.ok, true);
      assert.equal(
        batchGroup.devices.find((d: any) => d.key === 'ABB700000001/ch0004').effectiveGroup,
        'Backyard Pumps',
      );

      const batchUngroup = await (
        await fetch(`${baseUrl}/api/devices/overrides/batch`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            channelKeys: ['ABB700000001/ch0005'],
            action: 'ungroup',
          }),
        })
      ).json();
      assert.equal(batchUngroup.ok, true);
      assert.equal(
        batchUngroup.devices.find((d: any) => d.key === 'ABB700000001/ch0005').isUngrouped,
        true,
      );
      assert.equal(
        batchUngroup.devices.find((d: any) => d.key === 'ABB700000001/ch0005').effectiveGroup,
        '',
      );

      // 6. Send commands via Web UI API -> verify exact dynamic PUT datapoints hit mock SysAP
      await fetch(`${baseUrl}/api/devices/command`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ channelKey: 'ABB700000001/ch0003', action: 'onOff', value: true }),
      });
      await fetch(`${baseUrl}/api/devices/command`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ channelKey: 'ABB700000002/ch0000', action: 'brightness', value: 42 }),
      });
      await fetch(`${baseUrl}/api/devices/command`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ channelKey: 'ABB700000003/ch0000', action: 'blindPosition', value: 60 }),
      });
      await fetch(`${baseUrl}/api/devices/command`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ channelKey: 'ABB700000004/ch0000', action: 'thermostatSetpoint', value: 23.0 }),
      });

      assert.ok(receivedPuts.some((p) => p.url.endsWith('ABB700000001.ch0003.idp0002') && p.body === '1'));
      assert.ok(receivedPuts.some((p) => p.url.endsWith('ABB700000002.ch0000.idp0002') && p.body === '42'));
      assert.ok(receivedPuts.some((p) => p.url.endsWith('ABB700000003.ch0000.idp0002') && p.body === '60'));
      assert.ok(receivedPuts.some((p) => p.url.endsWith('ABB700000004.ch0000.idp0010') && p.body === '23.0'));

      // 7. Push real-time WebSocket updates from mock SysAP -> verify state updates in bridge
      await new Promise((r) => setTimeout(r, 150));
      assert.ok(wsClients.size >= 1, 'Expected WebSocket client connected to mock SysAP');
      const wsPayload = JSON.stringify({
        [MOCK_SYSAP_UUID]: {
          datapoints: {
            'ABB700000001/ch0004/odp0000': '1',
            'ABB700000004/ch0000/odp0010': '22.4',
            'ABB700000005/ch0000/odp0000': '1',
          },
        },
      });
      for (const client of wsClients) {
        client.send(wsPayload);
      }
      await new Promise((r) => setTimeout(r, 150));

      const afterWs = await (await fetch(`${baseUrl}/api/devices`)).json();
      assert.equal(afterWs.devices.find((d: any) => d.key === 'ABB700000001/ch0004').state.on, true);
      assert.equal(afterWs.devices.find((d: any) => d.key === 'ABB700000004/ch0000').state.measuredTemperature, 22.4);
      assert.equal(afterWs.devices.find((d: any) => d.key === 'ABB700000005/ch0000').state.contactOpen, true);

      // 7b. Live WS unresponsive=true -> marks Matter endpoint reachable=false (stays mounted!) & blocks commands
      const wsOfflinePayload = JSON.stringify({
        [MOCK_SYSAP_UUID]: {
          devices: {
            ABB700000002: { unresponsive: true },
          },
        },
      });
      for (const client of wsClients) client.send(wsOfflinePayload);
      await new Promise((r) => setTimeout(r, 150));

      const afterOffline = await (await fetch(`${baseUrl}/api/devices`)).json();
      const offlineDimmer = afterOffline.devices.find((d: any) => d.key === 'ABB700000002/ch0000');
      assert.equal(offlineDimmer.unresponsive, true);
      assert.equal(offlineDimmer.reachable, false);
      assert.ok(offlineDimmer.bridged, 'Unresponsive endpoint must NOT be removed from Matter');
      assert.equal(offlineDimmer.bridged.reachable, false);

      const statusOffline = await (await fetch(`${baseUrl}/api/status`)).json();
      assert.equal(statusOffline.counts.unresponsiveCount, 1);

      // Attempting to switch an unresponsive lamp must fail cleanly and NOT send a PUT to SysAP
      const putsBeforeOfflineCmd = receivedPuts.length;
      const blockedCmd = await fetch(`${baseUrl}/api/devices/command`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ channelKey: 'ABB700000002/ch0000', action: 'onOff', value: false }),
      });
      assert.equal(blockedCmd.status, 500);
      const blockedJson = await blockedCmd.json();
      assert.match(blockedJson.error, /unresponsive|offline/i);
      assert.equal(receivedPuts.length, putsBeforeOfflineCmd);

      // Live WS unresponsive=false -> restores Matter endpoint reachable=true
      const wsOnlinePayload = JSON.stringify({
        [MOCK_SYSAP_UUID]: {
          devices: {
            ABB700000002: { unresponsive: false },
          },
        },
      });
      for (const client of wsClients) client.send(wsOnlinePayload);
      await new Promise((r) => setTimeout(r, 150));

      const afterOnline = await (await fetch(`${baseUrl}/api/devices`)).json();
      const onlineDimmer = afterOnline.devices.find((d: any) => d.key === 'ABB700000002/ch0000');
      assert.equal(onlineDimmer.unresponsive, false);
      assert.equal(onlineDimmer.reachable, true);
      assert.equal(onlineDimmer.bridged.reachable, true);

      // 7c. Two-way displayName sync via POST /api/devices/override { syncNameToSysAp: true }
      const syncNameRes = await (
        await fetch(`${baseUrl}/api/devices/override`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            channelKey: 'ABB700000002/ch0000',
            override: { customName: 'Dining Lamp' },
            syncNameToSysAp: true,
          }),
        })
      ).json();
      assert.equal(syncNameRes.ok, true);
      assert.equal(syncNameRes.syncedNameToSysAp, true);
      const syncedDimmer = syncNameRes.devices.find((d: any) => d.key === 'ABB700000002/ch0000');
      assert.equal(syncedDimmer.channelDisplayName, 'Dining Lamp');
      assert.equal(syncedDimmer.effectiveName, 'Living Room Dining Lamp');
      assert.equal(syncedDimmer.defaultName, 'Living Room Dining Lamp');
      assert.equal(syncedDimmer.override, null);

      // 8. Verify commissioning window open/close endpoints & structured logs export
      const commRes = await (
        await fetch(`${baseUrl}/api/matter/commission`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ timeoutSeconds: 300 }),
        })
      ).json();
      assert.equal(commRes.ok, true);
      assert.equal(commRes.manualPairingCode.length, 11);

      const closeCommRes = await (
        await fetch(`${baseUrl}/api/matter/commission/close`, {
          method: 'POST',
        })
      ).json();
      assert.equal(closeCommRes.ok, true);
      assert.equal(typeof closeCommRes.windowStatus, 'string');

      const logsRes = await (await fetch(`${baseUrl}/api/logs?limit=200`)).json();
      assert.ok(logsRes.entries.length > 5);
      assert.ok(logsRes.entries.some((e: any) => e.component === 'freeathome.ws'));
      assert.ok(logsRes.entries.some((e: any) => e.component === 'matter.bridge'));

      // 9. Verify Web UI index HTML & floorplan.js serve cleanly
      const uiHtml = await (await fetch(`${baseUrl}/`)).text();
      assert.ok(uiHtml.includes('free@home Matter Bridge'));
      assert.ok(uiHtml.includes('panel-floorplan'));
      const fpJs = await (await fetch(`${baseUrl}/floorplan.js`)).text();
      assert.ok(fpJs.includes('createFloorplanController'));

      // 10. Verify Floorplan & Multipage 2D CAD REST API (GET, export DXF, parse DXF, PUT, bindings, sync-sysap, DELETE)
      const fpInitial = await (await fetch(`${baseUrl}/api/floorplan`)).json();
      assert.equal(fpInitial.hasCustom, false);
      assert.equal(fpInitial.floorplan.floors.length, 2);
      assert.ok(Array.isArray(fpInitial.sysapFloors) && fpInitial.sysapFloors.length >= 1);

      const exportedDxf = await (await fetch(`${baseUrl}/api/floorplan/export?format=dxf`)).text();
      assert.ok(exportedDxf.includes('SECTION'));
      assert.ok(exportedDxf.includes('FLOOR_01_Ground-Floor_0.0m__ROOMS'));
      assert.ok(exportedDxf.includes('FLOOR_02_Upper-Floor_3.0m__ROOMS'));

      const parsedCadRes = await (
        await fetch(`${baseUrl}/api/floorplan/parse`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ files: [{ name: 'house-multipage.dxf', content: exportedDxf }] }),
        })
      ).json();
      assert.equal(parsedCadRes.ok, true);
      assert.equal(parsedCadRes.diagnostics.floorCount, 2);
      assert.equal(parsedCadRes.diagnostics.roomCount, 7);

      const savedCadRes = await (
        await fetch(`${baseUrl}/api/floorplan`, {
          method: 'PUT',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ floorplan: parsedCadRes.floorplan }),
        })
      ).json();
      assert.equal(savedCadRes.ok, true);
      assert.equal(savedCadRes.hasCustom, true);
      assert.equal(savedCadRes.floorplan.source, 'dxf');

      const syncSysapRes = await (
        await fetch(`${baseUrl}/api/floorplan/sync-sysap`, { method: 'POST' })
      ).json();
      assert.equal(syncSysapRes.ok, true);
      assert.ok(syncSysapRes.floorplan.floors.length >= 1);

      const resetFpRes = await (
        await fetch(`${baseUrl}/api/floorplan`, { method: 'DELETE' })
      ).json();
      assert.equal(resetFpRes.ok, true);
      assert.equal(resetFpRes.hasCustom, false);
      assert.equal(resetFpRes.floorplan.source, 'builtin');

      // 11. Verify built-in Streamable HTTP MCP endpoint (/mcp) with Access Token Auth & Revocation
      // 11a. Unauthenticated request must fail with 401 when requireAuth is true (default)
      const unauthRes = await fetch(`${baseUrl}/mcp`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'tools/list', params: {} }),
      });
      assert.equal(unauthRes.status, 401);

      // 11b. Create a dedicated MCP access token via API
      const createdTokRes = await (
        await fetch(`${baseUrl}/api/mcp/tokens`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ name: 'E2E Test Client' }),
        })
      ).json();
      assert.equal(createdTokRes.ok, true);
      const tokenId: string = createdTokRes.token.id;
      const tokenVal: string = createdTokRes.token.tokenValue;
      assert.ok(tokenVal.startsWith('fah_mcp_'));

      const mcpPost = async (payload: unknown, usePrivateUrl = false, customToken = tokenVal) => {
        const target = usePrivateUrl ? `${baseUrl}/mcp/t/${encodeURIComponent(customToken)}` : `${baseUrl}/mcp`;
        const headers: Record<string, string> = { 'Content-Type': 'application/json', Accept: 'application/json' };
        if (!usePrivateUrl) headers.Authorization = `Bearer ${customToken}`;
        const r = await fetch(target, { method: 'POST', headers, body: JSON.stringify(payload) });
        return { status: r.status, json: r.status === 202 ? null : await r.json() };
      };

      // 11c. Standard Bearer header auth works
      const initRes = await mcpPost({
        jsonrpc: '2.0',
        id: 1,
        method: 'initialize',
        params: { protocolVersion: '2025-03-26', capabilities: {}, clientInfo: { name: 'test', version: '1.0' } },
      });
      assert.equal(initRes.status, 200);
      assert.equal(initRes.json.result.serverInfo.name, 'matterbridge-freeathome');

      // 11d. Private embedded-token URL (/mcp/t/<token>) also works
      const privToolsRes = await mcpPost({ jsonrpc: '2.0', id: 2, method: 'tools/list', params: {} }, true);
      assert.equal(privToolsRes.status, 200);
      assert.ok(privToolsRes.json.result.tools.length >= 15);

      const notifRes = await mcpPost({ jsonrpc: '2.0', method: 'notifications/initialized' });
      assert.equal(notifRes.status, 202);

      const pairingsRes = await mcpPost({
        jsonrpc: '2.0',
        id: 3,
        method: 'tools/call',
        params: { name: 'fah_list_pairings', arguments: {} },
      });
      const pairingsData = JSON.parse(pairingsRes.json.result.content[0].text);
      assert.equal(pairingsData.count, 1);
      assert.equal(pairingsData.pairings[0].actuator, 'ABB700000001/ch0003');

      const renameRes = await mcpPost({
        jsonrpc: '2.0',
        id: 4,
        method: 'tools/call',
        params: {
          name: 'fah_rename_sysap_device',
          arguments: { serial: 'ABB700000001', channelId: 'ch0003', displayName: 'Ceiling Lamp Main', rediscover: false },
        },
      });
      assert.equal(renameRes.json.result.isError, false);
      assert.ok(receivedPuts.some((p) => p.url.includes('/api/rest/channel/') && p.body.includes('Ceiling Lamp Main')));

      const orgRes = await mcpPost({
        jsonrpc: '2.0',
        id: 5,
        method: 'tools/call',
        params: {
          name: 'fah_organize_devices',
          arguments: { channelKeys: ['ABB700000001/ch0003'], action: 'setRoom', customRoom: 'Living Room' },
        },
      });
      assert.equal(orgRes.json.result.isError, false);
      assert.equal(JSON.parse(orgRes.json.result.content[0].text).updatedCount, 1);

      const fpToolRes = await mcpPost({
        jsonrpc: '2.0',
        id: 6,
        method: 'tools/call',
        params: { name: 'fah_get_floorplan', arguments: {} },
      });
      assert.equal(JSON.parse(fpToolRes.json.result.content[0].text).floors.length, 2);

      // 11e. Revoke token -> MUST immediately return 401 on BOTH header and private URL!
      const revokeRes = await (
        await fetch(`${baseUrl}/api/mcp/tokens/revoke`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ id: tokenId }),
        })
      ).json();
      assert.equal(revokeRes.ok, true);
      assert.equal((await mcpPost({ jsonrpc: '2.0', id: 7, method: 'tools/list', params: {} }, false)).status, 401);
      assert.equal((await mcpPost({ jsonrpc: '2.0', id: 8, method: 'tools/list', params: {} }, true)).status, 401);

      // 12. Verify restart pre-mounts all endpoints BEFORE Matter goes online with exact same endpoint numbers!
      const beforeRestartEndpoints = new Map(
        app.matterBridge.getStatus().bridgedEndpoints.map((e) => [e.channelKey, e.endpointNumber]),
      );
      await app.shutdown();

      const app2 = await bootstrap({ dataDir: tmpDir });
      try {
        const afterRestartStatus = app2.matterBridge.getStatus();
        assert.equal(afterRestartStatus.bridgedCount, beforeRestartEndpoints.size);
        for (const ep of afterRestartStatus.bridgedEndpoints) {
          assert.equal(ep.endpointNumber, beforeRestartEndpoints.get(ep.channelKey));
        }
      } finally {
        await app2.shutdown();
      }
    } finally {
      await app.shutdown();
      for (const c of wsClients) c.terminate();
      wss.close();
      await new Promise<void>((resolve) => mockServer.close(() => resolve()));
      fs.rmSync(tmpDir, { recursive: true, force: true });
      if (prevWebPort === undefined) delete process.env.WEB_PORT;
      else process.env.WEB_PORT = prevWebPort;
      if (prevMatterPort === undefined) delete process.env.MATTER_PORT;
      else process.env.MATTER_PORT = prevMatterPort;
      if (prevWebHost === undefined) delete process.env.WEB_HOST;
      else process.env.WEB_HOST = prevWebHost;
    }
  });

  it('5. Multipage 2D CAD parser round-trips DXF layers, splits spatial sheets, and parses multi-floor SVG', () => {
    // 5a. Lossless round-trip of built-in 2-floor sample blueprint via exported ASCII DXF
    const builtin = createBuiltinFloorplan();
    const dxf = exportFloorplanToDxf(builtin);
    const parsed = parseUploadedCad([{ name: 'blueprint-2floors.dxf', content: dxf }]);
    assert.equal(parsed.diagnostics.format, 'dxf');
    assert.equal(parsed.diagnostics.floorCount, 2);
    assert.equal(parsed.diagnostics.roomCount, 7);
    assert.deepEqual(
      parsed.document.floors.map((f) => f.name),
      ['Ground Floor', 'Upper Floor'],
    );
    const gfRooms = parsed.document.floors[0].rooms.map((r) => r.defaultRoom).sort();
    assert.deepEqual(gfRooms, ['Bathroom', 'Hallway', 'Kitchen', 'Living Room']);

    // 5b. Multi-floor SVG parsing
    const multiSvg = `
      <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 600 400">
        <g data-floor="Erdgeschoss" data-elevation="0">
          <rect x="0" y="0" width="600" height="400" class="wall" />
          <polygon points="20,20 280,20 280,380 20,380" data-room="Living Room" />
          <polygon points="300,20 580,20 580,380 300,380" data-room="Kitchen" />
        </g>
        <g data-floor="Obergeschoss" data-elevation="3">
          <rect x="0" y="0" width="600" height="400" class="wall" />
          <polygon points="20,20 580,20 580,380 20,380" data-room="Bedroom" />
        </g>
      </svg>
    `;
    const svgParsed = parseUploadedCad([{ name: 'villa.svg', content: multiSvg }]);
    assert.equal(svgParsed.diagnostics.floorCount, 2);
    assert.equal(svgParsed.diagnostics.roomCount, 3);
    assert.equal(svgParsed.document.floors[0].name, 'Erdgeschoss');
    assert.equal(svgParsed.document.floors[1].rooms[0].defaultRoom, 'Bedroom');
  });
});
