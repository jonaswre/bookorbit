import { ConflictException, Inject, Injectable, Logger, OnApplicationBootstrap, OnModuleDestroy, ServiceUnavailableException } from '@nestjs/common';
import type { ConfigType } from '@nestjs/config';
import { HttpAdapterHost } from '@nestjs/core';
import type { ConnectSettings, ConnectStatus } from '@bookorbit/types';
import { spawn, type ChildProcessByStdio } from 'node:child_process';
import { existsSync } from 'node:fs';
import type { Server } from 'node:http';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import type { Readable, Writable } from 'node:stream';
import { storageConfig } from '../../config/config';

type StatusCommand = { op: 'status' } | ({ op: 'configure' } & ConnectSettings) | { op: 'cancel' | 'revoke'; id: string };
type Ticket = { id: string; code: string; serverId: string; relay: string | null; expiresAt: number };
type Process = ChildProcessByStdio<Writable, Readable, null>;
type Reply = ConnectStatus | Ticket;

@Injectable()
export class ConnectSidecar implements OnApplicationBootstrap, OnModuleDestroy {
  private readonly logger = new Logger(ConnectSidecar.name);
  private readonly directory: string;
  private child?: Process;
  private readonly pending: { resolve: (value: Reply) => void; reject: (error: Error) => void; timer: NodeJS.Timeout }[] = [];
  private retry?: NodeJS.Timeout;
  private stopped = false;

  constructor(
    private readonly adapter: HttpAdapterHost,
    @Inject(storageConfig.KEY) storage: ConfigType<typeof storageConfig>,
  ) {
    this.directory = join(storage.appDataPath, 'connect');
  }

  onApplicationBootstrap() {
    const server: Server | undefined = this.adapter.httpAdapter?.getHttpServer();
    server?.once('listening', this.restore);
  }

  onModuleDestroy() {
    this.stopped = true;
    clearTimeout(this.retry);
    this.adapter.httpAdapter?.getHttpServer()?.off('listening', this.restore);
    if (this.child) this.stop(this.child);
  }

  private readonly restore = () => {
    if (this.stopped || this.child || !existsSync(join(this.directory, 'state.json'))) return;
    const start = Date.now();
    void this.request({ op: 'status' }).catch(() => {
      this.logger.warn(
        `[connect.restore] [fail] durationMs=${Date.now() - start} errorClass=ServiceUnavailableException error="sidecar unavailable" - private access unavailable`,
      );
    });
  };

  private start(): Process {
    const server: Server = this.adapter.httpAdapter.getHttpServer();
    const address = server.address();
    if (!address || typeof address === 'string' || this.stopped) throw new ServiceUnavailableException();

    let host = address.address;
    if (host === '0.0.0.0') host = '127.0.0.1';
    if (host === '::') host = '::1';
    const target = `${host.includes(':') ? '[' + host + ']' : host}:${address.port}`;
    const binary = join(process.cwd(), 'bin', process.platform === 'win32' ? 'bookorbit-connect.exe' : 'bookorbit-connect');
    const child = spawn(binary, [this.directory, target], { stdio: ['pipe', 'pipe', 'ignore'], env: {} });
    this.child = child;
    child.once('error', () => this.stop(child));
    child.once('exit', () => this.stop(child));
    child.stdin.on('error', () => this.stop(child));
    const lines = createInterface({ input: child.stdout });
    lines.on('error', () => this.stop(child));
    lines.on('line', (line) => {
      if (this.child !== child) return;
      try {
        const response = JSON.parse(line) as { result?: Reply; error?: boolean };
        const request = this.pending.shift();
        if (!request) return;
        clearTimeout(request.timer);
        if (response.result) request.resolve(response.result);
        else request.reject(new ConflictException('Connect could not apply this change'));
      } catch {
        this.stop(child);
      }
    });
    return child;
  }

  private stop(child: Process) {
    if (child !== this.child) return;
    this.child = undefined;
    child.kill();
    for (const request of this.pending.splice(0)) {
      clearTimeout(request.timer);
      request.reject(new ServiceUnavailableException('Connect sidecar unavailable'));
    }
    if (!this.stopped) {
      clearTimeout(this.retry);
      this.retry = setTimeout(this.restore, 10_000);
      this.retry.unref();
    }
  }

  request(command: StatusCommand): Promise<ConnectStatus>;
  request(command: { op: 'invite' }): Promise<Ticket>;
  request(command: StatusCommand | { op: 'invite' }): Promise<Reply> {
    return new Promise((resolve, reject) => {
      if (this.pending.length >= 32) throw new ServiceUnavailableException('Connect is busy');
      const child = this.child ?? this.start();
      // One response per command, in order. Discard the pipe on timeout to avoid
      // ever returning a late pairing code to a different request.
      const timer = setTimeout(() => this.stop(child), 15_000);
      this.pending.push({ resolve, reject, timer });
      child.stdin.write(JSON.stringify(command) + '\n');
    });
  }
}
