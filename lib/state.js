/**
 * Bookkeeping between `cua` tool traffic and the floating monitor helper.
 *
 * The plugin never knows where an element is on screen; it only knows what the
 * agent just did. Two sources give it geometry:
 *   - every screenshot result carries the window's global `bounds` plus
 *     `pixelWidth` / `pixelHeight`, so screenshot-pixel coordinates normalize
 *     exactly;
 *   - a `details: true` accessibility tree embeds `bounds=[x,y,w,h]` per
 *     element, which is cached so element-target actions still move the cursor.
 * Anything the plugin cannot place is simply reported as a label, never guessed
 * into a wrong pixel.
 */

const POINTER_METHODS = new Set([
  'mouseMove',
  'move',
  'click',
  'rightClick',
  'middleClick',
  'doubleClick',
  'hover',
  'drag',
  'scroll',
]);

const CLICK_METHODS = new Set(['click', 'rightClick', 'middleClick', 'doubleClick']);

const OBSERVE_METHODS = new Set([
  'screenshot',
  'getState',
  'getAccessibilityTree',
  'listWindows',
  'invoke',
  'performAction',
]);

const ELEMENT_LINE =
  /^\s*-\s*\[(\d+)\][^\n]*?bounds=\[(-?[\d.]+),(-?[\d.]+),(-?[\d.]+),(-?[\d.]+)\]/gm;

const clamp = (value) => Math.min(1.05, Math.max(-0.05, value));

/** Raw `cua` calls arrive as `{ method, params }`; object-API calls do not reach here. */
export function parseCuaCall(args) {
  if (!args || typeof args !== 'object' || Array.isArray(args)) return null;
  const method = typeof args.method === 'string' ? args.method : null;
  if (!method) return null;
  const params = args.params && typeof args.params === 'object' ? args.params : {};
  return { method, params };
}

function windowIdOf(params) {
  const candidates = [
    params.windowId,
    params.element && typeof params.element === 'object' ? params.element.windowId : null,
    params.window && typeof params.window === 'object' ? params.window.windowId : null,
  ];
  for (const candidate of candidates) {
    if (typeof candidate === 'number' && Number.isFinite(candidate)) return candidate;
  }
  return null;
}

function elementIdOf(params) {
  if (typeof params.elementId === 'number' || typeof params.elementId === 'string') {
    return String(params.elementId);
  }
  const element = params.element;
  if (element && typeof element === 'object' && element.elementId !== undefined) {
    return String(element.elementId);
  }
  if (typeof element === 'string') return element;
  return null;
}

function sessionLabel(sessionId) {
  if (typeof sessionId !== 'string' || !sessionId) return 'session';
  if (sessionId.length <= 14) return sessionId;
  const tail = sessionId.replace(/[^a-zA-Z0-9]/g, '').slice(-6);
  return tail ? `session ${tail}` : 'session';
}

export class MonitorState {
  constructor(bridge, options = {}) {
    this.bridge = bridge;
    // 'display' mirrors the whole screen (desktop, Dock, menus, every app);
    // 'window' keeps the per-window mirror from 1.0.
    this.mode = options.mode === 'window' ? 'window' : 'display';
    this.defaultFps = options.fps ?? 5;
    this.maxMonitors = options.maxMonitors ?? 12;
    this.records = new Map();
    this.monitors = new Map();
    this.dismissed = new Set();
    this.lastBySession = new Map();
    this.disposed = false;
    this.bridge.onEvent((message) => {
      if (message.event === 'closed' && typeof message.mid === 'string') this.forget(message.mid);
    });
  }

  dispose() {
    this.disposed = true;
  }

  record(sessionId, windowId) {
    const key = `${sessionId ?? 'default'}#${windowId}`;
    let record = this.records.get(key);
    if (!record) {
      record = {
        key,
        sessionId,
        windowId,
        appName: '',
        title: '',
        bounds: null,
        pixelWidth: 0,
        pixelHeight: 0,
        elements: new Map(),
        last: { nx: 0.5, ny: 0.5 },
        lastAction: 'idle',
      };
      this.records.set(key, record);
    }
    if (sessionId) this.lastBySession.set(sessionId, windowId);
    return record;
  }

  /** One panel per session in display mode; empty when window mode is active. */
  panelRecord(sessionId) {
    const key = `d#${sessionId ?? 'default'}`;
    let record = this.records.get(key);
    if (!record) {
      record = {
        key,
        sessionId,
        windowId: 0,
        appName: '整屏',
        title: '',
        bounds: null,
        pixelWidth: 0,
        pixelHeight: 0,
        elements: new Map(),
        last: { nx: 0.5, ny: 0.5 },
        lastAction: 'idle',
      };
      this.records.set(key, record);
    }
    return record;
  }

