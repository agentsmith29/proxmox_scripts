import { ConfigStore } from './config.js';
import { FreeAtHomeBlindClient } from './freeathome/client.js';
import { StructuredLogger } from './logger.js';
import { TrackingEngine } from './tracker/engine.js';
import { WeatherService } from './weather/provider.js';
import { SonnenfolgerWebServer } from './web/server.js';

export interface SonnenfolgerApp {
  configStore: ConfigStore;
  logger: StructuredLogger;
  freeAtHome: FreeAtHomeBlindClient;
  weatherService: WeatherService;
  engine: TrackingEngine;
  webServer: SonnenfolgerWebServer;
  shutdown: () => Promise<void>;
}

export async function bootstrap(options?: {
  configPath?: string;
  dataDir?: string;
  publicDir?: string;
  skipInitialWeatherFetch?: boolean;
}): Promise<SonnenfolgerApp> {
  const configStore = new ConfigStore({
    configPath: options?.configPath,
    dataDir: options?.dataDir,
  });
  const cfg = configStore.get();

  const logger = new StructuredLogger({
    level: cfg.logging.level,
    maxEntries: cfg.logging.maxMemoryEntries,
    logFilePath: cfg.logging.logFilePath,
  });

  logger.info('boot', 'Starting Sonnenfolger (free@home Solar Blind Tracker)...', {
    version: '1.0.0',
    node: process.version,
    configPath: configStore.configPath,
    webPort: cfg.web.port,
  });

  const freeAtHome = new FreeAtHomeBlindClient(cfg.sysap, logger);
  const weatherService = new WeatherService({
    logger,
    getLocation: () => configStore.get().location,
    getWeatherCfg: () => configStore.get().weather,
    getLocalOverlay: () => freeAtHome.getLocalWeather(),
  });
  const engine = new TrackingEngine({
    configStore,
    freeAtHome,
    weatherService,
    logger,
  });
  const webServer = new SonnenfolgerWebServer({
    configStore,
    freeAtHome,
    weatherService,
    engine,
    logger,
    publicDir: options?.publicDir,
  });

  await webServer.start();
  await freeAtHome.start();
  if (!options?.skipInitialWeatherFetch) {
    weatherService.start();
  }
  engine.start();

  let shuttingDown = false;
  const shutdown = async () => {
    if (shuttingDown) return;
    shuttingDown = true;
    logger.info('boot', 'Shutting down Sonnenfolger...');
    engine.stop();
    weatherService.stop();
    freeAtHome.stop();
    await webServer.stop();
    logger.close();
  };

  return { configStore, logger, freeAtHome, weatherService, engine, webServer, shutdown };
}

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
      console.error('Fatal Sonnenfolger startup error:', err);
      process.exit(1);
    });
}
