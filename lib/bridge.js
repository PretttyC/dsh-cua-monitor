import { spawn } from 'node:child_process';
import { connect } from 'node:net';
import { existsSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';

/** Where the helper listens; mirrored by Permissions.swift on the native side. */
export const SOCKET_PATH = join(homedir(), 'Library', 'Application Support', 'DSH CUA Monitor', 'control.sock');

const CONNECT_TIMEOUT_MS = 1500;
const LAUNCH_WAIT_MS = 150;
const MAX_LAUNCH_WAIT_MS = 6000;

/**
 * Line-delimited JSON client for the floating monitor helper.
 *
 * The helper is launched on demand with `open -g`, so it never becomes the
 * frontmost application and never takes focus from the user. Requests are
 * correlated by id; a dropped socket is retried once after a reconnect, which
 * is what makes "user closed the helper" recoverable.
 */
export class MonitorBridge {
  constructor(options = {}) {
    this.appPath = options.appPath;
    this.socketPath = options.socketPath ?? SOCKET_PATH;
    this.socket = null;
    this.buffer = '';
    this.pending = new Map();
    this.events = new Set();
    this.sequence = 0;
    this.connecting = null;
    this.lastLaunchAt = 0;
    this.launchFailed = null;
  }

  get available() {
    return Boolean(this.appPath) && existsSync(this.appPath);
  }

  onEvent(listener) {
    this.events.add(listener);
    return () => this.events.delete(listener);
  }

  async connect() {
    if (this.socket && !this.socket.destroyed) return this.socket;
    if (this.connecting) return this.connecting;
    if (!this.available) {
      throw new Error(`monitor helper missing: ${this.appPath ?? '(no path)'}`);
    }
    this.connecting = this.openWithRetry().finally(() => {
      this.connecting = null;
    });
    return this.connecting;
  }

  async openWithRetry() {
    const deadline = Date.now() + MAX_LAUNCH_WAIT_MS;
    let lastError = null;
    while (Date.now() < deadline) {
      try {
        return await this.openOnce();
      } catch (error) {
        lastError = error;
        if (!this.launchFailed) this.launch();
        await new Promise((resolve) => setTimeout(resolve, LAUNCH_WAIT_MS));
      }
    }
    throw lastError ?? new Error('monitor helper did not start');
  }

  launch() {
    if (Date.now() - this.lastLaunchAt < 2000) return;
    this.lastLaunchAt = Date.now();
    try {
      const child = spawn('/usr/bin/open', ['-g', '-a', this.appPath], { stdio: 'ignore', detached: true });
      child.on('error', (error) => {
        this.launchFailed = error.message;
      });
      child.unref();
    } catch (error) {
      this.launchFailed = error.message;
    }
  }

  openOnce() {
    return new Promise((resolve, reject) => {
      const socket = connect(this.socketPath);
      const timer = setTimeout(() => {
        socket.destroy();
        reject(new Error('monitor helper connect timeout'));
      }, CONNECT_TIMEOUT_MS);
      socket.setNoDelay(true);
      socket.once('connect', () => {
        clearTimeout(timer);
        this.socket = socket;
        this.buffer = '';
        socket.setEncoding('utf8');
        socket.on('data', (chunk) => this.receive(chunk));
        socket.on('close', () => this.dropSocket(socket));
        socket.on('error', () => {});
        resolve(socket);
      });
      socket.once('error', (error) => {
        clearTimeout(timer);
        socket.destroy();
        reject(error);
      });
    });
  }

  dropSocket(socket) {
    if (this.socket !== socket) return;
    this.socket = null;
    this.buffer = '';
    for (const [, entry] of this.pending) {
      entry.reject(new Error('monitor helper disconnected'));
    }
    this.pending.clear();
  }

  receive(chunk) {
    this.buffer += chunk;
    let newline = this.buffer.indexOf('\n');
    while (newline >= 0) {
      const line = this.buffer.slice(0, newline).trim();
      this.buffer = this.buffer.slice(newline + 1);
      if (line) this.deliver(line);
      newline = this.buffer.indexOf('\n');
    }
  }

  deliver(line) {
    let message;
    try {
      message = JSON.parse(line);
    } catch {
      return;
    }
    if (message.id && this.pending.has(message.id)) {
      const entry = this.pending.get(message.id);
      this.pending.delete(message.id);
      clearTimeout(entry.timer);
      if (message.ok === false) {
        const error = new Error(message.error ?? 'monitor helper error');
        error.code = message.code;
        entry.reject(error);
      } else {
        entry.resolve(message.data ?? {});
      }
      return;
    }
    if (message.event) {
      for (const listener of this.events) listener(message);
    }
  }

  async request(op, payload = {}, options = {}) {
    const timeout = options.timeout ?? 4000;
    let lastError = null;
    for (let attempt = 0; attempt < 2; attempt += 1) {
      try {
        return await this.send(op, payload, timeout);
      } catch (error) {
        lastError = error;
        if (error.code === 'NO_MONITOR' || error.code === 'UNKNOWN_OP') throw error;
        this.socket?.destroy();
        this.socket = null;
      }
    }
    throw lastError ?? new Error('monitor helper unavailable');
  }

  async send(op, payload, timeout) {
    const socket = await this.connect();
    this.sequence += 1;
    const id = `m${this.sequence}`;
    const body = JSON.stringify({ id, op, ...payload }) + '\n';
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`monitor helper timed out on ${op}`));
      }, timeout);
      this.pending.set(id, { resolve, reject, timer });
      socket.write(body, (error) => {
        if (!error) return;
        clearTimeout(timer);
        this.pending.delete(id);
        reject(error);
      });
    });
  }
}