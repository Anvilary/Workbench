#!/usr/bin/env node
/**
 * Reproducible Linux distribution release builder for Anvilary Workbench.
 *
 * Implements Alternative A:
 *   - Co-installable versioned Electron system runtime package:
 *       workbench-electron-<electronVersion>_<arch>.deb
 *   - Self-contained immutable user-space release payload:
 *       anvilary-workbench-payload-<version>-linux-<arch>.tar.gz
 *       (prebuilt backend, ptyd, web UI, desktop runtime code, production node_modules,
 *        stripped ABI-matched Node runtime, lifecycle helpers, and licenses/notices)
 *   - Canonical installer copy: install.sh
 *   - Integrity & metadata: SHA256SUMS.txt, latest-linux.json, release-notes-<version>.md
 *
 * Usage:
 *   node scripts/workbench/build-linux-release.mjs [outDir] [--skip-build] [--repo <owner/repo>] [--tag <tag>]
 */
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { createReadStream, existsSync } from 'node:fs';
import {
  chmod,
  cp,
  lstat,
  mkdir,
  mkdtemp,
  readFile,
  readdir,
  realpath,
  rename,
  rm,
  stat,
  utimes,
  writeFile,
} from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const archMap = { x64: 'amd64', arm64: 'arm64' };
const debArch = archMap[process.arch];
if (process.platform !== 'linux' || !debArch) {
  throw new Error(`Unsupported build host (${process.platform}/${process.arch}); build on Linux x86_64 or arm64.`);
}

function parseArgs(argv) {
  const opts = {
    outDir: path.join(root, 'dist-release'),
    skipBuild: false,
    repo: process.env.WORKBENCH_GITHUB_REPO || 'Anvilary/Workbench',
    tag: process.env.WORKBENCH_RELEASE_TAG || null,
  };
  let positionalSet = false;
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--skip-build') opts.skipBuild = true;
    else if (arg === '--repo') opts.repo = argv[++i];
    else if (arg === '--tag') opts.tag = argv[++i];
    else if (arg === '--help' || arg === '-h') {
      console.log('Usage: node scripts/workbench/build-linux-release.mjs [outDir] [--skip-build] [--repo owner/repo] [--tag vX.Y.Z]');
      process.exit(0);
    } else if (!arg.startsWith('-') && !positionalSet) {
      opts.outDir = path.resolve(arg);
      positionalSet = true;
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }
  return opts;
}

function resolveSourceDateEpoch() {
  if (process.env.SOURCE_DATE_EPOCH && /^\d+$/.test(process.env.SOURCE_DATE_EPOCH)) {
    return Number(process.env.SOURCE_DATE_EPOCH);
  }
  try {
    const gitEpoch = execFileSync('git', ['-C', root, 'log', '-1', '--format=%ct'], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'ignore'],
    }).trim();
    if (/^\d+$/.test(gitEpoch)) return Number(gitEpoch);
  } catch {}
  return 1704067200;
}

function resolveGitCommit() {
  try {
    return execFileSync('git', ['-C', root, 'rev-parse', 'HEAD'], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'ignore'],
    }).trim();
  } catch {
    return '0000000000000000000000000000000000000000';
  }
}

async function sha256File(filePath) {
  const hash = createHash('sha256');
  await new Promise((resolve, reject) => {
    const stream = createReadStream(filePath);
    stream.on('data', (chunk) => hash.update(chunk));
    stream.on('error', reject);
    stream.on('end', resolve);
  });
  return hash.digest('hex');
}

function extractChangelogNotes(changelogText, version) {
  const heading = `## ${version}`;
  const lines = changelogText.split('\n');
  let active = false;
  const collected = [];
  for (const line of lines) {
    if (line === heading || line.startsWith(`${heading} `)) {
      active = true;
      continue;
    }
    if (active && line.startsWith('## ')) break;
    if (active) collected.push(line);
  }
  const trimmed = collected.join('\n').trim();
  if (trimmed.length > 0) return `${trimmed}\n`;
  return `Anvilary Workbench v${version} Linux release.\n`;
}

