import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { readFileSync } from 'node:fs';

const require = createRequire(import.meta.url);
const { createAuth, HOST_RETRY_MS } = require('../lib/auth.js');

/** A fake host, session storage, clock and app. `host` is a token, null ({ok:false}) or an Error (host missing). */
function setup({ host = 'tok-1', stored = null, accepts = ['tok-1'] } = {}) {
  const t = { host, stored, accepts, now: 0, hostCalls: 0, sent: [], saved: [] };
  t.auth = createAuth({
    requestToken: async () => {
      t.hostCalls++;
      if (t.host instanceof Error) throw t.host;
      return t.host ? { ok: true, token: t.host } : { ok: false };
    },
    load: async () => t.stored,
    save: async (token) => {
      t.saved.push(token);
      t.stored = token;
    },
    now: () => t.now
  });
  // What background.js passes: a fetch that puts the token in the Authorization header.
  t.post = () =>
    t.auth.send(async (token) => {
      t.sent.push('Bearer ' + token);
      return { status: t.accepts.includes(token) ? 200 : 401, ok: t.accepts.includes(token) };
    });
  return t;
}

test('first POST gets the token from the host, caches it and sends it', async () => {
  const t = setup();
  assert.equal(t.auth.state(), 'unknown');
  const res = await t.post();
  assert.equal(res.status, 200);
  assert.deepEqual(t.sent, ['Bearer tok-1']);
  assert.deepEqual(t.saved, ['tok-1']);
  assert.equal(t.auth.state(), 'ok');
  await t.post();
  await t.post();
  assert.equal(t.hostCalls, 1, 'later POSTs reuse the token');
  assert.equal(t.sent.length, 3);
});

test('a restarted worker uses the session copy without asking the host', async () => {
  const t = setup({ stored: 'tok-1' });
  assert.equal((await t.post()).status, 200);
  assert.equal(t.hostCalls, 0);
  assert.deepEqual(t.saved, []);
});

test('on a 401 the token is fetched again once and the POST retried once', async () => {
  const t = setup({ stored: 'old', host: 'tok-2', accepts: ['tok-2'] });
  const res = await t.post();
  assert.equal(res.status, 200);
  assert.deepEqual(t.sent, ['Bearer old', 'Bearer tok-2']);
  assert.equal(t.hostCalls, 1);
  assert.equal(t.stored, 'tok-2');
  assert.equal(t.auth.state(), 'ok');
  await t.post();
  assert.deepEqual(t.sent.slice(2), ['Bearer tok-2']);
});

test('a token the app keeps refusing is not retried in a loop', async () => {
  const t = setup({ host: 'tok-1', accepts: [] });
  const res = await t.post();
  assert.equal(res.status, 401);
  assert.deepEqual(t.sent, ['Bearer tok-1'], 'the host has no newer token, so no second POST');
  assert.equal(t.auth.state(), 'rejected');
  t.now = HOST_RETRY_MS;
  assert.equal((await t.post()).status, 401);
  assert.equal(t.hostCalls, 2);
  assert.equal(t.sent.length, 2, 'same token again: still one POST per call');

  const stale = setup({ stored: 'old', host: 'tok-2', accepts: [] });
  assert.equal((await stale.post()).status, 401);
  assert.deepEqual(stale.sent, ['Bearer old', 'Bearer tok-2'], 'retried once, not more');
  assert.equal(stale.auth.state(), 'rejected');
});

test('a missing host sends nothing, reports no-host and is asked again only after a pause', async () => {
  const t = setup({ host: new Error('Specified native messaging host not found.') });
  assert.equal(await t.post(), null);
  assert.deepEqual(t.sent, []);
  assert.equal(t.auth.state(), 'no-host');
  for (let i = 0; i < 5; i++) assert.equal(await t.post(), null);
  assert.equal(t.hostCalls, 1, 'not one host start per heartbeat');

  // The user opens Chrupio: the host is installed and the next try after the pause works.
  t.host = 'tok-1';
  t.now = HOST_RETRY_MS - 1;
  assert.equal(await t.post(), null);
  t.now = HOST_RETRY_MS;
  assert.equal((await t.post()).status, 200);
  assert.equal(t.auth.state(), 'ok');
});

test('a host that answers {ok:false} (the app never ran) counts as no token', async () => {
  const t = setup({ host: null });
  assert.equal(await t.post(), null);
  assert.equal(t.auth.state(), 'no-host');
  assert.deepEqual(t.saved, []);
});

