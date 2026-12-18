import assert from 'node:assert/strict';
import { test } from 'node:test';
import { EventEmitter } from 'node:events';
import { spawn } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import path from 'node:path';
import {
  isFido2ToolsAvailable,
  discoverFido2Devices,
  getDeviceCapabilities,
  listResidentCredentials,
  executeAssertion,
  CANCELLED_MESSAGE,
} from '../../../src/security/webauthn/backend.mjs';

test('discoverFido2Devices parses device list accurately', async () => {
  const mockExec = async () => ({
    stdout: '/dev/hidraw3: vendor=0x1050, product=0x0406 (Yubico YubiKey FIDO+CCID)\n/dev/hidraw4: vendor=0x1050, product=0x0407 (Yubico YubiKey OTP+FIDO+CCID)\n',
  });

  const devices = await discoverFido2Devices(mockExec);
  assert.equal(devices.length, 2);
  assert.equal(devices[0].path, '/dev/hidraw3');
  assert.equal(devices[0].vendor, '0x1050');
  assert.equal(devices[0].product, '0x0406');
  assert.equal(devices[0].description, 'Yubico YubiKey FIDO+CCID');

  assert.equal(devices[1].path, '/dev/hidraw4');
  assert.equal(devices[1].vendor, '0x1050');
  assert.equal(devices[1].product, '0x0407');
});

test('discoverFido2Devices returns empty array on failure or no devices', async () => {
  const failingExec = async () => { throw new Error('Device not found'); };
  const devices = await discoverFido2Devices(failingExec);
  assert.deepEqual(devices, []);
});

test('getDeviceCapabilities parses clientPin and retry counters', async () => {
  const mockExecWithPin = async () => ({
    stdout: 'proto: 0x02\noptions: rk, up, clientPin, credMgmt\npin retries: 5\nminpinlen: 6\n',
  });
  const caps = await getDeviceCapabilities('/dev/hidraw3', mockExecWithPin);
  assert.equal(caps.hasClientPin, true);
  assert.equal(caps.pinRetries, 5);
  assert.equal(caps.minPinLength, 6);

  const mockExecNoPin = async () => ({
    stdout: 'proto: 0x02\noptions: rk, up, noplat\npin retries: undefined\nminpinlen: 4\n',
  });
  const capsNoPin = await getDeviceCapabilities('/dev/hidraw4', mockExecNoPin);
  assert.equal(capsNoPin.hasClientPin, false);
  assert.equal(capsNoPin.pinRetries, null);
  assert.equal(capsNoPin.minPinLength, 4);
});

// Mock spawn process for testing child process lifecycle
class MockProcess extends EventEmitter {
  constructor() {
    super();
    this.pid = 99999;
    this.stdin = {
      written: [],
      write: (data) => { this.stdin.written.push(data); },
      end: () => { this.stdin.ended = true; },
      ended: false,
    };
    this.stdout = new EventEmitter();
    this.stderr = new EventEmitter();
    this.killed = false;
  }
  kill(signal) {
    this.killed = true;
    this.killSignal = signal;
  }
}

test('executeAssertion sends credential parameters and captures stdout successfully', async () => {
  const proc = new MockProcess();
  const mockSpawn = (cmd, args, opts) => {
    assert.equal(cmd, 'fido2-assert');
    assert.ok(args.includes('-G'));
    assert.ok(args.includes('/dev/hidraw3'));
    assert.equal(opts.detached, true);
    setImmediate(() => {
      proc.stdout.emit('data', Buffer.from('mock-assertion-stdout\n'));
      proc.emit('close', 0);
    });
    return proc;
  };

  const clientDataHash = Buffer.alloc(32, 0x12);
  const result = await executeAssertion({
    devicePath: '/dev/hidraw3',
    rpId: 'auth.openai.com',
    clientDataHash,
    credentialId: 'test-cred',
    pin: null,
    timeoutMs: 5000,
    spawnFn: mockSpawn,
  });

  assert.equal(result, 'mock-assertion-stdout\n');
  assert.ok(proc.stdin.written.join('').includes(clientDataHash.toString('base64')));
  assert.ok(proc.stdin.written.join('').includes('auth.openai.com'));
});

