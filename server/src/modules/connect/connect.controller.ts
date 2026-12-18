import { Body, Controller, Delete, Get, Header, Param, Post, Put } from '@nestjs/common';
import { Permission, type ConnectInvitation, type ConnectStatus } from '@bookorbit/types';
import { InteractiveOnly } from '../../common/decorators/api-key-policy.decorator';
import { CurrentUser } from '../../common/decorators/current-user.decorator';
import { ForbidPermission } from '../../common/decorators/forbid-permission.decorator';
import { RequirePermission } from '../../common/decorators/require-permission.decorator';
import type { RequestUser } from '../../common/types/request-user';
import { ConnectService } from './connect.service';
import { ConnectDeviceDto, ConnectInvitationDto, ConnectSettingsDto } from './dto/connect-settings.dto';

@Controller('connect')
@InteractiveOnly()
@RequirePermission(Permission.ManageAppSettings)
@ForbidPermission(Permission.DemoRestricted)
export class ConnectController {
  constructor(private readonly service: ConnectService) {}

  @Get()
  @Header('Cache-Control', 'no-store')
  status(): Promise<ConnectStatus> {
    return this.service.status();
  }

  @Put()
  configure(@CurrentUser() user: RequestUser, @Body() settings: ConnectSettingsDto): Promise<ConnectStatus> {
    return this.service.configure(user.id, settings);
  }

  @Post('invitations')
  @Header('Cache-Control', 'no-store')
  invite(@CurrentUser() user: RequestUser): Promise<ConnectInvitation> {
    return this.service.invite(user.id);
  }

  @Delete('invitations/:id')
  cancel(@CurrentUser() user: RequestUser, @Param() params: ConnectInvitationDto): Promise<ConnectStatus> {
    return this.service.cancel(user.id, params.id);
  }

  @Delete('devices/:id')
  revoke(@CurrentUser() user: RequestUser, @Param() params: ConnectDeviceDto): Promise<ConnectStatus> {
    return this.service.revoke(user.id, params.id);
  }
}
