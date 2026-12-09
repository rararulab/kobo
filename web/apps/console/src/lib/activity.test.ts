import { expect, test } from "bun:test";
import type { LedgerEvent } from "@kobo/sdk";
import { describeEvent } from "./activity";

const ev = (kind: string, actor: string, message = "") =>
  ({
    seq: 1,
    timestamp: 0,
    kind,
    actor,
    project_id: "META",
    entity_id: "META-T1",
    message,
  }) as LedgerEvent;

test("ledger events read as sentences", () => {
  expect(describeEvent(ev("blueprint.transition", "orchestrator", "reviewing"))).toEqual({
    who: "Kobo",
    action: "转到「评审中」",
    detail: "",
    tone: "idle",
  });
  expect(describeEvent(ev("human_gate.approved", "founder", "ok"))).toMatchObject({
    who: "你",
    detail: "ok",
    tone: "live",
  });
  // A profile id or a person's login stays as it is.
  expect(describeEvent(ev("planner.decomposed", "claude-main")).who).toBe("claude-main");
});

test("only trouble is red", () => {
  expect(describeEvent(ev("blueprint.verify_failed", "verifier")).tone).toBe("danger");
  expect(describeEvent(ev("ops.incident_opened", "alert-router")).tone).toBe("danger");
  expect(describeEvent(ev("blueprint.research_unblocked", "researcher")).tone).toBe("live");
  expect(describeEvent(ev("human_gate.opened", "orchestrator")).tone).toBe("warn");
});
