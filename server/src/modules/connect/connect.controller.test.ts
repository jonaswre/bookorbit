import { ValidationPipe } from '@nestjs/common';
import { APP_GUARD } from '@nestjs/core';
import { FastifyAdapter, type NestFastifyApplication } from '@nestjs/platform-fastify';
import { Test } from '@nestjs/testing';
import { Permission } from '@bookorbit/types';
import { ApiKeyPolicyGuard } from '../../common/guards/api-key-policy.guard';
import { PermissionGuard } from '../../common/guards/permission.guard';
import { PermissionService } from '../../common/services/permission.service';
import { appConfig } from '../../config/config';
import { ServerIdentityService } from '../server-identity/server-identity.service';
import { ConnectController } from './connect.controller';
import { ConnectService } from './connect.service';
import { ConnectSidecar } from './connect.sidecar';

describe('Connect administration', () => {
  let app: NestFastifyApplication;
  const request = vi.fn();
  const url = '/api/v1/connect';

  beforeAll(async () => {
    const moduleRef = await Test.createTestingModule({
      controllers: [ConnectController],
      providers: [
        ConnectService,
        PermissionService,
        { provide: ConnectSidecar, useValue: { request } },
        { provide: ServerIdentityService, useValue: { getIdentity: () => Promise.resolve({ instanceId: 'instance' }) } },
        { provide: appConfig.KEY, useValue: { appUrl: 'https://books.example/' } },
        { provide: APP_GUARD, useClass: ApiKeyPolicyGuard },
        { provide: APP_GUARD, useClass: PermissionGuard },
      ],
    }).compile();

    const adapter = new FastifyAdapter();
    adapter.getInstance().addHook('onRequest', (req, _reply, done) => {
      const role = req.headers.role;
      const permissions = role === 'reader' ? [] : [Permission.ManageAppSettings];
      if (role === 'demo') permissions.push(Permission.DemoRestricted);
      const credential = role === 'key' ? { kind: 'api_key', audience: 'api', access: 'write' } : undefined;
      Object.assign(req, { user: { id: 8, permissions, credential } });
      done();
    });
    app = moduleRef.createNestApplication<NestFastifyApplication>(adapter, { logger: false });
    app.setGlobalPrefix('api/v1');
    app.useGlobalPipes(new ValidationPipe({ whitelist: true, forbidNonWhitelisted: true, transform: true }));
    await app.init();
  });

  afterAll(async () => app.close());
  beforeEach(() => {
    request.mockReset();
  });

  it.each(['reader', 'demo', 'key'])('rejects %s access before issuing any command', async (role) => {
    const headers = { role };
    expect((await app.inject({ url, headers })).statusCode).toBe(403);
    expect((await app.inject({ method: 'POST', url: url + '/invitations', headers })).statusCode).toBe(403);
    expect((await app.inject({ method: 'DELETE', url: url + '/devices/' + 'a'.repeat(64), headers })).statusCode).toBe(403);
    expect(request).not.toHaveBeenCalled();
  });

  it('only accepts an HTTPS relay origin or null and rejects unknown fields', async () => {
    for (const relay of [
      'http://books.example',
      'https://user:pass@books.example',
      'https://books.example/path',
      'https://books.example?token=secret',
    ]) {
      expect((await app.inject({ method: 'PUT', url, payload: { enabled: true, relay } })).statusCode).toBe(400);
    }
    expect((await app.inject({ method: 'PUT', url, payload: { enabled: true, relay: null, op: 'invite' } })).statusCode).toBe(400);
    expect(request).not.toHaveBeenCalled();
    for (const relay of [null, 'https://relay.example:443']) {
      const payload = { enabled: true, relay };
      request.mockResolvedValueOnce({ ...payload, devices: [], invitationId: null });
      const response = await app.inject({ method: 'PUT', url, payload });
      expect(response.statusCode).toBe(200);
      expect(response.json()).toMatchObject(payload);
      expect(request).toHaveBeenLastCalledWith({ op: 'configure', ...payload });
    }
  });

  it('includes the persisted installation identity in a non-cacheable mobile ticket', async () => {
    const ticket = { serverId: 'a'.repeat(64), expiresAt: Date.now() + 300000, relay: null, code: 'b'.repeat(64) };
    const id = 'c'.repeat(32);
    request.mockResolvedValueOnce({ id, ...ticket });
    const response = await app.inject({ method: 'POST', url: url + '/invitations' });
    expect(response.statusCode).toBe(201);
    expect(response.headers['cache-control']).toBe('no-store');
    expect(response.json()).toMatchObject({ id, expiresAt: ticket.expiresAt });
    expect(JSON.parse(response.json().payload)).toEqual({
      ...ticket,
      protocol: 'bookorbit/connect/1',
      instanceId: 'instance',
      localUrl: 'https://books.example',
    });
  });
});