test('executeAssertion passes parameters via -i and pipes only PIN on stdin, cleaning up temp input', async () => {
  const proc = new MockProcess();
  let capturedInputPath = null;
  let capturedFileContent = null;
  const mockSpawn = (cmd, args) => {
    assert.equal(cmd, 'fido2-assert');
    assert.ok(args.includes('-v'));
    const inputFlagIdx = args.indexOf('-i');
    assert.ok(inputFlagIdx >= 0, 'expected -i flag when PIN is supplied');
    capturedInputPath = args[inputFlagIdx + 1];
    assert.ok(capturedInputPath && existsSync(capturedInputPath), 'expected -i input file to exist before spawn completes');
    capturedFileContent = readFileSync(capturedInputPath, 'utf8');
    setImmediate(() => {
      proc.stdout.emit('data', Buffer.from('pin-succeeded-assertion\n'));
      proc.emit('close', 0);
    });
    return proc;
  };

  const clientDataHash = Buffer.alloc(32, 0x34);
  const secretPin = 'super-secret-pin-1234';

  const result = await executeAssertion({
    devicePath: '/dev/hidraw3',
    rpId: 'auth.openai.com',
    clientDataHash,
    isResident: true,
    pin: secretPin,
    timeoutMs: 5000,
    spawnFn: mockSpawn,
  });

  assert.equal(result, 'pin-succeeded-assertion\n');
  assert.equal(capturedFileContent, `${clientDataHash.toString('base64')}\nauth.openai.com\n`);
  assert.ok(!capturedFileContent.includes(secretPin), 'PIN must never be written to temp input file');
  assert.deepEqual(proc.stdin.written, [secretPin + '\n']);
  assert.equal(proc.stdin.ended, true);
  assert.equal(existsSync(capturedInputPath), false, 'temp input file must be cleaned up on close');
  assert.equal(existsSync(path.dirname(capturedInputPath)), false, 'temp input directory must be cleaned up on close');
});

test('executeAssertion cleans up temp input file on spawn throw, error, timeout, and abort', async () => {
  const clientDataHash = Buffer.alloc(32, 0x35);

  let thrownInputPath = null;
  await assert.rejects(
    () => executeAssertion({
      devicePath: '/dev/hidraw3',
      rpId: 'auth.openai.com',
      clientDataHash,
      pin: '1234',
      timeoutMs: 5000,
      spawnFn: (_cmd, args) => {
        thrownInputPath = args[args.indexOf('-i') + 1];
        throw new Error('spawn ENOENT');
      },
    }),
    /Could not spawn fido2-assert/,
  );
  assert.ok(thrownInputPath);
  assert.equal(existsSync(path.dirname(thrownInputPath)), false);

  let timedOutInputPath = null;
  await assert.rejects(
    () => executeAssertion({
      devicePath: '/dev/hidraw3',
      rpId: 'auth.openai.com',
      clientDataHash,
      pin: '1234',
      timeoutMs: 30,
      spawnFn: (_cmd, args) => {
        timedOutInputPath = args[args.indexOf('-i') + 1];
        return new MockProcess();
      },
    }),
    /timed out after 30ms/,
  );
  assert.ok(timedOutInputPath);
  assert.equal(existsSync(path.dirname(timedOutInputPath)), false);

  let abortedInputPath = null;
  const controller = new AbortController();
  await assert.rejects(
    () => executeAssertion({
      devicePath: '/dev/hidraw3',
      rpId: 'auth.openai.com',
      clientDataHash,
      pin: '1234',
      timeoutMs: 5000,
      signal: controller.signal,
      spawnFn: (_cmd, args) => {
        abortedInputPath = args[args.indexOf('-i') + 1];
        setImmediate(() => controller.abort());
        return new MockProcess();
      },
    }),
    (err) => err.message === CANCELLED_MESSAGE,
  );
  assert.ok(abortedInputPath);
  assert.equal(existsSync(path.dirname(abortedInputPath)), false);
});

test('executeAssertion preserves PIN on raw stdin when child reads assertion params from -i', async () => {
  const clientDataHash = Buffer.alloc(32, 0x42);
  const credentialId = Buffer.from('cred-id-bytes').toString('base64url');
  const expectedPin = '739104';

  const realPipeSpawn = (_cmd, args, opts) => {
    const script = [
      'const fs = require("node:fs");',
      'const argv = process.argv.slice(1);',
      'const iIdx = argv.indexOf("-i");',
      'if (iIdx < 0) process.exit(2);',
      'const params = fs.readFileSync(argv[iIdx + 1], "utf8").trim().split("\\n");',
      'const chunks = [];',
      'const buf = Buffer.alloc(1);',
      'while (true) {',
      '  const n = fs.readSync(0, buf, 0, 1, null);',
      '  if (n <= 0 || buf[0] === 0x0a) break;',
      '  chunks.push(Buffer.from(buf));',
      '}',
      'const pin = Buffer.concat(chunks).toString("utf8");',
      'if (pin.length < 4) { process.stderr.write("fido2-assert: invalid PIN length\\n"); process.exit(1); }',
      'process.stdout.write(JSON.stringify({ params, pin }) + "\\n");',
    ].join('\n');
    return spawn(process.execPath, ['-e', script, '--', ...args], opts);
  };

  const stdout = await executeAssertion({
    devicePath: '/dev/hidraw3',
    rpId: 'auth.openai.com',
    clientDataHash,
    credentialId,
    isResident: false,
    pin: expectedPin,
    timeoutMs: 5000,
    spawnFn: realPipeSpawn,
  });

  const parsed = JSON.parse(stdout.trim());
  assert.deepEqual(parsed.params, [
    clientDataHash.toString('base64'),
    'auth.openai.com',
    Buffer.from('cred-id-bytes').toString('base64'),
  ]);
  assert.equal(parsed.pin, expectedPin);
});

