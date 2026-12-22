// APNs provider token (JWT, ES256) with WebCrypto only (D0 §9, R15, R20).
//
// Never node:crypto and never an npm JWT library: in edge-runtime v1.77.1 the
// node:crypto ECDSA path disagreed with WebCrypto (D0 §5.3, cause untested).
// The Apple .p8 exists only as a function secret (O7); tests generate a P-256
// key in memory. No key material, armored or not, lives in this repository.

const enc = new TextEncoder();

export function b64url(data: Uint8Array | string): string {
  const bytes = typeof data === "string" ? enc.encode(data) : data;
  let bin = "";
  for (const b of bytes) bin += String.fromCharCode(b);
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

export function b64urlDecode(s: string): Uint8Array<ArrayBuffer> {
  const b64 = s.replace(/-/g, "+").replace(/_/g, "/") +
    "===".slice((s.length + 3) % 4);
  return Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));
}

/**
 * Imports the contents of an Apple .p8 (PKCS#8, P-256) as a non-extractable
 * signing key. Accepts armored text or the bare base64 body.
 */
export async function importP8(p8Text: string): Promise<CryptoKey> {
  const body = p8Text.replace(/-{5}[^-]+-{5}|\s/g, "");
  const der = Uint8Array.from(atob(body), (c) => c.charCodeAt(0));
  return await crypto.subtle.importKey(
    "pkcs8",
    der,
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"],
  );
}

const ID_RE = /^[A-Z0-9]{10}$/;

/**
 * header {alg: ES256, kid}, claims {iss: teamId, iat}; signature = raw r||s
 * (64 bytes, JWS ES256), which is what WebCrypto ECDSA returns.
 */
export async function buildProviderJwt(
  signingKey: CryptoKey,
  keyId: string,
  teamId: string,
  iat = Math.floor(Date.now() / 1000),
): Promise<string> {
  if (!ID_RE.test(keyId) || !ID_RE.test(teamId)) {
    throw new Error("invalid_apns_key_or_team_id");
  }
  const head = b64url(JSON.stringify({ alg: "ES256", kid: keyId }));
  const body = b64url(JSON.stringify({ iss: teamId, iat }));
  const input = `${head}.${body}`;
  const sig = new Uint8Array(
    await crypto.subtle.sign(
      { name: "ECDSA", hash: "SHA-256" },
      signingKey,
      enc.encode(input),
    ),
  );
  if (sig.length !== 64) throw new Error("unexpected_signature_length");
  return `${input}.${b64url(sig)}`;
}
