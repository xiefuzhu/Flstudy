import assert from 'node:assert/strict';
import { mkdtemp, rm, stat, unlink } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import test from 'node:test';

import { createAccount, issuePairingCode, pairDevice, sha256 } from '../src/auth.mjs';
import { loadConfig } from '../src/config.mjs';
import { createPool } from '../src/db.mjs';
import { createApp } from '../src/index.mjs';
import { api, openEvents, startPostgres } from './helpers.mjs';

test('指定账号分享冻结选择、隔离学习记录并幂等接收独立副本', async (t) => {
  const db = await startPostgres();
  let app;
  let storage;
  let events;
  t.after(async () => {
    try {
      await events?.close();
      await app?.close();
    } finally {
      await db.stop();
      db.cleanup();
      if (storage) await rm(storage, { recursive: true, force: true });
    }
  });
  storage = await mkdtemp(path.join(tmpdir(), 'flstudy-shares-'));
  const pool = createPool(db.url);
  const clock = new Date('2027-01-01T00:00:00Z');
  const config = { ...loadConfig({}), databaseUrl: db.url, libraryDir: storage };
  app = await createApp({ config, pool, now: () => clock, scheduler: false, log: () => {} });
  await new Promise((resolve) => app.server.listen(0, '127.0.0.1', resolve));
  const base = `http://127.0.0.1:${app.server.address().port}`;
  async function device(id) {
    await createAccount(pool, id, id);
    const { code } = await issuePairingCode(pool, id, 10, clock);
    return (await pairDevice(pool, code, 'test', clock)).token;
  }
  const a = await device('alpha');
  const b = await device('beta');
  const post = (endpoint, body, token = a) => api(base, 'POST', `/v1/${endpoint}`, { token, body });
  const get = (endpoint, token = b) => api(base, 'GET', `/v1/${endpoint}`, { token });
  const blob = (sha, token, options = {}) => fetch(`${base}/v1/library/blob/${sha}`, {
    ...options, headers: { authorization: `Bearer ${token}` },
  });
  async function upload(id, relativePath, content, token = a) {
    const sha = sha256(content);
    const response = await blob(sha, token, { method: 'PUT', body: content });
    assert.equal(response.status, 200, await response.text());
    return { id, path: relativePath, sha256: sha, size: Buffer.byteLength(content) };
  }
  const docText = `# 正文
![图](../assets/%E5%9B%BE.png)
[附件][handout]
[未选文章](two.md)
[handout]: ../assets/handout.pdf
[unused]: ../assets/private.pdf
\`[示例](../assets/private.pdf)\`
\`\`\`md
![示例](../assets/private.pdf)
\`\`\``;
  const [doc, image, handout, other, third, secret] = await Promise.all([
    upload('doc-one', 'docs/one.md', docText), upload('image', 'assets/图.png', 'image bytes'),
    upload('handout', 'assets/handout.pdf', 'pdf bytes'), upload('doc-two', 'docs/two.md', 'private two'),
    upload('doc-three', 'docs/three.md', 'private three'), upload('secret', 'assets/private.pdf', 'private attachment'),
  ]);
  const firstCommit = { op_id: 'files-v1', library_id: 'reading', base_version: 0, name: '读书',
    upserts: [doc, image, handout, other, third, secret], deletes: [] };
  assert.equal((await post('library/commit', firstCommit)).status, 200);
  const recipientFile = await upload('beta-doc', 'private.md', 'beta-only', b);
  assert.equal((await post('library/commit', { ...firstCommit, upserts: [recipientFile] }, b)).status, 200);

  const references = ['reading/docs/one.md#章节', 'reading/docs/two.md', 'reading/docs/three.md'];
  const plan = { id: 'route-a', title: '冻结路线', source_md: '# 冻结路线', is_sample: 0, imported_at: clock.getTime(),
    progress: 'private-progress', parsed_json: JSON.stringify({ title: '冻结路线', private: 'private-plan', days: [{
      day: 1, taskId: 'day1', stableKey: 'stable-day', phase: '阶段', title: '任务', description: '描述', acceptance: '验收', references,
      todos: [{ id: 'todo1', title: '阅读', minutes: 10, category: 'reading', done: true }], reviewLog: 'private-review',
    }] }) };
  const upsert = (entity, id, payload, baseVersion = 0, opId = `${entity}-${id}`) => ({
    op_id: opId, entity, record_id: id, payload, kind: 'upsert', base_version: baseVersion,
  });
  async function push(ops, token = a) {
    const response = await post('sync/push', { ops }, token);
    assert.equal(response.status, 200);
    assert.ok(response.body.results.every((result) => result.status === 'ok'));
  }
  await push([
    upsert('plan_version', 'route-a', plan),
    upsert('plan_state', 'current', { version_id: 'route-a', start_day_key: 20270101 }),
    upsert('review_log', 'review-one', { id: 'review-one', content: 'sender review' }),
    upsert('code_submission', 'submission-one', { id: 'submission-one', code: 'sender submission' }),
  ]);
  await push([upsert('plan_state', 'current', { version_id: 'beta-route', start_day_key: 20261201 })], b);
  const selection = { recipient_id: 'beta', route_version_id: 'route-a',
    selected_documents: [{ library_id: 'reading', file_ids: [doc.id] }] };
  assert.equal((await post('shares/preview', selection, null)).status, 401);
  assert.equal((await post('shares/preview', { ...selection, recipient_id: 'missing' })).status, 404);
  assert.equal((await post('shares/preview', { ...selection, recipient_id: 'alpha' })).status, 400);
  assert.equal((await post('shares/preview', { ...selection, selected_documents: [{ library_id: 'reading', file_ids: [recipientFile.id] }] })).status, 404);
  assert.equal((await post('shares/preview', { ...selection, selected_documents: [{ library_id: 'reading', file_ids: [image.id] }] })).status, 400);
  assert.equal((await post('shares/preview', { ...selection, selected_documents: [{ library_id: '../beta', file_ids: [recipientFile.id] }] })).status, 400);
  const { body: preview, status: previewStatus } = await post('shares/preview', selection);
  assert.equal(previewStatus, 200, JSON.stringify(preview));
  assert.deepEqual(preview.libraries[0].files, [
    { ...doc, kind: 'document' }, { ...handout, kind: 'attachment' }, { ...image, kind: 'attachment' },
  ]);
  assert.ok(preview.total_bytes > doc.size + image.size + handout.size);
  assert.deepEqual(preview.route.references.map((ref) => [ref.status, ref.source_file_id]), [
    ['selected', doc.id], ['available', other.id], ['available', third.id],
  ]);
  assert.equal((await post('shares/invite', { ...selection, op_id: 'stale', preview_token: 'a'.repeat(64) })).body.code, 'share_preview_changed');
  assert.equal((await post('shares/invite', { ...selection, op_id: 'no-preview' })).status, 400);
  assert.deepEqual((await get('shares/inbox')).body, { invites: [], next_before: null });
  events = openEvents(base, b);
  assert.ok(await events.wait((event) => event.event === 'hello'));

  const request = { ...selection, op_id: 'send-once', preview_token: preview.preview_token,
    content: { plan_state: 'injected', files: [secret] } };
  const [sent, duplicate] = await Promise.all([post('shares/invite', request), post('shares/invite', request)]);
  assert.equal(sent.status, 200, JSON.stringify(sent.body));
  assert.deepEqual(duplicate, sent);
  const { invite_id: inviteId, seq: inviteSeq } = sent.body;
  assert.ok(await events.wait((event) => event.event === 'change' && event.data.seq === inviteSeq));
  assert.equal((await post('shares/invite', { ...request, file_ids: [other.id], library_id: 'reading' })).body.code, 'op_id_reused');
  assert.deepEqual((await get('shares/inbox', a)).body.invites, []);
  assert.equal((await get('shares/inbox', null)).status, 401);
  assert.equal((await post('shares/accept', { invite_id: inviteId }, a)).status, 404);
  assert.equal((await blob(doc.sha256, b)).status, 404);
  const pending = (await get('shares/inbox')).body.invites[0];
  assert.equal(pending.invite_id, inviteId);
  assert.equal(pending.status, 'pending');
  assert.equal(pending.result, null);
  assert.equal(pending.route.content, undefined);
  assert.deepEqual(pending.route.references.map((ref) => [ref.status, ref.source_file_id]), [
    ['selected', doc.id], ['not_shared', null], ['not_shared', null],
  ]);

  assert.equal((await post('library/commit', { ...firstCommit, op_id: 'delete-originals', base_version: 1,
    upserts: [], deletes: [doc.id, image.id, handout.id] })).status, 200);
  await push([upsert('plan_version', 'route-a', { ...plan, source_md: '# 发送后编辑' }, 1, 'rewrite-route')]);
  await assert.rejects(pool.query('DELETE FROM library_blobs WHERE account_id=$1 AND sha256=$2', ['alpha', doc.sha256]), { code: '23503' });
  assert.deepEqual(await post('shares/invite', request), sent);

  // 模拟接收方卷发布成功、数据库事务随后失败，重试须复用文件并完整发布一次。
  await pool.query(`CREATE FUNCTION test_share_failure() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN RAISE EXCEPTION 'test rollback'; END $$;
    CREATE TRIGGER test_share_failure BEFORE INSERT ON libraries FOR EACH ROW
    WHEN (NEW.account_id = 'beta') EXECUTE FUNCTION test_share_failure()`);
  assert.equal((await post('shares/accept', { invite_id: inviteId }, b)).status, 500);
  assert.ok((await stat(path.join(storage, sha256('beta'), doc.sha256))).isFile());
  assert.equal((await blob(doc.sha256, b)).status, 404);
  assert.equal((await get('shares/inbox')).body.invites[0].status, 'pending');
  await pool.query('DROP TRIGGER test_share_failure ON libraries');

  const [accepted, acceptedAgain] = await Promise.all([
    post('shares/accept', { invite_id: inviteId }, b), post('shares/accept', { invite_id: inviteId }, b),
  ]);
  assert.equal(accepted.status, 200, JSON.stringify(accepted.body));
  assert.deepEqual(acceptedAgain, accepted);
  assert.ok(await events.wait((event) => event.event === 'change' && event.data.seq === accepted.body.seq));
  const { libraries: [copy], route } = accepted.body;
  assert.notEqual(copy.library_id, 'reading');
  assert.notEqual(route.route_version_id, 'route-a');
  assert.deepEqual(route.references.map((ref) => ref.status), ['shared', 'not_shared', 'not_shared']);
  const copyDoc = copy.files.find((f) => f.source_file_id === doc.id);
  assert.notEqual(copyDoc.file_id, doc.id);
  assert.deepEqual(route.references[0], { reference: references[0], anchor: '章节', status: 'shared',
    library_id: copy.library_id, file_id: copyDoc.file_id, path: doc.path });
  assert.deepEqual((await get('shares/inbox')).body.invites[0].result, accepted.body);
  assert.deepEqual((await get(`shares/inbox?before=${inviteSeq}`)).body.invites, []);

  for (const file of [doc, handout, image]) {
    await pool.query('DELETE FROM library_blobs WHERE account_id=$1 AND sha256=$2', ['alpha', file.sha256]);
    await unlink(path.join(storage, sha256('alpha'), file.sha256));
    assert.equal((await blob(file.sha256, a)).status, 404);
    assert.equal((await blob(file.sha256, b)).status, 200);
  }
  assert.equal(await (await blob(doc.sha256, b)).text(), docText);
  assert.equal(await (await blob(image.sha256, b)).text(), 'image bytes');
  assert.equal(await (await blob(handout.sha256, b)).text(), 'pdf bytes');
  for (const file of [other, third, secret]) assert.equal((await blob(file.sha256, b)).status, 404);
  assert.equal((await get(`library/manifest?library_id=${copy.library_id}`, a)).status, 404);
  assert.equal((await get(`library/manifest?library_id=${copy.library_id}`)).body.files.length, 3);
  const changes = (await get(`library/pull?since=${inviteSeq}`)).body.changes;
  assert.deepEqual(changes.map((change) => [change.library_id, change.kind, change.upserts.length]), [[copy.library_id, 'commit', 3]]);
  const learning = (await get('sync/pull')).body.changes;
  assert.deepEqual(learning.map((change) => change.entity), ['plan_state', 'plan_version']);
  assert.equal(learning[0].data.version_id, 'beta-route');
  assert.equal(learning[1].data.id, route.route_version_id);
  assert.equal(learning[1].data.source_md, plan.source_md);
  assert.equal(learning[1].data.progress, undefined);
  const parsed = JSON.parse(learning[1].data.parsed_json);
  assert.equal(parsed.private, undefined);
  assert.equal(parsed.days[0].reviewLog, undefined);
  assert.equal(parsed.days[0].stableKey, 'stable-day');
  assert.equal(parsed.days[0].todos[0].done, undefined);
  assert.deepEqual(parsed.days[0].references, references);

  const docsOnly = { recipient_id: 'beta', library_id: 'reading', file_ids: [other.id] };
  const docsPreview = await post('shares/preview', docsOnly);
  assert.equal(docsPreview.status, 200);
  assert.equal(docsPreview.body.route, null);
  assert.equal(docsPreview.body.total_bytes, other.size);
  const docsInvite = await post('shares/invite', { ...docsOnly, op_id: 'docs-only', preview_token: docsPreview.body.preview_token });
  assert.equal(docsInvite.status, 200);
  const page = (await get('shares/inbox?limit=1')).body;
  assert.equal(page.invites[0].route, null);
  assert.equal(page.next_before, docsInvite.body.seq);

  const routeOnly = { recipient_id: 'beta', route_version_id: 'route-a' };
  const routePreview = await post('shares/preview', routeOnly);
  assert.equal(routePreview.status, 200);
  assert.deepEqual(routePreview.body.libraries, []);
  const routeRequest = { ...routeOnly, op_id: 'route-only', preview_token: routePreview.body.preview_token };
  await push([upsert('plan_version', 'route-a', { ...plan, source_md: '# 需要重新预览' }, 2, 'rewrite-route-again')]);
  assert.equal((await post('shares/invite', routeRequest)).body.code, 'share_preview_changed');
  const refreshed = await post('shares/preview', routeOnly);
  const routeInvite = await post('shares/invite', { ...routeRequest, preview_token: refreshed.body.preview_token });
  assert.equal(routeInvite.status, 200);
  const routeAccepted = await post('shares/accept', { invite_id: routeInvite.body.invite_id }, b);
  assert.equal(routeAccepted.status, 200);
  assert.deepEqual(routeAccepted.body.libraries, []);
  assert.ok(routeAccepted.body.route.references.every((ref) => ref.status === 'not_shared' && ref.file_id === null));
});
