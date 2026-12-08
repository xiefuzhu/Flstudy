import { nextSeq, withTx } from './db.mjs';
import { LibraryError } from './library_sync.mjs';

const validId = (value) => typeof value === 'string' && /^[A-Za-z0-9][A-Za-z0-9_-]{0,119}$/u.test(value);
const timestamp = (value) => Number.isSafeInteger(value) && value >= 0;
const text = (value, max) => typeof value === 'string' && value.length <= max;
const object = (value) => value != null && typeof value === 'object' && !Array.isArray(value);

function validate({ op_id, kind, payload } = {}) {
  if (!validId(op_id) || !object(payload) || Buffer.byteLength(JSON.stringify(payload)) > 512 * 1024) {
    throw new LibraryError('无效阅读或问答操作');
  }
  if (kind === 'reading_position') {
    if (!validId(payload.library_id) || !validId(payload.document_id) || !timestamp(payload.updated_at) ||
        !Number.isFinite(payload.offset_ratio) || payload.offset_ratio < 0 || payload.offset_ratio > 1 ||
        !(payload.anchor == null || text(payload.anchor, 1024))) {
      throw new LibraryError('无效阅读位置');
    }
  } else if (kind === 'chat_message') {
    const session = payload.session;
    if (!object(session) || !validId(session.id) || !text(session.title, 512) || !object(session.scope) ||
        !timestamp(session.created_at) || !timestamp(session.updated_at) || !timestamp(payload.created_at) ||
        payload.stable_id !== op_id || !['user', 'assistant'].includes(payload.role) ||
        !text(payload.content, 240000) || !(payload.reasoning == null || text(payload.reasoning, 240000)) ||
        !Array.isArray(payload.citations) || payload.citations.length > 256 || payload.citations.some((citation) => !object(citation))) {
      throw new LibraryError('无效问答消息');
    }
  } else {
    throw new LibraryError('未知阅读或问答操作');
  }
  return { op_id, kind, payload };
}

export function createLibraryActivity({ pool, onChange }) {
  async function push(account, input) {
    if (!Array.isArray(input) || input.length > 50 || input.some((value) => !object(value))) {
      throw new LibraryError('无效阅读或问答队列');
    }
    const operations = input.map(validate);
    let changed = false;
    const ack = await withTx(pool, async (tx) => {
      await tx.query('SELECT 1 FROM accounts WHERE id=$1 FOR UPDATE', [account]);
      for (const { op_id, kind, payload } of operations) {
        const saved = await tx.query(`SELECT kind=$3 AND payload=$4::jsonb AS equal FROM library_activity
          WHERE account_id=$1 AND op_id=$2`, [account, op_id, kind, JSON.stringify(payload)]);
        if (saved.rowCount) {
          if (saved.rows[0].equal !== true) throw new LibraryError('操作 ID 已使用', 409, 'activity_op_reused');
          continue;
        }
        const seq = await nextSeq(tx, account);
        await tx.query('INSERT INTO library_activity(account_id,op_id,seq,kind,payload) VALUES ($1,$2,$3,$4,$5)',
          [account, op_id, seq, kind, JSON.stringify(payload)]);
        changed = true;
      }
      return operations.map((op) => op.op_id);
    });
    if (changed) onChange(account);
    return { ack };
  }

  async function pull(account, since) {
    const cursor = Number(since ?? 0);
    if (!timestamp(cursor)) throw new LibraryError('无效阅读与问答同步游标');
    const { rows } = await pool.query(`SELECT seq,op_id,kind,payload FROM library_activity
      WHERE account_id=$1 AND seq>$2 ORDER BY seq LIMIT 21`, [account, cursor]);
    const changes = rows.slice(0, 20);
    return { changes, cursor: changes.at(-1)?.seq ?? cursor, more: rows.length > changes.length };
  }
  return { push, pull };
}
