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
