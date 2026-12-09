// R20: the WebCrypto ES256 provider JWT is verified by implementations that do
// not share code with the signer: (1) a from-scratch BigInt P-256 ECDSA
// verifier below, (2) OpenSSL (r||s → DER) when the binary is available.
// Keys are generated in memory per run; no private key or PEM is committed or
// written to disk (only the PUBLIC key is written to a temp dir for OpenSSL).
// No node:crypto, no npm JWT library.
import { assert, assertEquals, assertFalse, assertRejects } from "@std/assert";
import {
  b64url,
  b64urlDecode,
  buildProviderJwt,
  importP8,
} from "./apns_jwt.ts";

const P = 0xffffffff00000001000000000000000000000000ffffffffffffffffffffffffn;
const A = P - 3n;
const B = 0x5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604bn;
const N = 0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551n;
const G: Pt = {
  x: 0x6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296n,
  y: 0x4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5n,
};
type Pt = { x: bigint; y: bigint } | null;

const mod = (a: bigint, m: bigint) => ((a % m) + m) % m;
function inv(a: bigint, m: bigint): bigint {
  let [r0, r1, s0, s1] = [mod(a, m), m, 1n, 0n];
  while (r1 !== 0n) {
    const q = r0 / r1;
    [r0, r1] = [r1, r0 - q * r1];
    [s0, s1] = [s1, s0 - q * s1];
  }
  return mod(s0, m);
}
function add(p: Pt, q: Pt): Pt {
  if (!p) return q;
  if (!q) return p;
  if (p.x === q.x && mod(p.y + q.y, P) === 0n) return null;
  const l = p.x === q.x && p.y === q.y
    ? mod((3n * p.x * p.x + A) * inv(2n * p.y, P), P)
    : mod((q.y - p.y) * inv(q.x - p.x, P), P);
  const x = mod(l * l - p.x - q.x, P);
  return { x, y: mod(l * (p.x - x) - p.y, P) };
}
function mul(k: bigint, p: Pt): Pt {
  let r: Pt = null;
  let a = p;
  while (k > 0n) {
    if (k & 1n) r = add(r, a);
    a = add(a, a);
    k >>= 1n;
  }
  return r;
}
const toInt = (b: Uint8Array) =>
  BigInt(
    "0x" + ([...b].map((x) => x.toString(16).padStart(2, "0")).join("") || "0"),
  );
const onCurve = (q: { x: bigint; y: bigint }) =>
  mod(q.y * q.y - (q.x * q.x * q.x + A * q.x + B), P) === 0n;

/** Independent ECDSA P-256 / SHA-256 verification of a JWS ES256 (raw r||s). */
async function bigintVerify(
  jwt: string,
  q: { x: bigint; y: bigint },
): Promise<boolean> {
  const [h, c, s] = jwt.split(".");
  const sig = b64urlDecode(s);
  if (sig.length !== 64 || !onCurve(q)) return false;
  const r = toInt(sig.slice(0, 32));
  const ss = toInt(sig.slice(32));
  if (r <= 0n || r >= N || ss <= 0n || ss >= N) return false;
  const e = toInt(
    new Uint8Array(
      await crypto.subtle.digest(
        "SHA-256",
        new TextEncoder().encode(`${h}.${c}`),
      ),
    ),
  );
  const w = inv(ss, N);
  const X = add(mul(mod(e * w, N), G), mul(mod(r * w, N), q));
  return X !== null && mod(X.x, N) === r;
}

/** r||s (64 bytes) → DER ECDSA-Sig-Value, for OpenSSL. */
function rawToDer(sig: Uint8Array): Uint8Array {
  const int = (b: Uint8Array) => {
    let i = 0;
    while (i < b.length - 1 && b[i] === 0) i++;
    const v = b.slice(i);
    return v[0] & 0x80
      ? Uint8Array.of(0x02, v.length + 1, 0, ...v)
      : Uint8Array.of(0x02, v.length, ...v);
  };
  const r = int(sig.slice(0, 32));
  const s = int(sig.slice(32));
  return Uint8Array.of(0x30, r.length + s.length, ...r, ...s);
}

async function keyPair() {
  const kp = await crypto.subtle.generateKey(
    { name: "ECDSA", namedCurve: "P-256" },
    true,
    ["sign", "verify"],
  );
  const jwk = await crypto.subtle.exportKey("jwk", kp.publicKey);
  const q = { x: toInt(b64urlDecode(jwk.x!)), y: toInt(b64urlDecode(jwk.y!)) };
  return { kp, q };
}

/** The production import path (.p8 = PKCS#8) without any key text in source. */
async function viaP8(priv: CryptoKey): Promise<CryptoKey> {
  const der = new Uint8Array(await crypto.subtle.exportKey("pkcs8", priv));
  let bin = "";
  for (const b of der) bin += String.fromCharCode(b);
  return await importP8(btoa(bin));
}

Deno.test("R20: header/claims shape, raw 64-byte signature, not DER", async () => {
  const { kp } = await keyPair();
  const jwt = await buildProviderJwt(
    await viaP8(kp.privateKey),
    "TESTKEY001",
    "TESTTEAM01",
    1796748055,
  );
  const [h, c, s] = jwt.split(".");
  assertEquals(JSON.parse(new TextDecoder().decode(b64urlDecode(h))), {
    alg: "ES256",
    kid: "TESTKEY001",
  });
  assertEquals(JSON.parse(new TextDecoder().decode(b64urlDecode(c))), {
    iss: "TESTTEAM01",
    iat: 1796748055,
  });
  const sig = b64urlDecode(s);
  assertEquals(sig.length, 64);
  assert(!(sig[0] === 0x30 && sig[1] === 62), "not a DER SEQUENCE");
});

