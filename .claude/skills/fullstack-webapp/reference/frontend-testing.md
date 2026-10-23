# Frontend testing: Vitest unit/component tests + Playwright browser tests

Two layers:

| Layer | Tool | Runs against | Command |
|---|---|---|---|
| Unit / component | Vitest + `@vue/test-utils`, jsdom | nothing: `fetch` is stubbed, or the `api` module is mocked | `pnpm test` |
| Browser (e2e) | `@playwright/test`, system Chrome | the production frontend build + the real backend binary + a real Postgres | `pnpm test:e2e` |

Rules:
- **Browser tests are hermetic.** Every third-party service is stubbed: a local stub server for
  anything the *backend* calls, wired in through the backend's endpoint `Config` fields (the
  same seam the backend tests use for wiremock), and `context.route()` for anything the
  *browser* loads (widget scripts). Every other outbound request is aborted, so a test can't
  silently depend on the internet. Do a live check against real providers by hand, never in CI.
- **Test the production build** (`vite build && vite preview`), not the dev server: it's what
  ships, and the dev server's dependency re-optimization can reload the page mid-test.
- **Serial, with a clean database per test**: `workers: 1` and an auto fixture that truncates
  every table (migrations stay applied).
- **Separate ports** from the everyday dev servers (e.g. backend 3100, preview 4173, stub 4010),
  so you can run the tests while developing. The Vite `/api` proxy target comes from an env var
  for this.
- **The browser uses UTC** (`timezoneId: 'UTC'`) when the backend's "today" is UTC.
- Unit tests live next to the code as `*.test.ts` under `src/`. Browser tests live in
  `frontend/e2e/`. Both are type-checked by `vue-tsc -b`.

Install: `pnpm add -D vitest @vue/test-utils jsdom @playwright/test pg @types/pg`.
`package.json` scripts: `"test": "vitest run"`, `"test:e2e": "sh e2e/run.sh"`.

## vite.config.ts

```ts
/// <reference types="vitest/config" />
import vue from '@vitejs/plugin-vue'
import { defineConfig } from 'vite'

// The browser tests run their own backend on another port, so the dev/preview proxy target is
// overridable; everyday `pnpm dev` keeps using :3000.
const apiTarget = process.env.APP_API_TARGET ?? 'http://127.0.0.1:3000'

export default defineConfig({
  plugins: [vue()],
  server: { proxy: { '/api': { target: apiTarget, changeOrigin: false } } },
  // `vite preview` (used by the browser tests) inherits server.proxy.
  test: {
    environment: 'jsdom',
    include: ['src/**/*.test.ts'], // keeps Vitest away from e2e/
  },
})
```

`tsconfig.node.json`: include `"playwright.config.ts", "e2e/**/*.ts"` and add `"DOM"` to `lib`,
because `page.evaluate` callbacks reference `document`/`fetch`.

`.gitignore` / `.dockerignore`: `e2e/.tmp`, `test-results`, `playwright-report`, `blob-report`.

## Unit tests

### API client: stub `fetch`, cover the session logic

The client's 401 → refresh → replay logic is the most valuable thing to unit test. Use a fake
backend whose token is "expired" until `/auth/refresh` is called:

