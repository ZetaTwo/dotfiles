# Frontend: Vue 3 + TS + Pinia + Vite (pnpm)

## Scaffold

```sh
pnpm create vite@latest frontend -- --template vue-ts
cd frontend && pnpm add vue-router pinia && pnpm install
```

Always use **pnpm**, never npm or yarn. Scripts: `pnpm dev`, `pnpm build` (`vue-tsc -b && vite build`).

## vite.config.ts

```ts
import vue from '@vitejs/plugin-vue'
import { defineConfig } from 'vite'

export default defineConfig({
  plugins: [vue()],
  server: {
    // Single origin in dev: the browser only ever talks to :5173, so auth cookies stay
    // same-site and no CORS is needed. Wherever the app is hosted must do the same.
    proxy: {
      '/api': {
        target: 'http://127.0.0.1:3000',
        changeOrigin: false,
      },
    },
  },
})
```

## src/main.ts

```ts
import { createApp } from 'vue'
import { createPinia } from 'pinia'
import App from './App.vue'
import router from './router'
import { onSessionExpired } from './api/client'
import { useAuthStore } from './stores/auth'
import './style.css'

const app = createApp(App)
app.use(createPinia())
app.use(router)

// The refresh token couldn't renew the session (expired, or revoked by "log out everywhere"):
// drop the stale user, and leave a page that needs one for the login form.
onSessionExpired(() => {
  useAuthStore().user = null
  const current = router.currentRoute.value
  if (current.meta.requiresAuth || current.meta.requiresAdmin) {
    router.push({ name: 'login', query: { redirect: current.fullPath } })
  }
})

app.mount('#app')
```

## src/api/client.ts

The access token lives 15 minutes and the refresh token 30 days (backend-auth.md). Without the
refresh-and-replay below, every user appears logged out after 15 minutes. Unit-test this logic
(frontend-testing.md).

```ts
import type { ApiErrorBody } from './types'

export class ApiError extends Error {
  status: number
  code: string

  constructor(status: number, body: ApiErrorBody) {
    super(body.error)
    this.status = status
    this.code = body.code
  }
}

// Endpoints whose 401 means "wrong credentials" or "no session", not "access token expired" —
// retrying them after a refresh would be pointless (or, for /auth/refresh itself, a loop).
const NO_REFRESH_PATHS = new Set(['/auth/login', '/auth/register', '/auth/refresh', '/auth/logout'])

let sessionExpiredHandler: () => void = () => {}

/** Called when a request 401s and the refresh token can't renew the session either. */
export function onSessionExpired(handler: () => void) {
  sessionExpiredHandler = handler
}

let refreshInFlight: Promise<boolean> | null = null

/**
 * Rotates the access/refresh token pair via the refresh cookie (scoped to /api/auth/refresh, so
 * only this call sends it). Concurrent 401s share one refresh: the refresh token rotates on use,
 * so a second parallel refresh would race the first.
 */
function refreshSession(): Promise<boolean> {
  refreshInFlight ??= fetch('/api/auth/refresh', { method: 'POST', credentials: 'include' })
    .then((response) => response.ok)
    .catch(() => false)
    .finally(() => {
      refreshInFlight = null
    })
  return refreshInFlight
}

async function request<T>(path: string, init?: RequestInit, retried = false): Promise<T> {
  const response = await fetch(`/api${path}`, {
    credentials: 'include',
    headers: init?.body ? { 'Content-Type': 'application/json' } : undefined,
    ...init,
  })

  // The access token lives 15 minutes; the refresh token 30 days. An expired access token
  // surfaces as a 401 here — renew it once and replay the request.
  if (response.status === 401 && !retried && !NO_REFRESH_PATHS.has(path)) {
    if (await refreshSession()) {
      return request<T>(path, init, true)
    }
    sessionExpiredHandler()
  }

  if (response.status === 204) {
    return undefined as T
  }

  const body = await response.json().catch(() => null)

  if (!response.ok) {
    throw new ApiError(response.status, body ?? { error: response.statusText, code: 'unknown' })
  }

  return body as T
}

export const api = {
  get: <T>(path: string) => request<T>(path),
  post: <T>(path: string, data?: unknown) =>
    request<T>(path, { method: 'POST', body: data !== undefined ? JSON.stringify(data) : undefined }),
  patch: <T>(path: string, data?: unknown) =>
    request<T>(path, { method: 'PATCH', body: data !== undefined ? JSON.stringify(data) : undefined }),
  delete: <T>(path: string) => request<T>(path, { method: 'DELETE' }),
}
```

## src/api/types.ts

Hand-written, not generated. Keep this header:

```ts
// Mirrors the Rust DTOs in backend/src/models/* and backend/src/routes/* by convention —
// hand-written, not generated; check against GET /api/openapi.json if they drift. Dates are ISO
// strings as sent by serde (NaiveDate -> "YYYY-MM-DD", DateTime<Utc> -> RFC3339).

export type Uuid = string

export interface ApiErrorBody {
  error: string
  code: string
}

export interface User {
  id: Uuid
  username: string
  is_admin: boolean
}

export type ItemVisibility = 'draft' | 'private' | 'public' // serde rename_all = "lowercase"

export interface Item {
  id: Uuid
  user_id: Uuid
  status: ItemVisibility
  text_content: string | null // Option<T> -> T | null
  created_at: string
}
```

Field names stay snake_case, matching serde exactly. Don't add a camelCase mapping layer.

## Pinia setup stores

