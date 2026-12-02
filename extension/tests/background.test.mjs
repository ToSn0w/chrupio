import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import { fileURLToPath } from 'node:url';

const root = path.join(path.dirname(fileURLToPath(import.meta.url)), '..');

/** background.js in its own context with a fake chrome, clock and app; `posts` collects every POST body. */
function startWorker() {
  const posts = [];
  const listeners = {};
  const event = (name) => ({ addListener: (fn) => (listeners[name] = fn) });
  let session = {};
  const sandbox = {
    clock: 1_000_000,
    console,
    AbortSignal,
    URL,
    Date: { now: () => sandbox.clock },
    fetch: async (url, init) => {
      posts.push({ url, body: JSON.parse(init.body) });
      return { ok: true, status: 200 };
    },
    chrome: {
      runtime: {
        onMessage: event('message'),
        onInstalled: event('installed'),
        onStartup: event('startup'),
        getManifest: () => ({ version: '0.0.0', content_scripts: [] }),
        sendNativeMessage: async () => ({ ok: true, token: 't' })
      },
      storage: {
        session: {
          get: async (key) => ({ [key]: session[key] }),
          set: async (obj) => {
            session = { ...session, ...JSON.parse(JSON.stringify(obj)) };
          }
        }
      },
      tabs: { onRemoved: event('removed'), onReplaced: event('replaced'), onUpdated: event('updated'), get: async () => ({}), query: async () => [] },
      alarms: { get: async () => ({}), create: () => {}, onAlarm: event('alarm') },
      scripting: { executeScript: async () => {} }
    }
  };
  sandbox.self = sandbox;
  sandbox.importScripts = (...files) => {
    for (const f of files) vm.runInContext(fs.readFileSync(path.join(root, f), 'utf8'), sandbox, { filename: f });
  };
  vm.createContext(sandbox);
  vm.runInContext(fs.readFileSync(path.join(root, 'background.js'), 'utf8'), sandbox, { filename: 'background.js' });
  /** One content-script message from top-level tab `tabId`, after `ms` on the clock. */
  const message = (tabId, msg, ms = 1000, openerTabId) => {
    sandbox.clock += ms;
    return new Promise((resolve) => {
      if (listeners.message(msg, { tab: { id: tabId, openerTabId }, frameId: 0 }, resolve) !== true) resolve();
    });
  };
  const meetings = () => posts.filter((p) => p.url.endsWith('/v1/event') && p.body.type === 'meeting').map((p) => p.body);
  return { message, meetings, sandbox };
}

const CLIENT = 'https://app.slack.com/client/T1/C1';
const tabState = (over = {}) => ({ platform: 'slack', url: CLIENT, title: 'Huddle in dev', inMeeting: true, participants: ['Me Myself'], activeSpeakers: [], selfName: 'Me Myself', limitedView: true, ...over });
const windowState = (over = {}) => ({ platform: 'slack', url: 'about:blank', title: null, inMeeting: true, participants: ['Me Myself', 'Jane Doe', 'Bob Smith'], activeSpeakers: ['Jane Doe'], selfName: 'Me Myself', limitedView: false, ...over });

test('Slack huddle window closes mid-call: the client tab keeps reporting, limited, with the names the window showed', async () => {
  const w = startWorker();
  await w.message(1, { kind: 'state', state: tabState(), changed: true });
  assert.equal(w.meetings().at(-1).limitedView, true, 'bar only, before the window opens');

  await w.message(2, { kind: 'relay', state: windowState() }, 500, 1);
  let m = w.meetings().at(-1);
  assert.equal(m.tabId, 1);
  assert.deepEqual(m.participants, ['Me Myself', 'Jane Doe', 'Bob Smith']);
  assert.deepEqual(m.activeSpeakers, ['Jane Doe']);
  assert.equal(m.limitedView, false, 'tiles are visible in the window');
  const callId = m.callId;

  // The window is closed; the huddle goes on in the client tab's bar, which names one avatar it learned.
  await w.message(2, { kind: 'relayGone', platform: 'slack' }, 500);
  await w.message(1, { kind: 'state', state: tabState({ participants: ['Me Myself', 'Bob Smith'], activeSpeakers: ['Bob Smith'] }), changed: true });
  m = w.meetings().at(-1);
  assert.equal(m.inMeeting, true);
  assert.equal(m.callId, callId, 'still the same call');
  assert.equal(m.limitedView, true);
  assert.deepEqual(m.participants, ['Me Myself', 'Jane Doe', 'Bob Smith'], 'Jane is not on the bar but was in the call');
  assert.deepEqual(m.activeSpeakers, ['Bob Smith'], 'speakers come from the tab again');

  // Minutes later, with no relay at all, the heartbeats still carry everyone.
  const before = w.meetings().length;
  for (let i = 0; i < 5; i++) await w.message(1, { kind: 'state', state: tabState(), changed: false }, 60000);
  assert.equal(w.meetings().length, before + 5);
  assert.deepEqual(w.meetings().at(-1).participants, ['Me Myself', 'Jane Doe', 'Bob Smith']);
  assert.equal(w.meetings().at(-1).limitedView, true);
});

