#!/usr/bin/env node
/**
 * Validate and stage an immutable binary Anvilary Workbench release payload tarball.
 *
 * Performs strict pre-extraction validation (path traversal, escaping links, unexpected
 * entry types, free disk space, template metadata, target Electron runtime presence, and
 * native node-pty ABI loading under the bundled Node runtime) before staging or writing
 * release pointers.
 */
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { createReadStream, existsSync } from 'node:fs';
import {
  chmod,
  lstat,
  mkdir,
  readFile,
  rm,
  statfs,
  writeFile,
} from 'node:fs/promises';
import { homedir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { createGunzip } from 'node:zlib';
import { assertRuntime, runtimeFor } from './desktop-runtime.mjs';

const archMap = { x64: 'amd64', arm64: 'arm64' };
const hostArch = archMap[process.arch] || process.arch;

function parseArgs(argv) {
  const opts = {
    tarball: '',
    releaseId: '',
    stateDir: process.env.WORKBENCH_STATE_DIR || path.join(process.env.XDG_DATA_HOME || path.join(homedir(), '.local/share'), 'workbench'),
    headless: process.env.WORKBENCH_HEADLESS === '1',
    ref: 'release',
    expectedSha256: '',
    checkOnly: false,
  };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--tarball') opts.tarball = path.resolve(argv[++i]);
    else if (arg === '--release-id') opts.releaseId = argv[++i];
    else if (arg === '--state-dir') opts.stateDir = path.resolve(argv[++i]);
    else if (arg === '--headless') opts.headless = true;
    else if (arg === '--ref') opts.ref = argv[++i];
    else if (arg === '--sha256') opts.expectedSha256 = (argv[++i] || '').toLowerCase();
    else if (arg === '--check-only') opts.checkOnly = true;
    else if (arg === '--help' || arg === '-h') {
      console.log('Usage: node binary-stage.mjs --tarball <file.tar.gz> --release-id <id> [--state-dir <dir>] [--sha256 <hex>] [--headless]');
      process.exit(0);
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }
  if (!opts.tarball) throw new Error('--tarball is required');
  if (!opts.checkOnly && !/^[0-9]{14}-[0-9a-f]{4,40}(-[0-9]+)?$/.test(opts.releaseId)) {
    throw new Error(`Invalid releaseId: ${opts.releaseId}`);
  }
  return opts;
}

async function sha256File(filePath) {
  const hash = createHash('sha256');
  await new Promise((resolve, reject) => {
    const s = createReadStream(filePath);
    s.on('data', (c) => hash.update(c));
    s.on('error', reject);
    s.on('end', resolve);
  });
  return hash.digest('hex');
}

const MAX_TAR_BYTES = 768 * 1024 * 1024;

function readTarStream(tarGzPath) {
  return new Promise((resolve, reject) => {
    const gunzip = createGunzip();
    const input = createReadStream(tarGzPath);
    const chunks = [];
    let totalBytes = 0;
    let settled = false;
    const fail = (err) => {
      if (settled) return;
      settled = true;
      input.destroy();
      gunzip.destroy();
      reject(err);
    };
    input.on('error', fail);
    gunzip.on('error', fail);
    gunzip.on('data', (d) => {
      totalBytes += d.length;
      if (totalBytes > MAX_TAR_BYTES) {
        fail(new Error(`Decompressed tar payload exceeds limit (${MAX_TAR_BYTES} bytes)`));
        return;
      }
      chunks.push(d);
    });
    gunzip.on('end', () => {
      if (!settled) {
        settled = true;
        resolve(Buffer.concat(chunks));
      }
    });
    input.pipe(gunzip);
  });
}

function parseOctal(buf, start, len) {
  const raw = buf.subarray(start, start + len).toString('utf8').replace(/\0.*$/, '').trim();
  if (!raw) return 0;
  if (!/^[0-7]+$/.test(raw)) throw new Error(`Invalid tar octal header field: ${raw}`);
  return parseInt(raw, 8);
}

function parsePaxHeaders(dataBuf) {
  const str = dataBuf.toString('utf8');
  let i = 0;
  let paxPath = null;
  while (i < str.length) {
    const sp = str.indexOf(' ', i);
    if (sp < 0) break;
    const len = parseInt(str.slice(i, sp), 10);
    if (!Number.isFinite(len) || len <= 0) break;
    const rec = str.slice(sp + 1, i + len - 1);
    const eq = rec.indexOf('=');
    if (eq > 0) {
      const key = rec.slice(0, eq);
      const val = rec.slice(eq + 1);
      if (key === 'linkpath' || key === 'size' || key.startsWith('GNU.')) {
        throw new Error(`Disallowed PAX tar header attribute '${key}'`);
      }
      if (key === 'path') paxPath = val;
    }
    i += len;
  }
  return paxPath;
}

function validateNormalizedEntryPath(entryName) {
  if (!entryName || entryName.includes('\0') || entryName.includes('\\')) {
    throw new Error(`Unsafe tar entry name: ${JSON.stringify(entryName)}`);
  }
  if (entryName.startsWith('/')) {
    throw new Error(`Absolute path refused in tar archive: ${entryName}`);
  }
  const normalized = entryName.replace(/\/+$/, '');
  if (normalized === '' || normalized === '.') return '.';
  const segments = normalized.split('/');
  for (const seg of segments) {
    if (seg === '..') {
      throw new Error(`Path traversal refused in tar archive: ${entryName}`);
    }
    if (seg === '') {
      throw new Error(`Malformed empty path segment in tar archive: ${entryName}`);
    }
  }
  return path.posix.normalize(normalized);
}

async function inspectTarGzAndExtractTemplate(tarGzPath) {
  const tarBuf = await readTarStream(tarGzPath);
  if (tarBuf.length % 512 !== 0) {
    throw new Error('Malformed tar archive length (not a multiple of 512 bytes)');
  }

  let offset = 0;
  let paxNextPath = null;
  let gnuLongName = null;
  let totalUnpackedBytes = 0;
  let templateJsonText = null;
  const seenFiles = new Set();
  const seenEntries = new Set();

  while (offset + 512 <= tarBuf.length) {
    const hdr = tarBuf.subarray(offset, offset + 512);
    offset += 512;
    if (hdr.every((b) => b === 0)) break;

    const declaredChecksum = parseOctal(hdr, 148, 8);
    let computedChecksum = 0;
    for (let i = 0; i < 512; i++) {
      computedChecksum += (i >= 148 && i < 156) ? 32 : hdr[i];
    }
    if (declaredChecksum !== computedChecksum) {
      throw new Error('Corrupt tar header checksum');
    }

    const namePart = hdr.subarray(0, 100).toString('utf8').replace(/\0.*$/, '');
    const prefixPart = hdr.subarray(345, 500).toString('utf8').replace(/\0.*$/, '');
    const typeFlag = String.fromCharCode(hdr[156] === 0 ? 48 : hdr[156]);
    const size = parseOctal(hdr, 124, 12);
    const blocks = Math.ceil(size / 512) * 512;
    if (offset + blocks > tarBuf.length) {
      throw new Error('Truncated tar entry payload');
    }
    const payload = hdr.subarray ? tarBuf.subarray(offset, offset + size) : Buffer.alloc(0);
    offset += blocks;

    if (typeFlag === 'x' || typeFlag === 'g') {
      const p = parsePaxHeaders(payload);
      if (typeFlag === 'g' && p) {
        throw new Error('Disallowed global PAX path override in tar archive');
      }
      if (typeFlag === 'x' && p) paxNextPath = p;
      continue;
    }
    if (typeFlag === 'L') {
      gnuLongName = payload.toString('utf8').replace(/\0.*$/, '');
      continue;
    }

    const rawName = paxNextPath || gnuLongName || (prefixPart ? `${prefixPart}/${namePart}` : namePart);
    paxNextPath = null;
    gnuLongName = null;

    if (typeFlag !== '0' && typeFlag !== '5') {
      throw new Error(`Disallowed tar entry type '${typeFlag}' for ${rawName} (only regular files and directories permitted)`);
    }

    const relPath = validateNormalizedEntryPath(rawName);
    if (relPath !== '.' && seenEntries.has(relPath)) {
      throw new Error(`Duplicate tar entry refused: ${relPath}`);
    }
    seenEntries.add(relPath);
    if (typeFlag === '0') {
      totalUnpackedBytes += size;
      seenFiles.add(relPath);
      if (relPath === '.workbench-release-template.json') {
        templateJsonText = payload.toString('utf8');
      }
    }
  }

  for (const req of [
    '.workbench-release-template.json',
    'package.json',
    'packages/server/dist/index.mjs',
    'packages/server/dist/ptyd.mjs',
    'packages/server/dist/terminal-state.mjs',
    'packages/web/dist/index.html',
    'packages/desktop/main.mjs',
    'runtime/node/bin/node',
  ]) {
    if (!seenFiles.has(req)) {
      throw new Error(`Release archive missing required entry: ${req}`);
    }
  }

  if (!templateJsonText) {
    throw new Error('Missing .workbench-release-template.json inside archive');
  }
  let template;
  try {
    template = JSON.parse(templateJsonText);
  } catch {
    throw new Error('Invalid JSON in .workbench-release-template.json');
  }
  if (
    template?.schemaVersion !== 1 ||
    template?.format !== 'binary' ||
    template?.supervisor !== true ||
    typeof template?.version !== 'string' ||
    !/^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$/.test(template.version) ||
    template.tag !== `v${template.version}` ||
    !/^[a-f0-9]{7,40}$/.test(template?.commit || '') ||
    !/^\d+\.\d+\.\d+$/.test(template?.electronVersion || '') ||
    template?.arch !== hostArch
  ) {
    throw new Error(`Invalid or incompatible release metadata template: ${JSON.stringify(template)}`);
  }

  return { template, totalUnpackedBytes, fileCount: seenFiles.size };
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (!existsSync(opts.tarball)) {
    throw new Error(`Release tarball does not exist: ${opts.tarball}`);
  }
  const tarballStat = await lstat(opts.tarball);
  if (!tarballStat.isFile()) {
    throw new Error(`Release tarball is not a regular file: ${opts.tarball}`);
  }

  if (opts.expectedSha256) {
    const actualSha = await sha256File(opts.tarball);
    if (actualSha !== opts.expectedSha256) {
      throw new Error(`Tarball SHA-256 mismatch: expected ${opts.expectedSha256}, got ${actualSha}`);
    }
  }

  const { template, totalUnpackedBytes } = await inspectTarGzAndExtractTemplate(opts.tarball);
  if (opts.checkOnly) {
    console.log(JSON.stringify({ ok: true, template, totalUnpackedBytes }));
    return;
  }

  await mkdir(path.join(opts.stateDir, 'releases'), { recursive: true, mode: 0o700 });
  const fsStats = await statfs(path.join(opts.stateDir, 'releases'));
  const freeBytes = Number(fsStats.bavail) * Number(fsStats.bsize);
  const minRequired = Number(process.env.WORKBENCH_MIN_FREE_BYTES || (totalUnpackedBytes + 128 * 1024 * 1024));
  if (freeBytes < minRequired) {
    throw new Error(
      `Insufficient disk space in ${opts.stateDir}/releases: ${(freeBytes / (1024 * 1024)).toFixed(1)} MiB free, ${(minRequired / (1024 * 1024)).toFixed(1)} MiB required.`,
    );
  }

  const candidateDir = path.join(opts.stateDir, 'releases', opts.releaseId);
  if (existsSync(candidateDir)) {
    throw new Error(`Candidate directory already exists: ${candidateDir}`);
  }

  let succeeded = false;
  try {
    await mkdir(candidateDir, { recursive: false, mode: 0o755 });
    await writeFile(
      path.join(candidateDir, '.workbench-candidate'),
      `${JSON.stringify({ pid: process.pid, source: 'github-release', tag: template.tag })}\n`,
    );

    execFileSync(
      'tar',
      ['--no-same-owner', '--no-same-permissions', '-xzf', opts.tarball, '-C', candidateDir],
      { stdio: 'inherit' },
    );

    const bundledNode = path.join(candidateDir, 'runtime/node/bin/node');
    await chmod(bundledNode, 0o755);

    if (!opts.headless) {
      const expectedRuntime = await runtimeFor(candidateDir);
      try {
        await assertRuntime(candidateDir);
      } catch (err) {
        const debName = `workbench-electron-${expectedRuntime.version}_${hostArch}.deb`;
        throw new Error(
          `Required Electron runtime ${expectedRuntime.version} (${expectedRuntime.directory}) is missing or invalid (${err.message}). ` +
          `Download ${debName} and install with sudo apt-get install -y ./${debName}, or pass WORKBENCH_HEADLESS=1 for headless installation.`,
        );
      }
    }

    // Syntax-check bundles and verify bundled ABI-matched Node runtime + native node-pty.
    const nodeVerCheck = execFileSync(
      bundledNode,
      ['-e', 'console.log(JSON.stringify({ node: process.versions.node, modules: process.versions.modules, arch: process.arch }))'],
      { cwd: candidateDir, encoding: 'utf8' },
    );
    const nodeRuntimeInfo = JSON.parse(nodeVerCheck.trim());
    if (template.nodeVersion && nodeRuntimeInfo.node !== template.nodeVersion) {
      throw new Error(`Bundled Node mismatch: expected ${template.nodeVersion}, got ${nodeRuntimeInfo.node}`);
    }
    if (template.nodeModuleVersion && nodeRuntimeInfo.modules !== template.nodeModuleVersion) {
      throw new Error(`Bundled Node ABI mismatch: expected ${template.nodeModuleVersion}, got ${nodeRuntimeInfo.modules}`);
    }
    for (const rel of [
      'packages/server/dist/index.mjs',
      'packages/server/dist/ptyd.mjs',
      'packages/server/dist/terminal-state.mjs',
    ]) {
      execFileSync(bundledNode, ['-c', path.join(candidateDir, rel)], { stdio: 'pipe' });
    }
    execFileSync(bundledNode, ['-e', 'require("./packages/server/node_modules/node-pty")'], {
      cwd: candidateDir,
      stdio: 'pipe',
    });

    const controlScript = existsSync(path.join(candidateDir, 'scripts/workbench/control.mjs'))
      ? path.join(candidateDir, 'scripts/workbench/control.mjs')
      : path.join(path.dirname(fileURLToPath(import.meta.url)), 'control.mjs');
    execFileSync(bundledNode, [controlScript, 'check-data', candidateDir], { stdio: 'inherit' });

    const meta = {
      releaseId: opts.releaseId,
      version: template.version,
      tag: template.tag,
      commit: template.commit,
      payloadSha256: opts.expectedSha256 || null,
      ref: opts.ref || template.tag,
      channel: 'approved',
      format: 'binary',
      electronVersion: template.electronVersion,
      nodeVersion: template.nodeVersion,
      nodeModuleVersion: template.nodeModuleVersion,
      builtAt: template.builtAt,
      source: 'github-release',
      schema: template.schema || 3,
      supervisor: true,
    };
    await writeFile(path.join(candidateDir, '.workbench-release-meta.json'), `${JSON.stringify(meta, null, 2)}\n`);
    await rm(path.join(candidateDir, '.workbench-candidate'), { force: true });
    succeeded = true;
    console.log(JSON.stringify({ ok: true, releaseId: opts.releaseId, candidateDir, meta }));
  } finally {
    if (!succeeded) {
      await rm(candidateDir, { recursive: true, force: true }).catch(() => {});
    }
  }
}

await main();