```ts
// src/api/client.test.ts
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { api, ApiError, onSessionExpired } from './client'

const UNAUTHORIZED = { error: 'unauthorized', code: 'unauthorized' }
const json = (status: number, body: unknown) => new Response(JSON.stringify(body), { status })

let calls: string[]
let handler: (url: string, init?: RequestInit) => Response
let expired: number

function expiringSession(refreshOk = true): typeof handler {
  let tokenValid = false
  return (url) => {
    if (url === '/api/auth/refresh') {
      tokenValid = refreshOk
      return refreshOk ? json(200, {}) : json(401, UNAUTHORIZED)
    }
    return tokenValid ? json(200, { ok: true }) : json(401, UNAUTHORIZED)
  }
}

beforeEach(() => {
  calls = []
  expired = 0
  onSessionExpired(() => expired++)
  vi.stubGlobal('fetch', async (url: string, init?: RequestInit) => {
    calls.push(`${init?.method ?? 'GET'} ${url}`)
    return handler(url, init)
  })
})
afterEach(() => vi.unstubAllGlobals())

it('refreshes an expired access token and replays the request once', async () => {
  handler = expiringSession()
  await expect(api.get('/items')).resolves.toEqual({ ok: true })
  expect(calls).toEqual(['GET /api/items', 'POST /api/auth/refresh', 'GET /api/items'])
})

it('shares one refresh between concurrent 401s', async () => {
  handler = expiringSession()
  await Promise.all([api.get('/a'), api.get('/b'), api.post('/c', { x: 1 })])
  expect(calls.filter((c) => c === 'POST /api/auth/refresh')).toHaveLength(1)
})
```

Cover these cases:
- the refresh fails: the expiry callback fires once and an `ApiError` 401 surfaces;
- no refresh is attempted for login, register, refresh or logout;
- `/auth/me` does refresh;
- a replay that still 401s doesn't loop;
- the body survives the replay, and a 204 returns `undefined`;
- error bodies become `ApiError`, with a fallback when the body isn't JSON.

Under `erasableSyntaxOnly`, type a caught error explicitly:
`(await p.catch((e: unknown) => e)) as ApiError`.

### Stores: mock the api module

```ts
// src/stores/stores.test.ts
import { beforeEach, expect, it, vi } from 'vitest'
import { createPinia, setActivePinia } from 'pinia'

vi.mock('../api/client', () => ({
  api: { get: vi.fn(), post: vi.fn(), patch: vi.fn(), delete: vi.fn() },
}))
const { api } = await import('../api/client')
const { useItemsStore } = await import('./items')

beforeEach(() => {
  setActivePinia(createPinia())
  vi.resetAllMocks()
})

it('removes a deleted item from every list holding it', async () => {
  const store = useItemsStore()
  store.mine = [item({ id: 'a' }), item({ id: 'b' })]
  vi.mocked(api.delete).mockResolvedValue(undefined)
  await store.remove('a')
  expect(api.delete).toHaveBeenCalledWith('/items/a')
  expect(store.mine.map((i) => i.id)).toEqual(['b'])
})

it('leaves state untouched when the call fails', async () => {
  const store = useItemsStore()
  store.mine = [item({ id: 'a' })]
  vi.mocked(api.delete).mockRejectedValue(new Error('403'))
  await expect(store.remove('a')).rejects.toThrow('403')
  expect(store.mine).toHaveLength(1)
})
```

Use a small factory per DTO, e.g. `const item = (over: Partial<Item> = {}): Item => ({ ...defaults, ...over })`.

### Components: mount, interact, assert emits and store calls

```ts
import { flushPromises, mount } from '@vue/test-utils'

it('emits an empty date as null and trims the text', async () => {
  const wrapper = mount(ItemForm, { props: { submitLabel: 'Create' } })
  await wrapper.find('textarea').setValue('  hello  ')
  await wrapper.find('form').trigger('submit')
  expect(wrapper.emitted('submit')).toEqual([[{ text: 'hello', date: null }]])
})

it('saves through the store', async () => {
  setActivePinia(createPinia())
  const update = vi.spyOn(useItemsStore(), 'update').mockResolvedValue(item())
  const wrapper = mount(OwnItem, { props: { item: item() }, global: { stubs: { HeavyChild: true } } })
  await wrapper.find('select').setValue('public')
  await flushPromises()
  expect(update).toHaveBeenCalledWith('i1', { status: 'public' })
})

it('only deletes after confirmation', async () => {
  const confirm = vi.spyOn(window, 'confirm').mockReturnValueOnce(false)
  // ...click Delete, expect no call; then confirm.mockReturnValueOnce(true), expect the call
})
```

