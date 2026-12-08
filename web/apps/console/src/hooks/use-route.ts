import type { ConsoleView } from "@/components/top-nav";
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

const SLUGS: Record<ConsoleView, string> = {
  overview: "overview",
  pipeline: "issues",
  gates: "inbox",
  projects: "projects",
  spend: "spend",
  gateway: "agents",
  incidents: "ops",
  receipts: "runs",
};
const VIEWS = Object.fromEntries(Object.entries(SLUGS).map(([v, s]) => [s, v])) as Record<
  string,
  ConsoleView
>;

export function parseRoute(hash: string): Route {
  const [path = "", query = ""] = hash.replace(/^#\/?/, "").split("?");
  const [slug = "", ticketId = ""] = path.split("/").map(decodeURIComponent);
  const project = new URLSearchParams(query).get("project") ?? "";
  return { view: VIEWS[slug] ?? "overview", ticketId: ticketId, project };
}

export function formatRoute(r: Route): string {
  const path = `#/${SLUGS[r.view]}${r.ticketId ? `/${encodeURIComponent(r.ticketId)}` : ""}`;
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
