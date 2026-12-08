import { type AuthStatus, KoboClient, type NodeSummary, type TelemetrySnapshot } from "@kobo/sdk";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";

const ACTIVE_STAGES = new Set([
  "implementing",
  "verifying",
  "reviewing",
  "holdout_testing",
  "releasing",
  "researching",
]);

export function useTelemetry(selectedNode: string, autoRefresh: boolean) {
  const client = useMemo(() => new KoboClient(), []);
  const [auth, setAuth] = useState<AuthStatus | null>(null);
  const [nodes, setNodes] = useState<NodeSummary[]>([]);
  const [data, setData] = useState<TelemetrySnapshot | null>(null);
  const [loading, setLoading] = useState(true);
  const [syncing, setSyncing] = useState(false);
  const [error, setError] = useState("");
  const authRef = useRef<AuthStatus | null>(null);

  const hasLiveActivity = useMemo(() => {
    if (!data) return false;
    if (data.active_runs.length > 0) return true;
    return data.ledger.tickets.some((t) => ACTIVE_STAGES.has(t.stage));
  }, [data]);

  // While the event stream is up, the ledger pushes changes and polling is only a fallback.
  const [streaming, setStreaming] = useState(false);
  const pollIntervalMs = streaming ? 30000 : hasLiveActivity ? 2000 : 5000;

  const refresh = useCallback(
    async (forceAuthCheck = false) => {
      setSyncing(true);
      try {
        let currentAuth = authRef.current;
        if (!currentAuth || forceAuthCheck) {
          currentAuth = await client.fetchAuthStatus().catch(
            (): AuthStatus => ({
              authenticated: false,
              oauth_configured: false,
              mode: "github-oauth",
              user: null,
            }),
          );
          authRef.current = currentAuth;
          setAuth(currentAuth);
        }

        if (!currentAuth.authenticated) {
          setData(null);
          setNodes([]);
          setError("");
          return;
        }

        const fetchedNodes = await client.fetchNodes().catch(() => [] as NodeSummary[]);
        if (fetchedNodes.length > 0) setNodes(fetchedNodes);
        const target = selectedNode || fetchedNodes[0]?.name || "";
        const snap = await client.fetchTelemetry(target || undefined);
        setData(snap);
        setError("");
      } catch (err) {
        const msg = err instanceof Error ? err.message : "Unable to load telemetry";
        if (msg.includes("401")) {
          authRef.current = null;
        }
        setError(msg);
      } finally {
        setLoading(false);
        setSyncing(false);
      }
    },
    [client, selectedNode],
  );

  useEffect(() => {
    void refresh(true);
  }, [refresh]);

  useEffect(() => {
    if (!autoRefresh || !auth?.authenticated) return;
    const id = window.setInterval(() => {
      void refresh(false);
    }, pollIntervalMs);
    return () => window.clearInterval(id);
  }, [autoRefresh, auth?.authenticated, pollIntervalMs, refresh]);

  // Refresh as soon as the ledger changes (debounced: a step writes several events at once).
  useEffect(() => {
    if (!autoRefresh || !auth?.authenticated || typeof EventSource === "undefined") return;
    const es = new EventSource("/api/v1/stream");
    let timer = 0;
    es.onopen = () => setStreaming(true);
    es.onerror = () => setStreaming(false);
    es.onmessage = () => {
      window.clearTimeout(timer);
      timer = window.setTimeout(() => void refresh(false), 400);
    };
    return () => {
      window.clearTimeout(timer);
      es.close();
      setStreaming(false);
    };
  }, [autoRefresh, auth?.authenticated, refresh]);

  return {
    client,
    streaming,
    auth,
    nodes,
    data,
    loading,
    syncing,
    hasLiveActivity,
    pollIntervalMs,
    error,
    refresh: () => refresh(false),
  };
}
