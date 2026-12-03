import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { chmod, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import type { AgencyRuntimeSession, AgencyServerMessage, RuntimeSessionId, WorkspaceId } from '@anvilary/workbench-shared';
import { AgentRegistry } from '../../../src/agents/registry.js';
import { BrowserTabAdapter } from '../../../src/features/browser/browser-tab-adapter.js';
import { BrowserTabStore } from '../../../src/features/browser/browser-tab-store.js';
import { AgencyNotificationStore } from '../../../src/features/notifications/notification-store.js';
import { TabActivityManager } from '../../../src/features/notifications/tab-activity-manager.js';
import { AgencySessionRuntime } from '../../../src/features/sessions/session-runtime.js';
import { AgencySessionStore, SplitAgencySessionStore } from '../../../src/features/sessions/session-store.js';
import { TerminalRegistry } from '../../../src/features/terminals/terminal-registry.js';
import type { OpenTabsStore } from '../../../src/features/terminals/open-tabs-store.js';
import { AgencyTabCoordinator } from '../../../src/features/workspaces/tab-coordinator.js';
import { WorkspaceMutex } from '../../../src/features/workspaces/workspace-lock.js';
import { AgencyWorkspaceStore } from '../../../src/features/workspaces/workspace-store.js';
import { handleSessionMessage } from '../../../src/transport/websocket/handlers/session-handler.js';

function makeSession(
  opts: {
    id?: string;
    workspaceId?: string;
    tabId?: string;
    closedAt?: string | null;
    closedSeq?: number | null;
    lifecycle?: AgencyRuntimeSession['lifecycle'];
    selected?: boolean;
    updatedAt?: string;
    name?: string;
  } = {},
): AgencyRuntimeSession {
  const id = (opts.id ?? randomUUID()) as RuntimeSessionId;
  const workspaceId = (opts.workspaceId ?? randomUUID()) as WorkspaceId;
  const ts = opts.updatedAt ?? '2026-12-03T10:00:00.000Z';
  const lifecycle = opts.lifecycle ?? 'exited';
  return {
    id,
    workspaceId,
    kind: 'terminal',
    profileId: null,
    terminalId: null,
    lifecycle,
    activity: lifecycle === 'running' ? 'idle' : 'offline',
    exitCode: lifecycle === 'exited' ? 0 : null,
    nativeSessionId: null,
    selectedModel: null,
    selectedEffort: null,
    stoppedByUser: false,
    createdAt: ts,
    updatedAt: ts,
    startedAt: ts,
    stoppedAt: lifecycle === 'exited' ? ts : null,
    tab: {
      id: opts.tabId ?? randomUUID(),
      order: 0,
      selected: opts.selected ?? false,
      current: true,
      closedAt: opts.closedAt === undefined ? ts : opts.closedAt,
      closedSeq: opts.closedSeq === undefined ? (opts.closedAt === null ? null : 1) : opts.closedSeq,
      name: opts.name ?? 'Shell',
      terminalNumber: 1,
    },
  };
}

async function readPrimarySessions(filePath: string): Promise<AgencyRuntimeSession[]> {
  const parsed = JSON.parse(await readFile(filePath, 'utf8')) as { version: number; sessions: AgencyRuntimeSession[] };
  return parsed.sessions;
}

class DisposableOpenTabsStore {
  getWorkspace() { return null; }
  async setSessionTab() {}
  async load() { return { byWorkspace: {}, byPath: {} }; }
  async save() {}
  async flush() {}
}

test('SplitAgencySessionStore C1 matrix: repeated live failures, recovery retry, multi-session moves, and unrelated record preservation', { skip: process.platform === 'win32' || process.getuid?.() === 0 }, async (t) => {
  const root = await mkdtemp(path.join(tmpdir(), 'wb18-c1-matrix-'));
  const liveDir = path.join(root, 'live');
  const historyDir = path.join(root, 'history');
  await mkdir(liveDir, { recursive: true });
  await mkdir(historyDir, { recursive: true });
  t.after(async () => {
    await chmod(liveDir, 0o700).catch(() => {});
    await chmod(historyDir, 0o700).catch(() => {});
    await rm(root, { recursive: true, force: true });
  });

  const liveFile = path.join(liveDir, 'agency-sessions.json');
  const historyFile = path.join(historyDir, 'agency-sessions-history.json');
  const wsId = randomUUID() as WorkspaceId;

  const unrelatedLive = makeSession({
    workspaceId: wsId,
    lifecycle: 'running',
    closedAt: null,
    closedSeq: null,
    selected: false,
    name: 'Unrelated Live',
  });
  const toCloseSession = makeSession({
    workspaceId: wsId,
    lifecycle: 'exited',
    closedAt: null,
    closedSeq: null,
    selected: true,
    name: 'Closing Live',
  });
  const toReopenClosed = makeSession({
    workspaceId: wsId,
    lifecycle: 'exited',
    closedAt: '2026-12-03T10:00:00.000Z',
    closedSeq: 1,
    selected: false,
    name: 'Reopen Target',
  });
  const unrelatedClosed = makeSession({
    workspaceId: wsId,
    lifecycle: 'exited',
    closedAt: '2026-12-03T10:00:00.000Z',
    closedSeq: 2,
    selected: false,
    name: 'Unrelated Closed',
  });

  // 1. Normal split persistence & initial verification
  const store1 = new SplitAgencySessionStore(liveFile, historyFile);
  await store1.save([unrelatedLive, toCloseSession, toReopenClosed, unrelatedClosed]);
  assert.deepEqual(
    (await readPrimarySessions(liveFile)).map(s => s.id).sort(),
    [toCloseSession.id, unrelatedLive.id].sort(),
  );
  assert.deepEqual(
    (await readPrimarySessions(historyFile)).map(s => s.id).sort(),
    [toReopenClosed.id, unrelatedClosed.id].sort(),
  );

  // 2. Normal live-to-history transition
  const store2 = new SplitAgencySessionStore(liveFile, historyFile);
  const loaded2 = await store2.load();
  assert.equal(loaded2.length, 4);
  const closedCopy: AgencyRuntimeSession = {
    ...toCloseSession,
    updatedAt: '2026-12-03T10:00:01.000Z',
    tab: { ...toCloseSession.tab!, closedAt: '2026-12-03T10:00:01.000Z', selected: false, closedSeq: 3 },
  };
  await store2.save([unrelatedLive, closedCopy, toReopenClosed, unrelatedClosed]);
  assert.deepEqual((await readPrimarySessions(liveFile)).map(s => s.id), [unrelatedLive.id]);
  assert.deepEqual(
    (await readPrimarySessions(historyFile)).map(s => s.id).sort(),
    [closedCopy.id, toReopenClosed.id, unrelatedClosed.id].sort(),
  );

  // 3. First and repeated failed history->live transitions on SAME store instance
  await chmod(liveDir, 0o555);

  for (let attempt = 2; attempt <= 4; attempt += 1) {
    const reopenAttempt: AgencyRuntimeSession = {
      ...toReopenClosed,
      updatedAt: `2026-12-03T10:00:0${attempt}.000Z`,
      tab: { ...toReopenClosed.tab!, closedAt: null, selected: true, closedSeq: null },
    };
    await assert.rejects(() => store2.save([unrelatedLive, closedCopy, reopenAttempt, unrelatedClosed]));
    assert.deepEqual(
      (await readPrimarySessions(historyFile)).map(s => s.id).sort(),
      [closedCopy.id, toReopenClosed.id, unrelatedClosed.id].sort(),
      `attempt ${attempt}: primary history file must still retain target and unrelated rows`,
    );
    assert.deepEqual((await readPrimarySessions(liveFile)).map(s => s.id), [unrelatedLive.id]);
  }

  // 4. Process restart following repeated failures recovers all 4 sessions cleanly
  const restartedAfterFailures = new SplitAgencySessionStore(liveFile, historyFile);
  const loadedAfterFailures = await restartedAfterFailures.load();
  assert.equal(loadedAfterFailures.length, 4);
  const reloadedTarget = loadedAfterFailures.find(s => s.id === toReopenClosed.id);
  assert.ok(reloadedTarget?.tab?.closedAt, 'reloaded target remains closed after failed live writes');

  // 5. Multiple sessions moving in opposite directions (history->live + live->history) in one save
  const secondLiveToClose = makeSession({
    id: unrelatedLive.id,
    workspaceId: wsId,
    tabId: unrelatedLive.tab!.id,
    lifecycle: 'exited',
    closedAt: '2026-12-03T10:00:05.000Z',
    closedSeq: 4,
    selected: false,
    updatedAt: '2026-12-03T10:00:05.000Z',
    name: 'Unrelated Live',
  });
  const reopenedForBidir: AgencyRuntimeSession = {
    ...toReopenClosed,
    updatedAt: '2026-12-03T10:00:05.000Z',
    tab: { ...toReopenClosed.tab!, closedAt: null, selected: true, closedSeq: null },
  };
  await assert.rejects(() => restartedAfterFailures.save([secondLiveToClose, closedCopy, reopenedForBidir, unrelatedClosed]));
  const failCombined = new Set([
    ...(await readPrimarySessions(liveFile)).map(s => s.id),
    ...(await readPrimarySessions(historyFile)).map(s => s.id),
  ]);
  assert.deepEqual([...failCombined].sort(), [unrelatedLive.id, closedCopy.id, toReopenClosed.id, unrelatedClosed.id].sort());

  // 6. Successful retry once live directory becomes writable
  await chmod(liveDir, 0o700);
  const reopenedSuccess: AgencyRuntimeSession = {
    ...toReopenClosed,
    updatedAt: '2026-12-03T10:00:06.000Z',
    tab: { ...toReopenClosed.tab!, closedAt: null, selected: true, closedSeq: null },
  };
  await restartedAfterFailures.save([secondLiveToClose, closedCopy, reopenedSuccess, unrelatedClosed]);
  assert.deepEqual((await readPrimarySessions(liveFile)).map(s => s.id), [toReopenClosed.id]);
  assert.deepEqual(
    (await readPrimarySessions(historyFile)).map(s => s.id).sort(),
    [secondLiveToClose.id, closedCopy.id, unrelatedClosed.id].sort(),
  );
});

test('SplitAgencySessionStore commit and cleanup boundary: runtime/client consistency, deferred cleanup failure, and crash windows', { skip: process.platform === 'win32' || process.getuid?.() === 0 }, async (t) => {
  const root = await mkdtemp(path.join(tmpdir(), 'wb18-c1-commit-'));
  const liveDir = path.join(root, 'live');
  const historyDir = path.join(root, 'history');
  await mkdir(liveDir, { recursive: true });
  await mkdir(historyDir, { recursive: true });
  t.after(async () => {
    await chmod(liveDir, 0o700).catch(() => {});
    await chmod(historyDir, 0o700).catch(() => {});
    await rm(root, { recursive: true, force: true });
  });

  const liveFile = path.join(liveDir, 'agency-sessions.json');
  const historyFile = path.join(historyDir, 'agency-sessions-history.json');

  const workspaceStore = new AgencyWorkspaceStore(path.join(root, 'workspaces.json'));
  await workspaceStore.load();
  const project = await workspaceStore.createProject('CommitBoundaryProj');
  const workspace = await workspaceStore.createWorkspace(project.id, 'Main', root);
  const lock = new WorkspaceMutex();

  const store = new SplitAgencySessionStore(liveFile, historyFile);
  const closedSession = makeSession({
    workspaceId: workspace.id,
    lifecycle: 'exited',
    closedAt: '2026-12-03T10:00:00.000Z',
    closedSeq: 1,
    selected: false,
    name: 'Cleanup Target',
  });
  await store.save([closedSession]);

  const registry = new TerminalRegistry(
    new AgentRegistry([]),
    { file: '/bin/bash', args: ['--norc', '--noprofile', '-i'], name: 'bash' },
    new DisposableOpenTabsStore() as unknown as OpenTabsStore,
    undefined,
    undefined,
    undefined,
    { persistentPty: false },
  );
  t.after(() => registry.disposeAll());

  const runtime = new AgencySessionRuntime({
    registry,
    store,
    profiles: { resolveLaunch: async () => { throw new Error('unused'); } },
    workspaces: {
      protectedDirectories: () => [],
      withSessionReservation: (id, work) => lock.runExclusive(id, () => work(workspaceStore.getWorkspace(id))),
    },
  });
  await runtime.initialize();
  t.after(() => runtime.dispose());

  const browser = new BrowserTabAdapter({ store: new BrowserTabStore(path.join(root, 'web.json')), workspaceStore });
  await browser.restore();
  const coordinator = new AgencyTabCoordinator(runtime, browser, workspaceStore, () => {});
  const notificationStore = new AgencyNotificationStore(path.join(root, 'notifications.json'));
  await notificationStore.initialize();
  const activityManager = new TabActivityManager({ notificationStore, storageDir: root });
  await activityManager.initialize();
  t.after(() => activityManager.dispose());

  const messages: AgencyServerMessage[] = [];
  const ctx = {
    agencyActivityManager: activityManager,
    agencyRuntime: runtime,
    send: (_socket: unknown, message: AgencyServerMessage) => { messages.push(message); },
    socket: {} as Parameters<typeof handleSessionMessage>[1]['socket'],
    tabCoordinator: coordinator,
  } as unknown as Parameters<typeof handleSessionMessage>[1];

  // Staging already matches loaded history on disk, so making historyDir read-only causes
  // live.save() to commit at the commit point and only the final history cleanup write to fail.
  await chmod(historyDir, 0o555);
  await handleSessionMessage({
    type: 'agency.tab.reopen',
    requestId: 'reopen-cleanup-fail',
    workspaceId: workspace.id,
    tabId: closedSession.tab!.id,
  }, ctx);

  // 1. Client receives committed agency.tab.reopened outcome (never agency.error)
  assert.equal(messages.length, 1);
  assert.equal(messages[0]!.type, 'agency.tab.reopened');

  // 2. Runtime in-memory state preserves committed open tab cleanly
  const runtimeAfter = runtime.get(closedSession.id);
  assert.equal(runtimeAfter?.tab?.closedAt, null);
  assert.equal(runtimeAfter?.tab?.selected, true);

  // 3. Live primary file has committed open session; stale duplicate stays in history until cleanup reconciles
  assert.deepEqual((await readPrimarySessions(liveFile)).map(s => s.id), [closedSession.id]);
  assert.deepEqual((await readPrimarySessions(historyFile)).map(s => s.id), [closedSession.id]);

  // 4. Fresh process startup & store reload resolves to open session (live updatedAt > stale history updatedAt)
  const restartedDuringDuplicate = new SplitAgencySessionStore(liveFile, historyFile);
  const reloadedOpen = await restartedDuringDuplicate.load();
  assert.equal(reloadedOpen.length, 1);
  assert.equal(reloadedOpen[0]!.tab?.closedAt, null);
  assert.equal(reloadedOpen[0]!.tab?.selected, true);

  // 5. Next runtime save after history dir recovers reconciles and prunes stale duplicate
  await chmod(historyDir, 0o700);
  await runtime.renameTab(workspace.id, closedSession.tab!.id, 'Reconciled Shell');
  assert.deepEqual((await readPrimarySessions(liveFile)).map(s => s.id), [closedSession.id]);
  assert.deepEqual((await readPrimarySessions(historyFile)).map(s => s.id), []);

  // 6. Simulate crash between staging-history and live writes on disk
  const sCrashStage = makeSession({ workspaceId: workspace.id, closedAt: '2026-12-03T10:00:10.000Z', closedSeq: 2, selected: false });
  const stageLiveStore = new AgencySessionStore(path.join(root, 'crash1-live.json'));
  const stageHistStore = new AgencySessionStore(path.join(root, 'crash1-history.json'));
  await stageLiveStore.save([]);
  await stageHistStore.save([sCrashStage]);
  const crash1Recovered = await new SplitAgencySessionStore(stageLiveStore.file, stageHistStore.file).load();
  assert.equal(crash1Recovered.length, 1);
  assert.equal(crash1Recovered[0]!.id, sCrashStage.id);
  assert.ok(crash1Recovered[0]!.tab?.closedAt);

  // 7. Simulate crash between committed live write and history cleanup on disk
  const sCrashLive = {
    ...sCrashStage,
    updatedAt: '2026-12-03T10:00:11.000Z',
    tab: { ...sCrashStage.tab!, closedAt: null, selected: true, closedSeq: null },
  };
  await stageLiveStore.save([sCrashLive]);
  const crash2Store = new SplitAgencySessionStore(stageLiveStore.file, stageHistStore.file);
  const crash2Recovered = await crash2Store.load();
  assert.equal(crash2Recovered.length, 1);
  assert.equal(crash2Recovered[0]!.tab?.closedAt, null);
  await crash2Store.save(crash2Recovered);
  assert.deepEqual((await readPrimarySessions(stageHistStore.file)).map(s => s.id), []);
});

test('SplitAgencySessionStore preserves legacy v1 single-file stores and backup safeguard', async (t) => {
  const root = await mkdtemp(path.join(tmpdir(), 'wb18-c1-legacy-'));
  t.after(() => rm(root, { recursive: true, force: true }));

  const legacyFile = path.join(root, 'agency-sessions.json');
  const legacyHistoryFile = path.join(root, 'agency-sessions-history.json');
  const wsId = randomUUID() as WorkspaceId;
  const liveId = randomUUID() as RuntimeSessionId;
  const supersededId = randomUUID() as RuntimeSessionId;
  const ts = '2026-12-03T09:00:00.000Z';

  await writeFile(legacyFile, JSON.stringify({
    version: 1,
    sessions: [
      {
        id: supersededId,
        workspaceId: wsId,
        kind: 'terminal',
        profileId: null,
        terminalId: null,
        lifecycle: 'exited',
        activity: 'offline',
        exitCode: 0,
        nativeSessionId: null,
        selectedModel: null,
        selectedEffort: null,
        recovery: { status: 'superseded', message: null },
        createdAt: ts,
        updatedAt: ts,
        startedAt: ts,
        stoppedAt: ts,
      },
      {
        id: liveId,
        workspaceId: wsId,
        kind: 'terminal',
        profileId: null,
        terminalId: null,
        lifecycle: 'exited',
        activity: 'offline',
        exitCode: 0,
        nativeSessionId: null,
        selectedModel: null,
        selectedEffort: null,
        createdAt: ts,
        updatedAt: ts,
        startedAt: ts,
        stoppedAt: ts,
      },
    ],
  }, null, 2));

  const store = new SplitAgencySessionStore(legacyFile, legacyHistoryFile);
  const loaded = await store.load();
  assert.equal(loaded.length, 2);
  assert.equal(loaded.find(s => s.id === liveId)?.tab?.current, true);
  assert.equal(loaded.find(s => s.id === liveId)?.tab?.selected, true);
  assert.equal(loaded.find(s => s.id === supersededId)?.tab?.current, false);

  await store.save(loaded);
  assert.deepEqual((await readPrimarySessions(legacyFile)).map(s => s.id), [liveId]);
  assert.deepEqual((await readPrimarySessions(legacyHistoryFile)).map(s => s.id), [supersededId]);

  // Write one more change so .bak exists, corrupt primary liveFile -> backup recovery + schema guard remain intact
  const updatedLive = { ...loaded.find(s => s.id === liveId)!, updatedAt: '2026-12-03T09:05:00.000Z' };
  await store.save([updatedLive, loaded.find(s => s.id === supersededId)!]);
  await writeFile(legacyFile, '{corrupt json', 'utf8');
  const recovered = await new SplitAgencySessionStore(legacyFile, legacyHistoryFile).load();
  assert.equal(recovered.length, 2);
});
