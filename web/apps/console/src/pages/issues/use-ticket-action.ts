import { actionErrorText } from "@/lib/console";
import type { KoboClient, TicketAction } from "@kobo/sdk";
import { useState } from "react";

/** One ticket action through `POST /api/v1/tickets/actions`; errors (409 etc.) go to the toast. */
export function useTicketAction(
  client: KoboClient,
  ticketId: string,
  onDone: (msg: string) => void,
) {
  const [busy, setBusy] = useState(false);
  async function run(action: TicketAction, okMsg: string): Promise<boolean> {
    setBusy(true);
    try {
      await client.ticketAction({ ticket_id: ticketId, ...action });
      onDone(`${ticketId} ${okMsg}`);
      return true;
    } catch (err) {
      onDone(`操作失败：${actionErrorText(err)}`);
      return false;
    } finally {
      setBusy(false);
    }
  }
  return { busy, run };
}
