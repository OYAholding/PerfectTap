import { makeVerifierSet } from "../_shared/apple.ts";
import { Environment, SignedDataVerifier } from "@apple/app-store-server-library";
import { Buffer } from "node:buffer";
import { X509Certificate } from "node:crypto";

const rd = (f: string) => Deno.readTextFileSync(`/certs/${f}`).trim();
const b64u = (b: Uint8Array | string) =>
  Buffer.from(typeof b === "string" ? new TextEncoder().encode(b) : b).toString("base64url");

async function sign(payload: Record<string, unknown>, x5c = [rd("leaf.b64"), rd("int.b64"), rd("root.b64")]) {
  const pem = rd("leaf.p8").replace(/-----[^-]+-----|\s/g, "");
  const key = await crypto.subtle.importKey("pkcs8", Buffer.from(pem, "base64"), { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const head = b64u(JSON.stringify({ alg: "ES256", x5c }));
  const body = b64u(JSON.stringify(payload));
  const sig = new Uint8Array(await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, new TextEncoder().encode(`${head}.${body}`)));
  return `${head}.${body}.${b64u(sig)}`;
}
const tx = (env: string) => ({
  transactionId: "2000000999999999", originalTransactionId: "2000000999999999",
  bundleId: "com.perfecttap.app", productId: "com.perfecttap.coins.500",
  purchaseDate: Date.now(), signedDate: Date.now(), environment: env, type: "Consumable", quantity: 1,
});

Deno.serve(async () => {
  const r: Record<string, string> = {};
  const run = async (name: string, f: () => Promise<unknown>) => {
    try { const o = await f() as Record<string, unknown>; r[name] = "OK " + (o?.productId ?? ""); }
    catch (e) { r[name] = "FAIL status=" + ((e as any)?.status ?? "?") + " " + String((e as any)?.cause?.message ?? (e as Error).message).slice(0, 120); }
  };
  const root = new X509Certificate(Buffer.from(rd("root.b64"), "base64"));
  r.native_verify_probe = (() => { try { return String(root.verify(root.publicKey)); } catch (e) { return "THROWS " + (e as Error).message; } })();
  r.ca_prop = String(new X509Certificate(Buffer.from(rd("int.b64"), "base64")).ca);
  r.date_parse = String(new Date(root.validTo).getTime() > 0);
  const v = makeVerifierSet()!;
  await run("1_valid_sandbox", async () => v.verifyAndDecodeTransaction(await sign(tx("Sandbox"))));
  await run("2_valid_production_appid", async () => v.verifyAndDecodeTransaction(await sign({ ...tx("Production"), appAppleId: 6760975737 })));
  await run("3_tampered_payload(expect FAIL)", async () => {
    const j = (await sign(tx("Sandbox"))).split(".");
    j[1] = b64u(JSON.stringify({ ...tx("Sandbox"), productId: "com.perfecttap.coins.8000" }));
    return v.verifyAndDecodeTransaction(j.join("."));
  });
  await run("4_wrong_bundle(expect FAIL)", async () => v.verifyAndDecodeTransaction(await sign({ ...tx("Sandbox"), bundleId: "com.evil.app" })));
  await run("5_xcode_env(expect FAIL)", async () => v.verifyAndDecodeTransaction(await sign(tx("Xcode"))));
  await run("6_untrusted_root(expect FAIL)", async () => {
    const evil = new SignedDataVerifier([Buffer.from(rd("evil.b64"), "base64")], false, Environment.SANDBOX, "com.perfecttap.app");
    return evil.verifyAndDecodeTransaction(await sign(tx("Sandbox")));
  });
  await run("7_production_wrong_appid(expect FAIL)", async () => v.verifyAndDecodeTransaction(await sign({ ...tx("Production"), appAppleId: 1 })));
  const notif = (env: string, appId: number) => ({ notificationType: "REFUND", notificationUUID: crypto.randomUUID(), version: "2.0", signedDate: Date.now(),
    data: { bundleId: "com.perfecttap.app", appAppleId: appId, environment: env, signedTransactionInfo: "x" } });
  await run("8_notification_sandbox", async () => { const o: any = await v.verifyAndDecodeNotification(await sign(notif("Sandbox", 6760975737))); return { productId: o.notificationType }; });
  await run("9_notification_production", async () => { const o: any = await v.verifyAndDecodeNotification(await sign(notif("Production", 6760975737))); return { productId: o.notificationType }; });
  await run("10_notification_prod_wrong_appid(expect FAIL)", async () => v.verifyAndDecodeNotification(await sign(notif("Production", 1))));
  return new Response(JSON.stringify(r, null, 1));
});
