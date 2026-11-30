import { KoboClient, type NodeSummary, type TelemetrySnapshot } from "@kobo/sdk";
import { useCallback, useEffect, useMemo, useState } from "react";

export function useTelemetry(selectedNode: string, autoRefresh: boolean) {
  const client = useMemo(() => new KoboClient(), []);
  const [nodes, setNodes] = useState<NodeSummary[]>([]);
  const [data, setData] = useState<TelemetrySnapshot | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState("");

  const refresh = useCallback(async () => {
    try {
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
    if (!autoRefresh) return;
    const id = window.setInterval(() => {
      void refresh();
    }, 5000);
    return () => window.clearInterval(id);
  }, [autoRefresh, refresh]);

  return { client, nodes, data, loading, error, refresh };
}
