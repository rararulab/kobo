import { eventKindLabel } from "@/lib/console";
import { type LedgerEvent, STAGE_LABELS, type TicketStage, getEventMessage } from "@kobo/sdk";

export type ActivityTone = "live" | "warn" | "danger" | "idle";

export interface Activity {
  who: string;
  action: string;
  /** The event's own message, when the action does not already say it. */
  detail: string;
  tone: ActivityTone;
}

/** Ledger actors in plain words. Machinery is all "Kobo"; people and agent profiles keep their name. */
const ACTOR: Record<string, string> = {
  founder: "你",
  implementer: "智能体",
  reviewer: "智能体",
  researcher: "智能体",
  "sre-agent": "智能体",
};
const MACHINERY = new Set([
  "",
  "alert-router",
  "archivist",
  "audit-engine",
  "budget-monitor",
  "ci-watch",
  "github-io",
  "github-sync",
  "gitops",
  "holdout",
  "kobo",
  "orchestrator",
  "release-guard",
  "sandbox",
  "store",
  "system",
  "tamper-guard",
  "verifier",
]);

function tone(kind: string): ActivityTone {
  if (kind === "human_gate.opened" || kind.startsWith("budget.") || kind === "ticket.held") {
    return "warn";
  }
  if (/failed|rejected|blocked|refused|conflict|invalid|unconfigured|incident_opened/.test(kind)) {
    return "danger";
  }
  if (/live$|approved|passed|verified|reviewed|implemented|merged|resolved/.test(kind)) {
    return "live";
  }
  return "idle";
}

/** One ledger event as a sentence: who, did what, and the detail worth a second line. */
export function describeEvent(ev: LedgerEvent): Activity {
  const who = ACTOR[ev.actor] ?? (MACHINERY.has(ev.actor) ? "Kobo" : ev.actor);
  const message = getEventMessage(ev);
  if (ev.kind === "blueprint.transition") {
    const stage = STAGE_LABELS[message as TicketStage] ?? message;
    return { who, action: `转到「${stage}」`, detail: "", tone: "idle" };
  }
  // "research_unblocked" is good news, whatever the word contains.
  const t = ev.kind === "blueprint.research_unblocked" ? "live" : tone(ev.kind);
  return { who, action: eventKindLabel(ev.kind), detail: message, tone: t };
}
