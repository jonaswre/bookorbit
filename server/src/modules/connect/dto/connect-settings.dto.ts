import type { ConnectSettings } from '@bookorbit/types';
import { IsBoolean, IsUrl, Matches, MaxLength, ValidateIf } from 'class-validator';

export class ConnectSettingsDto implements ConnectSettings {
  @IsBoolean()
  enabled: boolean;

  @ValidateIf((_object, value) => value !== null)
  @IsUrl({ protocols: ['https'], require_protocol: true, disallow_auth: true, require_tld: false })
  @Matches(/^https:\/\/[^\s/?#@\\]+\/?$/)
  @MaxLength(255)
  relay: string | null;
}

export class ConnectDeviceDto {
  @Matches(/^[0-9a-f]{64}$/)
  id: string;
}

export class ConnectInvitationDto {
  @Matches(/^[0-9a-f]{32}$/)
  id: string;
}