Deno.test("R20: independent BigInt ECDSA verifier accepts the WebCrypto signature (20 keys)", async () => {
  for (let i = 0; i < 20; i++) {
    const { kp, q } = await keyPair();
    const jwt = await buildProviderJwt(
      await viaP8(kp.privateKey),
      "TESTKEY001",
      "TESTTEAM01",
    );
    assert(await bigintVerify(jwt, q), `key ${i}`);
  }
});

Deno.test("R20: tampered signature, payload or key are rejected by the independent verifier", async () => {
  const { kp, q } = await keyPair();
  const other = await keyPair();
  const jwt = await buildProviderJwt(
    await viaP8(kp.privateKey),
    "TESTKEY001",
    "TESTTEAM01",
  );
  const [h, c, s] = jwt.split(".");
  const sig = b64urlDecode(s);
  sig[10] ^= 0x01;
  assertFalse(await bigintVerify(`${h}.${c}.${b64url(sig)}`, q));
  const forged = b64url(JSON.stringify({ iss: "OTHERTEAM1", iat: 1 }));
  assertFalse(await bigintVerify(`${h}.${forged}.${s}`, q));
  assertFalse(await bigintVerify(jwt, other.q));
  // WebCrypto itself agrees on the tamper case.
  assertFalse(
    await crypto.subtle.verify(
      { name: "ECDSA", hash: "SHA-256" },
      kp.publicKey,
      sig,
      new TextEncoder().encode(`${h}.${c}`),
    ),
  );
});

Deno.test("R20: OpenSSL verifies the DER-converted signature (skipped if openssl is absent)", async (t) => {
  let has = false;
  try {
    has = (await new Deno.Command("openssl", {
      args: ["version"],
      stdout: "null",
      stderr: "null",
    }).output()).success;
  } catch { /* not installed */ }
  if (!has) {
    await t.step({ name: "openssl not installed", ignore: true, fn: () => {} });
    return;
  }
  const { kp } = await keyPair();
  const jwt = await buildProviderJwt(
    await viaP8(kp.privateKey),
    "TESTKEY001",
    "TESTTEAM01",
  );
  const [h, c, s] = jwt.split(".");
  const dir = await Deno.makeTempDir({ prefix: "pt-apns-r20-" });
  try {
    const spki = new Uint8Array(
      await crypto.subtle.exportKey("spki", kp.publicKey),
    );
    let bin = "";
    for (const b of spki) bin += String.fromCharCode(b);
    const armor = "-".repeat(5);
    const pem = `${armor}BEGIN PUBLIC KEY${armor}\n${
      btoa(bin).match(/.{1,64}/g)!.join("\n")
    }\n${armor}END PUBLIC KEY${armor}\n`;
    await Deno.writeTextFile(`${dir}/pub.pem`, pem);
    await Deno.writeTextFile(`${dir}/data`, `${h}.${c}`);
    await Deno.writeFile(`${dir}/sig.der`, rawToDer(b64urlDecode(s)));
    const ok = await new Deno.Command("openssl", {
      args: [
        "dgst",
        "-sha256",
        "-verify",
        `${dir}/pub.pem`,
        "-signature",
        `${dir}/sig.der`,
        `${dir}/data`,
      ],
      stdout: "piped",
      stderr: "piped",
    }).output();
    assert(
      ok.success && new TextDecoder().decode(ok.stdout).includes("Verified OK"),
    );
    const bad = b64urlDecode(s);
    bad[40] ^= 0x01;
    await Deno.writeFile(`${dir}/sig.der`, rawToDer(bad));
    const no = await new Deno.Command("openssl", {
      args: [
        "dgst",
        "-sha256",
        "-verify",
        `${dir}/pub.pem`,
        "-signature",
        `${dir}/sig.der`,
        `${dir}/data`,
      ],
      stdout: "piped",
      stderr: "piped",
    }).output();
    assertFalse(no.success, "OpenSSL rejects a tampered signature");
  } finally {
    await Deno.remove(dir, { recursive: true });
  }
});

Deno.test("invalid key or team id is refused before signing", async () => {
  const { kp } = await keyPair();
  await assertRejects(() =>
    buildProviderJwt(kp.privateKey, "short", "TESTTEAM01")
  );
});

Deno.test("R20: the signing path imports no node:crypto and no JWT library", async () => {
  for (
    const f of [
      "apns_jwt.ts",
      "apns.ts",
      "dispatcher.ts",
      "token_cache.ts",
      "store.ts",
      "index.ts",
    ]
  ) {
    const src = await Deno.readTextFile(new URL(f, import.meta.url));
    assertFalse(
      /(from|import)\s*\(?\s*["'](node:crypto|npm:jsonwebtoken|npm:jose|jsr:@panva|npm:jsrsasign)/
        .test(src),
      f,
    );
    assertFalse(
      /Deno\.createHttpClient\(/.test(src),
      `${f}: default module-level fetch only (R21)`,
    );
  }
});
