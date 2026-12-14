// 集成测试辅助：临时真实 PostgreSQL 实例、服务实例、HTTP 与 SSE 客户端。
import { cpSync, existsSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import net from 'node:net';
import { spawn, spawnSync } from 'node:child_process';
import pg from 'pg';

import { createApp } from '../src/index.mjs';
import { loadConfig } from '../src/config.mjs';
import { createPool } from '../src/db.mjs';

export async function freePort() {
  return new Promise((resolve, reject) => {
    const s = net.createServer();
    s.listen(0, '127.0.0.1', () => {
      const { port } = s.address();
      s.close(() => resolve(port));
    });
    s.on('error', reject);
  });
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/**
 * 定位 PostgreSQL 17 二进制（来自 @embedded-postgres 平台包）。
 * Windows 下 initdb 无法处理含非 ASCII 字符的安装路径，此时复制一份到系统临时目录缓存。
 */
async function postgresBin() {
  const plat = { win32: 'windows', darwin: 'darwin', linux: 'linux' }[process.platform];
  const mod = await import(`@embedded-postgres/${plat}-${process.arch}`);
  const binDir = path.dirname(mod.initdb);
  // eslint-disable-next-line no-control-regex
  if (/^[\x00-\x7f]*$/.test(binDir)) return binDir;
  const nativeDir = path.dirname(binDir);
  const cache = path.join(tmpdir(), `fldoc-learning-pg-${plat}-${process.arch}-17`);
  if (!existsSync(path.join(cache, '.complete'))) {
    rmSync(cache, { recursive: true, force: true });
    cpSync(nativeDir, cache, { recursive: true });
    writeFileSync(path.join(cache, '.complete'), '');
  }
  return path.join(cache, 'bin');
}

const exe = (bin, name) => path.join(bin, process.platform === 'win32' ? `${name}.exe` : name);

async function waitReady(port, ms = 30000) {
  const end = Date.now() + ms;
  for (;;) {
    const c = new pg.Client({ host: '127.0.0.1', port, user: 'postgres', database: 'postgres' });
    try {
      await c.connect();
      await c.end();
      return;
    } catch (e) {
      await c.end().catch(() => {});
      if (Date.now() > end) throw new Error(`PostgreSQL 未就绪: ${e.message}`);
      await sleep(150);
    }
  }
}

/** 启动一个临时 PostgreSQL 17 实例（真实数据库进程）。传入 dir 时复用已有数据目录（验证重启持久化）。 */
export async function startPostgres({ dir } = {}) {
  const bin = await postgresBin();
  const databaseDir = dir ?? path.join(mkdtempSync(path.join(tmpdir(), 'learning-pg-')), 'data');
  if (!dir) {
    // 本地测试实例：仅监听 127.0.0.1，trust 认证；不继承系统区域设置
    const r = spawnSync(
      exe(bin, 'initdb'),
      ['-D', databaseDir, '-U', 'postgres', '--auth=trust', '--locale=C', '--encoding=UTF8', '--no-sync'],
      { encoding: 'utf8' },
    );
    if (r.status !== 0) throw new Error(`initdb 失败: ${r.stderr || r.stdout}`);
  }
  const port = await freePort();
  const proc = spawn(exe(bin, 'postgres'), ['-D', databaseDir, '-p', String(port), '-c', 'listen_addresses=127.0.0.1', '-c', 'fsync=off'], {
    stdio: 'ignore',
  });
  let exited = false;
  const exitedP = new Promise((r) => proc.on('exit', () => r((exited = true))));
  await waitReady(port);
  if (!dir) {
    const c = new pg.Client({ host: '127.0.0.1', port, user: 'postgres', database: 'postgres' });
    await c.connect();
    await c.query('CREATE DATABASE learning');
    await c.end();
  }
  return {
    port,
    databaseDir,
    url: `postgres://postgres@127.0.0.1:${port}/learning`,
    async stop() {
      if (exited) return;
      spawnSync(exe(bin, 'pg_ctl'), ['stop', '-D', databaseDir, '-m', 'fast', '-w'], { encoding: 'utf8' });
      await Promise.race([exitedP, sleep(10000)]);
      if (!exited) proc.kill();
    },
    cleanup() {
      try {
        rmSync(path.dirname(databaseDir), { recursive: true, force: true });
      } catch {}
    },
  };
}

/** 启动服务并监听随机端口。 */
export async function startServer({ url, model, now, scheduler = false, autoDailyCards = false, dailyCheckIntervalMs = 3600000, libraryDir }) {
  const config = { ...loadConfig({}), databaseUrl: url, port: 0, sseHeartbeatMs: 1000, autoDailyCards, dailyCheckIntervalMs, modelRetries: 2, ...(libraryDir ? { libraryDir } : {}) };
  const logs = [];
  const app = await createApp({ config, pool: createPool(url), model, now, log: (e) => logs.push(e), scheduler });
  await new Promise((r) => app.server.listen(0, '127.0.0.1', r));
  const base = `http://127.0.0.1:${app.server.address().port}`;
  return { app, base, logs, close: () => app.close() };
}

export async function api(base, method, p, { token, body } = {}) {
  const res = await fetch(base + p, {
    method,
    headers: { 'content-type': 'application/json', ...(token ? { authorization: `Bearer ${token}` } : {}) },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const text = await res.text();
  let json = null;
  try {
    json = JSON.parse(text);
  } catch {}
  return { status: res.status, body: json };
}

/** 极简 SSE 客户端：收集事件，可等待指定事件。 */
export function openEvents(base, token) {
  const ac = new AbortController();
  const events = [];
  const waiters = [];
  let closed = false;
  const done = (async () => {
    try {
      const res = await fetch(`${base}/v1/events`, { headers: { authorization: `Bearer ${token}` }, signal: ac.signal });
      if (res.status !== 200) {
        events.push({ event: 'http_error', data: { status: res.status } });
        return;
      }
      const dec = new TextDecoder();
      let buf = '';
      for await (const chunk of res.body) {
        buf += dec.decode(chunk, { stream: true });
        let i;
        while ((i = buf.indexOf('\n\n')) >= 0) {
          const block = buf.slice(0, i);
          buf = buf.slice(i + 2);
          const ev = { event: 'message', data: null };
          for (const line of block.split('\n')) {
            if (line.startsWith('event: ')) ev.event = line.slice(7);
            if (line.startsWith('data: ')) ev.data = JSON.parse(line.slice(6));
          }
          if (block.startsWith(':')) continue;
          events.push(ev);
          for (const w of [...waiters]) if (w.pred(ev)) w.resolve(ev);
        }
      }
    } catch {}
    closed = true;
    for (const w of waiters) w.resolve(null);
  })();
  return {
    events,
    get closed() {
      return closed;
    },
    wait(pred, ms = 3000) {
      const hit = events.find(pred);
      if (hit) return Promise.resolve(hit);
      return new Promise((resolve) => {
        const w = { pred, resolve };
        waiters.push(w);
        setTimeout(() => resolve(null), ms);
      });
    },
    close() {
      ac.abort();
      return done;
    },
    done,
  };
}

/** 上海时间 → Date。 */
export const sh = (y, m, d, h = 0, min = 0, s = 0) => new Date(Date.UTC(y, m - 1, d, h, min, s) - 8 * 3600 * 1000);

/** 可调时钟。 */
export function makeClock(start) {
  let t = start;
  const now = () => new Date(t.getTime());
  now.set = (d) => {
    t = d;
  };
  return now;
}
