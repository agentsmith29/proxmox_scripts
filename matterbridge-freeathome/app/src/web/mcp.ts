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
