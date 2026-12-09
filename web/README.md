# Kobo Frontend Monorepo (Bun + React 19 + shadcn/ui + Cloudflare Workers)

Engineered as a multi-platform **Bun Workspace Monorepo** ready to share core domain contracts, API clients, and design tokens across **Web (Cloudflare Workers)**, **Desktop (Tauri v2)**, and **Mobile (Capacitor / Expo)**.

## Workspace Architecture

| Package | Role | Platform Dependencies |
|---|---|---|
| `packages/sdk` (`@kobo/sdk`) | Domain types, pure Sans-I/O selectors, typed `KoboClient` | Zero DOM / Zero React (Web, Worker, Desktop, Mobile) |
| `packages/tokens` (`@kobo/tokens`) | Shared OKLCH Linear-inspired Dark & Light tokens | TypeScript + CSS variables (`shadcn/ui` compatible) |
| `apps/console` (`@kobo/console`) | Vite + React 19 + Tailwind v4 + `shadcn/ui` Mission Control | Builds static `dist/` for CF Workers, Tauri, Capacitor, and `kobo serve` |
| `apps/worker` (`@kobo/worker`) | Cloudflare Workers Edge Control Plane (`wrangler.jsonc`) | Serves `apps/console/dist` + KV telemetry ingest / upstream proxy |

## Commands

```bash
cd web
bun install
bun run check        # Biome lint/format + tsc strict + bun test + Vite build + Wrangler dry-run
bun run dev          # Local Vite dev server (proxies /api -> http://127.0.0.1:8787)
bun run dev:worker   # Local Cloudflare Worker + built UI preview
```

## Adding shadcn/ui Components

```bash
cd web/apps/console
bunx shadcn@latest add sheet tabs command
```

## Deploying to Cloudflare Workers

```bash
cd web
bun run build
cd apps/worker
wrangler kv namespace create KOBO_STATE
# Bind returned KV id in web/apps/worker/wrangler.jsonc
wrangler secret put KOBO_INGEST_TOKEN
wrangler deploy
```

## Where console code lives

Everything is under `apps/console/src`. A tab's name in the code is its URL: `#/inbox` is `pages/inbox.tsx`.

| Folder | Holds |
| --- | --- |
| `App.tsx` | Loads the data and picks the page |
| `shell/` | What surrounds every page: top bar, page head, command palette, request form, shortcuts |
| `pages/` | One file per tab, or a folder when a tab has parts of its own (`issues/`, `projects/`, `agents/`) |
| `components/` | Pieces used by more than one page; `components/ui/` is the basic controls |
| `street/`, `site.css` | The night street, on the public pages and in the page heads |
| `lib/`, `hooks/` | Logic without markup, with its tests |
