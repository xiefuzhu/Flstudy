// 账号、配对码和设备令牌。只保存令牌与配对码的 SHA-256 摘要。
import { createHash, randomBytes, randomInt } from 'node:crypto';

export const sha256 = (s) => createHash('sha256').update(s).digest('hex');

const CODE_ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';

export async function createAccount(pool, id, name) {
  if (!/^[a-z0-9][a-z0-9_-]{0,31}$/.test(id)) throw new Error('账号 ID 只能包含小写字母、数字、- 和 _');
  await pool.query('INSERT INTO accounts(id, name) VALUES ($1, $2)', [id, name]);
  return { id, name };
}

/** 为账号签发短期一次性配对码（明文只返回这一次）。 */
export async function issuePairingCode(pool, accountId, ttlMinutes, now = new Date()) {
  const acc = await pool.query('SELECT 1 FROM accounts WHERE id=$1', [accountId]);
  if (acc.rowCount === 0) throw new Error(`账号不存在: ${accountId}`);
  let code = '';
  for (let i = 0; i < 8; i++) code += CODE_ALPHABET[randomInt(CODE_ALPHABET.length)];
  const expiresAt = new Date(now.getTime() + ttlMinutes * 60000);
  await pool.query('INSERT INTO pairing_codes(code_hash, account_id, expires_at) VALUES ($1, $2, $3)', [
    sha256(code),
    accountId,
    expiresAt,
  ]);
  return { code, expiresAt };
}

export class AuthError extends Error {
  constructor(message, status = 401) {
    super(message);
    this.status = status;
  }
}

/** 用配对码换取设备令牌。配对码只能使用一次。 */
export async function pairDevice(pool, code, deviceName, now = new Date()) {
  const normalized = String(code ?? '').trim().toUpperCase().replace(/[\s-]/g, '');
  if (!normalized) throw new AuthError('缺少配对码', 400);
  const client = await pool.connect();
  try {
    await client.query('BEGIN');
    const r = await client.query(
      `SELECT p.account_id, p.expires_at, p.used_at, a.name FROM pairing_codes p
       JOIN accounts a ON a.id = p.account_id WHERE p.code_hash = $1 FOR UPDATE OF p`,
      [sha256(normalized)],
    );
    const row = r.rows[0];
    if (!row || row.used_at || row.expires_at < now) {
      await client.query('ROLLBACK');
      throw new AuthError('配对码无效或已过期', 401);
    }
    const deviceId = `dev-${randomBytes(8).toString('hex')}`;
    const token = randomBytes(32).toString('base64url');
    await client.query('INSERT INTO devices(id, account_id, name, token_hash) VALUES ($1, $2, $3, $4)', [
      deviceId,
      row.account_id,
      String(deviceName ?? '').slice(0, 80),
      sha256(token),
    ]);
    await client.query('UPDATE pairing_codes SET used_at = $2, device_id = $3 WHERE code_hash = $1', [
      sha256(normalized),
      now,
      deviceId,
    ]);
    await client.query('COMMIT');
    return { token, deviceId, account: { id: row.account_id, name: row.name } };
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  } finally {
    client.release();
  }
}

/** 从 Authorization: Bearer 令牌确定账号与设备。失效或已撤销的令牌被拒绝。 */
export async function authenticate(pool, header) {
  const m = /^Bearer\s+(\S+)$/i.exec(header ?? '');
  if (!m) throw new AuthError('缺少设备令牌');
  const r = await pool.query(
    `UPDATE devices SET last_seen_at = now() WHERE token_hash = $1 AND revoked_at IS NULL
     RETURNING id, account_id, name`,
    [sha256(m[1])],
  );
  if (r.rowCount === 0) throw new AuthError('设备令牌无效或已撤销');
  const d = r.rows[0];
  return { deviceId: d.id, accountId: d.account_id, deviceName: d.name };
}

/** 撤销设备，并通过 NOTIFY 通知服务进程关闭该设备的实时连接。 */
export async function revokeDevice(pool, deviceId) {
  const r = await pool.query('UPDATE devices SET revoked_at = now() WHERE id = $1 AND revoked_at IS NULL RETURNING account_id', [
    deviceId,
  ]);
  if (r.rowCount > 0) await pool.query("SELECT pg_notify('device_revoked', $1)", [deviceId]);
  return r.rowCount > 0;
}
