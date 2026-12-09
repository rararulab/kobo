# Console design language

Learned from the client of [yetone/magpie](https://github.com/yetone/magpie). Every console page
follows it. Reference screenshots are in [`docs/magpie/`](docs/magpie/); the originals are
`site/public/img/*-zh-light.png` in yetone/magpie.

| Screenshot | Shows |
| --- | --- |
| [agents-zh-light.png](docs/magpie/agents-zh-light.png) | Shell, a list card of rows, status dot + word + fact, toggles |
| [routing-zh-light.png](docs/magpie/routing-zh-light.png) | Live strip, one-sentence decision, big numbers |
| [add-zh-light.png](docs/magpie/add-zh-light.png), [providers-light.png](docs/magpie/providers-light.png), [panel-light.png](docs/magpie/panel-light.png) | Adding things: tile grid, minimal form |

## Shell

- Canvas: light neutral gray (`--app-shell`, about `#f4f4f6`). Content sits on white cards
  (`--surface`) with about a 16px radius (`rounded-2xl`), a 1px hairline border
  (`--surface-border`), and no heavy shadows.
- Top bar (`components/top-nav.tsx`):
  - logo and name on the left;
  - a centered segmented pill tab group, with a gray track (`--seg-track`) and the active tab as a raised pill (`--seg-active`);
  - icon buttons on the right, plus the one primary action, 新需求;
  - no sidebar.
- The bar and the pages share one 1120px column.
- Tabs: 总览 · 项目 · 智能体 · 待办 · 花费 · 运维. 工单 and 运行记录 are drill-down detail. They sit after a thin divider, in smaller, fainter type.
- Under the tabs (`components/topbar.tsx`): one plain-language sentence saying what the page is for. When a page has no filters, the sentence shares a line with the live connection status.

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

## Adding things

- 「添加…」 opens a full panel: a searchable grid of tiles (icon, name, gray subline).
- Tiles are grouped under plain-language headers, e.g. 「订阅 · 登录即可，无需密钥」, 「API Key」, 「本机」.
- Tiles already configured are dimmed with a ✓.
- A dashed 「+ 自定义」 tile ends the grid.
- Picking a tile opens a minimal form: paste a key, or 「登录」 for subscriptions.

## Live state

- Say what the system is doing right now, in words: 「回答中…」, 「限流 · 6 秒后恢复」 (muted red).
- The section label is a small green dot plus 「实时 · …」, e.g. 「● 实时 · 工厂正在做什么」.
- Explain the current state in one human sentence, then give at most a short bullet trace.
- Key numbers are big digits (about 28px, semibold) with a tiny gray label underneath, e.g. 可用智能体 · 待你处理 · 今日花费.

## Type and color

- System font stack, with PingFang SC for Chinese. Weights 400, 500 and 600 only.
- Sizes come from the scale in `index.css` (`text-micro` to `text-figure`), never `text-[11px]`. A new size must also be registered in `lib/utils.ts`, or `cn` drops it.
- Monospace is for ids, SHAs, commands and output. Money and counts use the text face with `tabular-nums`.
- Text is at least 4.5:1 on cards and on the canvas, in both themes. `--faint-foreground` is the lightest text allowed.
- Corners: cards and dialogs `rounded-2xl`, blocks inside them `rounded-xl`, controls `rounded-lg`, status pills full.
- Empty values are words (无, 未设置, 未开始) or nothing, never a dash.
- Primary text is near-black; secondary text is gray (`--muted-foreground`).
- Use color only for meaning:
  - green dot (`--state-live`): ok or moving;
  - amber (`--state-warn`): waiting on someone;
  - muted red (`--state-danger`): failed or stuck;
  - gray: resting.
- Charts use `--series-1` to `--series-5`, one per project; never a status color.
- No gradients, no colored panels, and no dense tables on primary pages.
- Calm and sparse. Use few words, all of them plain Chinese.
- No internal jargon on primary surfaces: no ticket stages, "gate", PR numbers or ids. Jargon belongs only in drill-down detail (the ticket page, 运行记录).

## Applied in Kobo

- 总览 (`components/overview-view.tsx`):
  - a live strip at the top: a sentence plus big numbers;
  - one card with a row per project;
  - each row has an initial, the name, and 「● 状态 · 为什么/进度」;
  - the row's third line gives the requirement summary and the latest outcome in words;
  - a thin progress bar, spend against budget, and 「待你处理 N ›」 when relevant.
  - The status logic lives in `lib/overview.ts`: 进行中 / 空闲 / 受阻 / 暂停, pure and tested.
- 项目 (`components/projects-view.tsx`):
  - the same row pattern;
  - the detail page shows each 需求 as a disclosure row, with its tickets grouped by stage.
- 智能体: the Magpie Agents and Add-provider pattern.