To export a type from an SFC, put it in a separate plain `<script lang="ts">` block next to
`<script setup>`.

**Check that the tests bite.** Break the code on purpose (re-allow a forbidden action, drop the
refresh deduplication) and confirm the matching test fails, then restore it.

## Browser tests

### playwright.config.ts

```ts
import { mkdirSync, writeFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { defineConfig } from '@playwright/test'

const databaseUrl = process.env.APP_E2E_DATABASE_URL
if (!databaseUrl) throw new Error('APP_E2E_DATABASE_URL is not set — run via `pnpm test:e2e`')

const BACKEND_PORT = 3100
const PREVIEW_PORT = 4173
const STUB_PORT = 4010
const backendBin = resolve(process.env.APP_BACKEND_BIN ?? '../backend/target/debug/<app>-backend')

// The backend reads config only from a file. cookie_domain must match the browser's host
// (localhost); third-party endpoints point at the local stub.
const configPath = resolve('e2e/.tmp/config.toml')
mkdirSync(resolve('e2e/.tmp'), { recursive: true })
const stub = `http://127.0.0.1:${STUB_PORT}`
writeFileSync(configPath, `[app]
paseto_key = "BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc="
cookie_domain = "localhost"
listen_addr = "127.0.0.1:${BACKEND_PORT}"

[database]
url = "${databaseUrl}"

[some_api]
endpoint = "${stub}/some-api"
`)

export default defineConfig({
  testDir: 'e2e',
  workers: 1, // every test truncates the database
  fullyParallel: false,
  forbidOnly: !!process.env.CI,
  retries: process.env.CI ? 1 : 0,
  reporter: process.env.CI ? [['list'], ['html', { open: 'never' }]] : 'list',
  use: {
    baseURL: `http://localhost:${PREVIEW_PORT}`,
    channel: 'chrome', // system Chrome (preinstalled on GitHub's ubuntu runners): no download
    timezoneId: 'UTC',
    trace: 'retain-on-failure',
  },
  webServer: [
    { command: 'node e2e/stub-server.mjs', env: { STUB_PORT: String(STUB_PORT) }, url: `${stub}/health` },
    {
      // Same order as a deploy: migrate, then serve.
      command: `"${backendBin}" --config "${configPath}" migrate && exec "${backendBin}" --config "${configPath}"`,
      env: { RUST_LOG: 'warn' },
      url: `http://127.0.0.1:${BACKEND_PORT}/api/healthz`,
    },
    {
      command: `pnpm build && pnpm exec vite preview --port ${PREVIEW_PORT} --strictPort`,
      env: { APP_API_TARGET: `http://127.0.0.1:${BACKEND_PORT}` },
      url: `http://localhost:${PREVIEW_PORT}`,
      timeout: 120_000,
    },
  ],
})
```

Use `localhost` rather than `127.0.0.1` in `baseURL`: the backend's cookies are
`Domain=localhost; Secure`, and Chrome treats `http://localhost` as a secure context.

### e2e/stub-server.mjs: stand-ins for third parties the backend calls

Use plain `.mjs` so it runs on any Node version. Serve canned responses that are **valid for
the real protocol**: a backend that validates strictly (for example, oEmbed `video`/`rich`
responses must carry `width` and `height`) silently stores nothing for an invalid stub
response. Add a magic input (e.g. a URL containing `broken`) that returns a 500, to test the
degradation path.

```js
import { createServer } from 'node:http'
const port = Number(process.env.STUB_PORT ?? 4010)
createServer((req, res) => {
  const { pathname, searchParams } = new URL(req.url, 'http://stub')
  if (pathname === '/health') return res.writeHead(200).end()
  const input = searchParams.get('url') ?? ''
  if (input.includes('broken')) return res.writeHead(500).end()
  res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ /* canned */ }))
}).listen(port, '127.0.0.1')
```

