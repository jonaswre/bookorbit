<script setup lang="ts">
import { ref } from 'vue'
import { useI18n } from 'vue-i18n'
import { QrcodeSvg } from 'qrcode.vue'
import { QrCode } from '@lucide/vue'
import type { ConnectDevice } from '@bookorbit/types'
import { formatDateTime } from '@/i18n/formatters'
import { Button } from '@/components/ui/button'
import ConfirmDialog from '@/components/ui/ConfirmDialog.vue'
import ToggleSwitch from '@/components/ui/ToggleSwitch.vue'
import { useConnectSettings } from './composables/useConnectSettings'

const { t } = useI18n()
const { canManage, status, invitation, relay, busy, error, load, toggle, saveRelay, generate, cancel, revoke } = useConnectSettings()
const selected = ref<ConnectDevice>()

function askRevoke(device: ConnectDevice) {
  selected.value = device
}

function clearSelection() {
  selected.value = undefined
}

async function confirmRevoke() {
  if (!selected.value) return
  await revoke(selected.value.id)
  clearSelection()
}
</script>

<template>
  <div v-if="canManage" class="space-y-5">
    <div v-if="error" role="alert" class="settings-error-state flex items-center justify-between gap-3">
      {{ error }}
      <Button v-if="!status" variant="outline" @click="load">{{ t('connect.retry') }}</Button>
    </div>
    <p v-if="!status && !error" class="settings-loading-state" role="status">{{ t('common.loading') }}</p>
    <template v-if="status">
      <section class="settings-card">
        <div class="settings-row">
          <div>
            <p id="connect-label" class="settings-label">{{ t('connect.enabled') }}</p>
            <p id="connect-hint" class="settings-hint settings-prose">{{ t('connect.enabledHint') }}</p>
          </div>
          <ToggleSwitch
            :model-value="status.enabled"
            :disabled="busy"
            aria-labelledby="connect-label"
            aria-describedby="connect-hint"
            @update:model-value="toggle"
          />
        </div>
        <form class="space-y-2 p-4 md:px-5" @submit.prevent="saveRelay">
          <label for="connect-relay" class="settings-label">{{ t('connect.relay') }}</label>
          <div class="flex flex-col gap-2 sm:flex-row">
            <input
              id="connect-relay"
              v-model="relay"
              type="url"
              pattern="https://.+"
              maxlength="255"
              autocomplete="off"
              class="settings-control min-w-0"
              aria-describedby="relay-hint"
              :disabled="busy"
            />
            <Button type="submit" variant="outline" :disabled="busy || relay.trim() === (status.relay ?? '')">{{ t('connect.save') }}</Button>
          </div>
          <p id="relay-hint" class="settings-hint">{{ t('connect.relayHint') }}</p>
        </form>
      </section>

      <section class="settings-card">
        <div class="settings-card-header flex-wrap">
          <h2 class="settings-card-title">{{ t('connect.devices') }}</h2>
          <div v-if="status.enabled" class="flex flex-wrap gap-2">
            <Button v-if="invitation || status.invitationId" variant="outline" :disabled="busy" @click="cancel">{{ t('connect.cancel') }}</Button>
            <Button v-if="!invitation" :disabled="busy" @click="generate">
              <QrCode aria-hidden="true" />
              {{ t(status.invitationId ? 'connect.replace' : 'connect.generate') }}
            </Button>
          </div>
        </div>
        <div v-if="invitation" class="flex flex-col items-center gap-3 p-5 text-center" role="status">
          <QrcodeSvg
            id="connect-qr"
            :value="invitation.payload"
            :size="288"
            :margin="4"
            level="M"
            role="img"
            :aria-label="t('connect.qr')"
            class="h-auto max-w-full"
          />
          <p class="settings-label">{{ t('connect.scan') }}</p>
          <p class="settings-hint">{{ t('connect.expires', { time: formatDateTime(invitation.expiresAt) }) }}</p>
        </div>
        <p v-else-if="!status.devices.length" class="settings-hint p-5">{{ t('connect.empty') }}</p>
        <div v-for="device in status.devices" :key="device.id" class="settings-row">
          <div class="min-w-0">
            <p class="settings-label break-words">{{ device.name }}</p>
            <p class="settings-hint">{{ t('connect.paired', { date: formatDateTime(device.pairedAt) }) }} · {{ device.id.slice(0, 12) }}</p>
          </div>
          <Button variant="outline" class="text-destructive" :disabled="busy" @click="askRevoke(device)">{{ t('connect.revoke') }}</Button>
        </div>
      </section>
      <ConfirmDialog
        :open="!!selected"
        :title="t('connect.revokeTitle', { device: selected?.name })"
        :description="t('connect.revokeHint')"
        :confirm-label="t('connect.revoke')"
        :busy="busy"
        @confirm="confirmRevoke"
        @cancel="clearSelection"
      />
    </template>
  </div>
</template>
