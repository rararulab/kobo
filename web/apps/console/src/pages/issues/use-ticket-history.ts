import type { KoboClient } from "@kobo/sdk";
import type { LedgerEvent } from "@kobo/sdk";
import { useEffect, useState } from "react";

/** The ticket's own event history from the API (telemetry holds only the newest 80 overall). */
export function useTicketHistory(
  client: KoboClient,
  ticketId: string,
  version: string,
): LedgerEvent[] {
  const [history, setHistory] = useState<LedgerEvent[]>([]);
  // biome-ignore lint/correctness/useExhaustiveDependencies: `version` is the refetch trigger.
  useEffect(() => {
    let live = true;
    client
      .fetchTicketDetail(ticketId)
      .then((d) => {
        if (live) setHistory(Array.isArray(d.events) ? d.events : []);
      })
      .catch(() => {
        if (live) setHistory([]); // read-only snapshot mode: fall back to telemetry events
      });
    return () => {
      live = false;
    };
  }, [client, ticketId, version]);
  return history;
}

export function mergeBySeq(a: readonly LedgerEvent[], b: readonly LedgerEvent[]): LedgerEvent[] {
  const bySeq = new Map<number, LedgerEvent>();
  for (const ev of a) bySeq.set(ev.seq, ev);
  for (const ev of b) bySeq.set(ev.seq, ev);
  return [...bySeq.values()];
}
