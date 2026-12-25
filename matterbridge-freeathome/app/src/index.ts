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
