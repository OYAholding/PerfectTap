// Apple signature verification (App Store Server Library). Configuration comes
// from Edge Function secrets — nothing is hard-coded:
//   APPLE_ROOT_CAS_B64   comma-separated base64 DER root certificates from
//                        https://www.apple.com/certificateauthority/ (Apple Root CA G3 …)
//   APPLE_ENABLED_ENVIRONMENTS comma-separated Production,Sandbox (no default)
//   APPLE_APP_APPLE_ID   numeric App Store app id (required for Production)
import {
  Environment,
  SignedDataVerifier,
  VerificationException,
  VerificationStatus,
} from "@apple/app-store-server-library";
import { Buffer } from "node:buffer";
import { BUNDLE_ID } from "./purchases.ts";
import { installX509Polyfill, x509Ctor } from "./x509_polyfill.ts";

type DecodedTransaction = Awaited<
  ReturnType<SignedDataVerifier["verifyAndDecodeTransaction"]>
>;
type DecodedNotification = Awaited<
  ReturnType<SignedDataVerifier["verifyAndDecodeNotification"]>
>;

export interface AppleVerifierSet {
  verifyAndDecodeTransaction(jws: string): Promise<DecodedTransaction>;
  verifyAndDecodeNotification(jws: string): Promise<DecodedNotification>;
}

function describe(error: unknown) {
  // deno-lint-ignore no-explicit-any
  const e = error as any;
  return {
    status: e?.status ?? null,
    cause: String(e?.cause?.message ?? e?.message ?? e).slice(0, 200),
  };
}

function b64urlDecode(part: string): Uint8Array<ArrayBuffer> {
  return Uint8Array.from(Buffer.from(part, "base64url"));
}

/**
 * Same checks as the library's verifyJWT (validator, x5c length 3, Apple chain
 * via the library's own verifyCertificateChain, offline date = signedDate), but
 * the final ES256 signature check uses WebCrypto: the library's jsonwebtoken
 * path needs KeyObject.asymmetricKeyDetails, which the Edge Runtime lacks.
 */
class EdgeSignedDataVerifier extends SignedDataVerifier {
  override async verifyJWT(
    jwt: string,
    // deno-lint-ignore no-explicit-any
    validator: any,
    // deno-lint-ignore no-explicit-any
    signedDateExtractor: any,
    // deno-lint-ignore no-explicit-any
  ): Promise<any> {
    // deno-lint-ignore no-explicit-any
    const self = this as any;
    const parts = typeof jwt === "string" ? jwt.split(".") : [];
    if (parts.length !== 3) {
      throw new VerificationException(VerificationStatus.FAILURE);
    }
    // deno-lint-ignore no-explicit-any
    let header: any, payload: any;
    try {
      header = JSON.parse(new TextDecoder().decode(b64urlDecode(parts[0])));
      payload = JSON.parse(new TextDecoder().decode(b64urlDecode(parts[1])));
    } catch {
      throw new VerificationException(VerificationStatus.FAILURE);
    }
    if (!validator.validate(payload)) {
      throw new VerificationException(VerificationStatus.FAILURE);
    }
    if (
      self.environment === Environment.XCODE ||
      self.environment === Environment.LOCAL_TESTING
    ) {
      return payload; // callers reject Xcode; mirrors the library
    }
    if (header?.alg !== "ES256") {
      throw new VerificationException(VerificationStatus.VERIFICATION_FAILURE);
    }
    const chain: unknown = header?.x5c;
    if (!Array.isArray(chain) || chain.length !== 3) {
      throw new VerificationException(VerificationStatus.INVALID_CHAIN_LENGTH);
    }
    // deno-lint-ignore no-explicit-any
    let leaf: any, intermediate: any;
    try {
      const X509Certificate = x509Ctor(); // the (polyfilled) class the library itself uses
      leaf = new X509Certificate(Buffer.from(String(chain[0]), "base64"));
      intermediate = new X509Certificate(
        Buffer.from(String(chain[1]), "base64"),
      );
    } catch (error) {
      throw new VerificationException(
        VerificationStatus.INVALID_CERTIFICATE,
        error as Error,
      );
    }
    const effectiveDate = self.enableOnlineChecks
      ? new Date()
      : signedDateExtractor(payload);
    const publicKey = await self.verifyCertificateChain(
      self.rootCertificates,
      leaf,
      intermediate,
      effectiveDate,
    );
    try {
      const spki = publicKey.export({ type: "spki", format: "der" });
      const key = await crypto.subtle.importKey(
        "spki",
        new Uint8Array(spki),
        { name: "ECDSA", namedCurve: "P-256" },
        false,
        ["verify"],
      );
      const ok = await crypto.subtle.verify(
        { name: "ECDSA", hash: "SHA-256" },
        key,
        b64urlDecode(parts[2]),
        new TextEncoder().encode(`${parts[0]}.${parts[1]}`),
      );
      if (!ok) throw new Error("bad_signature");
    } catch (error) {
      throw new VerificationException(
        VerificationStatus.VERIFICATION_FAILURE,
        error as Error,
      );
    }
    return payload;
  }
}

export function makeVerifierSet(): AppleVerifierSet | null {
  const roots = (Deno.env.get("APPLE_ROOT_CAS_B64") ?? "").split(",").map((s) =>
    s.trim()
  ).filter(Boolean);
  if (roots.length === 0) return null;
  const appAppleId = Number(Deno.env.get("APPLE_APP_APPLE_ID") ?? "") ||
    undefined;
  const configured = new Set(
    (Deno.env.get("APPLE_ENABLED_ENVIRONMENTS") ?? "").split(",").map((s) =>
      s.trim()
    ),
  );
  const environments: Environment[] = [];
  if (configured.has("Production")) environments.push(Environment.PRODUCTION);
  if (configured.has("Sandbox")) environments.push(Environment.SANDBOX);
  if (
    environments.length === 0 ||
    (environments.includes(Environment.PRODUCTION) && !appAppleId)
  ) return null;
  const rootBuffers = roots.map((b64) => Buffer.from(b64, "base64"));
  // Must run before any SignedDataVerifier builds an X509Certificate.
  installX509Polyfill(rootBuffers[0]);
  const verifiers = environments.map((environment) =>
    new EdgeSignedDataVerifier(
      rootBuffers,
      // Online checks (OCSP) need X509Certificate APIs (infoAccess, verify on the
      // OCSP signer) that the Edge Runtime does not implement. Offline mode
      // validates the chain at the transaction's signedDate, as Apple's library allows.
      false,
      environment,
      BUNDLE_ID,
      environment === Environment.PRODUCTION ? appAppleId : undefined,
    )
  );

  async function tryEvery<T>(
    operation: (verifier: SignedDataVerifier) => Promise<T>,
  ): Promise<T> {
    let lastError: unknown = new Error("no_verifier");
    const failures: unknown[] = [];
    for (const verifier of verifiers) {
      try {
        return await operation(verifier);
      } catch (error) {
        lastError = error;
        failures.push(describe(error));
      }
    }
    // Status codes only (no payload): makes verification failures diagnosable.
    console.error("apple_verify_failed", JSON.stringify(failures));
    throw lastError;
  }

  return {
    verifyAndDecodeTransaction: (jws) =>
      tryEvery((verifier) => verifier.verifyAndDecodeTransaction(jws)),
    verifyAndDecodeNotification: (jws) =>
      tryEvery((verifier) => verifier.verifyAndDecodeNotification(jws)),
  };
}
