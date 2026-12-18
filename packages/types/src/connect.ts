export interface ConnectSettings {
  enabled: boolean;
  relay: string | null;
}

export interface ConnectDevice {
  id: string;
  name: string;
  pairedAt: number;
}

export interface ConnectStatus extends ConnectSettings {
  devices: ConnectDevice[];
  invitationId: string | null;
}

export interface ConnectInvitation {
  id: string;
  expiresAt: number;
  payload: string;
}
