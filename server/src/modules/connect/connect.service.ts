import { Inject, Injectable, Logger } from '@nestjs/common';
import type { ConfigType } from '@nestjs/config';
import type { ConnectInvitation, ConnectSettings, ConnectStatus } from '@bookorbit/types';
import { sanitizeLogValue } from '../../common/utils/log-sanitize.utils';
import { appConfig } from '../../config/config';
import { ServerIdentityService } from '../server-identity/server-identity.service';
import { ConnectSidecar } from './connect.sidecar';

@Injectable()
export class ConnectService {
  private readonly logger = new Logger(ConnectService.name);

  constructor(
    private readonly sidecar: ConnectSidecar,
    private readonly identity: ServerIdentityService,
    @Inject(appConfig.KEY) private readonly app: ConfigType<typeof appConfig>,
  ) {}

  status(): Promise<ConnectStatus> {
    return this.sidecar.request({ op: 'status' });
  }

  configure(userId: number, settings: ConnectSettings): Promise<ConnectStatus> {
    return this.change('configure', userId, ` enabled=${settings.enabled} customRelay=${!!settings.relay}`, () =>
      this.sidecar.request({ op: 'configure', ...settings }),
    );
  }

  invite(userId: number): Promise<ConnectInvitation> {
    return this.change('invite', userId, '', async () => {
      const { instanceId } = await this.identity.getIdentity();
      const { id, ...ticket } = await this.sidecar.request({ op: 'invite' });
      const payload = JSON.stringify({ protocol: 'bookorbit/connect/1', instanceId, localUrl: new URL(this.app.appUrl).origin, ...ticket });
      return { id, expiresAt: ticket.expiresAt, payload };
    });
  }

  cancel(userId: number, id: string): Promise<ConnectStatus> {
    return this.change('cancel', userId, '', () => this.sidecar.request({ op: 'cancel', id }));
  }

  revoke(userId: number, id: string): Promise<ConnectStatus> {
    return this.change('revoke', userId, ` deviceId=${id}`, () => this.sidecar.request({ op: 'revoke', id }));
  }

  private async change<T>(action: string, userId: number, flags: string, run: () => Promise<T>): Promise<T> {
    const start = Date.now();
    const event = `[connect.${action}]`;
    this.logger.log(`${event} [start] userId=${userId}${flags} - Connect change started`);
    try {
      const result = await run();
      this.logger.log(`${event} [end] userId=${userId} durationMs=${Date.now() - start} applied=true - Connect change completed`);
      return result;
    } catch (error) {
      this.logger.error(
        `${event} [fail] userId=${userId} durationMs=${Date.now() - start} errorClass=${error instanceof Error ? error.name : 'Unknown'} error="${sanitizeLogValue(error instanceof Error ? error.message : 'unavailable')}" - Connect change failed`,
      );
      throw error;
    }
  }
}
