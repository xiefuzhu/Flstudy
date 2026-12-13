import { createHash } from 'node:crypto';
import { createReadStream } from 'node:fs';
import { readFile } from 'node:fs/promises';
import { parentPort } from 'node:worker_threads';
import { prepareManifest, LibraryError } from './library_sync.mjs';
import { attachmentPaths } from './share.mjs';

async function processFile(task) {
  switch (task.kind) {
    case 'digest': {
      const hash = createHash('sha256');
      for await (const chunk of createReadStream(task.filename)) hash.update(chunk);
      return hash.digest('hex');
    }
    case 'attachments':
      return attachmentPaths(await readFile(task.filename, 'utf8'), task.documentPath);
    case 'manifest':
      return prepareManifest(task.input, task.staged);
    default:
      throw new Error('未知的工作线程任务');
  }
}

parentPort.on('message', async (task) => {
  try {
    parentPort.postMessage({ result: await processFile(task) });
  } catch (error) {
    const safe = error instanceof LibraryError
      ? { message: error.message, status: error.status, code: error.code }
      : { message: '文件处理失败', code: error.code };
    parentPort.postMessage({ error: safe });
  }
});
