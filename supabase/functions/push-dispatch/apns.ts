// APNs request building and the transport interface (R16, R21, V3 §11.4).
//
// Production transport: the module-level default `fetch` (HTTP/2 to APNs,
// D0 §6) to api.push.apple.com / api.sandbox.push.apple.com. Tests use a fake
// transport or a local mock server; they never reach Apple.

export type PushKind =
  | "invite"
  | "rematch"
  | "invite_accepted"
  | "friend_request";

export const PRODUCTION_ORIGIN = "https://api.push.apple.com";
export const SANDBOX_ORIGIN = "https://api.sandbox.push.apple.com";

/** What SQL revalidation hands the dispatcher for one delivery. */
export type AlertSendable = {
  send: true;
  purpose: "alert";
  token: string;
  apns_env: "development" | "production";
  kind: PushKind;
  source_id: string;
  binding_id: string;
  expires_at: string;
  sender_name?: string;
};
export type ChallengeSendable = {
  send: true;
  purpose: "challenge";
  token: string;
  apns_env: "development" | "production";
  challenge_id: string;
  nonce: string;
  expires_at: string;
};
export type Sendable = AlertSendable | ChallengeSendable;

export type ApnsRequest = {
  token: string;
  env: "development" | "production";
  headers: Record<string, string>;
  body: string;
};

export type ApnsResult = {
  /** HTTP status; 0 = no response (timeout or network). */
  status: number;
  reason: string;
  apnsId: string | null;
  /** APNs `timestamp` (milliseconds since epoch) on 410. */
  timestampMs: number | null;
};

export interface ApnsTransport {
  send(req: ApnsRequest, jwt: string, signal: AbortSignal): Promise<ApnsResult>;
}

const GENERIC: Record<PushKind, string> = {
  invite: "You have a new duel invitation",
  rematch: "Rematch request",
  invite_accepted: "Your duel invitation was accepted",
  friend_request: "New friend request",
};
const NAMED: Record<PushKind, (n: string) => string> = {
  invite: (n) => `${n} invited you to a duel`,
  rematch: (n) => `${n} wants a rematch`,
  invite_accepted: (n) => `${n} accepted your duel invitation`,
  friend_request: (n) => `${n} sent you a friend request`,
};
const ROUTE: Record<PushKind, string> = {
  invite: "duel_invite",
  rematch: "duel_invite",
  invite_accepted: "duel_accepted",
  friend_request: "friend_request",
};

/**
 * Usernames are attacker-chosen text (R16): strip control/format characters,
 * collapse whitespace, cap at 24 characters. Returns null when nothing is left.
 */
export function sanitizeName(raw: string | undefined | null): string | null {
  if (!raw) return null;
  const cleaned = raw.replace(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/gu, "")
    .replace(/\s+/g, " ").trim();
  if (!cleaned) return null;
  const chars = [...cleaned];
  return chars.length > 24 ? chars.slice(0, 24).join("") + "…" : cleaned;
}

export function alertBody(kind: PushKind, senderName?: string | null): string {
  const name = sanitizeName(senderName);
  return name ? NAMED[kind](name) : GENERIC[kind];
}

function expirationSeconds(expiresAt: string): string {
  const ms = Date.parse(expiresAt);
  if (!Number.isFinite(ms)) return "0";
  return String(Math.max(0, Math.floor(ms / 1000)));
}

/**
 * Alert: generic text unless that binding enabled lock-screen names (the SQL
 * side only returns sender_name in that case). userInfo carries only
 * route, source_id, kind and recipient_hint = binding_id (no uid, email, score).
 */