async function normalizeTree(targetDir, sourceDateEpoch) {
  await chmod(targetDir, 0o755);
  const entries = (await readdir(targetDir)).sort();
  for (const name of entries) {
    const full = path.join(targetDir, name);
    const info = await lstat(full);
    if (info.isSymbolicLink()) {
      throw new Error(`Unexpected symlink in payload tree: ${full}`);
    }
    if (info.isDirectory()) {
      await normalizeTree(full, sourceDateEpoch);
    } else {
      await chmod(full, info.mode & 0o111 ? 0o755 : 0o644);
      await utimes(full, sourceDateEpoch, sourceDateEpoch);
    }
  }
  await utimes(targetDir, sourceDateEpoch, sourceDateEpoch);
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  const rootPkg = JSON.parse(await readFile(path.join(root, 'package.json'), 'utf8'));
  const desktopPkg = JSON.parse(await readFile(path.join(root, 'packages/desktop/package.json'), 'utf8'));
  const version = rootPkg.version;
  const electronVersion = desktopPkg.devDependencies?.electron;
  if (!/^\d+\.\d+\.\d+$/.test(electronVersion || '')) {
    throw new Error(`Electron version must be pinned in packages/desktop/package.json (got: ${electronVersion})`);
  }

  if (!opts.skipBuild) {
    console.log('[release] Building production server and web bundles...');
    execFileSync('pnpm', ['build'], { cwd: root, stdio: 'inherit' });
  }

  for (const required of [
    'packages/server/dist/index.mjs',
    'packages/server/dist/ptyd.mjs',
    'packages/server/dist/terminal-state.mjs',
    'packages/web/dist/index.html',
    'packages/desktop/main.mjs',
    'scripts/install/install.sh',
  ]) {
    if (!existsSync(path.join(root, required))) {
      throw new Error(`Missing required build or installer file: ${required}`);
    }
  }

  const sourceDateEpoch = resolveSourceDateEpoch();
  const commit = resolveGitCommit();
  const tag = opts.tag || `v${version}`;
  const repoUrl = `https://github.com/${opts.repo}`;
  const buildDir = await mkdtemp(path.join(tmpdir(), 'workbench-linux-release-'));

  try {
    await mkdir(opts.outDir, { recursive: true });

    // 1. Assemble self-contained immutable user-space release payload.
    const payloadDir = path.join(buildDir, 'payload');
    await mkdir(path.join(payloadDir, 'packages/server/dist'), { recursive: true });
    await mkdir(path.join(payloadDir, 'packages/web'), { recursive: true });
    await mkdir(path.join(payloadDir, 'packages/desktop'), { recursive: true });
    await mkdir(path.join(payloadDir, 'packages/shared/src'), { recursive: true });
    await mkdir(path.join(payloadDir, 'scripts/workbench/pty-host'), { recursive: true });
    await mkdir(path.join(payloadDir, 'runtime/node/bin'), { recursive: true });

    console.log('[release] Staging production @anvilary/workbench-server runtime dependencies...');
    const deployDir = path.join(buildDir, 'server-deploy');
    execFileSync(
      'pnpm',
      ['--filter', '@anvilary/workbench-server', 'deploy', '--prod', '--legacy', deployDir],
      {
        cwd: root,
        env: {
          ...process.env,
          pnpm_config_node_linker: 'hoisted',
          pnpm_config_side_effects_cache: 'false',
          npm_config_side_effects_cache: 'false',
        },
        stdio: 'inherit',
      },
    );
    await rm(path.join(deployDir, 'node_modules/@anvilary'), { recursive: true, force: true });
    await rm(path.join(deployDir, 'node_modules/.pnpm'), { recursive: true, force: true });
    await cp(path.join(deployDir, 'node_modules'), path.join(payloadDir, 'packages/server/node_modules'), {
      recursive: true,
      dereference: true,
    });

    // pnpm deploy uses a separate temporary virtual store outside pnpm-workspace.yaml,
    // which can skip allowBuilds for node-pty or resolve stale cached artifacts.
    // Ensure the workspace-built native pty.node is staged in the payload.
    const stagedPtyDir = path.join(payloadDir, 'packages/server/node_modules/node-pty');
    const stagedPtyReleaseDir = path.join(stagedPtyDir, 'build/Release');
    const stagedPtyRelease = path.join(stagedPtyReleaseDir, 'pty.node');
    const stagedPtyPrebuild = path.join(stagedPtyDir, `prebuilds/linux-${process.arch}/pty.node`);
    const workspacePtyDir = await realpath(path.join(root, 'packages/server/node_modules/node-pty'));
    const workspaceBuildRelease = path.join(workspacePtyDir, 'build/Release');
    const workspacePrebuild = path.join(workspacePtyDir, `prebuilds/linux-${process.arch}`);
    if (existsSync(path.join(workspaceBuildRelease, 'pty.node'))) {
      await rm(stagedPtyReleaseDir, { recursive: true, force: true });
      await mkdir(path.join(stagedPtyDir, 'build'), { recursive: true });
      await cp(workspaceBuildRelease, stagedPtyReleaseDir, {
        recursive: true,
        dereference: true,
      });
    } else if (!existsSync(stagedPtyRelease) && !existsSync(stagedPtyPrebuild)) {
      if (existsSync(path.join(workspacePrebuild, 'pty.node'))) {
        await mkdir(path.join(stagedPtyDir, 'prebuilds'), { recursive: true });
        await cp(workspacePrebuild, path.join(stagedPtyDir, `prebuilds/linux-${process.arch}`), {
          recursive: true,
          dereference: true,
        });
      }
    }
    if (!existsSync(stagedPtyRelease) && !existsSync(stagedPtyPrebuild)) {
      throw new Error(`Native node-pty binary missing from both deployDir and workspace (${workspacePtyDir})`);
    }
    // Remove Windows-only winpty sources/tests and intermediate gyp build objects not used on Linux.
    await rm(path.join(stagedPtyDir, 'deps/winpty'), { recursive: true, force: true });
    await rm(path.join(stagedPtyReleaseDir, 'obj.target'), { recursive: true, force: true });
    await rm(path.join(stagedPtyReleaseDir, '.deps'), { recursive: true, force: true });

    // Server bundles + supervisor (exclude source maps to keep release compact).
    for (const file of ['index.mjs', 'ptyd.mjs', 'terminal-state.mjs']) {
      await cp(path.join(root, 'packages/server/dist', file), path.join(payloadDir, 'packages/server/dist', file));
    }
    await chmod(path.join(payloadDir, 'packages/server/dist/ptyd.mjs'), 0o755);

    // Web UI production build.
    await cp(path.join(root, 'packages/web/dist'), path.join(payloadDir, 'packages/web/dist'), { recursive: true });

    // Desktop runtime files (excluding tests, bench, fixtures, screenshots, node_modules).
    for (const rel of ['package.json', 'main.mjs', 'policy.mjs', 'preload.cjs', 'icon.png', 'assets', 'src']) {
      await cp(path.join(root, 'packages/desktop', rel), path.join(payloadDir, 'packages/desktop', rel), {
        recursive: true,
      });
    }

    // Shared runtime modules (.mjs/.cjs/.js/.json) & canonical lifecycle scripts.
    await cp(path.join(root, 'packages/shared/package.json'), path.join(payloadDir, 'packages/shared/package.json'));
    const sharedSrcRoot = path.join(root, 'packages/shared/src');
    const copyRuntimeFiles = async (srcDir, relPrefix = '') => {
      for (const entry of (await readdir(srcDir, { withFileTypes: true })).sort((a, b) => a.name.localeCompare(b.name))) {
        const rel = relPrefix ? path.join(relPrefix, entry.name) : entry.name;
        const abs = path.join(srcDir, entry.name);
        if (entry.isDirectory()) {
          await copyRuntimeFiles(abs, rel);
        } else if (entry.isFile() && /\.(mjs|cjs|js|json)$/.test(entry.name)) {
          const dest = path.join(payloadDir, 'packages/shared/src', rel);
          await mkdir(path.dirname(dest), { recursive: true });
          await cp(abs, dest);
        }
      }
    };
    await copyRuntimeFiles(sharedSrcRoot);
    const workbenchScripts = [
      'activate-guard.sh',
      'anvi-bench',
      'binary-stage.mjs',
      'control.mjs',
      'desktop-launch.mjs',
      'desktop-runtime.mjs',
      'env.mjs',
      'install.sh',
      'lib.sh',
      'migrate-config.mjs',
      'migrate-identity.mjs',
      'node-exec',
      'render-ptyd-unit.sh',
      'render-unit.sh',
      'restart-helper.sh',
      'service-readiness.mjs',
      'update.sh',
      'workbench',
      'workbench.service',
    ];
    for (const script of workbenchScripts) {
      await cp(path.join(root, 'scripts/workbench', script), path.join(payloadDir, 'scripts/workbench', script));
    }
    await cp(
      path.join(root, 'scripts/workbench/pty-host/workbench-ptyd.service'),
      path.join(payloadDir, 'scripts/workbench/pty-host/workbench-ptyd.service'),
    );

    // Retain the complete license and bundled third-party notices from
    // the same Node.js distribution that supplies the runtime binary.
    const nodeExecutable = await realpath(process.execPath);
    const nodeDistribution = path.dirname(path.dirname(nodeExecutable));
    const nodeLicensePath = path.join(nodeDistribution, 'LICENSE');

    const nodeLicense = await readFile(nodeLicensePath).catch((err) => {
      throw new Error(
        `Cannot locate the complete Node.js distribution license at ${nodeLicensePath}. ` +
        'Build Linux releases using an official Node.js binary distribution.',
        { cause: err },
      );
    });

    if (nodeLicense.length === 0) {
      throw new Error('Node.js distribution LICENSE is empty');
    }

    await writeFile(
      path.join(payloadDir, 'runtime/node/LICENSE'),
      nodeLicense,
    );

    const verifyPayloadModules = (nodeBin) => {
      execFileSync(
        nodeBin,
        [
          '--input-type=module',
          '-e',
          [
            'import { createRequire } from "node:module";',
            'const req = createRequire(import.meta.url);',
            'req("./packages/server/node_modules/node-pty/build/Release/pty.node");',
            'req("./packages/server/node_modules/node-pty");',
            'await import("./packages/server/node_modules/chokidar/index.js");',
            'await import("./packages/desktop/policy.mjs");',
            'await import("./packages/desktop/src/app/process-setup.mjs");',
            'await import("./packages/desktop/src/app/shell-shortcuts.mjs");',
            'await import("./packages/desktop/src/browser/navigation-guard.mjs");',
            'console.log(process.versions.node, process.versions.modules);',
          ].join(' '),
        ],
        { cwd: payloadDir, stdio: 'inherit' },
      );
    };

    // Bundled ABI-matched Node runtime; strip unneeded symbols only if verified compatible with native loading.
    const bundledNodePath = path.join(payloadDir, 'runtime/node/bin/node');
    await cp(process.execPath, bundledNodePath, { dereference: true });
    await chmod(bundledNodePath, 0o755);
    verifyPayloadModules(bundledNodePath);

    const strippedNodePath = path.join(buildDir, 'node-stripped');
    try {
      await cp(bundledNodePath, strippedNodePath);
      await chmod(strippedNodePath, 0o755);
      execFileSync('strip', ['--strip-unneeded', strippedNodePath], { stdio: 'ignore' });
      verifyPayloadModules(strippedNodePath);
      await rename(strippedNodePath, bundledNodePath);
    } catch {
      console.warn('[release] Warning: keeping unstripped bundled Node binary (strip check skipped or failed native verification).');
      await rm(strippedNodePath, { force: true });
    }

    // Licensing and corresponding-source notices.
    for (const file of ['LICENSE', 'LICENSE.UPSTREAM', 'NOTICE', 'LICENSING.md', 'CHANGELOG.md']) {
      if (existsSync(path.join(root, file))) {
        await cp(path.join(root, file), path.join(payloadDir, file));
      }
    }
    const sourceUrl = /^[a-f0-9]{40}$/.test(commit) ? `${repoUrl}/tree/${commit}` : repoUrl;
    await writeFile(
      path.join(payloadDir, 'SOURCE.md'),
      `# Corresponding Source

Source repository: ${sourceUrl}
Release tag: ${tag}

The AGPL-3.0-or-later license requires corresponding source for covered distributions.
The exact source revision, build scripts, and packaging recipes for this release are published at the repository URL above.
`,
    );
    await writeFile(
      path.join(payloadDir, 'runtime/node/SOURCE-AND-LICENSE.md'),
      `# Bundled Node.js Runtime Attribution

Version: v${process.versions.node}
Module ABI: ${process.versions.modules}
Architecture: ${debArch} (${process.arch})
License and third-party notices: see the accompanying LICENSE file from the bundled Node.js distribution.
Upstream source: https://nodejs.org/dist/v${process.versions.node}/node-v${process.versions.node}.tar.gz
`,
    );

    // Minimal package.json preserving version, licensing, engines, and compatibility metadata.
    const minimalPkg = {
      name: rootPkg.name,
      version: rootPkg.version,
      private: true,
      type: 'module',
      description: rootPkg.description,
      license: rootPkg.license,
      engines: rootPkg.engines,
      workbenchCompatibility: rootPkg.workbenchCompatibility,
    };
    await writeFile(path.join(payloadDir, 'package.json'), `${JSON.stringify(minimalPkg, null, 2)}\n`);

    const releaseTemplate = {
      schemaVersion: 1,
      format: 'binary',
      schema: 3,
      supervisor: true,
      version,
      tag,
      commit,
      electronVersion,
      nodeVersion: process.versions.node,
      nodeModuleVersion: process.versions.modules,
      arch: debArch,
      builtAt: new Date(sourceDateEpoch * 1000).toISOString(),
    };
    await writeFile(
      path.join(payloadDir, '.workbench-release-template.json'),
      `${JSON.stringify(releaseTemplate, null, 2)}\n`,
    );

    // Enforce zero symlinks and deterministic permissions/timestamps across entire payload.
    await normalizeTree(payloadDir, sourceDateEpoch);
    for (const execRel of [
      'runtime/node/bin/node',
      'packages/server/dist/ptyd.mjs',
      'scripts/workbench/anvi-bench',
      'scripts/workbench/workbench',
      'scripts/workbench/node-exec',
      'scripts/workbench/update.sh',
      'scripts/workbench/restart-helper.sh',
      'scripts/workbench/activate-guard.sh',
      'scripts/workbench/render-unit.sh',
      'scripts/workbench/render-ptyd-unit.sh',
      'scripts/workbench/install.sh',
    ]) {
      await chmod(path.join(payloadDir, execRel), 0o755);
      await utimes(path.join(payloadDir, execRel), sourceDateEpoch, sourceDateEpoch);
    }

    const payloadFilename = `anvilary-workbench-payload-${version}-linux-${debArch}.tar.gz`;
    const payloadTarball = path.join(opts.outDir, payloadFilename);
    console.log(`[release] Packing payload archive ${payloadFilename}...`);
    execFileSync(
      'tar',
      [
        '--sort=name',
        `--mtime=@${sourceDateEpoch}`,
        '--owner=0',
        '--group=0',
        '--numeric-owner',
        '-czf',
        payloadTarball,
        '-C',
        payloadDir,
        '.',
      ],
      { stdio: 'inherit', env: { ...process.env, GZIP: '-n' } },
    );

    // 2. Build co-installable versioned Electron runtime .deb via existing canonical builder.
    const debFilename = `workbench-electron-${electronVersion}_${debArch}.deb`;
    const debFile = path.join(opts.outDir, debFilename);
    console.log(`[release] Building versioned Electron runtime package ${debFilename}...`);
    execFileSync(process.execPath, [path.join(root, 'scripts/workbench/build-desktop-deb.mjs'), opts.outDir], {
      cwd: root,
      stdio: 'inherit',
      env: { ...process.env, SOURCE_DATE_EPOCH: String(sourceDateEpoch) },
    });
    if (!existsSync(debFile)) {
      throw new Error(`Expected Electron runtime package not created: ${debFile}`);
    }

    // 3. Copy canonical installer script and generate integrity digests, release notes, and latest-linux.json.
    const installerFilename = 'install.sh';
    const installerOut = path.join(opts.outDir, installerFilename);
    await cp(path.join(root, 'scripts/install/install.sh'), installerOut);
    await chmod(installerOut, 0o755);

    const debSha = await sha256File(debFile);
    const debSize = (await stat(debFile)).size;
    const payloadSha = await sha256File(payloadTarball);
    const payloadSize = (await stat(payloadTarball)).size;
    const installerSha = await sha256File(installerOut);
    const installerSize = (await stat(installerOut)).size;

    const checksumsContent = [
      `${debSha}  ${debFilename}`,
      `${payloadSha}  ${payloadFilename}`,
      `${installerSha}  ${installerFilename}`,
      '',
    ].join('\n');
    await writeFile(path.join(opts.outDir, 'SHA256SUMS.txt'), checksumsContent);

    const changelog = existsSync(path.join(root, 'CHANGELOG.md'))
      ? await readFile(path.join(root, 'CHANGELOG.md'), 'utf8')
      : '';
    const releaseNotes = extractChangelogNotes(changelog, version);
    const notesFilename = `release-notes-${version}.md`;
    await writeFile(path.join(opts.outDir, notesFilename), releaseNotes);

    const downloadBase = `${repoUrl}/releases/download/${tag}`;
    const manifest = {
      schemaVersion: 1,
      product: 'Anvilary Workbench',
      architecture: 'versioned-electron-deb-plus-immutable-payload',
      version,
      tag,
      commit,
      electronVersion,
      electronPackage: `workbench-electron-${electronVersion.replaceAll('.', '-')}`,
      nodeVersion: process.versions.node,
      nodeModuleVersion: process.versions.modules,
      arch: debArch,
      publishedAt: new Date(sourceDateEpoch * 1000).toISOString(),
      releaseUrl: `${repoUrl}/releases/tag/${tag}`,
      releaseNotes,
      checksumsUrl: `${downloadBase}/SHA256SUMS.txt`,
      assets: [
        {
          filename: installerFilename,
          type: 'installer',
          arch: 'all',
          size: installerSize,
          sha256: installerSha,
          url: `${downloadBase}/${installerFilename}`,
        },
        {
          filename: debFilename,
          type: 'electron-runtime-deb',
          arch: debArch,
          size: debSize,
          sha256: debSha,
          url: `${downloadBase}/${debFilename}`,
        },
        {
          filename: payloadFilename,
          type: 'payload',
          arch: debArch,
          size: payloadSize,
          sha256: payloadSha,
          url: `${downloadBase}/${payloadFilename}`,
        },
      ],
    };
    await writeFile(path.join(opts.outDir, 'latest-linux.json'), `${JSON.stringify(manifest, null, 2)}\n`);

    console.log('[release] Linux release artifacts generated:');
    console.log(`  Installer: ${installerOut} (${installerSize} B, sha256=${installerSha.slice(0, 12)}...)`);
    console.log(`  Runtime:   ${debFile} (${(debSize / (1024 * 1024)).toFixed(1)} MiB, sha256=${debSha.slice(0, 12)}...)`);
    console.log(`  Payload:   ${payloadTarball} (${(payloadSize / (1024 * 1024)).toFixed(1)} MiB, sha256=${payloadSha.slice(0, 12)}...)`);
    console.log(`  Metadata:  ${path.join(opts.outDir, 'latest-linux.json')}`);
    console.log(`  Digests:   ${path.join(opts.outDir, 'SHA256SUMS.txt')}`);
  } finally {
    await rm(buildDir, { recursive: true, force: true });
  }
}

await main();
