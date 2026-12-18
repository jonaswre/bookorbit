import { Module } from '@nestjs/common';
import { ServerIdentityModule } from '../server-identity/server-identity.module';
import { ConnectController } from './connect.controller';
import { ConnectService } from './connect.service';
import { ConnectSidecar } from './connect.sidecar';

@Module({
  imports: [ServerIdentityModule],
  controllers: [ConnectController],
  providers: [ConnectService, ConnectSidecar],
})
export class ConnectModule {}
