export interface SessionUser {
  login: string;
  name: string;
  avatar_url: string;
  exp: number;
}

const SESSION_COOKIE = "kobo_session";
const OAUTH_STATE_COOKIE = "kobo_oauth_state";
const SESSION_TTL_SECS = 60 * 60 * 24 * 7;

export function parseCookies(cookieHeader: string | null): Record<string, string> {
  const out: Record<string, string> = {};
  if (!cookieHeader) return out;
  for (const part of cookieHeader.split(";")) {
    const idx = part.indexOf("=");
    if (idx <= 0) continue;
    const key = part.slice(0, idx).trim();
    const val = part.slice(idx + 1).trim();
    if (key) out[key] = decodeURIComponent(val);
  }
  return out;
}

export function isAllowedGitHubUser(login: string, allowlistCsv: string | undefined): boolean {
  if (!allowlistCsv || !login) return false;
  const target = login.trim().toLowerCase();
  if (!target) return false;
  for (const raw of allowlistCsv.split(",")) {
    if (raw.trim().toLowerCase() === target) return true;
  }
  return false;
}

function toBase64Url(bytes: Uint8Array): string {
  let bin = "";
  for (const b of bytes) bin += String.fromCharCode(b);
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function fromBase64Url(str: string): Uint8Array | null {
  try {
    const padded =
      str.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat((4 - (str.length % 4)) % 4);
    const bin = atob(padded);
    const out = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
    return out;
  } catch {
    return null;
  }
}

async function importHmacKey(secret: string): Promise<CryptoKey> {
  const enc = new TextEncoder();
  return crypto.subtle.importKey(
    "raw",
    enc.encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign", "verify"],
  );
}

export async function signSessionToken(
  user: Omit<SessionUser, "exp">,
  secret: string,
  nowUnixSec: number = Math.floor(Date.now() / 1000),
): Promise<string> {
  const payload: SessionUser = { ...user, exp: nowUnixSec + SESSION_TTL_SECS };
  const payloadB64 = toBase64Url(new TextEncoder().encode(JSON.stringify(payload)));
  const key = await importHmacKey(secret);
  const sig = new Uint8Array(
    await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(payloadB64)),
  );
  return `${payloadB64}.${toBase64Url(sig)}`;
}

export async function verifySessionToken(
  token: string | undefined,
  secret: string | undefined,
  nowUnixSec: number = Math.floor(Date.now() / 1000),
): Promise<SessionUser | null> {
  if (!token || !secret) return null;
  const dot = token.indexOf(".");
  if (dot <= 0 || dot === token.length - 1) return null;

  const payloadB64 = token.slice(0, dot);
  const sigB64 = token.slice(dot + 1);
  const sigBytes = fromBase64Url(sigB64);
  if (!sigBytes) return null;

  const key = await importHmacKey(secret);
  const valid = await crypto.subtle.verify(
    "HMAC",
    key,
    sigBytes,
    new TextEncoder().encode(payloadB64),
  );
  if (!valid) return null;

  const rawBytes = fromBase64Url(payloadB64);
  if (!rawBytes) return null;
  try {
    const parsed = JSON.parse(new TextDecoder().decode(rawBytes)) as SessionUser;
    if (!parsed.login || typeof parsed.exp !== "number" || parsed.exp <= nowUnixSec) return null;
    return parsed;
  } catch {
    return null;
  }
}

export function randomHex(bytes = 24): string {
  const buf = new Uint8Array(bytes);
  crypto.getRandomValues(buf);
  return Array.from(buf, (b) => b.toString(16).padStart(2, "0")).join("");
}

export function buildSessionCookie(token: string, secure: boolean): string {
  const sec = secure ? "; Secure" : "";
  return `${SESSION_COOKIE}=${encodeURIComponent(token)}; Path=/; HttpOnly; SameSite=Lax; Max-Age=${SESSION_TTL_SECS}${sec}`;
}

export function buildClearSessionCookie(secure: boolean): string {
  const sec = secure ? "; Secure" : "";
  return `${SESSION_COOKIE}=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0${sec}`;
}

export function buildOAuthStateCookie(state: string, secure: boolean): string {
  const sec = secure ? "; Secure" : "";
  return `${OAUTH_STATE_COOKIE}=${encodeURIComponent(state)}; Path=/auth; HttpOnly; SameSite=Lax; Max-Age=600${sec}`;
}

export function buildClearOAuthStateCookie(secure: boolean): string {
  const sec = secure ? "; Secure" : "";
  return `${OAUTH_STATE_COOKIE}=; Path=/auth; HttpOnly; SameSite=Lax; Max-Age=0${sec}`;
}

export function getSessionCookie(request: Request): string | undefined {
  return parseCookies(request.headers.get("cookie"))[SESSION_COOKIE];
}

export function getOAuthStateCookie(request: Request): string | undefined {
  return parseCookies(request.headers.get("cookie"))[OAUTH_STATE_COOKIE];
}
