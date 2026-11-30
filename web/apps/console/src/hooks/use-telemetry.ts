import { type AuthStatus, KoboClient, type NodeSummary, type TelemetrySnapshot } from "@kobo/sdk";
import { useCallback, useEffect, useMemo, useState } from "react";

export function useTelemetry(selectedNode: string, autoRefresh: boolean) {
  const client = useMemo(() => new KoboClient(), []);
  const [auth, setAuth] = useState<AuthStatus | null>(null);
  const [nodes, setNodes] = useState<NodeSummary[]>([]);
  const [data, setData] = useState<TelemetrySnapshot | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState("");

  const refresh = useCallback(async () => {
    try {
      const authStatus = await client.fetchAuthStatus().catch(
        (): AuthStatus => ({
          authenticated: false,
          oauth_configured: false,
          mode: "github-oauth",
          user: null,
        }),
      );
      setAuth(authStatus);
      if (!authStatus.authenticated) {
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
      setError(err instanceof Error ? err.message : "Unable to load telemetry");
    } finally {
      setLoading(false);
    }
  }, [client, selectedNode]);

  useEffect(() => {
    void refresh();
  }, [refresh]);

  useEffect(() => {
    if (!autoRefresh || !auth?.authenticated) return;
    const id = window.setInterval(() => {
      void refresh();
    }, 5000);
    return () => window.clearInterval(id);
  }, [autoRefresh, auth?.authenticated, refresh]);

  return { client, auth, nodes, data, loading, error, refresh };
}