export function buildAlertRequest(
  s: AlertSendable,
  topic: string,
): ApnsRequest {
  const payload = {
    aps: {
      alert: { title: "Perfect Tap", body: alertBody(s.kind, s.sender_name) },
      sound: "default",
      "thread-id": s.kind,
      category: s.kind,
    },
    route: ROUTE[s.kind],
    source_id: s.source_id,
    kind: s.kind,
    recipient_hint: s.binding_id,
  };
  return {
    token: s.token,
    env: s.apns_env,
    headers: {
      "apns-push-type": "alert",
      "apns-priority": "10",
      "apns-topic": topic,
      "apns-collapse-id": `${s.kind}:${s.source_id}`,
      "apns-expiration": expirationSeconds(s.expires_at),
    },
    body: JSON.stringify(payload),
  };
}

/** Silent PoP challenge (R4): background, priority 5, content-available only; challenge_id + nonce, nothing else. */
export function buildChallengeRequest(
  s: ChallengeSendable,
  topic: string,
): ApnsRequest {
  return {
    token: s.token,
    env: s.apns_env,
    headers: {
      "apns-push-type": "background",
      "apns-priority": "5",
      "apns-topic": topic,
      "apns-expiration": expirationSeconds(s.expires_at),
    },
    body: JSON.stringify({
      aps: { "content-available": 1 },
      challenge_id: s.challenge_id,
      nonce: s.nonce,
    }),
  };
}

export function buildRequest(s: Sendable, topic: string): ApnsRequest {
  return s.purpose === "alert"
    ? buildAlertRequest(s, topic)
    : buildChallengeRequest(s, topic);
}

/** Parses an APNs response body ({reason, timestamp}). */
export async function parseApnsResponse(res: Response): Promise<ApnsResult> {
  const apnsId = res.headers.get("apns-id");
  if (res.status === 200) {
    await res.body?.cancel();
    return { status: 200, reason: "", apnsId, timestampMs: null };
  }
  let reason = "";
  let timestampMs: number | null = null;
  try {
    const j = await res.json();
    if (typeof j?.reason === "string") reason = j.reason.slice(0, 48);
    if (typeof j?.timestamp === "number" && Number.isFinite(j.timestamp)) {
      timestampMs = Math.trunc(j.timestamp);
    }
  } catch {
    // Non-JSON body: keep the status only.
  }
  return { status: res.status, reason, apnsId, timestampMs };
}

/**
 * The production transport. `origins` defaults to Apple's two hosts; a test
 * may pass a loopback origin explicitly. Any other origin is refused.
 */
export class FetchApnsTransport implements ApnsTransport {
  private readonly origins: { development: string; production: string };

  constructor(
    origins?: { development: string; production: string },
    private readonly fetcher: typeof fetch = fetch,
  ) {
    this.origins = origins ?? {
      development: SANDBOX_ORIGIN,
      production: PRODUCTION_ORIGIN,
    };
    for (const o of Object.values(this.origins)) {
      const u = new URL(o);
      const apple = u.protocol === "https:" &&
        (u.hostname === "api.push.apple.com" ||
          u.hostname === "api.sandbox.push.apple.com");
      const loopback = u.protocol === "http:" && u.hostname === "127.0.0.1";
      if (!apple && !loopback) throw new Error("apns_origin_not_allowed");
    }
  }

  async send(
    req: ApnsRequest,
    jwt: string,
    signal: AbortSignal,
  ): Promise<ApnsResult> {
    if (!/^[0-9a-f]{64,200}$/.test(req.token)) {
      // Not an APNs answer: a permanent local failure, never a token fault (no revocation).
      return {
        status: 400,
        reason: "LocalInvalidToken",
        apnsId: null,
        timestampMs: null,
      };
    }
    const url = `${this.origins[req.env]}/3/device/${req.token}`;
    try {
      const res = await this.fetcher(url, {
        method: "POST",
        headers: {
          ...req.headers,
          authorization: `bearer ${jwt}`,
          "content-type": "application/json",
        },
        body: req.body,
        signal,
      });
      return await parseApnsResponse(res);
    } catch (e) {
      const name = (e as Error)?.name ?? "";
      const reason = name === "TimeoutError" || name === "AbortError"
        ? "timeout"
        : "network";
      return { status: 0, reason, apnsId: null, timestampMs: null };
    }
  }
}