test('concurrent POSTs share one request to the host', async () => {
  const t = setup();
  const results = await Promise.all([t.post(), t.post(), t.post()]);
  assert.deepEqual(results.map((r) => r.status), [200, 200, 200]);
  assert.equal(t.hostCalls, 1);
});

test('concurrent POSTs while the session copy is still being read all use it and never ask the host', async () => {
  // A restarted worker: the top-level hello and the alarm's hello overlap before storage has answered.
  let release;
  const gate = new Promise((resolve) => { release = resolve; });
  const t = { hostCalls: 0, loads: 0, sent: [] };
  const auth = createAuth({
    requestToken: async () => {
      t.hostCalls++;
      return { ok: true, token: 'from-host' };
    },
    load: () => {
      t.loads++;
      return gate.then(() => 'tok-1');
    },
    save: async () => {},
    now: () => 0
  });
  const post = () =>
    auth.send(async (token) => {
      t.sent.push(token);
      return { status: 200, ok: true };
    });
  const all = Promise.all([post(), post(), post()]);
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(t.hostCalls, 0, 'nobody asks the host while the stored token is loading');
  release();
  await all;
  assert.deepEqual(t.sent, ['tok-1', 'tok-1', 'tok-1']);
  assert.equal(t.hostCalls, 0);
  assert.equal(t.loads, 1, 'the session copy is read once');
});

test('concurrent POSTs with a stale session copy share one host call', async () => {
  let release;
  const gate = new Promise((resolve) => { release = resolve; });
  let hostCalls = 0;
  const auth = createAuth({
    requestToken: async () => {
      hostCalls++;
      await gate;
      return { ok: true, token: 'tok-2' };
    },
    load: async () => 'old',
    save: async () => {},
    now: () => 0
  });
  const sent = [];
  const post = () =>
    auth.send(async (token) => {
      sent.push(token);
      return { status: token === 'tok-2' ? 200 : 401, ok: token === 'tok-2' };
    });
  const all = Promise.all([post(), post(), post()]);
  for (let i = 0; i < 5; i++) await new Promise((resolve) => setImmediate(resolve));
  assert.equal(hostCalls, 1, 'three 401s, one request to the host');
  release();
  const results = await all;
  assert.deepEqual(results.map((r) => r.status), [200, 200, 200]);
  assert.equal(hostCalls, 1);
  assert.deepEqual(sent, ['old', 'old', 'old', 'tok-2', 'tok-2', 'tok-2']);
  assert.equal(auth.state(), 'ok');
});

test('a 401 on an old token uses the newer token another request already fetched, without the host', async () => {
  // POST A is in flight with the old token; meanwhile POST B got a 401, asked the host and stored tok-2.
  const t = setup({ stored: 'old', host: 'tok-2', accepts: ['tok-2'] });
  let releaseA;
  const gateA = new Promise((resolve) => { releaseA = resolve; });
  const sent = [];
  const slow = t.auth.send(async (token) => {
    sent.push(token);
    if (token === 'old') await gateA;
    return { status: token === 'tok-2' ? 200 : 401 };
  });
  for (let i = 0; i < 5; i++) await new Promise((resolve) => setImmediate(resolve));
  assert.equal((await t.post()).status, 200);
  assert.equal(t.hostCalls, 1);
  releaseA();
  assert.equal((await slow).status, 200);
  assert.deepEqual(sent, ['old', 'tok-2']);
  assert.equal(t.hostCalls, 1, 'the host is not started a second time (and its 15 s pause does not fail this POST)');
});

test('a network error from the POST reaches the caller and leaves the token in place', async () => {
  const t = setup();
  await t.post();
  await assert.rejects(t.auth.send(async () => { throw new TypeError('Failed to fetch'); }));
  assert.equal((await t.post()).status, 200);
  assert.equal(t.hostCalls, 1);
});

test('the manifest asks for native messaging and the worker sends the token', () => {
  const manifest = JSON.parse(readFileSync(new URL('../manifest.json', import.meta.url), 'utf8'));
  assert.ok(manifest.permissions.includes('nativeMessaging'));
  assert.equal(manifest.version, '1.1.2');
  const worker = readFileSync(new URL('../background.js', import.meta.url), 'utf8');
  assert.match(worker, /importScripts\('lib\/policy\.js', 'lib\/auth\.js'\)/);
  assert.match(worker, /sendNativeMessage\(NATIVE_HOST, \{ kind: 'token' \}\)/);
  assert.match(worker, /Authorization: 'Bearer ' \+ token/);
  assert.equal((worker.match(/\bfetch\(/g) || []).length, 1, 'every POST goes through the one authorized fetch');
});