```ts
// src/stores/auth.ts
import { computed, ref } from 'vue'
import { defineStore } from 'pinia'
import { api } from '../api/client'
import type { User } from '../api/types'

export const useAuthStore = defineStore('auth', () => {
  const user = ref<User | null>(null)
  const bootstrapped = ref(false)
  const isAuthenticated = computed(() => user.value !== null)

  async function bootstrap() {
    try {
      user.value = await api.get<User>('/auth/me')
    } catch {
      user.value = null
    } finally {
      bootstrapped.value = true
    }
  }

  async function login(username: string, password: string) {
    user.value = await api.post<User>('/auth/login', { username, password })
  }

  async function register(username: string, email: string, password: string) {
    await api.post<User>('/auth/register', { username, email, password })
    await login(username, password)
  }

  async function logout() {
    await api.post('/auth/logout')
    user.value = null
  }

  // Bumps token_generation server-side, revoking every session's refresh token — other devices
  // drop out once their 15-minute access token expires. Offer it on an account page.
  async function logoutAll() {
    await api.post('/auth/logout-all')
    user.value = null
  }

  const isAdmin = computed(() => user.value?.is_admin ?? false)

  return { user, bootstrapped, isAuthenticated, isAdmin, bootstrap, login, register, logout, logoutAll }
})
```

A resource store exposes state refs plus `loading`/`notFound` flags:

```ts
export const useItemsStore = defineStore('items', () => {
  const current = ref<Item | null>(null)
  const loading = ref(false)
  const notFound = ref(false)

  async function fetchOne(id: string) {
    loading.value = true
    notFound.value = false
    current.value = null
    try {
      current.value = await api.get<Item>(`/items/${id}`)
    } catch {
      notFound.value = true
    } finally {
      loading.value = false
    }
  }

  return { current, loading, notFound, fetchOne }
})
```

Refetch on every view entry when the server returns non-deterministic data (randomized order,
etc.), because a cached list would be wrong.

## src/router/index.ts

```ts
import { createRouter, createWebHistory } from 'vue-router'
import { useAuthStore } from '../stores/auth'

const router = createRouter({
  history: createWebHistory(),
  routes: [
    { path: '/', name: 'home', component: () => import('../views/HomeView.vue') },
    {
      path: '/mine',
      name: 'mine',
      component: () => import('../views/MineView.vue'),
      meta: { requiresAuth: true },
    },
    {
      path: '/admin',
      name: 'admin',
      component: () => import('../views/AdminView.vue'), // lazy chunk: regular users never load it
      meta: { requiresAdmin: true },
    },
    { path: '/login', name: 'login', component: () => import('../views/LoginView.vue') },
    { path: '/register', name: 'register', component: () => import('../views/RegisterView.vue') },
  ],
})

// UX only — the backend is the real gate.
router.beforeEach(async (to) => {
  const auth = useAuthStore()
  if (!auth.bootstrapped) {
    await auth.bootstrap()
  }
  if ((to.meta.requiresAuth || to.meta.requiresAdmin) && !auth.isAuthenticated) {
    return { name: 'login', query: { redirect: to.fullPath } }
  }
  if (to.meta.requiresAdmin && !auth.isAdmin) {
    return { name: 'home' }
  }
})

export default router
```

Don't call `bootstrap()` in App.vue as well. The guard already does it before the first
navigation resolves.

## Views

`<script setup lang="ts">`, with stores loaded in `onMounted`. Templates branch on
`loading` → `notFound` → data:

```vue
<template>
  <section>
    <p v-if="items.loading" class="muted">Loading…</p>
    <p v-else-if="items.notFound" class="muted">Nothing here.</p>
    <template v-else-if="items.current">...</template>
  </section>
</template>
```

Discriminated rendering uses one branch-point component (e.g. `ItemRenderer.vue` switching on
`kind`/`platform`). The variant components share a prop contract and know nothing about each
other.

## Theming

`index.html`: `<html lang="en" data-theme="minimal">`.

```css
/* src/theme/theme-base.css
 * Custom-property contract only — no values here. Each theme-*.css supplies the values;
 * components consume var(--...) and never branch on which theme is active. */
:root {
  --color-bg: initial;
  --color-text: initial;
  --color-muted: initial;
  --color-accent: initial;
  --color-border: initial;
  --font-display: initial;
  --font-ui: initial;
  --radius-card: initial;
  --border-style: initial;
  --shadow-card: initial;
}
```

```css
/* src/theme/theme-minimal.css — the default theme. */
:root[data-theme='minimal'] {
  --color-bg: #ffffff;
  --color-text: #1a1a1a;
  --color-muted: #6b6b6b;
  --color-accent: #2b5fd9;
  --color-border: #e2e2e2;
  --font-display: system-ui, sans-serif;
  --font-ui: system-ui, sans-serif;
  --radius-card: 4px;
  --border-style: solid;
  --shadow-card: none;
}

@media (prefers-color-scheme: dark) {
  :root[data-theme='minimal'] {
    --color-bg: #17181a;
    --color-text: #ececec;
    --color-muted: #9a9a9a;
    --color-accent: #6c93f2;
    --color-border: #333438;
  }
}
```

`style.css` imports both, sets `html { color-scheme: light dark; }` and
`body { background: var(--color-bg); color: var(--color-text); font-family: var(--font-ui); }`,
and defines a small set of utility classes (`.muted`, `.error`, `.card`, `.field`, `.actions`,
`.app-shell`, `.app-nav`). Plain CSS with no CSS framework.
