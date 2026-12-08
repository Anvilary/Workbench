import assert from 'node:assert/strict';
import {
  mkdirSync,
  mkdtempSync,
  writeFileSync,
  readFileSync,
  readlinkSync,
  symlinkSync,
  existsSync,
  rmSync,
  readdirSync,
  copyFileSync,
  chmodSync,
} from 'node:fs';
import { spawnSync, execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const scripts = path.dirname(fileURLToPath(import.meta.url));
const root = mkdtempSync(path.join(tmpdir(), 'wb-lifecycle-test-'));

const arch = { x64: 'amd64', arm64: 'arm64' }[process.arch];
assert.ok(arch, 'Unsupported test architecture');

let passed = 0;

function write(file, contents = '', mode = 0o644) {
  mkdirSync(path.dirname(file), { recursive: true });
  writeFileSync(file, contents, { mode });
}

function json(file, data) {
  write(file, JSON.stringify(data));
}

function test(name, fn) {
  fn();
  passed++;
  console.log(`  PASS: ${name}`);
}

function sandbox(name) {
  const dir = path.join(root, name);
  const home = path.join(dir, 'home');
  const state = path.join(dir, 'state');
  const bin = path.join(dir, 'bin');
  const lib = path.join(dir, 'lib');
  const units = path.join(dir, 'units');
  const runtime = path.join(dir, 'runtime');
  const logs = path.join(dir, 'systemctl.log');
  const restart = path.join(dir, 'restart.log');

  for (const p of [
    home, state, bin, lib, units, runtime,
    path.join(state, 'releases'),
  ]) {
    mkdirSync(p, { recursive: true });
  }

  symlinkSync(process.execPath, path.join(bin, 'node'));

  write(path.join(dir, 'cgroup'), '');
  write(path.join(dir, 'control.mjs'),
    'console.log("Terminals: 0");\n');

  write(path.join(bin, 'systemctl'), `#!/bin/sh
set -eu

printf '%s\\n' "$*" >> "$WB_TEST_SYSTEMCTL_LOG"

[ "$1" = "--user" ] || exit 90
shift

case "$1" in
  show)
    case "$*" in
      *--property=ActiveState*)
        if [ "$WB_TEST_MODE" = "still-active" ]; then
          printf 'active\\n'
        else
          printf 'inactive\\n'
        fi
        ;;
      *--property=MainPID*|*--property=ControlPID*)
        printf '0\\n'
        ;;
      *) exit 91 ;;
    esac
    ;;
  stop)
    case "$2" in
      wb-test-backend.service|wb-test-supervisor.service) ;;
      *) exit 92 ;;
    esac
    [ "$WB_TEST_MODE" != "stop-failure" ] || exit 17
    ;;
  disable)
    [ "$WB_TEST_MODE" != "disable-failure" ] || exit 18
    ;;
  daemon-reload)
    ;;
  *) exit 93 ;;
esac
`, 0o755);

  write(path.join(dir, 'restart.sh'), `#!/bin/sh
set -eu
flock -n "$WORKBENCH_UPDATE_LOCK" true
printf 'restart\\n' >> "$WB_TEST_RESTART_LOG"
`, 0o755);

  for (const name of [
    'gtk-update-icon-cache',
    'update-desktop-database',
  ]) {
    write(path.join(bin, name), '#!/bin/sh\nexit 0\n', 0o755);
  }

  const env = {
    HOME: home,
    PATH: `${bin}:/usr/bin:/bin`,
    XDG_CONFIG_HOME: path.join(home, '.config'),
    XDG_DATA_HOME: path.join(home, '.local/share'),
    XDG_STATE_HOME: path.join(home, '.local/state'),
    XDG_RUNTIME_DIR: runtime,
    WORKBENCH_STATE_DIR: state,
    WORKBENCH_RELEASES_DIR: path.join(state, 'releases'),
    WORKBENCH_LIB_DIR: lib,
    WORKBENCH_BIN_DIR: bin,
    WORKBENCH_SYSTEMD_USER_DIR: units,
    WORKBENCH_SYSTEMD_RUNTIME_DIR: runtime,
    WORKBENCH_SYSTEMD_BUS_ADDRESS: `unix:path=${runtime}/unused-bus`,
    WORKBENCH_RUNTIME_DIR: runtime,
    WORKBENCH_UPDATE_LOCK: path.join(state, 'update.lock'),
    WORKBENCH_NODE_BIN: path.join(bin, 'node'),
    WORKBENCH_UNIT: 'wb-test-backend.service',
    WORKBENCH_PTYD_UNIT: 'wb-test-supervisor.service',
    WORKBENCH_CONTROL_SCRIPT: path.join(dir, 'control.mjs'),
    WORKBENCH_RESTART_HELPER: path.join(dir, 'restart.sh'),
    WORKBENCH_CGROUP_FILE: path.join(dir, 'cgroup'),
    WORKBENCH_HEADLESS: '1',
    WORKBENCH_OVERRIDE_UNAME_M: arch,
    WB_TEST_SYSTEMCTL_LOG: logs,
    WB_TEST_RESTART_LOG: restart,
    WB_TEST_MODE: 'normal',
    NO_COLOR: '1',
  };

  function run(script, args, extraEnv = {}) {
    const result = spawnSync(
      '/bin/sh',
      [path.join(scripts, script), ...args],
      {
        env: { ...env, ...extraEnv },
        cwd: dir,
        encoding: 'utf8',
        timeout: 30000,
      },
    );

    assert.ifError(result.error);
    assert.equal(result.signal, null);

    return {
      status: result.status,
      output: `${result.stdout}${result.stderr}`,
    };
  }

  return { dir, home, state, bin, lib, units, logs, restart, env, run };
}

function requireSuccess(result) {
  assert.equal(result.status, 0, result.output);
}

function requireFailure(result, pattern) {
  assert.notEqual(result.status, 0, result.output);
  assert.match(result.output, pattern);
}

function payload(box, tag = 'v0.9.0', extra = '') {
  const tree = path.join(box.dir, 'payload-tree');

  for (const file of [
    'packages/server/dist/index.mjs',
    'packages/server/dist/ptyd.mjs',
    'packages/server/dist/terminal-state.mjs',
    'packages/web/dist/index.html',
    'packages/desktop/main.mjs',
    'runtime/node/bin/node',
  ]) {
    write(path.join(tree, file));
  }

  json(path.join(tree, 'package.json'), { version: '0.9.0' });

  json(path.join(tree, '.workbench-release-template.json'), {
    schemaVersion: 1,
    schema: 3,
    format: 'binary',
    supervisor: true,
    version: '0.9.0',
    tag,
    commit: 'abcdef1',
    electronVersion: '45.2.0',
    arch,
  });

  write(path.join(tree, 'fixture.txt'), extra);

  const artifact = path.join(box.dir, 'payload.tar.gz');

  execFileSync('tar', ['-czf', artifact, '-C', tree, '.']);

  return {
    artifact,
    digest: createHash('sha256')
      .update(readFileSync(artifact))
      .digest('hex'),
  };
}

function release(box, id, digest, commit = 'abcdef1') {
  const dir = path.join(box.state, 'releases', id);

  for (const file of [
    'packages/server/dist/index.mjs',
    'packages/server/dist/ptyd.mjs',
    'packages/server/dist/terminal-state.mjs',
    'packages/web/dist/index.html',
  ]) {
    write(path.join(dir, file));
  }

  mkdirSync(path.join(dir, 'packages/server/node_modules/node-pty'),
    { recursive: true });

  mkdirSync(path.join(dir, 'runtime/node/bin'), { recursive: true });

  symlinkSync(process.execPath, path.join(dir, 'runtime/node/bin/node'));

  json(path.join(dir, '.workbench-release-meta.json'), {
    releaseId: id,
    format: 'binary',
    supervisor: true,
    schema: 3,
    version: '0.9.0',
    tag: 'v0.9.0',
    commit,
    payloadSha256: digest,
  });

  return dir;
}

function prepareStaged(box, artifact) {
  const old = release(box, '20260101000000-1111111', 'old', '1111111');
  const staged = release(box, '20260102000000-abcdef1', artifact.digest);

  symlinkSync(old, path.join(box.state, 'current'));
  symlinkSync(old, path.join(box.state, 'healthy'));
  symlinkSync(staged, path.join(box.state, 'staged'));

  return { old, staged };
}

function unchanged(box, old, staged) {
  assert.equal(readlinkSync(path.join(box.state, 'current')), old);
  assert.equal(readlinkSync(path.join(box.state, 'healthy')), old);
  assert.equal(readlinkSync(path.join(box.state, 'staged')), staged);
  assert.equal(readdirSync(path.join(box.state, 'releases')).length, 2);
}

function prepareUninstall(box) {
  const files = [
    path.join(box.lib, 'preserve.txt'),
    path.join(box.bin, 'anvi-bench'),
    path.join(box.bin, 'workbench'),
    path.join(box.units, 'wb-test-backend.service'),
    path.join(box.units, 'wb-test-supervisor.service'),
    path.join(box.state, 'user-data.txt'),
    path.join(box.home, '.config/workbench/config.json'),
  ];

  for (const file of files) write(file, 'fixture');

  return files;
}

try {
  test('malformed artifact tag is rejected before activation', () => {
    const box = sandbox('bad-tag');
    const marker = path.join(box.dir, 'unexpected-execution');
    const p = payload(box, `v0.9.0$(touch ${marker})`);

    requireFailure(
      box.run('update.sh', ['--artifact', p.artifact, '--restart']),
      /Invalid release archive/,
    );

    assert.ok(!existsSync(marker));
    assert.ok(!existsSync(box.restart));
    assert.ok(!existsSync(path.join(box.state, 'staged')));
  });

  test('matching staged artifact with --no-restart remains staged', () => {
    const box = sandbox('already-staged');
    const p = payload(box);
    const { old, staged } = prepareStaged(box, p);

    const result = box.run('update.sh', [
      '--artifact', p.artifact, '--no-restart',
    ]);

    requireSuccess(result);
    assert.match(result.output, /already staged/);
    assert.ok(!existsSync(box.restart));

    unchanged(box, old, staged);
  });

  test('matching staged artifact with --restart hands off activation once', () => {
    const box = sandbox('staged-restart');
    const p = payload(box);
    const { old, staged } = prepareStaged(box, p);

    const result = box.run('update.sh', [
      '--artifact', p.artifact, '--restart',
    ]);

    requireSuccess(result);
    assert.equal(readFileSync(box.restart, 'utf8'), 'restart\n');

    unchanged(box, old, staged);
  });

  test('uninstall preserves installation when stop fails', () => {
    const box = sandbox('stop-failure');
    const files = prepareUninstall(box);

    requireFailure(
      box.run('anvi-bench', ['uninstall', '--yes'], {
        WB_TEST_MODE: 'stop-failure',
      }),
      /Could not verify shutdown/,
    );

    for (const file of files) assert.ok(existsSync(file), file);

    const log = readFileSync(box.logs, 'utf8');
    assert.doesNotMatch(log, /stop wb-test-supervisor\.service/);
    assert.doesNotMatch(log, /disable /);
  });

  test('uninstall refuses an apparently successful but unverified stop', () => {
    const box = sandbox('still-active');
    const files = prepareUninstall(box);

    requireFailure(
      box.run('anvi-bench', ['uninstall', '--yes'], {
        WB_TEST_MODE: 'still-active',
      }),
      /Could not verify shutdown/,
    );

    for (const file of files) assert.ok(existsSync(file), file);
  });

  test('uninstall preserves installation when disable fails', () => {
    const box = sandbox('disable-failure');
    const files = prepareUninstall(box);

    requireFailure(
      box.run('anvi-bench', ['uninstall', '--yes'], {
        WB_TEST_MODE: 'disable-failure',
      }),
      /Could not disable Workbench services/,
    );

    for (const file of files) assert.ok(existsSync(file), file);
  });

  test('successful uninstall preserves user configuration and release data', () => {
    const box = sandbox('successful-uninstall');
    const files = prepareUninstall(box);

    requireSuccess(box.run('anvi-bench', ['uninstall', '--yes']));

    for (const file of files.slice(0, 5)) {
      assert.ok(!existsSync(file), file);
    }

    for (const file of files.slice(5)) {
      assert.ok(existsSync(file), file);
    }
  });

  test('candidate helper & runtime changes stay isolated until verified activation and roll back cleanly', () => {
    const box = sandbox('helper-compat');
    const repoScripts = path.resolve(scripts, '../..');
    const r1 = path.join(box.state, 'releases', '20260101000000-1111111');
    const r2 = path.join(box.state, 'releases', '20260102000000-2222222');

    function populateRelease(dir, { id, commit, electronVer, helperMarker, controlReady = true }) {
      for (const f of [
        'packages/server/dist/index.mjs',
        'packages/server/dist/ptyd.mjs',
        'packages/server/dist/terminal-state.mjs',
        'packages/web/dist/index.html',
        'packages/desktop/main.mjs',
      ]) {
        write(path.join(dir, f), 'export {};\n');
      }
      mkdirSync(path.join(dir, 'packages/server/node_modules/node-pty'), { recursive: true });
      json(path.join(dir, 'package.json'), { version: '0.9.0' });
      json(path.join(dir, 'packages/desktop/package.json'), { devDependencies: { electron: electronVer } });
      json(path.join(dir, '.workbench-release-meta.json'), {
        releaseId: id,
        format: 'binary',
        supervisor: true,
        schema: 3,
        version: '0.9.0',
        tag: 'v0.9.0',
        commit,
        electronVersion: electronVer,
        payloadSha256: 'abc',
      });
      mkdirSync(path.join(dir, 'runtime/node/bin'), { recursive: true });
      const nodeMarker = path.join(box.dir, `node-used-${id}.log`);
      write(
        path.join(dir, 'runtime/node/bin/node'),
        `#!/bin/sh\nprintf '%s\\n' "${id}" >> ${JSON.stringify(nodeMarker)}\nexec ${JSON.stringify(process.execPath)} "$@"\n`,
        0o755,
      );
      for (const f of [
        'lib.sh', 'control.mjs', 'service-readiness.mjs', 'desktop-runtime.mjs',
        'desktop-launch.mjs', 'binary-stage.mjs', 'workbench.service', 'node-exec',
        'update.sh', 'restart-helper.sh', 'render-unit.sh', 'render-ptyd-unit.sh',
        'activate-guard.sh', 'anvi-bench', 'workbench',
      ]) {
        const src = path.join(scripts, f);
        const dst = path.join(dir, 'scripts/workbench', f);
        mkdirSync(path.dirname(dst), { recursive: true });
        copyFileSync(src, dst);
        if (f.endsWith('.sh') || ['node-exec', 'anvi-bench', 'workbench'].includes(f)) {
          chmodSync(dst, 0o755);
        }
      }
      mkdirSync(path.join(dir, 'scripts/workbench/pty-host'), { recursive: true });
      copyFileSync(
        path.join(scripts, 'pty-host/workbench-ptyd.service'),
        path.join(dir, 'scripts/workbench/pty-host/workbench-ptyd.service'),
      );
      write(
        path.join(dir, 'packages/shared/src/workbench-env.mjs'),
        readFileSync(path.join(repoScripts, 'packages/shared/src/workbench-env.mjs'), 'utf8'),
      );
      // Mark helper identity and provide deterministic control.mjs for activation probe.
      write(path.join(dir, 'scripts/workbench/activate-guard.sh'), `#!/bin/sh\n# ${helperMarker}\nexit 0\n`, 0o755);
      write(
        path.join(dir, 'scripts/workbench/control.mjs'),
        `// ${helperMarker}\n` +
        `const cmd = process.argv[2];\n` +
        `if (cmd === 'check-data' || cmd === 'ptyd-empty') process.exit(0);\n` +
        `if (cmd === 'ptyd-release') { console.log(${JSON.stringify(r1)}); process.exit(0); }\n` +
        `if (cmd === 'status') {\n` +
        `  const fs = await import('node:fs');\n` +
        `  const cur = fs.readlinkSync(${JSON.stringify(path.join(box.state, 'current'))});\n` +
        `  if (${controlReady} && cur === ${JSON.stringify(dir)}) process.exit(0);\n` +
        `  process.exit(1);\n` +
        `}\n`,
      );
    }

    populateRelease(r1, { id: '20260101000000-1111111', commit: '1111111', electronVer: '45.2.0', helperMarker: 'marker-r1' });
    populateRelease(r2, { id: '20260102000000-2222222', commit: '2222222', electronVer: '46.0.0', helperMarker: 'marker-r2' });

    // Seed R1 as active installed release with its helpers and legacy unit file.
    symlinkSync(r1, path.join(box.state, 'current'));
    symlinkSync(r1, path.join(box.state, 'healthy'));
    for (const f of ['lib.sh', 'restart-helper.sh', 'control.mjs', 'activate-guard.sh', 'anvi-bench', 'workbench', 'node-exec']) {
      copyFileSync(path.join(r1, 'scripts/workbench', f), path.join(box.lib, f));
    }
    copyFileSync(path.join(r1, 'scripts/workbench/anvi-bench'), path.join(box.bin, 'anvi-bench'));
    copyFileSync(path.join(r1, 'scripts/workbench/workbench'), path.join(box.bin, 'workbench'));
    write(path.join(box.lib, 'desktop-runtime-version'), '45.2.0');
    write(path.join(box.units, 'wb-test-backend.service'), 'ExecStart=/usr/bin/node /old/index.mjs --prod\nRuntimeDirectory=wb-test\n');
    write(path.join(box.units, 'wb-test-supervisor.service'), 'ExecStart=/usr/bin/node /old/ptyd.mjs\nRuntimeDirectory=wb-test-ptyd\n');

    // Stateful systemctl mock so activation, rollback, and ptyd check run accurately.
    write(path.join(box.bin, 'systemctl'), `#!/bin/sh
set -eu
[ "$1" = "--user" ] || exit 90
shift
case "$1" in
  show)
    case "$*" in
      *--property=ActiveState*) printf 'active\\n' ;;
      *--property=MainPID*|*--property=ControlPID*) printf '0\\n' ;;
      *--property=ControlGroup*) printf '\\n' ;;
      *) printf 'exit-code\\n' ;;
    esac ;;
  start|restart|stop|daemon-reload|reset-failed) ;;
  *) exit 93 ;;
esac
`, 0o755);

    // Prepare custom run helper without WORKBENCH_CONTROL_SCRIPT / WORKBENCH_RESTART_HELPER overrides.
    const cleanEnv = { ...box.env, WORKBENCH_READY_TIMEOUT: '2' };
    delete cleanEnv.WORKBENCH_CONTROL_SCRIPT;
    delete cleanEnv.WORKBENCH_RESTART_HELPER;
    delete cleanEnv.WORKBENCH_NODE_BIN;

    // 1. Failing R3 (broken readiness) must roll back to R1 and preserve R1 helpers, units, and desktop-runtime-version.
    const r3Bad = path.join(box.state, 'releases', '20260103000000-3333333');
    populateRelease(r3Bad, { id: '20260103000000-3333333', commit: '3333333', electronVer: '47.0.0', helperMarker: 'marker-r3-bad', controlReady: false });
    symlinkSync(r3Bad, path.join(box.state, 'staged'));
    const failRes = spawnSync('/bin/sh', [path.join(box.bin, 'anvi-bench'), 'restart', '--force'], { env: cleanEnv, encoding: 'utf8' });
    assert.equal(failRes.status, 2, `${failRes.stdout}${failRes.stderr}`);
    assert.equal(readlinkSync(path.join(box.state, 'current')), r1);
    assert.equal(readFileSync(path.join(box.lib, 'desktop-runtime-version'), 'utf8'), '45.2.0');
    assert.match(readFileSync(path.join(box.lib, 'activate-guard.sh'), 'utf8'), /marker-r1/);
    assert.match(readFileSync(path.join(box.units, 'wb-test-backend.service'), 'utf8'), /ExecStart=\/usr\/bin\/node/);

    // 2. Staging R2 leaves R1 helpers untouched; activating R2 delegates to R2, runs R2's Node, updates units to node-exec, and syncs R2 helpers.
    symlinkSync(r2, path.join(box.state, 'staged'));
    const okRes = spawnSync('/bin/sh', [path.join(box.bin, 'anvi-bench'), 'restart', '--force'], { env: cleanEnv, encoding: 'utf8' });
    assert.equal(okRes.status, 0, `${okRes.stdout}${okRes.stderr}`);
    assert.equal(readlinkSync(path.join(box.state, 'current')), r2);
    assert.equal(readlinkSync(path.join(box.state, 'healthy')), r2);
    assert.equal(readlinkSync(path.join(box.state, 'previous')), r1);
    assert.equal(readFileSync(path.join(box.lib, 'desktop-runtime-version'), 'utf8'), '46.0.0');
    assert.match(readFileSync(path.join(box.lib, 'activate-guard.sh'), 'utf8'), /marker-r2/);
    assert.match(readFileSync(path.join(box.units, 'wb-test-backend.service'), 'utf8'), /\/node-exec /);
    assert.match(readFileSync(path.join(box.units, 'wb-test-supervisor.service'), 'utf8'), /\/node-exec /);
    assert.ok(existsSync(path.join(box.dir, 'node-used-20260102000000-2222222.log')));

    // 3. Syntax-broken staged helper is refused without touching R2 or current.
    const r4Syntax = path.join(box.state, 'releases', '20260104000000-4444444');
    populateRelease(r4Syntax, { id: '20260104000000-4444444', commit: '4444444', electronVer: '48.0.0', helperMarker: 'marker-r4' });
    write(path.join(r4Syntax, 'scripts/workbench/restart-helper.sh'), '#!/bin/sh\nif then fi broken (\n', 0o755);
    symlinkSync(r4Syntax, path.join(box.state, 'staged'));
    const synRes = spawnSync('/bin/sh', [path.join(box.bin, 'anvi-bench'), 'restart', '--force'], { env: cleanEnv, encoding: 'utf8' });
    assert.notEqual(synRes.status, 0);
    assert.equal(readlinkSync(path.join(box.state, 'current')), r2);
    assert.equal(readFileSync(path.join(box.lib, 'desktop-runtime-version'), 'utf8'), '46.0.0');
  });

  test('node-exec selects bundled Node for binary releases and falls back to saved node_path for source rollbacks', () => {
    const box = sandbox('node-exec-fallback');
    const binRel = path.join(box.state, 'releases', '20260102000000-2222222');
    const srcRel = path.join(box.state, 'releases', '20260101000000-1111111');
    const markerBin = path.join(box.dir, 'bin-node.txt');
    const markerSrc = path.join(box.dir, 'src-node.txt');
    write(path.join(binRel, 'runtime/node/bin/node'), `#!/bin/sh\nprintf 'binary' > ${JSON.stringify(markerBin)}\n`, 0o755);
    mkdirSync(srcRel, { recursive: true });
    write(path.join(box.dir, 'host-node'), `#!/bin/sh\nprintf 'source' > ${JSON.stringify(markerSrc)}\n`, 0o755);
    write(path.join(box.state, 'node_path'), `${path.join(box.dir, 'host-node')}\n`);
    symlinkSync(binRel, path.join(box.state, 'current'));

    const ne = path.join(scripts, 'node-exec');
    let res = spawnSync('/bin/sh', [ne, '-v'], { env: { ...box.env, WORKBENCH_STATE_DIR: box.state }, encoding: 'utf8' });
    assert.equal(res.status, 0, res.stderr);
    assert.equal(readFileSync(markerBin, 'utf8'), 'binary');

    rmSync(path.join(box.state, 'current'));
    symlinkSync(srcRel, path.join(box.state, 'current'));
    res = spawnSync('/bin/sh', [ne, '-v'], { env: { ...box.env, WORKBENCH_STATE_DIR: box.state }, encoding: 'utf8' });
    assert.equal(res.status, 0, res.stderr);
    assert.equal(readFileSync(markerSrc, 'utf8'), 'source');
  });

  test('render-ptyd-unit.sh propagates WORKBENCH_STATE_DIR and EnvironmentFile for node-exec', () => {
    const box = sandbox('ptyd-unit-env');
    const customEnvFile = path.join(box.dir, 'custom-env');
    const rendered = spawnSync(
      '/bin/sh',
      [path.join(scripts, 'render-ptyd-unit.sh')],
      {
        env: {
          ...box.env,
          WORKBENCH_STATE_DIR: box.state,
          WORKBENCH_NODE_BIN: path.join(scripts, 'node-exec'),
          WORKBENCH_BIN_DIR: box.bin,
          WORKBENCH_PTYD_RUNTIME_NAME: 'wb-custom-ptyd',
          WORKBENCH_ENV_FILE: customEnvFile,
        },
        encoding: 'utf8',
      },
    );
    assert.equal(rendered.status, 0, rendered.stderr);
    assert.match(rendered.stdout, new RegExp(`Environment=WORKBENCH_STATE_DIR=${box.state.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}`));
    assert.match(rendered.stdout, new RegExp(`EnvironmentFile=-${customEnvFile.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}`));
  });

  console.log(`\n${passed} targeted lifecycle regressions passed.`);
} finally {
  rmSync(root, { recursive: true, force: true });
}
