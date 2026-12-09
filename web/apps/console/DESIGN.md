# Console design language

Kobo is a workshop (工房), and the console is the inside of the street on the public pages: the same night,
Helix Mono, one signal-yellow block for what waits on the founder. The list patterns come from
the client of [yetone/magpie](https://github.com/yetone/magpie), the quality floor from Apple's HIG. Reference screenshots are in [`docs/magpie/`](docs/magpie/); the originals are
`site/public/img/*-zh-light.png` in yetone/magpie.

| Screenshot | Shows |
| --- | --- |
| [agents-zh-light.png](docs/magpie/agents-zh-light.png) | Shell, a list card of rows, status dot + word + fact, toggles |
| [routing-zh-light.png](docs/magpie/routing-zh-light.png) | Live strip, one-sentence decision, big numbers |
| [add-zh-light.png](docs/magpie/add-zh-light.png), [providers-light.png](docs/magpie/providers-light.png), [panel-light.png](docs/magpie/panel-light.png) | Adding things: tile grid, minimal form |

## Shell

- Night is the default: blue-black canvas (`--app-shell`), indigo cards (`--surface`), hairline borders, no shadow. Light is a choice made with the toggle (`kobo-look`): cool gray canvas, white cards. The bar and the page head are night in both.
- Top bar (`shell/top-nav.tsx`): a full-width night bar. Logo, then plain text tabs with a lamp-yellow underline under the current one, then the live status, 新需求 and the icon buttons. No sidebar.
- The bar and the pages share one 1200px column.
- Tabs: 总览 · 项目 · 智能体 · 待办 · 花费 · 运维. 工单 and 运行记录 are drill-down detail, after a thin divider.
- Each page opens with `NightHead` (`street/street.tsx`): a 28px title and one plain sentence in the night sky, beside the street. A workshop is lit only while tickets are being worked on there, with their number under it (`streetCounts`); without a usable agent the street is dark. On a phone only 总览 shows the street.
- 总览 and a project's page bring their own heading.

## Lists (the core pattern)

- One white card holding rows separated by hairline dividers, not a stack of separately boxed cards.
  `components/ui/section.tsx` is that card, with a plain gray label above it. The label is not uppercase.
- Row:
  - a 32px icon or initial;
  - a title, medium weight, about 16px (`text-title-sm`);
  - a gray subtitle that starts with a status dot and a status word, then one short fact, e.g. 「● 进行中 · 3 个需求，2 个已完成」;
  - compact controls on the right: a gray rounded pill, a 「待你处理 1 ›」 link, a toggle.
- Long lists collapse: 「显示其余 N 个 ⌄」 centered at the bottom of the card.
- Secrets are never shown, only masked: 「● sk-d…0000」.

## Activity

`components/activity-log.tsx` tells what happened, newest first, on the ticket, project and 运维 pages:
a rail of dots, one sentence per step (who did what), the ticket as a chip, the time on the right.
A run in flight leads with a pulsing dot. `lib/activity.ts` turns ledger events into the sentences.

## Runs

`components/run-session.tsx` reads a run as a conversation, on 运行记录 and the ticket page: what the agent
said, its tool calls folded into one line in between (「读文件 3 次，运行命令 2 次」), errors in red, the raw
output folded away at the end. `lib/runs.ts` turns exit codes into words (「Claude 开发，没登录」) and merges
the same failure into one row with a count. Never show raw JSON first.

## Adding things

- A provider (Claude, Codex, Gemini) is one row and one credential. Kobo's profiles per role never show.
- 「接入」 opens a small dialog: one input, one button. Kobo works out which kind of key was pasted and saves it for every profile of that provider.
- Anything that needs a terminal is folded under the input.

## Live state

- Say what the system is doing right now, in words: 「回答中…」, 「限流 · 6 秒后恢复」 (muted red).
- On 总览 that sentence is the page heading. Lines break between clauses, never inside a word.
- What waits on the founder is the one solid block: `--signal`, dark text, one button. Use it nowhere else.
- Progress is a line of cells, one per ticket (`TicketLine`): ink done, cobalt in progress, red failed, gray queued. A legend with words and counts (`StageCounts`) goes with it.

## Type and color

- Helix Mono for Latin and digits, PingFang SC for Chinese. Self-hosted in `src/fonts` under the SIL OFL 1.1. Weights 400, 500 and 600 only.
- Word spaces are tightened outside code, because a monospace space is too wide between Chinese and digits.
- Sizes come from the scale in `index.css` (`text-micro` to `text-figure`), never `text-[11px]`. A new size must also be registered in `lib/utils.ts`, or `cn` drops it.
- `font-mono` marks ids, SHAs, commands and output: same face, full-width spaces.
- Text is at least 4.5:1 on cards and on the canvas, in both themes. `--faint-foreground` is the lightest text allowed.
- Corners: cards and dialogs `rounded-2xl` (10px), blocks inside them `rounded-xl` (8px), controls `rounded-lg` (6px), status pills full.
- On touch screens the main buttons are 44px high (`pointer-coarse:`). `prefers-contrast: more` turns gray text and borders to ink.
- Empty values are words (无, 未设置, 未开始) or nothing, never a dash.
- Primary text is near-black; secondary text is gray (`--muted-foreground`).
- Use color only for meaning:
  - green dot (`--state-live`): ok or moving;
  - amber (`--state-warn`): waiting on someone;
  - muted red (`--state-danger`): failed or stuck;
  - gray: resting.
- Charts use `--series-1` to `--series-5`, one per project; never a status color.
- No gradients except the sky, no colored panels except the decision block, and no dense tables on primary pages.
- Calm and sparse. Use few words, all of them plain Chinese.
- No internal jargon on primary surfaces: no ticket stages, "gate", PR numbers or ids. Jargon belongs only in drill-down detail (the ticket page, 运行记录).

## Public pages

`src/site.css` and `src/street/`: the sign-in page, 隐私政策, 服务条款, 404 and no-access pages.

- A street of old Japanese workshops at night, the same in both themes. 工房 is a craftsman's workshop, so no torii, pagodas or Mt Fuji. The manner is Kawase Hasui's: indigo sky, flat dark roofs, lit windows.
- Kobo iterates on itself, and each step of a round is a building: 发现 町家 (shop), 开发 合掌造 (farmhouse), 验证 土蔵 (storehouse), 上线 登窯 (climbing kiln).
- Yellow is lamplight. On the sign-in page (`street/street.tsx`) the light goes down the street, everything lights up when the round is done, and the next one starts. 暂停 stops it, and it starts paused under reduced motion.
- The story is a factory that builds itself. No order form, money or approvals here.
- Elsewhere the same street: all lit (documents), dark (404), the shop closed (no access). `street.svg` is the unlit street, the other files are one building's lights each.

## Applied in Kobo

- 总览 (`pages/overview.tsx`):
  - the heading says what the factory is doing, with the usable agents under it, over the street;
  - one card with a row per project: name, status, the ticket line with its legend, why it is stuck, the latest outcome;
  - no money here: it is on 花费;
  - beside it (above it on a phone) the decision block, and 最近动态.
  - The status logic lives in `lib/overview.ts`: 进行中 / 空闲 / 受阻 / 暂停, pure and tested.
- 项目 (`pages/projects/projects-page.tsx`):
  - the same row pattern;
  - the detail page shows each 需求 as a disclosure row, with its tickets grouped by stage.
- 智能体: the Magpie Agents list, one row per provider.
  - 「接入」 leads with 「用 … 账号登录」 (Claude, ChatGPT); pasted keys sit under 「改用密钥」.
