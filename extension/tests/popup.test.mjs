import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';

const require = createRequire(import.meta.url);
const P = require('../lib/policy.js');
const popupSource = readFileSync(new URL('../popup.js', import.meta.url), 'utf8');

test('connected needs an accepted token, never /health alone', () => {
  assert.equal(P.connectionState(null, 'ok', true), 'checking');
  assert.equal(P.connectionState('ok', 'unknown', false), 'checking');
  assert.equal(P.connectionState('ok', 'unknown', true), 'checking');
  assert.equal(P.connectionState('ok', 'ok', false), 'checking', 'an old "ok" is checked again first');
  assert.equal(P.connectionState('ok', 'ok', true), 'connected');
  assert.equal(P.connectionState('ok', 'rejected', false), 'rejected');
  assert.equal(P.connectionState('ok', 'rejected', true), 'rejected');
  assert.equal(P.connectionState('ok', 'no-host', false), 'no-host');
  assert.equal(P.connectionState('down', 'no-host', false), 'no-host');
  assert.equal(P.connectionState('down', 'ok', false), 'down');
  assert.equal(P.connectionState('down', 'rejected', false), 'down');
  assert.equal(P.connectionState('refused', 'ok', true), 'refused');
});

test('every state has its text', () => {
  assert.equal(P.CONNECTION_TEXT.connected, 'Connected to Chrupio');
  assert.equal(P.CONNECTION_TEXT.down, 'Chrupio app not running');
  assert.equal(P.CONNECTION_TEXT['no-host'], 'Open Chrupio once, then reload this extension');
  assert.match(P.CONNECTION_TEXT.rejected, /did not accept this extension/);
  assert.match(P.CONNECTION_TEXT.refused, /refused this extension/);
  assert.equal(P.CONNECTION_TEXT.checking, 'Checking app…');
});

/**
 * Runs popup.js against a fake page, app and worker. `health`: what GET /health answers ('ok', 'refused',
 * 'down'). `worker(kind)`: the worker's reply to getStatus / checkAuth.
 */
async function openPopup({ health, worker }) {
  const nodes = {};
  const node = (id) => (nodes[id] ||= { id, className: '', textContent: '', replaceChildren() {}, append() {} });
  const asked = [];
  const context = {
    globalThis: null,
    ChrupioPolicy: P,
    AbortSignal,
    Date,
    setInterval: () => 0,
    document: {
      getElementById: node,
      createElement: () => ({ setAttribute() {}, append() {}, textContent: '' })
    },
    fetch: async () => {
      if (health === 'down') throw new TypeError('Failed to fetch');
      return health === 'ok'
        ? { status: 200, json: async () => ({ ok: true, app: 'Chrupio' }) }
        : { status: 403, json: async () => ({ ok: false }) };
    },
    chrome: {
      runtime: {
        getManifest: () => ({ version: '1.1.0' }),
        sendMessage: async (msg) => {
          asked.push(msg.kind);
          return worker(msg.kind);
        }
      },
      tabs: { query: async () => [] }
    }
  };
  context.globalThis = context;
  vm.createContext(context);
  vm.runInContext(popupSource, context);
  const settle = async () => {
    for (let i = 0; i < 20; i++) await new Promise((resolve) => setImmediate(resolve));
  };
  await settle();
  return { conn: () => node('conn').textContent, dot: () => node('dot').className, asked, context, settle };
}

test('popup: the app answers /health but refuses the token: not shown as connected', async () => {
  const popup = await openPopup({
    health: 'ok',
    worker: (kind) => ({ tabs: [], auth: 'rejected', accepted: kind === 'checkAuth' ? false : undefined })
  });
  assert.ok(popup.asked.includes('checkAuth'));
  assert.equal(popup.conn(), 'Chrupio did not accept this extension: quit and reopen Chrupio');
  assert.doesNotMatch(popup.dot(), /\bok\b/);
});

test('popup: /health ok and a worker that has not sent anything yet stays on "Checking app…"', async () => {
  const popup = await openPopup({ health: 'ok', worker: () => ({ tabs: [], auth: 'unknown', accepted: false }) });
  assert.equal(popup.conn(), 'Checking app…');
  assert.doesNotMatch(popup.dot(), /\bok\b/);
});

test('popup: an old "ok" from the worker is not enough until this popup\'s check is accepted', async () => {
  let release;
  const gate = new Promise((resolve) => { release = resolve; });
  const popup = await openPopup({
    health: 'ok',
    worker: async (kind) => {
      if (kind === 'checkAuth') await gate;
      return { tabs: [], auth: 'ok', accepted: kind === 'checkAuth' ? true : undefined };
    }
  });
  assert.equal(popup.conn(), 'Checking app…');
  release();
  await popup.settle();
  assert.equal(popup.conn(), 'Connected to Chrupio');
  assert.equal(popup.dot(), 'dot ok');
});

test('popup: no native host shows the "open Chrupio once" advice, also while the app is running', async () => {
  const popup = await openPopup({ health: 'ok', worker: () => ({ tabs: [], auth: 'no-host', accepted: false }) });
  assert.equal(popup.conn(), 'Open Chrupio once, then reload this extension');
});

test('popup: a refused /health asks for a reload and does not ask the worker to check', async () => {
  const popup = await openPopup({ health: 'refused', worker: () => ({ tabs: [], auth: 'ok' }) });
  assert.equal(popup.conn(), 'Chrupio refused this extension: reload it in chrome://extensions');
  assert.ok(!popup.asked.includes('checkAuth'));
});

test('popup: one missed /health keeps "Checking app…"; the second says the app is not running', async () => {
  const popup = await openPopup({ health: 'down', worker: () => ({ tabs: [], auth: 'ok' }) });
  assert.equal(popup.conn(), 'Checking app…');
  await popup.context.checkHealth();
  assert.equal(popup.conn(), 'Chrupio app not running');
  assert.ok(!popup.asked.includes('checkAuth'));
});

test('the popup loads the shared logic and the worker answers checkAuth with an authorized hello', () => {
  const html = readFileSync(new URL('../popup.html', import.meta.url), 'utf8');
  assert.ok(html.indexOf('lib/policy.js') > 0 && html.indexOf('lib/policy.js') < html.indexOf('"popup.js"'));
  const worker = readFileSync(new URL('../background.js', import.meta.url), 'utf8');
  assert.match(worker, /msg\.kind === 'checkAuth'/);
  assert.match(worker, /post\(\{\}, true, HELLO_URL\)/);
});
