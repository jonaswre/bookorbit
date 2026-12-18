import { execFileSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { once } from 'node:events';
import { existsSync, linkSync, lstatSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { Agent, request, type IncomingMessage } from 'node:http';
import { isIP, SocketAddress, type Socket } from 'node:net';
import { join } from 'node:path';
import { text } from 'node:stream/consumers';
import { setTimeout as delay } from 'node:timers/promises';
import type { AuthResponse, Library } from '@bookorbit/types';
import type { SetupDto } from '../server/src/modules/auth/dto/setup.dto';
import type { CreateLibraryDto } from '../server/src/modules/library/dto/create-library.dto';

interface Manifest {
  user: string;
  admin: Omit<SetupDto, 'password'>;
  libraries: CreateLibraryDto[];
}

interface Progress {
  username: string;
  libraries: string[];
}

class ProvisionError extends Error {}

function requiredEnv(name: string): string {
  const value = process.env[name];
  if (!value) throw new ProvisionError(`Missing ${name}`);
  return value;
}

function writePrivate(path: string, value: string, mode: 'create' | 'replace') {
  const temporary = `${path}.${randomBytes(8).toString('hex')}.tmp`;
  try {
    writeFileSync(temporary, value + '\n', { mode: 0o600, flag: 'wx' });
    if (mode === 'replace') renameSync(temporary, path);
    else linkSync(temporary, path);
  } finally {
    rmSync(temporary, { force: true });
  }
}

function readSecret(path: string): string {
  return readFileSync(path, 'utf8').replace(/[\r\n]+$/, '');
}

function validSecret(name: string, value: string): boolean {
  if (!value.trim() || /[\0\r\n]/.test(value)) return false;
  if (name === 'admin-password') {
    return value.length >= 8 && value.length <= 1024 && /[A-Z]/.test(value) && /[a-z]/.test(value) && /[0-9]/.test(value);
  }
  if (name === 'jwt-secret') return value.length >= 16 && value !== 'change-me-in-production';
  return /^[ -~]+$/.test(value) && value === value.trim();
}

function prepareSecrets(directory: string, names: string[]) {
  for (const name of names) {
    if (!['jwt-secret', 'setup-token', 'admin-password'].includes(name)) throw new ProvisionError('Unknown credential');
    const path = join(directory, name);
    const file = lstatSync(path, { throwIfNoEntry: false });
    if (!file) {
      const value = name === 'admin-password' ? 'Aa1-' + randomBytes(32).toString('base64url') : randomBytes(32).toString('hex');
      writePrivate(path, value, 'create');
    } else if (!file.isFile() || (file.mode & 0o777) !== 0o600 || !validSecret(name, readSecret(path))) {
      throw new ProvisionError(`Invalid credential or permissions for ${name}`);
    }
  }
}

function localAddress(): string {
  const host = process.env.HOST?.trim() || '0.0.0.0';
  const family = isIP(host);
  if (!family) throw new ProvisionError('HOST must be an IP address');
  if (family === 4) return host === '0.0.0.0' ? '127.0.0.1' : host;
  const address = new SocketAddress({ family: 'ipv6', address: host }).address;
  return address === '::' ? '::1' : address;
}

// Check the accepted socket before sending credentials. Another process may own the port during startup.
function verifyServer(socket: Socket, user: string) {
  const host = socket.remoteFamily === 'IPv6' ? `[${socket.remoteAddress}]` : socket.remoteAddress;
  const server = `${host}:${socket.remotePort}`;
  const client = `${host}:${socket.localPort}`;
  const uid = execFileSync('id', ['-u', '--', user], { encoding: 'utf8' }).trim();
  const peer = execFileSync('ss', ['-HtnOe', 'state', 'established', 'src', server, 'dst', client], { encoding: 'utf8' });
  if (!peer.split(/\s+/).includes(`uid:${uid}`)) {
    throw new ProvisionError('The setup connection does not belong to the BookOrbit service user');
  }
}

class BookOrbit {
  private readonly agent = new Agent({ keepAlive: true, maxSockets: 1 });
  private readonly host = localAddress();
  private readonly port = Number(requiredEnv('PORT'));
  private readonly headers: Record<string, string> = { 'Content-Type': 'application/json' };
  private cookie?: string;

  private async send<T>(path: string, body?: object, headers?: Record<string, string>) {
    const method = body ? 'POST' : 'GET';
    const req = request({
      agent: this.agent,
      host: this.host,
      localAddress: this.host,
      port: this.port,
      path: '/api/v1/' + path,
      method,
      headers: { ...this.headers, ...headers },
      signal: AbortSignal.timeout(60_000),
    });
    const response = once(req, 'response');
    req.end(JSON.stringify(body));
    const [res] = (await response) as [IncomingMessage];
    const socket = res.socket;
    const data = await text(res);
    if (!res.statusCode || res.statusCode >= 300) throw new ProvisionError(`${method} ${path} returned HTTP ${res.statusCode}`);
    const cookie = res.headers['set-cookie']?.find((value) => value.startsWith('refresh_token='));
    if (cookie) this.cookie = cookie.split(';')[0];
    return { data: (data ? JSON.parse(data) : undefined) as T, socket };
  }

  async needsSetup(user: string): Promise<boolean> {
    const deadline = Date.now() + 600_000;
    while (true) {
      try {
        const { data, socket } = await this.send<{ needsSetup: boolean }>('auth/setup-status');
        if (typeof data?.needsSetup !== 'boolean') throw new ProvisionError('Invalid setup status');
        verifyServer(socket, user);
        // All authenticated requests must reuse the connection we just verified.
        this.agent.createConnection = () => {
          throw new ProvisionError('BookOrbit closed the setup connection');
        };
        return data.needsSetup;
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code !== 'ECONNREFUSED') throw error;
        if (Date.now() >= deadline) throw new ProvisionError('Timed out waiting for BookOrbit');
        await delay(1000);
      }
    }
  }

  async authenticate(admin: Manifest['admin'], fresh: boolean) {
    const password = readSecret(join(requiredEnv('CREDENTIALS_DIRECTORY'), 'admin-password'));
    const { data } = fresh
      ? await this.send<AuthResponse>('auth/setup', { ...admin, password }, { 'x-setup-token': requiredEnv('SETUP_BOOTSTRAP_TOKEN') })
      : await this.send<AuthResponse>('auth/login', { username: admin.username, password });
    if (!data.user.isSuperuser) throw new ProvisionError('Library provisioning requires the administrator account');
    this.headers.Authorization = 'Bearer ' + data.accessToken;
  }

  async createLibraries(pending: CreateLibraryDto[], progress: Progress, state: string) {
    const { data } = await this.send<Library[]>('libraries');
    const existing = new Map(data.map((library) => [library.name.toLowerCase(), library]));
    for (const library of pending) {
      const name = library.name.toLowerCase();
      const current = existing.get(name);
      if (current) {
        const paths = new Set(current.folders.map((folder) => folder.path));
        if (paths.size !== library.folders.length || !library.folders.every((path) => paths.has(path)) || current.readOnly !== library.readOnly) {
          throw new ProvisionError('An existing library has conflicting folders or read-only settings');
        }
      } else {
        await this.send('libraries', library);
      }
      progress.libraries.push(name);
      writePrivate(state, JSON.stringify(progress), 'replace');
    }
  }

  async close() {
    try {
      if (this.cookie) await this.send('auth/logout', {}, { Cookie: this.cookie });
    } finally {
      this.agent.destroy();
    }
  }
}

async function provision(config: Manifest, state: string) {
  const api = new BookOrbit();
  try {
    const fresh = await api.needsSetup(config.user);
    let progress: Progress;
    if (fresh) {
      // Record intent before the API commits so an interrupted setup can resume.
      progress = { username: config.admin.username, libraries: [] };
      writePrivate(state, JSON.stringify(progress), 'replace');
    } else if (existsSync(state)) {
      progress = JSON.parse(readFileSync(state, 'utf8'));
    } else {
      console.log('Existing BookOrbit installation detected, skipping first-run setup.');
      return;
    }
    const completed = new Set(progress.libraries);
    const pending = config.libraries.filter((library) => !completed.has(library.name.toLowerCase()));
    if (!fresh && !pending.length) return;
    if (progress.username !== config.admin.username) throw new ProvisionError('Use the original administrator to add libraries');
    await api.authenticate(config.admin, fresh);
    if (pending.length) await api.createLibraries(pending, progress, state);
    console.log(`BookOrbit setup complete, ${pending.length} library declarations processed.`);
  } finally {
    await api.close();
  }
}

async function main() {
  const directory = requiredEnv('STATE_DIRECTORY');
  const [command, ...args] = process.argv.slice(2);
  if (command === 'secrets') return prepareSecrets(directory, args);
  if (command !== 'setup' || args.length !== 1) throw new ProvisionError('Invalid provisioning command');
  await provision(JSON.parse(readFileSync(args[0], 'utf8')), join(directory, 'progress.json'));
}

void main().catch((error: unknown) => {
  // Node errors may include response bodies or credentials.
  const message = error instanceof ProvisionError ? error.message : 'Check the service and credentials.';
  console.error(`BookOrbit provisioning failed. ${message}`);
  process.exitCode = 1;
});