test('executeAssertion maps invalid PIN length stderr to FIDO_ERR_PIN_INVALID', async () => {
  const proc = new MockProcess();
  const mockSpawn = () => {
    setImmediate(() => {
      proc.stderr.emit('data', Buffer.from('fido2-assert: invalid PIN length\n'));
      proc.emit('close', 1);
    });
    return proc;
  };

  await assert.rejects(
    () => executeAssertion({
      devicePath: '/dev/hidraw3',
      rpId: 'auth.openai.com',
      clientDataHash: Buffer.alloc(32, 0x11),
      pin: '12',
      timeoutMs: 5000,
      spawnFn: mockSpawn,
    }),
    (err) => err.fidoCode === 'FIDO_ERR_PIN_INVALID',
  );
});

test('executeAssertion cleans up and rejects on cancellation signal', async () => {
  const proc = new MockProcess();
  const controller = new AbortController();

  const mockSpawn = () => {
    setImmediate(() => {
      controller.abort();
    });
    return proc;
  };

  const clientDataHash = Buffer.alloc(32, 0x56);
  await assert.rejects(
    async () => {
      await executeAssertion({
        devicePath: '/dev/hidraw3',
        rpId: 'auth.openai.com',
        clientDataHash,
        timeoutMs: 5000,
        signal: controller.signal,
        spawnFn: mockSpawn,
      });
    },
    (err) => err.message === CANCELLED_MESSAGE
  );
});

test('executeAssertion cleans up and rejects on timeout', async () => {
  const proc = new MockProcess();
  const mockSpawn = () => proc; // Never emits close

  const clientDataHash = Buffer.alloc(32, 0x78);
  await assert.rejects(
    async () => {
      await executeAssertion({
        devicePath: '/dev/hidraw3',
        rpId: 'auth.openai.com',
        clientDataHash,
        timeoutMs: 50,
        spawnFn: mockSpawn,
      });
    },
    /timed out after 50ms/
  );
});

test('discoverFido2Devices and getDeviceCapabilities time out instead of deadlocking', async () => {
  const hangingExec = () => new Promise(() => {});

  const devices = await discoverFido2Devices(hangingExec, { timeoutMs: 30 });
  assert.deepEqual(devices, []);

  const caps = await getDeviceCapabilities('/dev/hidraw0', hangingExec, {
    retries: 0,
    retryDelayMs: 0,
    timeoutMs: 30,
  });
  assert.equal(caps.probeError, true);
  assert.match(caps.error, /timed out/i);
});

test('executeAssertion and listResidentCredentials absorb async proc.stdin EPIPE errors without crashing', async () => {
  class EpipeMockProcess extends EventEmitter {
    constructor() {
      super();
      this.pid = 99998;
      this.stdin = new EventEmitter();
      this.stdin.write = () => {
        setImmediate(() => {
          const err = new Error('write EPIPE');
          err.code = 'EPIPE';
          this.stdin.emit('error', err);
        });
      };
      this.stdin.end = () => {};
      this.stdout = new EventEmitter();
      this.stderr = new EventEmitter();
    }
    kill() {}
  }

  const assertProc = new EpipeMockProcess();
  const mockSpawnAssert = () => {
    setImmediate(() => {
      assertProc.stderr.emit('data', Buffer.from('Enter PIN for /dev/hidraw0: '));
      setTimeout(() => assertProc.emit('close', 1), 15);
    });
    return assertProc;
  };
  await assert.rejects(
    () => executeAssertion({
      devicePath: '/dev/hidraw0',
      rpId: 'chatgpt.com',
      clientDataHash: Buffer.alloc(32, 1),
      pin: '1234',
      timeoutMs: 1000,
      spawnFn: mockSpawnAssert,
    }),
    /NotAllowedError/,
  );

  const listProc = new EpipeMockProcess();
  const mockSpawnList = () => {
    setImmediate(() => {
      listProc.stderr.emit('data', Buffer.from('Enter PIN for /dev/hidraw0: '));
      setTimeout(() => listProc.emit('close', 1), 15);
    });
    return listProc;
  };
  const creds = await listResidentCredentials({
    devicePath: '/dev/hidraw0',
    rpId: 'chatgpt.com',
    pin: '1234',
    timeoutMs: 1000,
    spawnFn: mockSpawnList,
  });
  assert.deepEqual(creds, []);
});
