// Supabase Edge Runtime implements node:crypto X509Certificate only partly:
// `raw`, `toString()`, `verify()`, `checkIssued()`, `infoAccess` all throw
// "Not implemented". The App Store Server Library needs raw/toString/verify to
// validate Apple's certificate chain, so without this polyfill EVERY
// Apple-signed JWS was rejected (incident 2026-12-07, INC-1.2.0-invalid-signature).
//
// The library obtains the class via CommonJS `require("crypto").X509Certificate`
// at call time. We replace that export with a subclass that keeps the DER bytes
// it was built from and implements the missing members with jsrsasign (already
// a dependency of the Apple library). Native members that work are kept.
// The patch is applied only when the native class lacks these members.
import nodeCrypto, { type KeyObject } from "node:crypto";
import { createRequire } from "node:module";
import { Buffer } from "node:buffer";
import jsrsasign from "jsrsasign";

// deno-lint-ignore no-explicit-any
type AnyCtor = new (...args: any[]) => any;

function toDer(input: unknown): Buffer {
  if (typeof input === "string") {
    const b64 = input.replace(/-----[^-]+-----|\s/g, "");
    return Buffer.from(b64, "base64");
  }
  return Buffer.from(input as Uint8Array);
}

function nativeWorks(Native: AnyCtor, sample: Buffer): boolean {
  try {
    const c = new Native(sample);
    void c.raw;
    c.toString();
    c.verify(c.publicKey);
    return true;
  } catch {
    return false;
  }
}

export function makePolyfilledX509(Native: AnyCtor): AnyCtor {
  return class X509CertificatePolyfill extends Native {
    #der: Buffer;
    constructor(input: unknown) {
      const der = toDer(input);
      super(der);
      this.#der = der;
    }
    get raw(): Buffer {
      return Buffer.from(this.#der);
    }
    toString(): string {
      const b64 = this.#der.toString("base64").match(/.{1,64}/g)?.join("\n") ??
        "";
      return `-----BEGIN CERTIFICATE-----\n${b64}\n-----END CERTIFICATE-----\n`;
    }
    toJSON(): string {
      return this.toString();
    }
    verify(key: KeyObject): boolean {
      const x = new jsrsasign.X509();
      x.readCertHex(this.#der.toString("hex"));
      const pem = key.export({ type: "spki", format: "pem" }).toString();
      // deno-lint-ignore no-explicit-any
      return x.verifySignature(jsrsasign.KEYUTIL.getKey(pem) as any) === true;
    }
    checkIssued(issuer: { subject: string; publicKey: KeyObject }): boolean {
      return this.issuer === issuer.subject && this.verify(issuer.publicKey);
    }
  };
}

let installed = false;

/** `sampleDer`: any valid certificate (we use a configured Apple root). */
export function installX509Polyfill(sampleDer: Buffer): void {
  if (installed) return;
  installed = true;
  const require = createRequire(import.meta.url);
  const cjsCrypto = require("node:crypto");
  const Native: AnyCtor = cjsCrypto.X509Certificate;
  if (nativeWorks(Native, sampleDer)) return;
  const Poly = makePolyfilledX509(Native);
  for (const target of [cjsCrypto, nodeCrypto]) {
    try {
      Object.defineProperty(target, "X509Certificate", {
        value: Poly,
        writable: true,
        configurable: true,
        enumerable: true,
      });
    } catch {
      try {
        (target as Record<string, unknown>).X509Certificate = Poly;
      } catch { /* frozen */ }
    }
  }
}

// deno-lint-ignore no-explicit-any
export function x509Ctor(): any {
  return createRequire(import.meta.url)("node:crypto").X509Certificate;
}

export function x509PolyfillActive(): boolean {
  const require = createRequire(import.meta.url);
  return require("node:crypto").X509Certificate?.name ===
    "X509CertificatePolyfill";
}