test('a relay that just stops (window killed without pagehide) is dropped after 5 s and the view turns limited', async () => {
  const w = startWorker();
  await w.message(1, { kind: 'state', state: tabState(), changed: true });
  await w.message(2, { kind: 'relay', state: windowState() }, 500, 1);
  await w.message(1, { kind: 'state', state: tabState(), changed: false }, 1000);
  assert.equal(w.meetings().at(-1).limitedView, false);
  await w.message(1, { kind: 'state', state: tabState(), changed: false }, 6000);
  const m = w.meetings().at(-1);
  assert.equal(m.limitedView, true);
  assert.deepEqual(m.activeSpeakers, []);
  assert.deepEqual(m.participants, ['Me Myself', 'Jane Doe', 'Bob Smith']);
});

test('participants accumulate over a call when the view shows a different subset each time', async () => {
  const w = startWorker();
  const meet = (participants) => ({ platform: 'meet', url: 'https://meet.google.com/abc-defg-hij', title: 'Sync', inMeeting: true, participants, activeSpeakers: [], selfName: 'Ann', limitedView: false });
  await w.message(7, { kind: 'state', state: meet(['Ann', 'Bob', 'Cid']), changed: true });
  await w.message(7, { kind: 'state', state: meet(['Ann', 'Dee']), changed: true });
  await w.message(7, { kind: 'state', state: meet(['Ann', 'Łukasz Żurek', 'bob']), changed: true });
  const m = w.meetings().at(-1);
  assert.deepEqual(m.participants, ['Ann', 'Bob', 'Cid', 'Dee', 'Łukasz Żurek']);
  assert.equal(m.limitedView, false);

  // The next call in the same tab starts from nobody.
  await w.message(7, { kind: 'state', state: { ...meet([]), inMeeting: false }, changed: true });
  await w.message(7, { kind: 'state', state: meet(['Ann', 'Eve']), changed: true });
  assert.deepEqual(w.meetings().at(-1).participants, ['Ann', 'Eve']);
});

test('a person announced as left is removed from the accumulated participants and comes back when seen again', async () => {
  const w = startWorker();
  await w.message(1, { kind: 'state', state: tabState({ participants: ['Me Myself', 'Jane Doe', 'Bob Smith'], limitedView: false }), changed: true });
  await w.message(1, { kind: 'state', state: tabState({ participants: ['Me Myself', 'Bob Smith'], left: ['jane doe'], limitedView: false }), changed: true });
  assert.deepEqual(w.meetings().at(-1).participants, ['Me Myself', 'Bob Smith']);
  // Still gone on later heartbeats, although she was seen earlier in the call.
  await w.message(1, { kind: 'state', state: tabState({ participants: ['Me Myself'], left: ['jane doe'], limitedView: false }), changed: true });
  assert.deepEqual(w.meetings().at(-1).participants, ['Me Myself', 'Bob Smith']);
  // The page shows her again (the content script dropped its mark).
  await w.message(1, { kind: 'state', state: tabState({ participants: ['Me Myself', 'Jane Doe'], limitedView: false }), changed: true });
  assert.deepEqual(w.meetings().at(-1).participants, ['Me Myself', 'Bob Smith', 'Jane Doe']);
});

test('limitedView is false on every heartbeat of a state that does not set it, and a flip posts at once', async () => {
  const w = startWorker();
  const teams = { platform: 'teams', url: 'https://teams.microsoft.com/v2/', title: 'Call', inMeeting: true, participants: ['Ann'], activeSpeakers: [], selfName: 'Ann' };
  await w.message(3, { kind: 'state', state: teams, changed: true });
  assert.equal(w.meetings().at(-1).limitedView, false);

  await w.message(1, { kind: 'state', state: tabState({ limitedView: false }), changed: true });
  const n = w.meetings().length;
  // 100 ms later and unchanged apart from the flag: not due, yet it goes out.
  await w.message(1, { kind: 'state', state: tabState({ limitedView: true }), changed: false }, 100);
  assert.equal(w.meetings().length, n + 1);
  assert.equal(w.meetings().at(-1).limitedView, true);
});
