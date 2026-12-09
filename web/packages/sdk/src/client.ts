import type {
  AgentCredentialResponse,
  AgentLoginInput,
  AgentLoginStatus,
  ClearAgentCredentialInput,
  SetAgentCredentialInput,
  SetAgentEnabledInput,
} from "./agent-credentials";
import { normalizeTelemetrySnapshot } from "./selectors";
import type {
  AuthStatus,
  CommentInput,
  CreateTicketInput,
  IntakeInput,
  IntakeJob,
  IntakeQueuedResponse,
  MutationResponse,
  NodeSummary,
  ResolveGateInput,
  RunStepRow,
  SpendReport,
  TelemetrySnapshot,
  TicketActionInput,
  TicketDetail,
} from "./types";

export interface KoboClientOptions {
  baseUrl?: string;
  bearerToken?: string;
  fetchImpl?: typeof fetch;
}

/**
 * Platform-agnostic Kobo HTTP client usable across Web (Cloudflare Workers),
 * Desktop (Tauri), and Mobile (Capacitor / React Native).
 */
export class KoboClient {
  private readonly baseUrl: string;
  private readonly bearerToken?: string;
  private readonly fetchImpl: typeof fetch;

  constructor(options: KoboClientOptions = {}) {
    this.baseUrl = (options.baseUrl ?? "").replace(/\/$/, "");
    this.bearerToken = options.bearerToken;
    this.fetchImpl = options.fetchImpl ?? ((input, init) => fetch(input, init));
  }

  private async requestJson<T>(path: string, init?: RequestInit): Promise<T> {
    const headers = new Headers(init?.headers);
    if (!headers.has("accept")) headers.set("accept", "application/json");
    if (init?.body && !headers.has("content-type")) headers.set("content-type", "application/json");
    if (this.bearerToken) headers.set("authorization", `Bearer ${this.bearerToken}`);

    const res = await this.fetchImpl(`${this.baseUrl}${path}`, { ...init, headers });
    const text = await res.text();
    let parsed: unknown = null;
    try {
      parsed = JSON.parse(text);
    } catch {
      // Non-JSON error body
    }
    if (!res.ok) {
      const msg =
        parsed &&
        typeof parsed === "object" &&
        "error" in parsed &&
        typeof parsed.error === "string"
          ? parsed.error
          : `HTTP ${res.status}`;
      throw new Error(msg);
    }
    return parsed as T;
  }

  async fetchAuthStatus(): Promise<AuthStatus> {
    return this.requestJson<AuthStatus>("/auth/me");
  }

  async fetchNodes(): Promise<NodeSummary[]> {
    const res = await this.requestJson<{ nodes: NodeSummary[] }>("/api/v1/nodes");
    return Array.isArray(res.nodes) ? res.nodes : [];
  }

  async fetchTelemetry(node?: string): Promise<TelemetrySnapshot> {
    const qs = node ? `?node=${encodeURIComponent(node)}` : "";
    const raw = await this.requestJson<Partial<TelemetrySnapshot>>(`/api/v1/telemetry${qs}`);
    return normalizeTelemetrySnapshot(raw);
  }

  async fetchTicketDetail(ticketId: string): Promise<TicketDetail> {
    return this.requestJson<TicketDetail>(`/api/v1/tickets/${encodeURIComponent(ticketId)}`);
  }

  /** What an agent did during a run after step `after`, oldest first, at most 500 at a time. */
  async fetchRunSteps(runId: string, after = 0): Promise<RunStepRow[]> {
    const res = await this.requestJson<{ steps: RunStepRow[] }>(
      `/api/v1/runs/steps?run=${encodeURIComponent(runId)}&after=${after}`,
    );
    return res.steps;
  }

  /** Spend over the last `days` UTC days (server default 14, max 90). */
  async fetchSpend(days = 14): Promise<SpendReport> {
    return this.requestJson<SpendReport>(`/api/v1/spend?days=${Math.trunc(days)}`);
  }

  /** The project's planner requests, newest first; each `requirement` is cut to its start. */
  async fetchProjectIntake(projectId: string): Promise<IntakeJob[]> {
    const res = await this.requestJson<{ jobs: IntakeJob[] }>(
      `/api/v1/intake?project=${encodeURIComponent(projectId)}`,
    );
    return res.jobs;
  }

  /** One line of at most 300 UTF-8 bytes; "" clears it. Rejects with `InvalidRequest`. */
  async describeProject(projectId: string, description: string): Promise<MutationResponse> {
    return this.requestJson("/api/v1/projects/description", {
      method: "POST",
      body: JSON.stringify({ project_id: projectId, description }),
    });
  }

  async createTicket(input: CreateTicketInput): Promise<MutationResponse> {
    return this.requestJson("/api/v1/tickets", {
      method: "POST",
      body: JSON.stringify(input),
    });
  }

  async submitIntake(input: IntakeInput): Promise<IntakeQueuedResponse> {
    return this.requestJson("/api/v1/intake", {
      method: "POST",
      body: JSON.stringify(input),
    });
  }

  async commentTicket(input: CommentInput): Promise<MutationResponse> {
    return this.requestJson("/api/v1/tickets/comment", {
      method: "POST",
      body: JSON.stringify(input),
    });
  }

  /** Rejects with the server's error name: `InvalidTransition`, `TicketNotFound`, `InvalidRequest`. */
  async ticketAction(input: TicketActionInput): Promise<MutationResponse> {
    return this.requestJson("/api/v1/tickets/actions", {
      method: "POST",
      body: JSON.stringify(input),
    });
  }

  async resolveGate(input: ResolveGateInput): Promise<MutationResponse> {
    return this.requestJson("/api/v1/gates/resolve", {
      method: "POST",
      body: JSON.stringify(input),
    });
  }

  /** Write-only: saves one key to the profile's k8s secret. Rejects with an error name. */
  async setAgentCredential(input: SetAgentCredentialInput): Promise<AgentCredentialResponse> {
    return this.requestJson("/api/v1/agents/credentials", {
      method: "POST",
      body: JSON.stringify({ ...input, action: "set" }),
    });
  }

  async clearAgentCredential(input: ClearAgentCredentialInput): Promise<AgentCredentialResponse> {
    return this.requestJson("/api/v1/agents/credentials", {
      method: "POST",
      body: JSON.stringify({ ...input, action: "clear" }),
    });
  }

  /** One step of signing an agent in with a subscription; poll `status` until it ends. */
  async agentLogin(input: AgentLoginInput): Promise<AgentLoginStatus> {
    return this.requestJson("/api/v1/agents/login", {
      method: "POST",
      body: JSON.stringify(input),
    });
  }

  async setAgentEnabled(
    input: SetAgentEnabledInput,
  ): Promise<{ ok: boolean; profile_id: string; enabled: boolean }> {
    return this.requestJson("/api/v1/agents/enabled", {
      method: "POST",
      body: JSON.stringify(input),
    });
  }

  async triggerLoop(): Promise<{ triggered: boolean; note?: string }> {
    return this.requestJson("/api/v1/loop/trigger", {
      method: "POST",
      body: JSON.stringify({}),
    });
  }
}