  /** Panel key: one per session for a display mirror, one per window otherwise. */
  panelKey(record, sessionId) {
    if (this.mode === 'display') return `d#${sessionId ?? record?.sessionId ?? 'default'}`;
    return record.key;
  }

  /** Short, filename-safe id for the display panel. */
  panelMid(sessionId) {
    const tail = String(sessionId ?? 'default').replace(/[^a-zA-Z0-9]/g, '').slice(-8);
    return `d${tail || 'efault'}`;
  }

  /** The window this session last touched, for calls that omit `windowId`. */
  lastWindowFor(sessionId) {
    const last = this.lastBySession.get(sessionId);
    return typeof last === 'number' ? last : null;
  }

  /** A panel the user closed stays closed for the rest of the session. */
  forget(mid) {
    for (const [key, monitor] of this.monitors) {
      if (monitor.mid !== mid) continue;
      this.monitors.delete(key);
      this.dismissed.add(key);
    }
  }

  reopen(windowId) {
    for (const key of [...this.dismissed]) {
      if (key.endsWith(`#${windowId}`)) this.dismissed.delete(key);
    }
  }

  async before(exec) {
    if (this.disposed) return;
    const call = parseCuaCall(exec?.arguments);
    if (!call) return;
    const windowId = windowIdOf(call.params) ?? this.lastWindowFor(exec?.agent?.id);
    if (windowId === null && this.mode !== 'display') return;
    if (!POINTER_METHODS.has(call.method) && !OBSERVE_METHODS.has(call.method)) return;
    if (!CLICK_METHODS.has(call.method) && call.method !== 'drag' && call.method !== 'scroll'
      && !OBSERVE_METHODS.has(call.method)) {
      return;
    }

    const sessionId = exec.agent?.id;
    const record = windowId === null
      ? this.panelRecord(sessionId)
      : this.record(sessionId, windowId);
    const ready = await this.ensure(record, exec.agent?.id);
    if (!ready) return;

    if (!POINTER_METHODS.has(call.method)) return;
    const point = this.pointFor(record, call);
    if (!point) return;
    await this.move(record, point, call.method, false);
  }

  async after(exec, result) {
    if (this.disposed) return;
    const call = parseCuaCall(exec?.arguments);
    if (!call) return;
    const windowId = windowIdOf(call.params) ?? this.lastWindowFor(exec?.agent?.id);
    if (windowId === null && this.mode !== 'display') return;

    const sessionId = exec.agent?.id;
    const record = windowId === null
      ? this.panelRecord(sessionId)
      : this.record(sessionId, windowId);
    this.absorb(record, result);

    if (!POINTER_METHODS.has(call.method)) return;
    const point = this.pointFor(record, call, true);
    if (!point) return;
    const click = CLICK_METHODS.has(call.method);
    await this.move(record, point, call.method, click);
  }

  /** Fold any geometry the result exposes into the record. */
  absorb(record, result) {
    const seen = new Set();
    const walk = (value, depth) => {
      if (!value || typeof value !== 'object' || depth > 3 || seen.has(value)) return;
      seen.add(value);
      if (Array.isArray(value)) {
        for (const item of value.slice(0, 40)) walk(item, depth + 1);
        return;
      }
      if (Array.isArray(value.windows)) this.absorbWindows(record, value.windows);
      if (typeof value.tree === 'string') this.absorbTree(record, value.tree);
      if (typeof value.pixelWidth === 'number' && value.pixelWidth > 0) {
        record.pixelWidth = value.pixelWidth;
        record.pixelHeight = value.pixelHeight ?? 0;
      }
      if (value.bounds && typeof value.bounds === 'object') this.absorbBounds(record, value.bounds);
      if (typeof value.appName === 'string' && value.appName) record.appName = value.appName;
      if (typeof value.title === 'string' && value.title) record.title = value.title;
      for (const nested of Object.values(value)) {
        if (nested && typeof nested === 'object') walk(nested, depth + 1);
      }
    };
    walk(result, 0);
  }

  absorbWindows(record, windows) {
    for (const window of windows) {
      if (!window || typeof window !== 'object') continue;
      if (window.windowId !== undefined && window.windowId !== record.windowId) continue;
      if (typeof window.appName === 'string' && window.appName) record.appName = window.appName;
      if (typeof window.title === 'string' && window.title) record.title = window.title;
      if (window.bounds) this.absorbBounds(record, window.bounds);
    }
  }

