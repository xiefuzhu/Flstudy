import { availableParallelism } from 'node:os';
import { Worker } from 'node:worker_threads';
import { AccountScheduler } from './task_scheduler.mjs';

// 常驻线程只处理纯计算和只读文件任务。主线程独占数据库、网络和最终文件发布。
export class FileWorkerPool {
  constructor(limit) {
    this.scheduler = new AccountScheduler(Math.min(availableParallelism(), limit));
    this.workers = new Set();
    this.idle = [];
    this.closed = false;
  }

  stats() {
    return { ...this.scheduler.stats(), threads: this.workers.size };
  }

  run(account, task) {
    return this.scheduler.run(account, () => {
      if (this.closed) throw new Error('工作线程池已停止');
      return new Promise((resolve, reject) => {
        const worker = this.idle.pop() ?? this.spawn();
        worker.pending = { resolve, reject };
        worker.ref();
        try {
          worker.postMessage(task);
        } catch (error) {
          worker.pending = null;
          worker.unref();
          this.idle.push(worker);
          reject(error);
        }
      });
    });
  }

  spawn() {
    const worker = new Worker(new URL('./file_worker.mjs', import.meta.url), { env: {}, execArgv: [] });
    this.workers.add(worker);
    worker.on('message', ({ result, error }) => {
      const job = worker.pending;
      worker.pending = null;
      worker.unref();
      this.idle.push(worker);
      if (error) job.reject(Object.assign(new Error(error.message), error));
      else job.resolve(result);
    });
    const release = (error) => {
      this.workers.delete(worker);
      const i = this.idle.indexOf(worker);
      if (i >= 0) this.idle.splice(i, 1);
      worker.pending?.reject(error);
      worker.pending = null;
    };
    worker.on('error', release);
    worker.on('exit', () => release(new Error('文件处理线程退出')));
    return worker;
  }

  async close() {
    this.closed = true;
    await Promise.all([...this.workers].map((worker) => worker.terminate()));
    this.idle.length = 0;
  }
}
