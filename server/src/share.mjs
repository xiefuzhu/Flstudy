// 指定账号分享。邀请固定路线及文件版本，接收时发布账号独立副本。
import { randomUUID } from 'node:crypto';
import { link, lstat, mkdir, readFile } from 'node:fs/promises';
import path from 'node:path';

import { sha256 } from './auth.mjs';
import { getRecord, nextSeq, withTx, writeRecord } from './db.mjs';
import { isLibraryPath } from './library_sync.mjs';
import { AccountScheduler, blobMaintenance, mapLimited } from './task_scheduler.mjs';

const MAX_FILES = 2000;
const MAX_MARKDOWN_BYTES = 16 * 1024 * 1024;
const ID = /^[A-Za-z0-9][A-Za-z0-9_-]{0,119}$/u;
const ACCOUNT = /^[a-z0-9][a-z0-9_-]{0,31}$/u;
const SHA = /^[0-9a-f]{64}$/u;
const invalidText = /[\p{Cc}\p{Cs}]/u;
const isId = (id) => typeof id === 'string' && ID.test(id) && !invalidText.test(id);
const isHash = (sha) => typeof sha === 'string' && sha.length === 64 && SHA.test(sha);
const isObject = (obj) => obj !== null && typeof obj === 'object' && !Array.isArray(obj);
const pathKey = (p) => p.toLowerCase().normalize('NFC');
const isDocument = (p) => /\.md$/iu.test(p);

export class ShareError extends Error {
  constructor(message, status = 400, code = 'invalid_share') {
    super(message);
    Object.assign(this, { status, code });
  }
}

function parseSelection(input, sender) {
  if (!isObject(input) || typeof input.recipient_id !== 'string' || !ACCOUNT.test(input.recipient_id) ||
    invalidText.test(input.recipient_id) || input.recipient_id === sender) {
    throw new ShareError('请填写另一位账号的有效 ID');
  }
  const { recipient_id, library_id, file_ids, route_version_id } = input;
  if (route_version_id !== undefined && (typeof route_version_id !== 'string' ||
    route_version_id.length < 1 || route_version_id.length > 200 || invalidText.test(route_version_id))) {
    throw new ShareError('route_version_id 无效');
  }
  const groups = input.selected_documents === undefined ? [] : input.selected_documents;
  if (!Array.isArray(groups) || groups.length > MAX_FILES) throw new ShareError('selected_documents 无效');
  const byLibrary = new Map();
  let count = 0;
  for (const group of library_id === undefined && file_ids === undefined ? groups : [...groups, { library_id, file_ids }]) {
    if (!isObject(group) || !isId(group.library_id) || !Array.isArray(group.file_ids) || !group.file_ids.length) {
      throw new ShareError('请为每个知识库指定文件 ID 列表');
    }
    count += group.file_ids.length;
    if (count > MAX_FILES) throw new ShareError('选中文件过多', 413, 'too_many_files');
    if (!group.file_ids.every(isId)) throw new ShareError('文件 ID 无效');
    const ids = byLibrary.get(group.library_id) ?? new Set();
    for (const id of group.file_ids) ids.add(id);
    byLibrary.set(group.library_id, ids);
  }
  if (!byLibrary.size && route_version_id === undefined) throw new ShareError('请选择要分享的文章或路线');
  return {
    recipient_id, route_version_id,
    documents: [...byLibrary.keys()].sort().map((id) => ({ library_id: id, file_ids: [...byLibrary.get(id)].sort() })),
  };
}

