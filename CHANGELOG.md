# Changelog

## [0.20.2](https://github.com/rararulab/kobo/compare/v0.20.1...v0.20.2) (2026-12-10)


### Bug Fixes

* **sandbox:** a k8s pod that never started is not the agent's failure, and is deleted ([#157](https://github.com/rararulab/kobo/issues/157)) ([9297941](https://github.com/rararulab/kobo/commit/92979411242099a736acad9c831f26646e57cfbb))

## [0.20.1](https://github.com/rararulab/kobo/compare/v0.20.0...v0.20.1) (2026-12-10)


### Bug Fixes

* **ci:** a run GitHub never started is an outage, not red CI ([#155](https://github.com/rararulab/kobo/issues/155)) ([4f2d7fe](https://github.com/rararulab/kobo/commit/4f2d7fe49d947445ac445064edf20ae008199983))
* **sandbox:** GC orphaned k8s pods by lease owner, and run it ([#153](https://github.com/rararulab/kobo/issues/153)) ([2aba92b](https://github.com/rararulab/kobo/commit/2aba92b47ec89c53d7b13b35279e24d259b93e79))

## [0.20.0](https://github.com/rararulab/kobo/compare/v0.19.2...v0.20.0) (2026-12-10)


### Features

* **agents:** run yolo profiles of claude and codex with every permission ([#142](https://github.com/rararulab/kobo/issues/142)) ([b0227d4](https://github.com/rararulab/kobo/commit/b0227d45d007a18e56b8a862a48d9cf28ce6b862))
* **agents:** show time and budget limits, and let agents report problems ([#143](https://github.com/rararulab/kobo/issues/143)) ([cc040bc](https://github.com/rararulab/kobo/commit/cc040bcc014b1e9e38651f267db3779cd3765b4c))
* **agents:** sign in to Claude and ChatGPT from the console ([#140](https://github.com/rararulab/kobo/issues/140)) ([005afd0](https://github.com/rararulab/kobo/commit/005afd079a83bbc41ac6b775be0a34da872965ad))
* **console:** give the console the public pages' night theme ([#134](https://github.com/rararulab/kobo/issues/134)) ([78daff9](https://github.com/rararulab/kobo/commit/78daff98762d633b41a4cd97ceb5b4416934b1d3))
* **console:** one row and one credential per agent provider ([#139](https://github.com/rararulab/kobo/issues/139)) ([8ee735b](https://github.com/rararulab/kobo/commit/8ee735bf780e9a7e0a561fa15a2649dcf9aa3909))
* **console:** redesign around Helix Mono, with an activity log ([#129](https://github.com/rararulab/kobo/issues/129)) ([88c5b3e](https://github.com/rararulab/kobo/commit/88c5b3ebbb4fc2fa2814ff911107b0486d1c9d81))
* read agent runs as sessions and resume claude by session id ([#137](https://github.com/rararulab/kobo/issues/137)) ([1dc6078](https://github.com/rararulab/kobo/commit/1dc60788e0a3b956f7901ffdfb9fac62df18a4fc))
* **web:** get the public site ready for visitors ([#131](https://github.com/rararulab/kobo/issues/131)) ([55aac1f](https://github.com/rararulab/kobo/commit/55aac1f536a15b9ed6ece64640fd2043dc99da85))
* **web:** redesign the public pages as a street of workshops ([#132](https://github.com/rararulab/kobo/issues/132)) ([fdba50e](https://github.com/rararulab/kobo/commit/fdba50efd7fd793e0bee143fa9baffc799327682))


### Bug Fixes

* run on rara-linux (sandbox CPU requests, venture cluster path) ([#144](https://github.com/rararulab/kobo/issues/144)) ([5ab7982](https://github.com/rararulab/kobo/commit/5ab7982e651f006a875543ea3072aa7803b45bd5))
* **sandbox:** fail on clone failure; refactor(mcp): schemas from argument structs ([#151](https://github.com/rararulab/kobo/issues/151)) ([2237454](https://github.com/rararulab/kobo/commit/22374543d05fee8b19406ccec4955f898cacd294))
* tamper-guard bypasses, crashes on bad input, and stale MCP state ([#146](https://github.com/rararulab/kobo/issues/146)) ([c8b073f](https://github.com/rararulab/kobo/commit/c8b073ff6b875a2c5aab1ffb438934f79d6a27ff))
* **venture:** give each venture its own Flux Kustomization ([#145](https://github.com/rararulab/kobo/issues/145)) ([dbe3cde](https://github.com/rararulab/kobo/commit/dbe3cde178b653bf869b4ec1421706172c78907a))
* **web:** hide the sub-pixel gap under the street ([#133](https://github.com/rararulab/kobo/issues/133)) ([229efe8](https://github.com/rararulab/kobo/commit/229efe801eeedee04006463e3f30c9ec81f042bc))


### Refactors

* **console:** group the code by page and split the big files ([#136](https://github.com/rararulab/kobo/issues/136)) ([4d0c0f8](https://github.com/rararulab/kobo/commit/4d0c0f8115fe6af4aa02c61b79d4d7eef6f6578f))
* drop dead code, use std helpers, remove the ssh sandbox backend ([#148](https://github.com/rararulab/kobo/issues/148)) ([47d0ff5](https://github.com/rararulab/kobo/commit/47d0ff5c481b00bad58e05ffacbfdd6417c4a0f0))
* portable store JSON, one command runner, CLI/MCP through commands ([#149](https://github.com/rararulab/kobo/issues/149)) ([b96290d](https://github.com/rararulab/kobo/commit/b96290d00cfcf62a2fe5ce8eac77d30168515a0d))
* scope zig modules into domain directories ([#135](https://github.com/rararulab/kobo/issues/135)) ([7521c7f](https://github.com/rararulab/kobo/commit/7521c7f84b448e5077ae07ba038b582b541bec45))
* use zig-clap and std instead of hand-rolled helpers ([#138](https://github.com/rararulab/kobo/issues/138)) ([7a199eb](https://github.com/rararulab/kobo/commit/7a199ebf98321c271de5d72b5b18be1e23e73961))

## [0.19.2](https://github.com/rararulab/kobo/compare/v0.19.1...v0.19.2) (2026-12-08)


### Bug Fixes

* overview progress, project descriptions and agent metrics ([#125](https://github.com/rararulab/kobo/issues/125)) ([4df7c08](https://github.com/rararulab/kobo/commit/4df7c085ae3b632b9866e1b29b12f522d3d390a2))

## [0.19.1](https://github.com/rararulab/kobo/compare/v0.19.0...v0.19.1) (2026-12-08)


### Bug Fixes

* **console:** live polish for agents and overview ([#123](https://github.com/rararulab/kobo/issues/123)) ([0a0927f](https://github.com/rararulab/kobo/commit/0a0927ff48b7bcf27b6c2afeb64d93081b31e6fb))

## [0.19.0](https://github.com/rararulab/kobo/compare/v0.18.0...v0.19.0) (2026-12-08)


### Features

* connect agents from the console ([#121](https://github.com/rararulab/kobo/issues/121)) ([9fe07a8](https://github.com/rararulab/kobo/commit/9fe07a8b2cda9f3b0cd5f8945aaed6eab4806a95))

## [0.18.0](https://github.com/rararulab/kobo/compare/v0.17.0...v0.18.0) (2026-12-08)


### Features

* **console:** projects overview home in magpie style ([#119](https://github.com/rararulab/kobo/issues/119)) ([bf68b68](https://github.com/rararulab/kobo/commit/bf68b6885ea2fb4a80586f11700a455605212e07))

## [0.17.0](https://github.com/rararulab/kobo/compare/v0.16.1...v0.17.0) (2026-12-08)


### Features

* connect agents on k8s via credential secrets or login dirs ([#117](https://github.com/rararulab/kobo/issues/117)) ([0d5cf3d](https://github.com/rararulab/kobo/commit/0d5cf3df2a331ed31f0e46710ce7b67e71633e45))

## [0.16.1](https://github.com/rararulab/kobo/compare/v0.16.0...v0.16.1) (2026-12-08)


### Bug Fixes

* host-based tamper base, per-profile agent health, fair scheduling ([#115](https://github.com/rararulab/kobo/issues/115)) ([9e6ae37](https://github.com/rararulab/kobo/commit/9e6ae371ff8387f0c075e2b5276889b0a0b77916))

## [0.16.0](https://github.com/rararulab/kobo/compare/v0.15.0...v0.16.0) (2026-12-08)


### Features

* postgres tests in ci, gateway simulation, metrics, retention ([#113](https://github.com/rararulab/kobo/issues/113)) ([3386b81](https://github.com/rararulab/kobo/commit/3386b8196df47e4baf5e185a94ca3f22e3d0c37a))

## [0.15.0](https://github.com/rararulab/kobo/compare/v0.14.1...v0.15.0) (2026-12-08)


### Features

* **delivery:** trace a ticket to its pr and release ([#111](https://github.com/rararulab/kobo/issues/111)) ([0929ea5](https://github.com/rararulab/kobo/commit/0929ea5e64d839a6489d2d897630e897153bfd6e))

## [0.14.1](https://github.com/rararulab/kobo/compare/v0.14.0...v0.14.1) (2026-12-08)


### Bug Fixes

* **sandbox:** harden worker git, sandbox the planner, gate plans on approval ([#109](https://github.com/rararulab/kobo/issues/109)) ([5b54701](https://github.com/rararulab/kobo/commit/5b54701d12866c2008aff11f8beda44cdaa98050))

## [0.14.0](https://github.com/rararulab/kobo/compare/v0.13.0...v0.14.0) (2026-12-08)


### Features

* **steering:** retry sends an in-flight ticket back to implementing ([#107](https://github.com/rararulab/kobo/issues/107)) ([5f5f48b](https://github.com/rararulab/kobo/commit/5f5f48ba16fa5db2b46040db3c29ce2fe7233d84))

## [0.13.0](https://github.com/rararulab/kobo/compare/v0.12.1...v0.13.0) (2026-12-08)


### Features

* **console:** ticket actions api, spend and projects views ([#105](https://github.com/rararulab/kobo/issues/105)) ([3ada5b9](https://github.com/rararulab/kobo/commit/3ada5b988e1d180dd26645866b4d4106704aaf32))

## [0.12.1](https://github.com/rararulab/kobo/compare/v0.12.0...v0.12.1) (2026-12-08)


### Bug Fixes

* **adopt:** re-adopting a venture keeps its budget, daily cap and blueprint ([#103](https://github.com/rararulab/kobo/issues/103)) ([6e19e8f](https://github.com/rararulab/kobo/commit/6e19e8f2b25a85df24cde9b0f697a85d763fb0d4))

## [0.12.0](https://github.com/rararulab/kobo/compare/v0.11.0...v0.12.0) (2026-12-08)


### Features

* **budget:** honest step costs, hard caps by default, daily cap, spend endpoint ([#99](https://github.com/rararulab/kobo/issues/99)) ([32bc9b6](https://github.com/rararulab/kobo/commit/32bc9b6758b67962aca45b07348c529a4a09976d))

## [0.11.0](https://github.com/rararulab/kobo/compare/v0.10.1...v0.11.0) (2026-12-08)


### Features

* **promotion:** gate live promotion of ventures on a human decision ([#97](https://github.com/rararulab/kobo/issues/97)) ([94b36cf](https://github.com/rararulab/kobo/commit/94b36cfdfb2d3b7bd8759dd36ab1ff5383aa5f40))

## [0.10.1](https://github.com/rararulab/kobo/compare/v0.10.0...v0.10.1) (2026-12-08)


### Bug Fixes

* runtime reliability (API wake, 429 cooldowns, lease keeper, graceful shutdown) ([#94](https://github.com/rararulab/kobo/issues/94)) ([98c30a5](https://github.com/rararulab/kobo/commit/98c30a53492f347ac81990367cc4f687dc4f1e8c))

## [0.10.0](https://github.com/rararulab/kobo/compare/v0.9.2...v0.10.0) (2026-12-08)


### Features

* ticket steering API, per-venture sync, founder notifications ([#92](https://github.com/rararulab/kobo/issues/92)) ([bad64f3](https://github.com/rararulab/kobo/commit/bad64f34d52e4e560fe7adcfcc1a9bb11cbcb478))

## [0.9.2](https://github.com/rararulab/kobo/compare/v0.9.1...v0.9.2) (2026-12-08)


### Bug Fixes

* **ui-preview:** follow the chinese console labels and serve the event stream ([#95](https://github.com/rararulab/kobo/issues/95)) ([730a654](https://github.com/rararulab/kobo/commit/730a654c2f4e7994001e1018ea3ceee7f620155e))

## [0.9.1](https://github.com/rararulab/kobo/compare/v0.9.0...v0.9.1) (2026-12-08)


### Bug Fixes

* sandbox holdouts, refresh retries onto main, trusted issue authors, per-profile agent homes ([#90](https://github.com/rararulab/kobo/issues/90)) ([19a5cbd](https://github.com/rararulab/kobo/commit/19a5cbdd8a3b412f34a6674de8898631b49b4837))

## [0.9.0](https://github.com/rararulab/kobo/compare/v0.8.0...v0.9.0) (2026-12-08)


### Features

* **pipeline:** make review, research and release gates verify something real ([#88](https://github.com/rararulab/kobo/issues/88)) ([5a8081e](https://github.com/rararulab/kobo/commit/5a8081e0edfd60c07ab7d58a7007e3a91b9ae215))

## [0.8.0](https://github.com/rararulab/kobo/compare/v0.7.1...v0.8.0) (2026-12-08)


### Features

* **console:** per-ticket steering, attention flags, decision history ([#87](https://github.com/rararulab/kobo/issues/87)) ([c859fb1](https://github.com/rararulab/kobo/commit/c859fb1c125aa5a8d287fe8bf455b98e5939c0b5))

## [0.7.1](https://github.com/rararulab/kobo/compare/v0.7.0...v0.7.1) (2026-12-08)


### Bug Fixes

* **console:** use the backend's stage names; tidy the incident list ([#85](https://github.com/rararulab/kobo/issues/85)) ([0da2de7](https://github.com/rararulab/kobo/commit/0da2de77f8f017c3ba079469710d2cf350106812))

## [0.7.0](https://github.com/rararulab/kobo/compare/v0.6.0...v0.7.0) (2026-12-08)


### Features

* **console:** translate the console UI into Simplified Chinese ([#83](https://github.com/rararulab/kobo/issues/83)) ([849a5cd](https://github.com/rararulab/kobo/commit/849a5cd0ed26ab7d7e09c802085abb42eb7cdc72))

## [0.6.0](https://github.com/rararulab/kobo/compare/v0.5.0...v0.6.0) (2026-12-08)


### Features

* **console:** URLs for every view, decisions where you are, a real new-request dialog ([#81](https://github.com/rararulab/kobo/issues/81)) ([d0c03f9](https://github.com/rararulab/kobo/commit/d0c03f9ccc5e2011ebffb4ba840a06fafd1cc413))

## [0.5.0](https://github.com/rararulab/kobo/compare/v0.4.0...v0.5.0) (2026-12-08)


### Features

* **store:** keep gateway, usage, self-upgrade and audit state in the database ([#77](https://github.com/rararulab/kobo/issues/77)) ([96bed3b](https://github.com/rararulab/kobo/commit/96bed3b6a9b591a75c292b43fea3e0fd9754eb92))

## [0.4.0](https://github.com/rararulab/kobo/compare/v0.3.0...v0.4.0) (2026-12-08)


### Features

* **holdouts:** keep holdout scripts in the database, not in state_dir files ([#75](https://github.com/rararulab/kobo/issues/75)) ([7a9ede7](https://github.com/rararulab/kobo/commit/7a9ede71e8ca9f60ea4cb3d4ca57d5ec952e12e6))
* **store:** run receipts and live run snapshots live in the database ([#76](https://github.com/rararulab/kobo/issues/76)) ([810a515](https://github.com/rararulab/kobo/commit/810a51571ac1d10d6b4b0799e4bcd65a400dfa18))

## [0.3.0](https://github.com/rararulab/kobo/compare/v0.2.0...v0.3.0) (2026-12-08)


### Features

* **release:** the coordinator merges release PRs itself ([#72](https://github.com/rararulab/kobo/issues/72)) ([b0a6b54](https://github.com/rararulab/kobo/commit/b0a6b545e8443fadde7b320aa670b53b5afac30e))


### Bug Fixes

* **ventures:** adopt commits with Kobo's agent identity ([#74](https://github.com/rararulab/kobo/issues/74)) ([2185c16](https://github.com/rararulab/kobo/commit/2185c16b9e89816c614877e1e0357dea0714a243))

## [0.2.0](https://github.com/rararulab/kobo/compare/v0.1.0...v0.2.0) (2026-12-08)


### Features

* **ventures:** kobo project adopt: a rararulab repo joins Kobo's release and deploy path ([#70](https://github.com/rararulab/kobo/issues/70)) ([c949594](https://github.com/rararulab/kobo/commit/c949594c3f466619965f1e3073ed1fbadf5ff319))

## 0.1.0 (2026-12-08)


### Features

* **acceptance,templates:** add tamper-proof diff guard, external isolated holdouts, and multi-stack Paved-Road Quality Packs ([82c6959](https://github.com/rararulab/kobo/commit/82c6959eaeee9f116abcb504f49dd8368d75c735))
* **api:** GET /api/v1/tickets/:id with the ticket's full event history ([#48](https://github.com/rararulab/kobo/issues/48)) ([d593fcd](https://github.com/rararulab/kobo/commit/d593fcdf5a89a94329aab7e37b65c82b7eea6063))
* **api:** live event stream (SSE) and a concurrent kobo serve ([#60](https://github.com/rararulab/kobo/issues/60)) ([04af453](https://github.com/rararulab/kobo/commit/04af4534fa8886ce86e9e8bb80069fe0283c4b2c))
* **auth:** protect kobo.crownni.com with fail-closed GitHub OAuth, HMAC sessions, and allowlist ([44b437c](https://github.com/rararulab/kobo/commit/44b437cfe7469c8a573f3c48ad17780cdf1cc182))
* **console:** agent health banner with the fix for each broken agent ([#41](https://github.com/rararulab/kobo/issues/41)) ([79540b8](https://github.com/rararulab/kobo/commit/79540b895201a84eea3785a8c2ab08b6a8877383))
* **console:** calmer Magpie-style layout — top tabs, list cards, plain-language status ([#62](https://github.com/rararulab/kobo/issues/62)) ([887c518](https://github.com/rararulab/kobo/commit/887c5185a70e3cb31e2c570822aa279e46e55b77))
* **daemon,gateway:** add launchd env+canary wrapper, codex --full-auto, and GH_TOKEN probe ([08c9a76](https://github.com/rararulab/kobo/commit/08c9a76178aec11a7b923db052b0d6503f2068b8))
* **deploy:** one image, api/coordinator/worker roles, compose for N workers ([#51](https://github.com/rararulab/kobo/issues/51)) ([bfe5f0a](https://github.com/rararulab/kobo/commit/bfe5f0a9e74c0620696ce6d6a548ffda6e49cc7b))
* **deploy:** run Kobo on local-rara's Kubernetes with in-cluster CD ([#53](https://github.com/rararulab/kobo/issues/53)) ([c50a8b4](https://github.com/rararulab/kobo/commit/c50a8b4109aac887a22b2f53ddf8d146ac867f9b))
* **feedback:** GitHub issue comments drive gates and feed implement prompts ([#33](https://github.com/rararulab/kobo/issues/33)) ([352a0d2](https://github.com/rararulab/kobo/commit/352a0d21390b6c84ca2e8ea0e37ab795589fe50b))
* **gateway:** account pools with shared per-account health ([#27](https://github.com/rararulab/kobo/issues/27)) ([065a2a1](https://github.com/rararulab/kobo/commit/065a2a179f61766efe891799aa71a454ae9a66cb))
* **gateway:** charge tickets the cost claude reports instead of a flat estimate ([#43](https://github.com/rararulab/kobo/issues/43)) ([0097fb1](https://github.com/rararulab/kobo/commit/0097fb1665aad3bb8cbf986857f98807a0c39963))
* **gateway:** continue the previous implement session on retries ([#32](https://github.com/rararulab/kobo/issues/32)) ([597d6c7](https://github.com/rararulab/kobo/commit/597d6c71e7f277e3d6a37976e260dbb0a63cf27c))
* **gateway:** detect quota/auth/missing agents and pause instead of burning tickets ([#20](https://github.com/rararulab/kobo/issues/20)) ([7d1b943](https://github.com/rararulab/kobo/commit/7d1b943115b14ec54894f46f4c823eee9419762e))
* **github,remote:** add Sans-I/O GitHub issue/PR pipelines and SSH remote support ([da5fd1f](https://github.com/rararulab/kobo/commit/da5fd1fc0bad76e1d12d82f63caf33b53b1a4cfd))
* **github:** mirror ticket progress onto its issue; allow ~/.bun in seatbelt ([#45](https://github.com/rararulab/kobo/issues/45)) ([34a4a63](https://github.com/rararulab/kobo/commit/34a4a6329dec32d645b89c4786a4eee37e5d6e4e))
* **governance:** adopt Magpie SHA pinning, Red-Green falsification, serialized verify slots, nightly audit, and subsystem docs ([d2ea705](https://github.com/rararulab/kobo/commit/d2ea705e1945d84206fa2ad5d658602cc572091c))
* **kobo:** add Sans-I/O core machines + AST purity rule, A/B Canary self-upgrade, kobo loop, and kobo rebrand ([b259c0f](https://github.com/rararulab/kobo/commit/b259c0f3fbdf0f41e597db35e3bc61432d077a59))
* **live:** stream real-time active_runs from Zig runner + Markdown rendering, live agent output & Multica motion ([bcea3d1](https://github.com/rararulab/kobo/commit/bcea3d190b18b6c0e59898abedc7cb34b4447002))
* **loop:** prune terminal ticket sandboxes; run the audit once a day ([#29](https://github.com/rararulab/kobo/issues/29)) ([3240ffa](https://github.com/rararulab/kobo/commit/3240ffa573956c25e07b528e2ef0f7c952513691))
* **magpie:** land 3-strikes friction proposal engine, ROADMAP north-star metrics & Playwright UI visual preview holdout ([3dbf908](https://github.com/rararulab/kobo/commit/3dbf9088d01e8553f95c8bc77a2eb6dcf32c9bcc))
* **ops:** non-blocking soft budget advisory notifications & human-readable PR titles/descriptions ([3123cd2](https://github.com/rararulab/kobo/commit/3123cd255d1f31835bbde5ba3ca482f058bd417d))
* **platform:** queue console mutations through an inbox; comments and deps in the UI ([#35](https://github.com/rararulab/kobo/issues/35)) ([c6f7d41](https://github.com/rararulab/kobo/commit/c6f7d4158d6e582b6ddafb11774fd345e2855717))
* **pool:** skip agent stages while their routing group is cooling down ([#30](https://github.com/rararulab/kobo/issues/30)) ([21597b8](https://github.com/rararulab/kobo/commit/21597b8e74cc322d1efb01f0126459d9ad5ccb6a))
* **release:** semver releases with release-please, versioned binaries and images ([#64](https://github.com/rararulab/kobo/issues/64)) ([9cbde19](https://github.com/rararulab/kobo/commit/9cbde1977949b557ffd3af25cb4c0120b780b855))
* **sandbox:** one hardened pod per run on Kubernetes ([#59](https://github.com/rararulab/kobo/issues/59)) ([a7a4a15](https://github.com/rararulab/kobo/commit/a7a4a159b877514dc448faddd8c040d1d38b8211))
* **scheduler:** ticket dependencies (blocked_by) from planner depends_on ([#31](https://github.com/rararulab/kobo/issues/31)) ([5e3d0b6](https://github.com/rararulab/kobo/commit/5e3d0b676ee991a2acb0fad521d4e96e1c3c376c))
* **store:** move the ledger to SQLite (WAL) with row-level saves ([#37](https://github.com/rararulab/kobo/issues/37)) ([b8d3253](https://github.com/rararulab/kobo/commit/b8d32536fe43de30bbc1a94bf80c54a5c3534610)), closes [#5](https://github.com/rararulab/kobo/issues/5)
* **store:** Postgres backend (pg.zig) and CloudNativePG on k8s ([#56](https://github.com/rararulab/kobo/issues/56)) ([0ddb3e2](https://github.com/rararulab/kobo/commit/0ddb3e299b364829c956b7901de047b33a577bcd))
* **store:** worker leases and direct API writes; drop the file inbox ([#39](https://github.com/rararulab/kobo/issues/39)) ([4ac3881](https://github.com/rararulab/kobo/commit/4ac3881e989843f0870300d18f17672e9a644fad))
* **ui,telemetry,worker:** add Linear-style Mission Control UI, telemetry API, and Cloudflare Worker ([ed79166](https://github.com/rararulab/kobo/commit/ed79166d62b9321228ba96c250bb1d423db037cc))
* **web:** engineer Bun monorepo with @kobo/sdk, @kobo/tokens, React+shadcn/ui console, Worker & CI ([1366533](https://github.com/rararulab/kobo/commit/136653377091af5f5b1e8fcade7c70eb93c03211))
* **web:** Multica-grade 3-tier console UI with Kanban board, split ticket detail & structured run timeline ([7f99a3c](https://github.com/rararulab/kobo/commit/7f99a3cf578379ca6b6d63cc936dbe696aa93102))


### Bug Fixes

* **audit:** count the last 7 days by exact event kind ([#47](https://github.com/rararulab/kobo/issues/47)) ([90cda1c](https://github.com/rararulab/kobo/commit/90cda1cc2b90935ececfdf7ca75617efa5739586))
* **blueprint:** research breaker trips on non-converging tickets even when PoCs pass ([#26](https://github.com/rararulab/kobo/issues/26)) ([09b11aa](https://github.com/rararulab/kobo/commit/09b11aa29d90b7c5104bbdcc561296aa52cfa51a))
* **ci-watch:** resolve CI incidents once the workflow is green again ([#57](https://github.com/rararulab/kobo/issues/57)) ([fc54660](https://github.com/rararulab/kobo/commit/fc546603ac4f30148f85ad03788c89dfcffd8991))
* **ci,ops:** remove implicit std.c.getenv for zero-libc Linux builds, add AST libc lint rule, Linux cross-build check, and kobo ci sync ([11cc8fc](https://github.com/rararulab/kobo/commit/11cc8fc0977ded185cceb886f17b60bb3ccf850a))
* **console:** truthful agent cards, compact health banner, dollars, mobile board ([#58](https://github.com/rararulab/kobo/issues/58)) ([f8496ae](https://github.com/rararulab/kobo/commit/f8496ae11c5e3d0c0cc630af943bd37f0e5568c1))
* **gateway:** codex dropped --full-auto; flag rejections no longer fail tickets ([#50](https://github.com/rararulab/kobo/issues/50)) ([cf0a664](https://github.com/rararulab/kobo/commit/cf0a6643eb1f55dc411346f95e23942a084600de))
* **image:** build kobo for the baseline CPU ([#54](https://github.com/rararulab/kobo/issues/54)) ([a97c230](https://github.com/rararulab/kobo/commit/a97c230e028cbdfbaab269da0f13791e0a8262a0))
* **intake:** claim planner jobs atomically so two workers never run one ([#49](https://github.com/rararulab/kobo/issues/49)) ([cd36183](https://github.com/rararulab/kobo/commit/cd36183f568b0930d0e8e2ee9ec12caacbe3d80e))
* **k8s:** liveness probe on the tunnel sidecar; document the cutover ([#55](https://github.com/rararulab/kobo/issues/55)) ([b24900d](https://github.com/rararulab/kobo/commit/b24900ddcadc87c2a8347a3399e9fffca06123ef))
* **ledger:** promote approved compliance_security gates to maintenance so protected-path tickets don't loop ([cd0b2a5](https://github.com/rararulab/kobo/commit/cd0b2a538b3beafc41bd4240874069ca7e5c3c1e))
* **loop:** bound subprocess wall-clock & feed release CI failures back to the implementer ([#19](https://github.com/rararulab/kobo/issues/19)) ([7ad042e](https://github.com/rararulab/kobo/commit/7ad042e0cbbb0e928e7137956a71503898e3b794))
* **loop:** restart kobo serve after a promoted self-upgrade ([#36](https://github.com/rararulab/kobo/issues/36)) ([ff6eda8](https://github.com/rararulab/kobo/commit/ff6eda8047d6361c0f5686b7859796faf700c9bf))
* **loop:** stop log overwrite, skip self-upgrade rebuild on unchanged HEAD, pre-pull main ([#25](https://github.com/rararulab/kobo/issues/25)) ([fb5a223](https://github.com/rararulab/kobo/commit/fb5a2233d132ab99d59f5a30845e0c345e8d6a34))
* **platform:** survive a tunnel outage; self-heal cloudflared ([#52](https://github.com/rararulab/kobo/issues/52)) ([9bbf94e](https://github.com/rararulab/kobo/commit/9bbf94ec38a35569156f25614239a3ebd9f89eb7))
* **pool:** claim each ticket at most once per pool run ([#24](https://github.com/rararulab/kobo/issues/24)) ([fd3c57a](https://github.com/rararulab/kobo/commit/fd3c57a9cffee25b1cb71cadb2b0978131774693))
* **pool:** replace flaky wall-clock concurrency check with deterministic barriers (META-T1) ([#1](https://github.com/rararulab/kobo/issues/1)) ([097a18f](https://github.com/rararulab/kobo/commit/097a18f92e25c43bc4347b1449cf324147b44f94))
* **release:** make pr_release.sh worktree-safe, idempotent on merged PRs & fail-fast on conflicts ([5313ea7](https://github.com/rararulab/kobo/commit/5313ea7a0d1ed72c0c9ef210d44cd3cb4f531582))
* **release:** wait for GitHub Actions check registration before gh pr checks --watch ([a7d6255](https://github.com/rararulab/kobo/commit/a7d62559d6f0c746fe24359e455023621b466645))
* **remote:** include homebrew and ~/.local/bin on SSH PATH and show stderr ([fbed0de](https://github.com/rararulab/kobo/commit/fbed0decc0a7b1f0d813758109ccd5dbf676abf6))
* **sandbox:** drop the build cache of tickets parked at a human gate ([#42](https://github.com/rararulab/kobo/issues/42)) ([d73e9e3](https://github.com/rararulab/kobo/commit/d73e9e38c6c8361e032b6dc6dc5b7e88ceea7319))
* **sandbox:** require locally cached docker image before auto-selecting docker backend ([76daad3](https://github.com/rararulab/kobo/commit/76daad3225ec5c6b028a40c3f67a823a21bfcf68))
* **store:** check for a prior migration inside the write lock ([#38](https://github.com/rararulab/kobo/issues/38)) ([cc3b9de](https://github.com/rararulab/kobo/commit/cc3b9de852af54490d427f0433575b0d69657316))
* **telemetry:** allow 60s for the ingest upload ([#34](https://github.com/rararulab/kobo/issues/34)) ([2a0acef](https://github.com/rararulab/kobo/commit/2a0acef730c19c107db5a90614f89fabb3349ac8))
* **web:** unify RunRecord telemetry contract with Kobo PR [#7](https://github.com/rararulab/kobo/issues/7) ([ea939cc](https://github.com/rararulab/kobo/commit/ea939cc784d76fa69e4d7a2f9f27480be93a512d))


### Performance

* **telemetry:** send only the newest 20 research/knowledge/release records ([#46](https://github.com/rararulab/kobo/issues/46)) ([1422c64](https://github.com/rararulab/kobo/commit/1422c643c42bbf511ec8e59a0fafe845ad5e1a74))


### Refactors

* **arch:** invert layers to strict Sans-I/O (interface -&gt; runtime -&gt; engine -&gt; core) with 100% zero-I/O core+engine AST enforcement and full-stack DST ([b99cc99](https://github.com/rararulab/kobo/commit/b99cc996b33226f50be4723607ac6f1ff3c9f828))
* **factory:** enforce 4-layer TigerStyle architecture, sandboxed worker pool, AST linter, and community Zig skills ([8447ef1](https://github.com/rararulab/kobo/commit/8447ef118b544780542f782c12e65c97ae05126e))
* pure command logic in engine, all SQL behind Store; stop on lost lease ([#40](https://github.com/rararulab/kobo/issues/40)) ([6884e1b](https://github.com/rararulab/kobo/commit/6884e1b63480c8f781243e24e9f392d2a557d934))
* **store:** typed SQL layer and comptime-derived schema (TigerBeetle-style, no ORM) ([#63](https://github.com/rararulab/kobo/issues/63)) ([2ae6ca1](https://github.com/rararulab/kobo/commit/2ae6ca1b12a991367f516320a8c407cdf2f82914))
