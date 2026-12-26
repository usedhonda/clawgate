const assert = require('node:assert/strict');
const test = require('node:test');

const load = import('../hub-outbox.js');
const LEGACY = { gatewayURL: 'http://example.invalid', gatewayToken: 'legacy' };
const page = (id, more = {}) => ({ id, userInitiated: true, visitedAt: '2026-10-02T00:00:00Z', ...more });
const turn = () => new Promise((resolve) => setImmediate(resolve));

// Answers after a turn of the event loop, as chrome.storage does.
function storage() {
  const values = {};
  return {
    values,
    async get(defaults) { await turn(); return { ...defaults, ...structuredClone(values) }; },
    async set(next) { await turn(); Object.assign(values, structuredClone(next)); },
    ids: () => (values.personalHubOutbox || []).map((event) => event.external_id),
  };
}

function receipt(event, more = {}) {
  return { storage_receipt: { receipt_version: 1, source: 'chrome', external_id: event.external_id, sha256: null,
    event_id: '00000000-0000-4000-8000-000000000001', byte_length: 0, ingest_sequence: 1, ...more } };
}

test('the Hub token only travels to an encrypted or local address without extras', async () => {
  const { enqueueHubEntry, flushHubOutbox } = await load;
  const cases = {
    'https://hub.example.test': 'https://hub.example.test/v1/events',
    'https://hub.example.test:8443/': 'https://hub.example.test:8443/v1/events',
    'http://127.0.0.1:9000': 'http://127.0.0.1:9000/v1/events',
    'http://[::1]:9000': 'http://[::1]:9000/v1/events',
    'http://hub.example.test': null,
    'http://localhost.example.test': null,
    'ftp://127.0.0.1': null,
    'https://user@hub.example.test': null,
    'https://:secret@hub.example.test': null,
    'https://hub.example.test/?a=1': null,
    'https://hub.example.test/#a': null,
    'https://hub.example.test/other': null,
    'not a url': null,
  };
  for (const [personalHubURL, expected] of Object.entries(cases)) {
    const local = storage();
    await enqueueHubEntry(page('x'), local);
    const seen = [];
    const result = await flushHubOutbox({ ...LEGACY, personalHubURL, personalHubToken: 'fixture' }, local, async (url, options) => {
      seen.push([url, options.headers.Authorization, options.redirect]);
      return { ok: true, status: 200, json: async () => receipt(JSON.parse(options.body)) };
    });
    assert.deepEqual(seen, expected ? [[expected, 'Bearer fixture', 'error']] : [], personalHubURL);
    assert.deepEqual(result, expected ? { pending: 0, acked: 1 } : { pending: 1, acked: 0 }, personalHubURL);
  }
});

test('the first failure stops the pass and everything stays in order', async () => {
  const { enqueueHubEntry, flushHubOutbox } = await load;
  const personal = { personalHubURL: 'https://hub.example.test', personalHubToken: 'fixture' };
  const answer = (status, body) => async () => ({ ok: status < 300, status, json: async () => body });
  const failures = {
    offline: [personal, async () => { throw new Error('offline'); }],
    'server error': [personal, answer(500, null)],
    'accepted but not stored': [personal, async (_url, o) => ({ ok: true, status: 202, json: async () => receipt(JSON.parse(o.body)) })],
    'no receipt': [personal, answer(200, {})],
    'receipt without a sequence': [personal, async (_url, o) => ({ ok: true, status: 200, json: async () => receipt(JSON.parse(o.body), { ingest_sequence: 0 }) })],
    'legacy says no': [LEGACY, answer(200, { ok: false })],
  };
  for (const [name, [settings, post]] of Object.entries(failures)) {
    const local = storage();
    await enqueueHubEntry(page('one'), local);
    await enqueueHubEntry(page('two'), local);
    let calls = 0;
    const result = await flushHubOutbox(settings, local, (...args) => { calls += 1; return post(...args); });
    assert.equal(calls, 1, name);
    assert.deepEqual(result, { pending: 2, acked: 0 }, name);
    assert.deepEqual(local.ids(), ['chrome:one', 'chrome:two'], name);
  }
});

test('entries added at the same moment are all kept', async () => {
  const { enqueueHubEntry } = await load;
  const local = storage();
  assert.deepEqual(await Promise.all(['a', 'b', 'c'].map((id) => enqueueHubEntry(page(id), local))), [true, true, true]);
  assert.deepEqual(local.ids(), ['chrome:a', 'chrome:b', 'chrome:c']);
});

test('one pass runs at a time, and the next one starts afresh', async () => {
  const { enqueueHubEntry, flushHubOutbox } = await load;
  const local = storage();
  let calls = 0;
  const post = async (_url, options) => {
    calls += 1;
    await turn();
    return { ok: true, status: 200, json: async () => ({ ok: true, externalId: JSON.parse(options.body).external_id, status: 'created' }) };
  };
  await enqueueHubEntry(page('a'), local);
  await Promise.all([flushHubOutbox(LEGACY, local, post), flushHubOutbox(LEGACY, local, post)]);
  assert.equal(calls, 1);
  assert.deepEqual(await flushHubOutbox(LEGACY, local, post), { pending: 0, acked: 0 });
  await enqueueHubEntry(page('b'), local);
  assert.deepEqual(await flushHubOutbox(LEGACY, local, post), { pending: 0, acked: 1 });
  assert.deepEqual(await flushHubOutbox({}, local, post), { pending: null, acked: 0 });
});

test('records without an id, a time or rows are refused', async () => {
  const { enqueueHubEntry, enqueueHubThreadList, hubEventForThreadList } = await load;
  const local = storage();
  for (const bad of [null, {}, page(''), page(5), page('x', { visitedAt: 5 }), page('x', { visitedAt: 'soon' })]) {
    assert.equal(await enqueueHubEntry(bad, local), false);
  }
  const capturedAt = '2026-10-04T03:00:00Z';
  for (const bad of [null, { capturedAt }, { rows: [] }, { rows: [], capturedAt: 'soon' }]) {
    assert.equal(await enqueueHubThreadList(bad, local), false);
  }
  assert.deepEqual(local.values, {});
  const { list } = hubEventForThreadList({ capturedAt, rows: [{ threadId: '1' }, { threadId: '2', name: 'n', isGroup: true, unread: true, lastActivityLabel: '5分' }] }).metadata;
  assert.deepEqual(list, { capturedAt, captureScope: 'visible_window', folders: [], threads: [
    { threadId: 'messenger:1', name: '', isGroup: false, unread: false, previewText: '', lastActivityLabel: '' },
    { threadId: 'messenger:2', name: 'n', isGroup: true, unread: true, previewText: '', lastActivityLabel: '5分' }] });
});

test('an oversized sidebar keeps its leading rows and drops no more than it must', async () => {
  const { hubEventForThreadList } = await load;
  const rows = Array.from({ length: 2000 }, (_, i) => ({ threadId: String(i), name: 'n'.repeat(200) }));
  const { list } = hubEventForThreadList({ capturedAt: '2026-10-04T03:00:00Z', rows }).metadata;
  const size = JSON.stringify(list).length;
  assert.ok(size <= 200 * 1024 && size > 170 * 1024, `kept ${size} characters`);
  assert.deepEqual(list.threads.map((t) => t.threadId), rows.slice(0, list.threads.length).map((r) => `messenger:${r.threadId}`));
});