  absorbBounds(record, bounds) {
    if (typeof bounds.width !== 'number' || typeof bounds.height !== 'number') return;
    if (bounds.width <= 0 || bounds.height <= 0) return;
    record.bounds = {
      x: bounds.x ?? bounds.left ?? 0,
      y: bounds.y ?? bounds.top ?? 0,
      width: bounds.width,
      height: bounds.height,
    };
  }

  absorbTree(record, tree) {
    ELEMENT_LINE.lastIndex = 0;
    let match = ELEMENT_LINE.exec(tree);
    while (match) {
      record.elements.set(match[1], {
        x: Number(match[2]),
        y: Number(match[3]),
        width: Number(match[4]),
        height: Number(match[5]),
      });
      if (record.elements.size > 4000) {
        const oldest = record.elements.keys().next().value;
        record.elements.delete(oldest);
      }
      match = ELEMENT_LINE.exec(tree);
    }
  }

  /** Normalized 0..1 point for the action, or null when geometry is missing. */
  pointFor(record, call, after = false) {
    const params = call.params;
    const elementId = elementIdOf(params);
    if (elementId && record.elements.has(elementId)) {
      const box = record.elements.get(elementId);
      if (record.bounds) {
        const cx = box.x + box.width / 2;
        const cy = box.y + box.height / 2;
        return {
          nx: clamp((cx - record.bounds.x) / record.bounds.width),
          ny: clamp((cy - record.bounds.y) / record.bounds.height),
        };
      }
    }

    const x = after && typeof params.toX === 'number' ? params.toX : params.x;
    const y = after && typeof params.toY === 'number' ? params.toY : params.y;
    if (typeof x !== 'number' || typeof y !== 'number') {
      if (!elementId) return null;
      return record.last ? { ...record.last } : null;
    }
    return this.normalize(record, x, y, params.coordinateSpace);
  }

  normalize(record, x, y, space) {
    if (space === 'relative') return { nx: clamp(x / 1000), ny: clamp(y / 1000) };
    if (record.pixelWidth > 0 && record.pixelHeight > 0) {
      const looksInPixels = x > record.bounds?.width || y > record.bounds?.height || space === 'screenshot-pixels';
      if (looksInPixels) {
        return {
          nx: clamp(x / record.pixelWidth),
          ny: clamp(y / record.pixelHeight),
        };
      }
    }
    if (record.bounds) {
      const width = record.bounds.width;
      const height = record.bounds.height;
      const scale = x > width * 1.05 || y > height * 1.05 ? 2 : 1;
      return { nx: clamp(x / (width * scale)), ny: clamp(y / (height * scale)) };
    }
    return null;
  }

  async ensure(record, sessionId) {
    const key = this.panelKey(record, sessionId);
    const existing = this.monitors.get(key);
    if (existing) return existing;
    if (this.dismissed.has(key)) return null;
    if (!(this.bridge.ready ? await this.bridge.ready() : this.bridge.available)) return null;
    if (this.monitors.size >= this.maxMonitors) {
      const oldest = this.monitors.entries().next().value;
      if (oldest) {
        const [key, monitor] = oldest;
        this.monitors.delete(key);
        this.bridge.request('close', { mid: monitor.mid }).catch(() => {});
      }
    }
    const mid = this.mode === 'display' ? this.panelMid(sessionId) : `w${record.windowId}`;
    try {
      await this.bridge.request(
        'open',
        {
          mid,
          ...(this.mode === 'display' ? { display: true } : { windowId: record.windowId }),
          appName: record.appName || '',
          title: record.title || '',
          session: sessionLabel(sessionId),
          fps: this.defaultFps,
        },
        { timeout: 6000 },
      );
      const monitor = { mid, fps: this.defaultFps };
      this.monitors.set(key, monitor);
      return monitor;
    } catch {
      return null;
    }
  }

  async move(record, point, action, click) {
    const monitor = this.monitors.get(this.panelKey(record, record.sessionId));
    if (!monitor) return;
    if (!point) return;
    record.last = { nx: point.nx, ny: point.ny };
    record.lastAction = action;
    const payload = {
      mid: monitor.mid,
      nx: point.nx,
      ny: point.ny,
      visible: true,
      action,
      click,
    };
    // The helper normalizes a global point against the mirrored display, which is
    // the only space that stays correct when the panel shows more than one window.
    if (this.mode === 'display' && record.bounds) {
      payload.gx = record.bounds.x + point.nx * record.bounds.width;
      payload.gy = record.bounds.y + point.ny * record.bounds.height;
    }
    try {
      await this.bridge.request('cursor', payload);
    } catch {
      /* a closed panel is not an error worth surfacing to the agent */
    }
  }
}