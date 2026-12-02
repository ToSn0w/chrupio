/*
 * Chrupio extension token: pure logic, no chrome APIs.
 * Loaded by background.js via importScripts() and by Node tests via require().
 *
 * The app refuses POSTs that carry only the extension's Origin header, which any local program can
 * forge. Every POST also carries a token that Chrome's native messaging host (com.chrupio.host, the
 * app's bundled chrupio-mcp) hands to this extension only.
 */
(function (root) {
  'use strict';

  // Each request to the host starts a program; a missing host or a refused token is not retried per heartbeat.
  const HOST_RETRY_MS = 15000;

  /**
   * deps.requestToken(): Promise of the host's reply ({ok:true, token}); rejects when the host is missing.
   * deps.load(): Promise<string|null>, deps.save(token): Promise: the copy kept for the browser session.
   * deps.now(): milliseconds.
   *
   * state(): 'unknown' before the first POST, 'ok' once the app accepted the token,
   * 'no-host' when the host gave no token (the app never ran, or is too old to install the host),
   * 'rejected' when the app refused the host's token.
   */
  function createAuth(deps) {
    let token = null;
    let loading = null;
    let pending = null;
    let nextHostAt = 0;
    let state = 'unknown';

    /** A token from the host, or null when it gave none or was asked too recently. */
    function fromHost() {
      if (pending) return pending;
      const now = deps.now();
      if (now < nextHostAt) return Promise.resolve(null);
      nextHostAt = now + HOST_RETRY_MS;
      pending = Promise.resolve()
        .then(() => deps.requestToken())
        .then(
          (reply) => (reply && reply.ok === true && typeof reply.token === 'string' && reply.token ? reply.token : null),
          () => null
        )
        .then((fresh) => {
          pending = null;
          if (!fresh) {
            state = 'no-host';
            return null;
          }
          token = fresh;
          if (state === 'no-host') state = 'unknown';
          return Promise.resolve(deps.save(fresh)).then(() => fresh, () => fresh);
        });
      return pending;
    }

    /** The session copy, read once. Every caller waits for the same read, so none sees "no token" while it runs. */
    function fromSession() {
      if (!loading) {
        loading = Promise.resolve()
          .then(() => deps.load())
          .then(
            (stored) => {
              // A token the host gave meanwhile is the newer one.
              if (!token && typeof stored === 'string' && stored) token = stored;
            },
            () => {
              /* no stored copy */
            }
          );
      }
      return loading;
    }

    async function current() {
      if (token) return token;
      await fromSession();
      if (token) return token;
      return fromHost();
    }

    /**
     * Runs doFetch(token) and returns its response. On a 401 asks the host once for a new token and, when
     * it differs, tries once more. Returns null without calling doFetch when there is no token to send.
     */
    async function send(doFetch) {
      const first = await current();
      if (!first) return null;
      let res = await doFetch(first);
      if (res.status !== 401) {
        state = 'ok';
        return res;
      }
      // Another request may have fetched a newer token while this one was in flight: try that before the host.
      const fresh = token && token !== first ? token : await fromHost();
      if (!fresh || fresh === first) {
        if (state !== 'no-host') state = 'rejected';
        return res;
      }
      res = await doFetch(fresh);
      state = res.status === 401 ? 'rejected' : 'ok';
      return res;
    }

    return { send, state: () => state };
  }

  const api = { HOST_RETRY_MS, createAuth };
  root.ChrupioAuth = api;
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
})(typeof globalThis !== 'undefined' ? globalThis : this);
