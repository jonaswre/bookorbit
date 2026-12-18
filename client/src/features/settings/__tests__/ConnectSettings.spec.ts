import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { flushPromises, mount } from '@vue/test-utils'
import { ref } from 'vue'
import ConnectSettings from '../ConnectSettings.vue'

const api = vi.hoisted(() => vi.fn<(input: string, init?: RequestInit) => Promise<{ ok: boolean; json: () => Promise<unknown> }>>())
const canManage = ref(true)
vi.mock('@/lib/api', () => ({ api }))
vi.mock('@/features/auth/composables/usePermissions', () => ({
  usePermissions: () => ({ hasPermission: () => canManage.value, isDemoRestrictedAccount: ref(false) }),
}))

const empty = { enabled: true, relay: null, devices: [], invitationId: null }
const endpoint = '/api/v1/connect'

function respond(value: unknown) {
  api.mockResolvedValueOnce({ ok: true, json: async () => value })
}

describe('Connect settings', () => {
  beforeEach(() => {
    vi.useFakeTimers({ toFake: ['Date', 'setInterval', 'clearInterval', 'setTimeout', 'clearTimeout'] })
    canManage.value = true
    api.mockReset()
  })

  afterEach(() => {
    vi.useRealTimers()
  })

  it('does not request device data without settings permission', async () => {
    canManage.value = false
    const wrapper = mount(ConnectSettings)
    await flushPromises()
    expect(api).not.toHaveBeenCalled()
    expect(wrapper.find('button').exists()).toBe(false)
    wrapper.unmount()
  })

  it('enables Connect and clears the QR when the paired device appears', async () => {
    respond({ ...empty, enabled: false })
    const wrapper = mount(ConnectSettings)
    await flushPromises()
    respond(empty)
    await wrapper.get('[role="switch"]').trigger('click')
    await flushPromises()
    expect(api).toHaveBeenLastCalledWith(endpoint, expect.objectContaining({ method: 'PUT', body: JSON.stringify({ enabled: true, relay: null }) }))
    respond({ id: 'id', expiresAt: Date.now() + 300000, payload: 'one-use' })
    await wrapper.get('section:last-of-type button').trigger('click')
    await flushPromises()
    expect(api).toHaveBeenLastCalledWith(endpoint + '/invitations', { method: 'POST' })
    expect(wrapper.find('svg[role="img"] path').exists()).toBe(true)
    respond({ ...empty, devices: [{ id: 'd'.repeat(64), name: 'My phone', pairedAt: Date.now() }] })
    await vi.advanceTimersByTimeAsync(3000)
    expect(wrapper.text()).toContain('My phone')
    expect(wrapper.find('svg[role="img"]').exists()).toBe(false)
    await vi.advanceTimersByTimeAsync(3000)
    expect(api).toHaveBeenCalledTimes(4)
    wrapper.unmount()
  })

  it('removes expired codes locally even if the status request is still in flight', async () => {
    respond(empty)
    const wrapper = mount(ConnectSettings)
    await flushPromises()
    respond({ id: 'id', expiresAt: Date.now() + 1000, payload: 'one-use' })
    await wrapper.get('section:last-of-type button').trigger('click')
    await flushPromises()
    expect(wrapper.find('svg[role="img"]').exists()).toBe(true)
    api.mockReturnValueOnce(new Promise(() => {}))
    await vi.advanceTimersByTimeAsync(1000)
    expect(wrapper.find('svg[role="img"]').exists()).toBe(false)
    wrapper.unmount()
  })
})