### e2e/fixtures.ts

```ts
import { test as base, expect, type BrowserContext, type Page } from '@playwright/test'
import pg from 'pg'
export { expect }

export const day = (offset = 0) => new Date(Date.now() + offset * 86_400_000).toISOString().slice(0, 10)
export const PASSWORD = 'correcthorsebattery'

export interface User {
  name: string
  context: BrowserContext
  page: Page
  /** fetch from inside the page: same origin, the browser's own auth cookies */
  api: <T = any>(method: string, path: string, body?: unknown) => Promise<{ status: number; body: T }>
}

/** No test may reach the internet: stub widget scripts the browser loads, block the rest. */
export async function isolate(context: BrowserContext) {
  await context.route(/^https?:\/\/(?!localhost[:/]|127\.0\.0\.1[:/])/, (route) =>
    route.request().url() === 'https://widget.example.com/embed.js'
      ? route.fulfill({ contentType: 'application/javascript', body: WIDGET_STUB })
      : route.abort('blockedbyclient'),
  )
}

export async function login(page: Page, name: string) {
  await page.goto('/login')
  await page.fill('#username', name)
  await page.fill('#password', PASSWORD)
  await page.click('button[type=submit]')
  await page.waitForURL('/') // the post-login redirect must not race later clicks
}

type Fixtures = {
  sql: <R = any>(text: string, params?: unknown[]) => Promise<R[]>
  newUser: (name: string, options?: { admin?: boolean }) => Promise<User>
}

export const test = base.extend<Fixtures, { db: pg.Client }>({
  db: [async ({}, use) => {
    const client = new pg.Client({ connectionString: process.env.APP_E2E_DATABASE_URL })
    await client.connect()
    await use(client)
    await client.end()
  }, { scope: 'worker' }],

  // Auto: every test starts from empty tables.
  sql: [async ({ db }, use) => {
    await db.query('TRUNCATE users, items /* every table */ CASCADE')
    await use(async (text, params) => (await db.query(text, params)).rows)
  }, { auto: true }],

  context: async ({ context }, use) => {
    await isolate(context)
    await use(context)
  },

  // Registers through the real UI, in its own browser context (= its own device).
  newUser: async ({ browser, baseURL, sql }, use) => {
    const contexts: BrowserContext[] = []
    await use(async (name, { admin = false } = {}) => {
      const context = await browser.newContext({ baseURL, timezoneId: 'UTC' }) // `use` options aren't inherited
      contexts.push(context)
      await isolate(context)
      const page = await context.newPage()
      page.on('dialog', (d) => d.accept())
      await page.goto('/register')
      // ...fill #username/#email/#password, submit, await page.waitForURL('/')
      if (admin) {
        // No route grants admin (by design): do what an operator would, then log in again so the
        // new access token carries the claim.
        await sql('UPDATE users SET is_admin = true WHERE username = $1', [name])
        await login(page, name)
      }
      const api: User['api'] = async <T>(method: string, path: string, body?: unknown) =>
        (await page.evaluate(async ([method, path, body]) => {
          const r = await fetch(`/api${path}`, {
            method, credentials: 'include',
            headers: body ? { 'Content-Type': 'application/json' } : {},
            body: body ? JSON.stringify(body) : undefined,
          })
          return { status: r.status, body: await r.json().catch(() => null) }
        }, [method, path, body] as const)) as { status: number; body: T }
      return { name, context, page, api }
    })
    for (const c of contexts) await c.close()
  },
})
```

Spec files import with the `.ts` extension (`from './fixtures.ts'`), as `nodenext` requires.

### What to cover, and how to write it

Cover:
- **Sessions:**
  - the cookie flags as the browser stores them (`context.cookies()`), and `document.cookie === ''`;
  - anonymous requests 401 (via the `request` fixture);
  - an expired access token: `context.clearCookies({ name: 'access_token' })`, then assert the
    `refresh` → replay sequence and the reload case;
  - both tokens gone: the user lands on login with a redirect;
  - "log out everywhere" across two contexts.
