import { computed, onMounted, onUnmounted, ref, watch } from 'vue'
import { Permission, type ConnectInvitation, type ConnectStatus } from '@bookorbit/types'
import { usePermissions } from '@/features/auth/composables/usePermissions'
import { apiJson, errorMessage, jsonBody } from '@/lib/api-json'

const endpoint = '/api/v1/connect'

export function useConnectSettings() {
  const { hasPermission, isDemoRestrictedAccount } = usePermissions()
  const canManage = computed(() => hasPermission(Permission.ManageAppSettings) && !isDemoRestrictedAccount.value)
  const status = ref<ConnectStatus>()
  const invitation = ref<ConnectInvitation>()
  const relay = ref('')
  const busy = ref(false)
  const error = ref('')
  let loading = false
  let revision = 0

  function apply(next: ConnectStatus) {
    if (relay.value === (status.value?.relay ?? '')) relay.value = next.relay ?? ''
    status.value = next
    if (next.invitationId !== invitation.value?.id) invitation.value = undefined
  }

  async function load() {
    if (!canManage.value || busy.value || loading) return
    loading = true
    const current = ++revision
    try {
      const next = await apiJson<ConnectStatus>(endpoint, undefined, 'connect.unavailable')
      if (current === revision) {
        apply(next)
        error.value = ''
      }
    } catch (reason) {
      if (current === revision) error.value = errorMessage(reason, 'connect.unavailable')
    } finally {
      loading = false
    }
  }

  async function change(action: () => Promise<void>) {
    if (busy.value || !canManage.value) return
    revision++
    busy.value = true
    error.value = ''
    try {
      await action()
    } catch (reason) {
      error.value = errorMessage(reason, 'connect.failed')
    } finally {
      busy.value = false
    }
  }

  function configure(enabled: boolean, value: string | null) {
    return change(async () => {
      const next = await apiJson<ConnectStatus>(endpoint, jsonBody('PUT', { enabled, relay: value }), 'connect.failed')
      apply(next)
      relay.value = next.relay ?? ''
    })
  }

  function toggle(enabled: boolean) {
    if (status.value) return configure(enabled, enabled ? relay.value.trim() || null : status.value.relay)
  }

  function saveRelay() {
    if (status.value) return configure(status.value.enabled, relay.value.trim() || null)
  }

  function generate() {
    return change(async () => {
      invitation.value = await apiJson<ConnectInvitation>(endpoint + '/invitations', { method: 'POST' }, 'connect.failed')
    })
  }

  function remove(path: string) {
    return change(async () => {
      apply(await apiJson<ConnectStatus>(endpoint + path, { method: 'DELETE' }, 'connect.failed'))
    })
  }

  function cancel() {
    const id = invitation.value?.id ?? status.value?.invitationId
    if (id) return remove('/invitations/' + id)
  }

  function revoke(id: string) {
    return remove('/devices/' + id)
  }

  watch(invitation, (ticket, _, cleanup) => {
    if (!ticket) return
    const poll = window.setInterval(load, 3000)
    const expiry = window.setTimeout(
      () => {
        invitation.value = undefined
        void load()
      },
      Math.max(0, ticket.expiresAt - Date.now()),
    )
    cleanup(() => {
      window.clearInterval(poll)
      window.clearTimeout(expiry)
    })
  })

  onMounted(load)
  onUnmounted(() => {
    revision++
  })

  return { canManage, status, invitation, relay, busy, error, load, toggle, saveRelay, generate, cancel, revoke }
}
