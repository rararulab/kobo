import { type ConsoleView, VIEW_TABS } from "@/shell/top-nav";
import { useCallback, useEffect, useState } from "react";

/** Where the console is, kept in the URL hash so back/forward, reload and shared links work:
 *  `#/overview` (the default), `#/issues`, `#/issues/META-T3`, `#/inbox`, `#/agents`, `#/ops`, `#/runs`, `#/spend`,
 *  `#/projects`, `#/projects/TRADER`, plus `?project=META`. */
export interface Route {
  view: ConsoleView;
  /** The second path segment: a ticket id, or under `#/projects` a project id. */
  ticketId: string;
  project: string;
}

export function parseRoute(hash: string): Route {
  const [path = "", query = ""] = hash.replace(/^#\/?/, "").split("?");
  const [slug = "", ticketId = ""] = path.split("/").map(decodeURIComponent);
  const project = new URLSearchParams(query).get("project") ?? "";
  const view = VIEW_TABS.find((t) => t.id === slug)?.id ?? "overview";
  return { view, ticketId, project };
}

export function formatRoute(r: Route): string {
  const path = `#/${r.view}${r.ticketId ? `/${encodeURIComponent(r.ticketId)}` : ""}`;
  return r.project ? `${path}?project=${encodeURIComponent(r.project)}` : path;
}

export function useRoute() {
  const [route, setRoute] = useState(() => parseRoute(window.location.hash));
  useEffect(() => {
    const onChange = () => setRoute(parseRoute(window.location.hash));
    window.addEventListener("hashchange", onChange);
    return () => window.removeEventListener("hashchange", onChange);
  }, []);
  const navigate = useCallback((next: Partial<Route>) => {
    const target = formatRoute({ ...parseRoute(window.location.hash), ...next });
    if (target !== window.location.hash) window.location.hash = target;
  }, []);
  return { route, navigate };
}