- **Every role-gated page:** the UX guard redirects, and the API returns 403 (the real gate).
- **Each feature's happy path through the UI,** plus its server-side errors shown in the UI
  (409, 400).
- **Visibility and authorization across two users.**
- **Third-party integrations through the stubs,** including the provider-failure fallback.
- **The OpenAPI document** lists every path the frontend calls.

Write them like this:
- **Assert with Playwright's auto-waiting `expect`** (`toBeVisible`, `toHaveURL`, `toHaveCount`,
  `toHaveAttribute`, `expect.poll` for DB state), never with fixed sleeps.
- **Wait for the app to settle before changing state underneath it.** Wait for the post-login
  redirect, and for a page's data to load before clearing cookies. Otherwise the test races the
  app's own correct reaction.
- **Locator pitfalls:**
  - Use exact names when one name is a substring of another
    (`getByRole('link', { name: 'Admin', exact: true })` when a user is called "admin").
  - Scope to a region when a name repeats (`getByRole('navigation').getByRole('link', ...)`).
  - When an element's text moves into an input value (edit mode), locate it by position.
- **When asserting network calls,** filter to the ones under test. Earlier page loads can land late.

### e2e/run.sh: one command locally, CI provides its own database

```sh
#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
cargo build --manifest-path ../backend/Cargo.toml

if [ -z "${APP_E2E_DATABASE_URL:-}" ]; then
  # First engine that actually answers (a `docker` CLI may exist without a reachable daemon).
  engine=
  for candidate in docker podman; do
    if "$candidate" info >/dev/null 2>&1; then engine=$candidate; break; fi
  done
  [ -n "$engine" ] || { echo "Need Docker or Podman, or set APP_E2E_DATABASE_URL" >&2; exit 1; }
  name="app-e2e-pg-$$"
  # Fully qualified image: podman doesn't resolve short names without registry config.
  "$engine" run -d --rm --name "$name" -e POSTGRES_PASSWORD=e2e -p 127.0.0.1::5432 \
    docker.io/library/postgres:16 >/dev/null
  trap '"$engine" stop "$name" >/dev/null 2>&1 || true' EXIT INT TERM
  port=$("$engine" port "$name" 5432/tcp | head -n1 | sed 's/.*://')
  until "$engine" exec "$name" pg_isready -U postgres >/dev/null 2>&1; do sleep 0.5; done
  export APP_E2E_DATABASE_URL="postgres://postgres:e2e@127.0.0.1:${port}/postgres"
fi

pnpm exec playwright test "$@"   # extra args pass through: a file, --ui, --grep ...
```

### Running in CI

All CI needs is a Postgres service and the env var. On `ubuntu-latest`, Chrome is preinstalled:

```yaml
test-e2e:
  runs-on: ubuntu-latest
  services:
    postgres:
      image: postgres:16
      env: { POSTGRES_PASSWORD: e2e }
      ports: ['5432:5432']
      options: --health-cmd pg_isready --health-interval 5s --health-timeout 5s --health-retries 10
  env:
    APP_E2E_DATABASE_URL: postgres://postgres:e2e@127.0.0.1:5432/postgres
  defaults: { run: { working-directory: frontend } }
  steps:
    - uses: actions/checkout@v7
    - uses: dtolnay/rust-toolchain@stable
    - uses: Swatinem/rust-cache@v2
      with: { workspaces: backend }
    - uses: actions/setup-node@v7
      with: { node-version: 22 }
    - run: corepack enable
    - run: pnpm install --frozen-lockfile
    - run: pnpm test:e2e
    - uses: actions/upload-artifact@v7
      if: failure()
      with:
        name: playwright-report
        path: |
          frontend/playwright-report/
          frontend/test-results/
```

Check the actions' current major versions when you copy this.