// 仅保留路线导入器定义的内容字段，清除解析结果里额外的私有字段。
function routeContent(data) {
  const invalid = () => new ShareError('路线内容不完整或格式无效', 409, 'invalid_route');
  if (!isObject(data) || typeof data.source_md !== 'string' || typeof data.parsed_json !== 'string') throw invalid();
  let parsed;
  try {
    parsed = JSON.parse(data.parsed_json);
  } catch {
    throw invalid();
  }
  if (!isObject(parsed) || typeof parsed.title !== 'string' || !Array.isArray(parsed.days) || !parsed.days.length) throw invalid();
  const days = parsed.days.map((day) => {
    if (!isObject(day) || !Number.isSafeInteger(day.day) || !Array.isArray(day.todos) ||
      !['taskId', 'phase', 'title', 'description', 'acceptance'].every((key) => typeof day[key] === 'string')) throw invalid();
    const { taskId, stableKey, phase, title, description, acceptance, algorithm, interview, milestone, references = [] } = day;
    if (![stableKey, algorithm, interview, milestone].every((text) => text == null || typeof text === 'string') ||
      !Array.isArray(references) || !references.every((ref) => typeof ref === 'string')) throw invalid();
    const todos = day.todos.map((todo) => {
      if (!isObject(todo) || typeof todo.id !== 'string' || typeof todo.title !== 'string' || !Number.isSafeInteger(todo.minutes) ||
        !['coding', 'flashcard', 'reading', 'algorithm', 'review', 'other'].includes(todo.category)) throw invalid();
      const { id, title, minutes, category } = todo;
      return { id, title, minutes, category };
    });
    return { day: day.day, taskId, stableKey, phase, title, description, acceptance, todos, algorithm, interview, milestone, references };
  });
  const isSample = parsed.isSample === true;
  return {
    title: parsed.title,
    source_md: data.source_md,
    parsed_json: JSON.stringify({ title: parsed.title, isSample, days }),
    is_sample: Number(isSample),
    references: [...new Set(days.flatMap((day) => day.references))],
  };
}

