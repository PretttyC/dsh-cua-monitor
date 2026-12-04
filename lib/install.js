import { execFile } from 'node:child_process';
import fs from 'node:fs/promises';
import { constants as fsConstants } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

const run = promisify(execFile);

/** Where the release artifact lives. Override with DSH_CUA_MONITOR_URL. */
const REPO = 'PretttyC/dsh-cua-monitor';
const ASSET = 'DSH-CUA-Monitor.zip';
const DEFAULT_URL = `https://github.com/${REPO}/releases/latest/download/${ASSET}`;

const APP_BUNDLE = 'DSH CUA Monitor.app';

/** The build shipped inside this package, when the plugin was installed from a checkout. */
const BUNDLED_APP = fileURLToPath(new URL(`../dist/${APP_BUNDLE}`, import.meta.url));

export function installRoot(home = os.homedir()) {
  return path.join(home, 'Library', 'Application Support', 'DSH CUA Monitor', 'App');
}

export function installedApp(home) {
  return path.join(installRoot(home), APP_BUNDLE);
}

async function isBundle(candidate) {
  if (!candidate) return false;
  try {
    const stat = await fs.stat(path.join(candidate, 'Contents', 'Info.plist'));
    return stat.isFile();
  } catch {
    return false;
  }
}

async function readMarker(root) {
  try {
    return (await fs.readFile(path.join(root, '.version'), 'utf8')).trim();
  } catch {
    return '';
  }
}

async function bundleVersion(bundle) {
  try {
    const { stdout } = await run('/usr/bin/plutil', [
      '-extract',
      'CFBundleShortVersionString',
      'raw',
      '-o',
      '-',
      path.join(bundle, 'Contents', 'Info.plist'),
    ]);
    return stdout.trim();
  } catch {
    return 'unknown';
  }
}

/**
 * Pick the app to launch, without downloading: explicit config wins, then a local
 * build (checkout), then a previously installed copy.
 *
 * @returns {Promise<{path: string, source: 'config'|'bundled'|'installed'}|null>}
 */
export async function findApp({ appPath, home } = {}) {
  const explicit = [appPath, process.env.DSH_CUA_MONITOR_APP].filter(Boolean);
  for (const candidate of explicit) {
    if (await isBundle(candidate)) return { path: candidate, source: 'config' };
  }
  if (await isBundle(BUNDLED_APP)) return { path: BUNDLED_APP, source: 'bundled' };
  const local = installedApp(home);
  if (await isBundle(local)) return { path: local, source: 'installed' };
  return null;
}

/**
 * Download the release zip and expand it into the install root.
 * `ditto -x -k` is used instead of a JS unzipper because it restores the bundle
 * layout and extended attributes (the code signature) exactly.
 */
async function fetchBytes(url, { attempts = 3, timeoutMs = 120_000, log = () => {} } = {}) {
  let last;
  for (let attempt = 1; attempt <= attempts; attempt += 1) {
    try {
      const response = await fetch(url, {
        redirect: 'follow',
        headers: { 'user-agent': 'dsh-cua-monitor' },
        signal: AbortSignal.timeout(timeoutMs),
      });
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      return Buffer.from(await response.arrayBuffer());
    } catch (error) {
      last = error;
      log(`attempt ${attempt}/${attempts} failed: ${error?.message ?? error}`);
      if (attempt < attempts) await new Promise((resolve) => setTimeout(resolve, 800 * attempt));
    }
  }
  throw new Error(`download failed: ${last?.message ?? last} (${url})`);
}

export async function downloadApp({ url = process.env.DSH_CUA_MONITOR_URL || DEFAULT_URL, home, marker, log = () => {} } = {}) {
  const root = installRoot(home);
  const target = installedApp(home);
  const staging = `${root}.incoming-${process.pid}`;

  log(`downloading ${url}`);
  const bytes = await fetchBytes(url, { log });
  if (bytes.length < 64 * 1024) {
    throw new Error(`download looks truncated (${bytes.length} bytes)`);
  }

  const zip = path.join(os.tmpdir(), `dsh-cua-monitor-${process.pid}.zip`);
  await fs.rm(staging, { recursive: true, force: true });
  await fs.mkdir(staging, { recursive: true });
  await fs.writeFile(zip, bytes);
  try {
    log(`expanding ${bytes.length} bytes`);
    await run('/usr/bin/ditto', ['-x', '-k', zip, staging]);
    const extracted = path.join(staging, APP_BUNDLE);
    if (!(await isBundle(extracted))) {
      throw new Error(`archive did not contain ${APP_BUNDLE}`);
    }
    // A signature break would make every capture fail with a TCC error that looks
    // like a permission problem, so verify it here where the message is useful.
    try {
      await run('/usr/bin/codesign', ['--verify', '--deep', '--strict', extracted], { timeout: 20_000 });
    } catch (error) {
      throw new Error(`downloaded app is not correctly signed: ${error?.stderr || error?.message || error}`);
    }
    await fs.rm(target, { recursive: true, force: true });
    await fs.mkdir(root, { recursive: true }); // rename needs the destination directory
    await fs.rename(extracted, target);
    if (marker) await fs.writeFile(path.join(root, '.version'), `${marker}\n`);
  } finally {
    await fs.rm(staging, { recursive: true, force: true });
    await fs.rm(zip, { force: true });
  }

  log(`installed ${target}`);
  return target;
}

/**
 * Resolve the app, installing it on first use. Concurrent callers share one attempt
 * through the caller's promise; a failure leaves nothing half-written behind.
 */
export async function ensureApp({ appPath, home, version = '', force = false, url, log = () => {} } = {}) {
  if (process.platform !== 'darwin') {
    throw new Error(`the monitor is macOS only (platform: ${process.platform})`);
  }
  const found = await findApp({ appPath, home });
  if (found && !force) {
    if (found.source !== 'installed') return found;
    const marker = await readMarker(installRoot(home));
    if (!version || marker === version) return found;
    log(`installed copy is ${marker || 'unversioned'}, plugin wants ${version}`);
  }
  if (found?.source === 'config') return found;
  const pathname = await downloadApp({ url, home, marker: version, log });
  return { path: pathname, source: 'downloaded', version: await bundleVersion(pathname) };
}

/** Small helper for the `cua_monitor install` action. */
export async function installStatus({ home, version = '' } = {}) {
  const found = await findApp({ home });
  const root = installRoot(home);
  const marker = await readMarker(root);
  return {
    installed: Boolean(found),
    path: found?.path ?? null,
    source: found?.source ?? null,
    appVersion: found ? await bundleVersion(found.path) : null,
    pluginVersion: version,
    marker,
    upToDate: Boolean(found) && (!version || marker === version || found.source !== 'installed'),
  };
}

export { APP_BUNDLE, DEFAULT_URL, BUNDLED_APP };