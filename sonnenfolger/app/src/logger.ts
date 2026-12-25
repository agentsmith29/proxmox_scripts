import { EventEmitter } from 'node:events';
import fs from 'node:fs';
import path from 'node:path';

export type LogLevel = 'debug' | 'info' | 'warn' | 'error';

export interface LogEntry {
  id: number;
  timestamp: string;
  level: LogLevel;
  component: string;
  message: string;
  meta?: Record<string, unknown>;
}

const LEVEL_WEIGHT: Record<LogLevel, number> = {
  debug: 10,
  info: 20,
  warn: 30,
  error: 40,
};

const SECRET_KEY_RE = /(pass(word)?|secret|token|authorization|apikey|api_key|cookie|credential)/i;

export function redactMeta(value: unknown, depth = 0): unknown {
  if (depth > 6 || value === null || value === undefined) return value;
  if (Array.isArray(value)) return value.map((item) => redactMeta(item, depth + 1));
  if (typeof value === 'object') {
    const out: Record<string, unknown> = {};
    for (const [k, v] of Object.entries(value as Record<string, unknown>)) {
      out[k] = SECRET_KEY_RE.test(k) ? '[REDACTED]' : redactMeta(v, depth + 1);
    }
    return out;
  }
  return value;
}

export class StructuredLogger extends EventEmitter {
  private level: LogLevel;
  private maxEntries: number;
  private entries: LogEntry[] = [];
  private nextId = 1;
  private fileStream: fs.WriteStream | null = null;

  constructor(options?: { level?: LogLevel; maxEntries?: number; logFilePath?: string }) {
    super();
    this.setMaxListeners(50);
    this.level = options?.level ?? 'info';
    this.maxEntries = options?.maxEntries ?? 2000;
    if (options?.logFilePath) {
      try {
        fs.mkdirSync(path.dirname(options.logFilePath), { recursive: true });
        this.fileStream = fs.createWriteStream(options.logFilePath, { flags: 'a', mode: 0o640 });
        this.fileStream.on('error', () => {
          this.fileStream = null;
        });
      } catch {
        this.fileStream = null;
      }
    }
  }

  public getLevel(): LogLevel {
    return this.level;
  }

  public setLevel(level: LogLevel): void {
    const prev = this.level;
    this.level = level;
    this.info('logger', `Log level changed from '${prev}' to '${level}'`, { previous: prev, current: level });
  }

  public log(level: LogLevel, component: string, message: string, meta?: Record<string, unknown>): LogEntry | null {
    if (LEVEL_WEIGHT[level] < LEVEL_WEIGHT[this.level]) return null;
    const entry: LogEntry = {
      id: this.nextId++,
      timestamp: new Date().toISOString(),
      level,
      component,
      message,
      ...(meta ? { meta: redactMeta(meta) as Record<string, unknown> } : {}),
    };
    this.entries.push(entry);
    if (this.entries.length > this.maxEntries) {
      this.entries.splice(0, this.entries.length - this.maxEntries);
    }
    const line = `[${entry.timestamp}] [${level.toUpperCase().padEnd(5)}] [${component}] ${message}${
      entry.meta ? ` ${JSON.stringify(entry.meta)}` : ''
    }`;
    if (level === 'error') console.error(line);
    else if (level === 'warn') console.warn(line);
    else console.log(line);

    if (this.fileStream) {
      try {
        this.fileStream.write(`${JSON.stringify(entry)}\n`);
      } catch {
        // ignore write errors
      }
    }
    this.emit('entry', entry);
    return entry;
  }

  public debug(component: string, message: string, meta?: Record<string, unknown>) {
    return this.log('debug', component, message, meta);
  }
  public info(component: string, message: string, meta?: Record<string, unknown>) {
    return this.log('info', component, message, meta);
  }
  public warn(component: string, message: string, meta?: Record<string, unknown>) {
    return this.log('warn', component, message, meta);
  }
  public error(component: string, message: string, meta?: Record<string, unknown>) {
    return this.log('error', component, message, meta);
  }

  public getEntries(filter?: { level?: LogLevel; component?: string; search?: string; limit?: number }): LogEntry[] {
    let list = this.entries;
    if (filter?.level) {
      const minW = LEVEL_WEIGHT[filter.level];
      list = list.filter((e) => LEVEL_WEIGHT[e.level] >= minW);
    }
    if (filter?.component) {
      const c = filter.component.toLowerCase();
      list = list.filter((e) => e.component.toLowerCase().includes(c));
    }
    if (filter?.search) {
      const q = filter.search.toLowerCase();
      list = list.filter(
        (e) =>
          e.message.toLowerCase().includes(q) ||
          e.component.toLowerCase().includes(q) ||
          (e.meta ? JSON.stringify(e.meta).toLowerCase().includes(q) : false),
      );
    }
    const limit = Math.max(1, Math.min(2000, filter?.limit ?? 500));
    return list.slice(-limit);
  }

  public clear(): void {
    this.entries = [];
  }

  public close(): void {
    if (this.fileStream) {
      this.fileStream.end();
      this.fileStream = null;
    }
  }
}