function localPath(target) {
  try {
    const decoded = decodeURIComponent(target.split(/[?#]/u, 1)[0]);
    if (!decoded || decoded.startsWith('/') || /[:\\]/u.test(decoded)) return null;
    return decoded;
  } catch {
    return null;
  }
}

// 识别常见 Markdown 行内链接和引用式链接，跳过代码及未使用的引用定义。
export function attachmentPaths(text, documentPath) {
  const definitions = new Map();
  const normalizeLabel = (label) => label.trim().toLowerCase().replace(/\s+/gu, ' ');
  let fence = null;
  const lines = [];
  for (const line of text.split('\n')) {
    const marker = /^ {0,3}(`{3,}|~{3,})(.*)$/u.exec(line);
    if (fence) {
      if (marker && marker[1].startsWith(fence) && !marker[2].trim()) fence = null;
      continue;
    }
    if (marker) {
      fence = marker[1];
      continue;
    }
    if (/^(?: {4}|\t)/u.test(line)) continue;
    const def = /^ {0,3}\[([^\]\n]+)\]:\s*(?:<([^>\n]+)>|([^\s]+))/u.exec(line);
    if (def) {
      const key = normalizeLabel(def[1]);
      if (!definitions.has(key)) definitions.set(key, def[2] ?? def[3]);
    } else {
      lines.push(line);
    }
  }
  const targets = new Set();
  for (const line of lines) {
    const inline = line.replace(/(?<!`)(`{1,32})(?!`)[^`]+\1(?!`)/gu, '');
    const withoutLinks = inline.replace(/(?<!\\)\[[^\[\]\n]*\]\(\s*(?:<([^>\n]+)>|([^\s()]+))(?:\s+["'][^\n]*?["'])?\s*\)/gu,
      (_, bracketed, bare) => { targets.add(bracketed ?? bare); return ''; });
    for (const match of withoutLinks.matchAll(/(?<!\\)\[([^\[\]\n]+)\](?:\[([^\[\]\n]*)\])?/gu)) {
      const target = definitions.get(normalizeLabel(match[2] || match[1]));
      if (target) targets.add(target);
    }
  }
  const keys = new Set();
  for (const target of targets) {
    const relative = localPath(target);
    if (relative === null) continue;
    const joined = path.posix.join(path.posix.dirname(documentPath), relative);
    if (isLibraryPath(joined) && !isDocument(joined) && pathKey(joined) !== 'manifest.json') keys.add(pathKey(joined));
  }
  return keys;
}

const foundFiles = `SELECT f.id, f.path, f.path_key, f.sha256, b.size FROM library_files f
  JOIN library_blobs b USING (account_id, sha256) WHERE f.account_id=$1 AND f.library_id=$2`;

function fileEntry({ id, path: filePath, sha256: sha, size }, kind) {
  return { id, path: filePath, sha256: sha, size, kind };
}

function referenceParts(reference) {
  const [target, ...fragment] = reference.trim().split('#');
  const rawPath = localPath(target);
  const anchor = fragment.join('#').trim() || null;
  if (rawPath === null || !isLibraryPath(rawPath)) return { anchor };
  const slash = rawPath.indexOf('/');
  return {
    anchor, bare: pathKey(rawPath),
    qualifier: slash < 0 ? null : pathKey(rawPath.slice(0, slash)),
    qualified: slash < 0 ? null : pathKey(rawPath.slice(slash + 1)),
  };
}

async function routeReferences(tx, sender, references, libraries) {
  const parts = references.map(referenceParts);
  const keys = [...new Set(parts.flatMap(({ bare, qualified }) => [bare, qualified].filter(Boolean)))];
  const { rows } = await tx.query(`SELECT l.library_id, l.name, f.id, f.path_key FROM library_files f
    JOIN libraries l USING (account_id, library_id)
    WHERE f.account_id=$1 AND l.trashed_at IS NULL AND f.path_key=ANY($2::text[]) ORDER BY l.library_id, f.id`, [sender, keys]);
  const byPath = new Map();
  for (const row of rows.filter((row) => isDocument(row.path_key))) {
    if (!byPath.has(row.path_key)) byPath.set(row.path_key, []);
    byPath.get(row.path_key).push(row);
  }
  const selected = new Map(libraries.map((l) => [l.library_id, new Set(l.files.filter((f) => f.kind === 'document').map((f) => f.id))]));
  return references.map((reference, index) => {
    const { anchor, bare, qualified, qualifier } = parts[index];
    const candidates = byPath.get(qualified) ?? [];
    const byId = candidates.filter((row) => pathKey(row.library_id) === qualifier);
    const byName = candidates.filter((row) => pathKey(row.name) === qualifier);
    const matches = byId.length ? byId : byName.length ? byName : (byPath.get(bare) ?? []);
    const file = matches.length === 1 ? matches[0] : null;
    const status = !file ? 'not_shared' : selected.get(file.library_id)?.has(file.id) ? 'selected' : 'available';
    return { reference, anchor, status, source_library_id: file?.library_id ?? null, source_file_id: file?.id ?? null };
  });
}

export function createShares({ pool, directory, now, onChange, workers, files: limiter = new AccountScheduler(8) }) {
  const blobDir = (account) => path.join(directory, sha256(account));
  function blobPath(account, sha) {
    if (!isHash(sha)) throw new Error('存储摘要无效');
    return path.join(blobDir(account), sha);
  }

  async function verifyBlob(filename, size) {
    const info = await lstat(filename).catch((e) => { if (e.code === 'ENOENT') return null; throw e; });
    if (!info?.isFile() || info.size !== size) throw new ShareError('分享所需文件暂不可用', 409, 'share_blob_unavailable');
  }

  async function snapshot(tx, sender, selection) {
    const libraries = [];
    let fileCount = 0;
    let markdownBytes = 0;
    for (const { library_id, file_ids } of selection.documents) {
      const library = (await tx.query(`SELECT library_id, name, version FROM libraries
        WHERE account_id=$1 AND library_id=$2 AND trashed_at IS NULL`, [sender, library_id])).rows[0];
      if (!library) throw new ShareError('知识库不存在', 404, 'share_library_not_found');
      const { rows } = await tx.query(`${foundFiles} AND f.id=ANY($3::text[]) ORDER BY f.path_key`, [sender, library_id, file_ids]);
      if (rows.length !== file_ids.length) throw new ShareError('选中的文件不存在', 404, 'share_file_not_found');
      const files = [];
      const dependencyKeys = new Set();
      for (const file of rows) {
        if (!isDocument(file.path)) throw new ShareError('只能直接选择 Markdown 文章');
        markdownBytes += file.size;
        if (markdownBytes > MAX_MARKDOWN_BYTES) throw new ShareError('单次分享的 Markdown 正文过大', 413, 'share_markdown_too_large');
      }
      const dependenciesByFile = await mapLimited(rows, limiter.limit, (file) => limiter.run(sender, async () => {
        const filename = blobPath(sender, file.sha256);
        await verifyBlob(filename, file.size);
        return workers ? workers.run(sender, { kind: 'attachments', filename, documentPath: file.path })
          : attachmentPaths(await readFile(filename, 'utf8'), file.path);
      }));
      for (const [index, keys] of dependenciesByFile.entries()) {
        for (const key of keys) dependencyKeys.add(key);
        if (dependencyKeys.size > MAX_FILES) throw new ShareError('正文中的附件引用过多', 413, 'too_many_files');
        files.push(fileEntry(rows[index], 'document'));
      }
      if (dependencyKeys.size) {
        const dependencies = await tx.query(`${foundFiles} AND f.path_key=ANY($3::text[]) ORDER BY f.path_key`,
          [sender, library_id, [...dependencyKeys]]);
        await mapLimited(dependencies.rows, limiter.limit, (file) =>
          limiter.run(sender, () => verifyBlob(blobPath(sender, file.sha256), file.size)));
        for (const file of dependencies.rows) files.push(fileEntry(file, 'attachment'));
      }
      fileCount += files.length;
      if (fileCount > MAX_FILES) throw new ShareError('分享文件过多', 413, 'too_many_files');
      libraries.push({ ...library, files });
    }

    let route = null;
    if (selection.route_version_id !== undefined) {
      const id = selection.route_version_id;
      const record = await getRecord(tx, sender, 'plan_version', id);
      if (!record || record.deleted) throw new ShareError('路线版本不存在', 404, 'share_route_not_found');
      const { references: rawReferences, ...content } = routeContent(record.data);
      const references = await routeReferences(tx, sender, rawReferences, libraries);
      route = { source_route_version_id: id, version: record.version, title: content.title, references, content };
    }
    const fileBytes = libraries.reduce((sum, library) => sum + library.files.reduce((bytes, file) => bytes + file.size, 0), 0);
    const total_bytes = fileBytes + (route ? Buffer.byteLength(route.content.source_md) + Buffer.byteLength(route.content.parsed_json) : 0);
    return { recipient_id: selection.recipient_id, libraries, route, total_bytes };
  }

  function summary(snap) {
    const route = snap.route;
    return { ...snap, route: route && {
      source_route_version_id: route.source_route_version_id, version: route.version, title: route.title, references: route.references,
    } };
  }

  async function requireRecipient(tx, recipient) {
    if (!(await tx.query('SELECT 1 FROM accounts WHERE id=$1', [recipient])).rowCount) {
      throw new ShareError('指定接收账号不存在', 404, 'share_recipient_not_found');
    }
  }

  // 磁盘内容检查与 Markdown 解析不占用事务；发布时再复核所有库、路线和引用映射。
  async function verifySnapshot(tx, sender, snap) {
    const changed = () => new ShareError('分享内容已变化，请重新预览', 409, 'share_preview_changed');
    const versions = new Map(snap.libraries.map((lib) => [lib.library_id, lib.version]));
    if (versions.size) {
      const { rows } = await tx.query(`SELECT library_id, version FROM libraries
        WHERE account_id=$1 AND library_id=ANY($2::text[]) AND trashed_at IS NULL`, [sender, [...versions.keys()]]);
      if (rows.length !== versions.size || rows.some((row) => versions.get(row.library_id) !== row.version)) throw changed();
    }
    if (snap.route) {
      const record = await getRecord(tx, sender, 'plan_version', snap.route.source_route_version_id);
      if (!record || record.deleted || record.version !== snap.route.version) throw changed();
      const references = await routeReferences(tx, sender, snap.route.references.map((ref) => ref.reference), snap.libraries);
      if (JSON.stringify(references) !== JSON.stringify(snap.route.references)) throw changed();
    }
  }

  async function preview(sender, body) {
    const selection = parseSelection(body, sender);
    await requireRecipient(pool, selection.recipient_id);
    const snap = await snapshot(pool, sender, selection);
    await withTx(pool, async (tx) => {
      await tx.query('SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY');
      await verifySnapshot(tx, sender, snap);
    });
    return { ...summary(snap), preview_token: sha256(JSON.stringify([sender, snap])) };
  }

  async function invite(sender, body) {
    const selection = parseSelection(body, sender);
    const { op_id, preview_token } = body;
    if (!isId(op_id) || !isHash(preview_token)) throw new ShareError('op_id 或 preview_token 无效');
    const recipient = selection.recipient_id;
    const fingerprint = sha256(JSON.stringify([selection, preview_token]));
    async function previous(db) {
      const prev = (await db.query(`SELECT id, fingerprint, received_seq FROM share_invites
        WHERE sender_id=$1 AND op_id=$2`, [sender, op_id])).rows[0];
      if (!prev) return null;
      if (prev.fingerprint !== fingerprint) throw new ShareError('op_id 已用于不同邀请', 409, 'op_id_reused');
      return { invite_id: prev.id, seq: prev.received_seq };
    }
    const existing = await previous(pool);
    if (existing) return existing;
    const snap = await snapshot(pool, sender, selection);
    const token = sha256(JSON.stringify([sender, snap]));
    const saved = await withTx(pool, async (tx) => {
      // 同时锁定双方，按固定顺序避免双向发送死锁；发送者的内容与同账号同步写入串行。
      await tx.query('SELECT id FROM accounts WHERE id=ANY($1::text[]) ORDER BY id FOR NO KEY UPDATE', [[sender, recipient]]);
      const prev = await previous(tx);
      if (prev) return { result: prev, changed: false };
      await requireRecipient(tx, recipient);
      await verifySnapshot(tx, sender, snap);
      if (token !== preview_token) {
        throw new ShareError('分享内容已变化，请重新预览', 409, 'share_preview_changed');
      }
      if (snap.route) {
        snap.route.references = snap.route.references.map((ref) => ref.status === 'selected' ? ref : {
          reference: ref.reference, anchor: ref.anchor, status: 'not_shared', source_library_id: null, source_file_id: null,
        });
      }
      const id = randomUUID();
      const seq = await nextSeq(tx, recipient);
      await tx.query(`INSERT INTO share_invites(id, sender_id, recipient_id, op_id, fingerprint, snapshot, created_at, received_seq)
        VALUES ($1,$2,$3,$4,$5,$6,$7,$8)`, [id, sender, recipient, op_id, fingerprint, JSON.stringify(snap), now(), seq]);
      const hashes = [...new Set(snap.libraries.flatMap((l) => l.files.map((f) => f.sha256)))];
      if (hashes.length) {
        await tx.query(`INSERT INTO share_blob_pins(invite_id, sender_id, sha256)
          SELECT $1,$2,u.sha256 FROM unnest($3::text[]) AS u(sha256)`, [id, sender, hashes]);
      }
      return { result: { invite_id: id, seq }, changed: true };
    });
    if (saved.changed) onChange(recipient);
    return saved.result;
  }

  async function inbox(recipient, params) {
    const before = params.get('before');
    const limit = params.get('limit') ?? '25';
    if (!/^\d+$/u.test(limit) || Number(limit) < 1 || Number(limit) > 100 ||
      (before !== null && (!/^\d+$/u.test(before) || !Number.isSafeInteger(Number(before))))) throw new ShareError('收件箱分页参数无效');
    const pendingOnly = params.get('pending') === '1';
    const { rows } = await pool.query(`SELECT id, sender_id, created_at, accepted_at, received_seq,
      snapshot #- '{route,content}' AS snapshot, result FROM share_invites
      WHERE recipient_id=$1 AND ($2::bigint IS NULL OR received_seq < $2) AND (NOT $4::boolean OR accepted_at IS NULL)
      ORDER BY received_seq DESC LIMIT $3`,
    [recipient, before, Number(limit) + 1, pendingOnly]);
    const invites = rows.slice(0, Number(limit)).map((row) => ({
      ...row.snapshot, invite_id: row.id, sender_id: row.sender_id, created_at: row.created_at,
      status: row.accepted_at ? 'accepted' : 'pending', accepted_at: row.accepted_at, result: row.result,
    }));
    return { invites, next_before: rows.length > invites.length ? rows[invites.length - 1].received_seq : null };
  }

  async function copyBlobs(sender, recipient, libraries) {
    const files = new Map(libraries.flatMap((l) => l.files.map((f) => [f.sha256, f.size])));
    if (!files.size) return [];
    await mkdir(blobDir(recipient), { recursive: true, mode: 0o700 });
    await mapLimited([...files], limiter.limit, ([sha, size]) => limiter.run(recipient, async () => {
      const source = blobPath(sender, sha);
      const dest = blobPath(recipient, sha);
      await verifyBlob(source, size);
      // 不可变 blob 同卷发布。回滚后保留链接，避免删掉已被并发上传引用的文件。
      await link(source, dest).catch((e) => { if (e.code !== 'EEXIST') throw e; });
      await verifyBlob(dest, size);
    }));
    return [...files].map(([sha256, size]) => ({ sha256, size }));
  }

  async function copyLibrary(tx, recipient, library) {
    const id = `share-${randomUUID()}`;
    const { name } = library;
    const files = library.files.map((file) => ({ ...file, file_id: randomUUID() }));
    await tx.query('INSERT INTO libraries(account_id, library_id, version, name) VALUES ($1,$2,1,$3)', [recipient, id, name]);
    const upserts = files.map((file) => ({ id: file.file_id, path: file.path, sha256: file.sha256, size: file.size }));
    await tx.query(`INSERT INTO library_files(account_id, library_id, id, path, path_key, sha256)
      SELECT $1,$2,u.id,u.path,u.path_key,u.sha256
      FROM jsonb_to_recordset($3::jsonb) AS u(id text, path text, path_key text, sha256 text)`,
    [recipient, id, JSON.stringify(upserts.map((f) => ({ ...f, path_key: pathKey(f.path) })))]);
    const seq = await nextSeq(tx, recipient);
    const change = { library_id: id, version: 1, name, deleted: false, trashed_at: null, expires_at: null,
      seq, base_version: 0, kind: 'commit', upserts, deletes: [] };
    await tx.query('INSERT INTO library_changes(account_id, seq, change) VALUES ($1,$2,$3)', [recipient, seq, JSON.stringify(change)]);
    return { source_library_id: library.library_id, library_id: id, name,
      files: files.map((f) => ({ source_file_id: f.id, file_id: f.file_id, path: f.path, kind: f.kind })) };
  }

  async function accept(recipient, body) {
    if (!isObject(body) || !isId(body.invite_id)) throw new ShareError('invite_id 无效');
    return blobMaintenance.run(recipient, () => acceptInvitation(recipient, body.invite_id));
  }

  async function acceptInvitation(recipient, id) {
    // 固定快照和源文件 pin 在完成接收前不可变。先复制，入库前重新确认收件人和邀请状态。
    const frozen = (await pool.query(`SELECT sender_id, snapshot, result FROM share_invites
      WHERE id=$1 AND recipient_id=$2`, [id, recipient])).rows[0];
    if (!frozen) throw new ShareError('分享邀请不存在', 404, 'share_invite_not_found');
    if (frozen.result) return frozen.result;
    const snap = frozen.snapshot;
    const blobs = await copyBlobs(frozen.sender_id, recipient, snap.libraries);
    const saved = await withTx(pool, async (tx) => {
      await tx.query('SELECT 1 FROM accounts WHERE id=$1 FOR UPDATE', [recipient]);
      const row = (await tx.query(`SELECT result FROM share_invites
        WHERE id=$1 AND recipient_id=$2 FOR UPDATE`, [id, recipient])).rows[0];
      if (!row) throw new ShareError('分享邀请不存在', 404, 'share_invite_not_found');
      if (row.result) return { result: row.result, changed: false };
      if (blobs.length) await tx.query(`INSERT INTO library_blobs(account_id, sha256, size)
        SELECT $1,u.sha256,u.size FROM jsonb_to_recordset($2::jsonb) AS u(sha256 text, size bigint)
        ON CONFLICT DO NOTHING`, [recipient, JSON.stringify(blobs)]);
      const libraries = [];
      for (const library of snap.libraries) libraries.push(await copyLibrary(tx, recipient, library));
      let route = null;
      const acceptedAt = now();
      if (snap.route) {
        const routeId = `share-${randomUUID()}`;
        const references = snap.route.references.map((ref) => {
          const library = libraries.find((l) => l.source_library_id === ref.source_library_id);
          const file = library?.files.find((f) => f.source_file_id === ref.source_file_id);
          return { reference: ref.reference, anchor: ref.anchor, status: file ? 'shared' : 'not_shared',
            library_id: file ? library.library_id : null, file_id: file?.file_id ?? null, path: file?.path ?? null };
        });
        const parsed = JSON.parse(snap.route.content.parsed_json);
        parsed.shared_references = references;
        await writeRecord(tx, { accountId: recipient, entity: 'plan_version', recordId: routeId,
          data: { ...snap.route.content, parsed_json: JSON.stringify(parsed), id: routeId, imported_at: acceptedAt.getTime() } });
        route = { route_version_id: routeId, source_route_version_id: snap.route.source_route_version_id, title: snap.route.title, references };
      }
      const seq = await nextSeq(tx, recipient);
      const result = { invite_id: id, libraries, route, seq };
      await tx.query('UPDATE share_invites SET accepted_at=$2, result=$3 WHERE id=$1', [id, acceptedAt, JSON.stringify(result)]);
      await tx.query('DELETE FROM share_blob_pins WHERE invite_id=$1', [id]);
      return { result, changed: true };
    });
    if (saved.changed) {
      onChange(recipient);
      if (snap.libraries.length) onChange(recipient, 'library');
      if (snap.route) onChange(recipient, 'learning');
    }
    return saved.result;
  }

  return { preview, invite, inbox, accept };
}
