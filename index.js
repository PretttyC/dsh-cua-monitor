import { MonitorBridge } from './lib/bridge.js';
import { ensureApp, installStatus } from './lib/install.js';
import { MonitorState } from './lib/state.js';

export const inject = ['tools'];

const FPS_PRESETS = [5, 10, 15, 24, 30];
const PLUGIN_VERSION = '1.0.2';

/**
 * The bridge cannot exist until the app does, and on a fresh machine the app still
 * has to be downloaded — so the bridge is created behind a promise and every caller
 * awaits it. Hooks only ever wait; they never fail the Computer Use call.
 */
class LazyBridge {
  #promise;
  #inner;

  constructor(loader) {
    this.#promise = loader().then((loaded) => {
      this.#inner = new MonitorBridge({ appPath: loaded.path });
      this.source = loaded.source;
      return this.#inner;
    });
    this.source = null;
  }

  get appPath() {
    return this.#inner?.appPath ?? '';
  }

  get available() {
    return Boolean(this.#inner?.available);
  }

  /** Lets the state layer wait for the app (possibly still downloading) before gating. */
  async ready() {
    try {
      const bridge = await this.#promise;
      return bridge.available;
    } catch {
      return false;
    }
  }

  onEvent(listener) {
    this.#promise.then((bridge) => bridge.onEvent(listener)).catch(() => {});
  }

  connect() {
    return this.#promise.then((bridge) => bridge.connect());
  }

  request(op, payload, options) {
    return this.#promise.then((bridge) => bridge.request(op, payload, options));
  }
}

/**
 * Floating monitor for background Computer Use.
 *
 * Two independent halves:
 *   1. hooks on `tools/pre-execute` / `tools/post-execute` watch every raw `cua`
 *      call, open one panel per (session, window) pair, and forward the pointer
 *      position the call is about to use;
 *   2. the `cua_monitor` tool exposes the panels for manual control.
 *
 * Hooks are deliberately fire-and-forget: a panel that cannot open must never
 * delay or fail the Computer Use call itself.
 */
export function apply(ctx, config = {}) {
  const log = config?.verbose ? (line) => process.stderr.write(`[cua-monitor] ${line}\n`) : () => {};

  const bridge = new LazyBridge(() =>
    ensureApp({ appPath: config?.appPath, url: config?.downloadUrl, version: PLUGIN_VERSION, log }),
  );

  const state = new MonitorState(bridge, {
    fps: Number.isFinite(config?.fps) ? config.fps : 10,
    maxMonitors: Number.isFinite(config?.maxMonitors) ? config.maxMonitors : 12,
  });

  // Trigger the download as soon as the plugin loads, so the first `cua` call does
  // not pay for it. A failure is retried on the next `cua_monitor` call instead.
  bridge.connect().catch((error) => log(`warm-up failed: ${error?.message ?? error}`));

  ctx.on('tools/pre-execute', (exec, next) => {
    state.before(exec).catch(() => {});
    return next();
  });

  ctx.on('tools/post-execute', (exec, result, next) => {
    state.after(exec, result).catch(() => {});
    return next();
  });

  ctx.effect(() => () => state.dispose());

  const mid = (windowId) => `w${windowId}`;

  const tool = {
    name: 'cua_monitor',
    description:
      'Control the floating Computer Use monitor windows. A monitor opens automatically the first time `cua` touches a window in a session, shows that window live (5/10/15/24/30 fps) and draws the pointer with a click ripple. Use action=status to list open monitors, open to show a window by id, close to hide one, set_fps to change a monitor\'s frame rate, permission to check Screen Recording access, install to fetch or repair the helper app. Failures here never affect `cua` itself.',
    parameters: {
      type: 'object',
      properties: {
        action: {
          type: 'string',
          enum: ['status', 'open', 'close', 'close_all', 'set_fps', 'permission', 'launch', 'install'],
          description: 'status lists panels; open shows one window; close hides one; close_all hides every panel; set_fps changes a frame rate; permission reports Screen Recording access; launch starts the helper without opening a panel; install downloads the helper app when it is missing and reports its version.',
        },
        windowId: { type: 'number', description: 'CUA window id, as returned by listWindows / screenshot.' },
        appName: { type: 'string', description: 'Owner application name used in the panel title when it is not known yet.' },
        session: { type: 'string', description: 'Label shown in the panel title; defaults to the current session id.' },
        fps: { type: 'number', enum: FPS_PRESETS, description: 'Frames per second, one of 5, 10, 15, 24, 30.' },
        reinstall: { type: 'boolean', description: 'With action=install: download the release artifact again even when the app is already present.' },
      },
      required: ['action'],
      additionalProperties: false,
    },
    output: {
      schema: {},
      render: (args, value) => [{ type: 'text', text: JSON.stringify(value, null, 2) }],
    },
    async execute(args, exec) {
      const session = args.session || String(exec?.agent?.id ?? 'manual');
      try {
        switch (args.action) {
          case 'install': {
            const loaded = await ensureApp({
              appPath: config?.appPath,
              url: config?.downloadUrl,
              version: PLUGIN_VERSION,
              force: args.reinstall === true,
              log,
            });
            const status = await installStatus({ version: PLUGIN_VERSION });
            return { ok: true, ...status, path: loaded.path, source: loaded.source };
          }
          case 'status': {
            const data = await bridge.request('list');
            const status = await installStatus({ version: PLUGIN_VERSION });
            return { ok: true, appPath: bridge.appPath, install: status, ...data };
          }
          case 'permission': {
            if (!bridge.available) return { ok: false, reason: 'helper-missing', appPath: bridge.appPath };
            const data = await bridge.request('permission', {}, { timeout: 6000 });
            return { ok: true, appPath: bridge.appPath, ...data };
          }
          case 'launch': {
            await bridge.connect();
            const data = await bridge.request('list');
            return { ok: true, appPath: bridge.appPath, ...data };
          }
          case 'open': {
            if (typeof args.windowId !== 'number') {
              return { ok: false, reason: 'windowId-required' };
            }
            state.reopen(args.windowId);
            const data = await bridge.request(
              'open',
              {
                mid: mid(args.windowId),
                windowId: args.windowId,
                appName: args.appName || '',
                session,
                fps: args.fps,
              },
              { timeout: 8000 },
            );
            return { ok: true, appPath: bridge.appPath, ...data };
          }
          case 'close': {
            if (typeof args.windowId !== 'number') {
              return { ok: false, reason: 'windowId-required' };
            }
            const data = await bridge.request('close', { mid: mid(args.windowId) });
            state.forget(mid(args.windowId));
            return { ok: true, ...data };
          }
          case 'close_all': {
            const data = await bridge.request('closeAll');
            state.monitors.clear();
            return { ok: true, ...data };
          }
          case 'set_fps': {
            const data = await bridge.request('fps', {
              mid: typeof args.windowId === 'number' ? mid(args.windowId) : undefined,
              fps: args.fps,
            });
            return { ok: true, ...data };
          }
          default:
            return { ok: false, reason: 'unknown-action' };
        }
      } catch (error) {
        return {
          ok: false,
          reason: error?.code || 'helper-unavailable',
          message: error?.message ?? String(error),
          appPath: bridge.appPath,
          hint: 'The floating helper is optional; `cua` keeps working without it. `cua_monitor install` retries the download.',
        };
      }
    },
  };

  ctx.tools.register(tool);
}