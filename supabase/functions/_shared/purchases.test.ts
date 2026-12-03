import { assertEquals } from "jsr:@std/assert@1.0.13";
import {
  type DecodedTransaction,
  notificationEnvironment,
  type RecordRpc,
  recordVerifiedTransaction,
} from "./purchases.ts";

const caller = "aaaaaaaa-0000-0000-0000-000000000001";
const base: DecodedTransaction = {
  transactionId: "2000000001",
  originalTransactionId: "2000000001",
  productId: "com.perfecttap.skin.glitchmode",
  bundleId: "com.perfecttap.app",
  environment: "Sandbox",
  appAccountToken: caller.toUpperCase(),
  purchaseDate: 1_790_000_000_000,
};

function fakeRpc(
  reply: { data: string | null; error: { message?: string } | null },
) {
  const calls: unknown[] = [];
  const rpc: RecordRpc = (args) => {
    calls.push(args);
    return Promise.resolve(reply);
  };
  return { rpc, calls };
}

Deno.test("records a verified transaction for the caller", async () => {
  const { rpc, calls } = fakeRpc({ data: "granted", error: null });
  const out = await recordVerifiedTransaction(base, caller, rpc);
  assertEquals(out, { status: 200, body: { status: "granted" } });
  assertEquals(calls.length, 1);
});

Deno.test("rejects another app's transaction", async () => {
  const { rpc, calls } = fakeRpc({ data: "granted", error: null });
  const out = await recordVerifiedTransaction(
    { ...base, bundleId: "com.other.app" },
    caller,
    rpc,
  );
  assertEquals(out.status, 403);
  assertEquals(calls.length, 0);
});

Deno.test("allows only a local restore for a non-consumable bound to an old anonymous player", async () => {
  const { rpc, calls } = fakeRpc({ data: "granted", error: null });
  const out = await recordVerifiedTransaction(
    { ...base, appAccountToken: "bbbbbbbb-0000-0000-0000-000000000009" },
    caller,
    rpc,
  );
  assertEquals(out, {
    status: 200,
    body: { status: "verified_local_restore" },
  });
  assertEquals(calls.length, 0);
});

Deno.test("allows only a local restore for an unbound non-consumable", async () => {
  const { rpc, calls } = fakeRpc({ data: "granted", error: null });
  const out = await recordVerifiedTransaction(
    { ...base, appAccountToken: undefined },
    caller,
    rpc,
  );
  assertEquals(out, {
    status: 200,
    body: { status: "verified_local_restore" },
  });
  assertEquals(calls.length, 0);
});

Deno.test("rejects a consumable bound to a different account", async () => {
  const { rpc, calls } = fakeRpc({ data: "granted", error: null });
  const out = await recordVerifiedTransaction(
    {
      ...base,
      productId: "com.perfecttap.coins.500",
      appAccountToken: "bbbbbbbb-0000-0000-0000-000000000009",
    },
    caller,
    rpc,
  );
  assertEquals(out, { status: 403, body: { error: "account_mismatch" } });
  assertEquals(calls.length, 0);
});

Deno.test("rejects an unbound consumable", async () => {
  const { rpc, calls } = fakeRpc({ data: "granted", error: null });
  const out = await recordVerifiedTransaction(
    {
      ...base,
      productId: "com.perfecttap.coins.500",
      appAccountToken: undefined,
    },
    caller,
    rpc,
  );
  assertEquals(out, { status: 403, body: { error: "missing_account_token" } });
  assertEquals(calls.length, 0);
});

Deno.test("passes revocation through and maps unknown products", async () => {
  const { rpc, calls } = fakeRpc({
    data: null,
    error: { message: "unknown_product" },
  });
  const out = await recordVerifiedTransaction(
    { ...base, revocationDate: 1_790_000_100_000 },
    caller,
    rpc,
  );
  assertEquals(out, { status: 400, body: { error: "unknown_product" } });
  assertEquals(
    (calls[0] as { p_revoked_at: string }).p_revoked_at,
    new Date(1_790_000_100_000).toISOString(),
  );
});

Deno.test("maps a replayed consumable transaction of another account to 409", async () => {
  const { rpc } = fakeRpc({
    data: null,
    error: { message: "owned_by_other_account" },
  });
  const out = await recordVerifiedTransaction(
    { ...base, productId: "com.perfecttap.coins.500" },
    caller,
    rpc,
  );
  assertEquals(out, { status: 409, body: { error: "owned_by_other_account" } });
});

Deno.test("keeps a replayed non-consumable out of the new server account", async () => {
  const { rpc } = fakeRpc({
    data: null,
    error: { message: "owned_by_other_account" },
  });
  const out = await recordVerifiedTransaction(base, caller, rpc);
  assertEquals(out, {
    status: 200,
    body: { status: "verified_local_restore" },
  });
});

Deno.test("never leaks raw database errors", async () => {
  const { rpc } = fakeRpc({
    data: null,
    error: { message: 'relation "x" does not exist' },
  });
  const out = await recordVerifiedTransaction(base, caller, rpc);
  assertEquals(out, { status: 500, body: { error: "internal_error" } });
});

Deno.test("rejects Xcode / LocalTesting transactions before the database", async () => {
  for (const environment of ["Xcode", "LocalTesting", "", "production"]) {
    const { rpc, calls } = fakeRpc({ data: "granted", error: null });
    const out = await recordVerifiedTransaction(
      { ...base, productId: "com.perfecttap.coins.500", environment },
      caller,
      rpc,
    );
    assertEquals(out, { status: 400, body: { error: "invalid_environment" } });
    assertEquals(calls.length, 0);
  }
});

Deno.test("passes the signed environment through unchanged", async () => {
  const { rpc, calls } = fakeRpc({ data: "granted", error: null });
  await recordVerifiedTransaction(
    {
      ...base,
      productId: "com.perfecttap.coins.500",
      environment: "Production",
    },
    caller,
    rpc,
  );
  assertEquals(
    (calls[0] as { p_environment: string }).p_environment,
    "Production",
  );
});

Deno.test("maps a fulfilment hold to 503 retryable (C2)", async () => {
  const { rpc } = fakeRpc({ data: "fulfillment_held", error: null });
  const out = await recordVerifiedTransaction(
    { ...base, productId: "com.perfecttap.coins.500" },
    caller,
    rpc,
  );
  assertEquals(out, {
    status: 503,
    body: { status: "fulfillment_held", retryable: true },
  });
});

Deno.test("maps a server-side invalid_environment to 400", async () => {
  const { rpc } = fakeRpc({
    data: null,
    error: { message: "invalid_environment" },
  });
  const out = await recordVerifiedTransaction(base, caller, rpc);
  assertEquals(out, { status: 400, body: { error: "invalid_environment" } });
});

Deno.test("notification environment comes only from signed data and must agree", () => {
  assertEquals(notificationEnvironment("Sandbox", "Sandbox"), "Sandbox");
  assertEquals(notificationEnvironment("Production", undefined), "Production");
  assertEquals(notificationEnvironment(undefined, "Sandbox"), "Sandbox");
  assertEquals(notificationEnvironment("Sandbox", "Production"), null);
  assertEquals(notificationEnvironment("Xcode", "Xcode"), null);
  assertEquals(notificationEnvironment(null, null), null);
});

Deno.test("maps an environment mismatch to 409, never a grant or a definitive rejection", async () => {
  const { rpc } = fakeRpc({ data: "environment_mismatch", error: null });
  const out = await recordVerifiedTransaction(
    { ...base, productId: "com.perfecttap.coins.500" },
    caller,
    rpc,
  );
  assertEquals(out, {
    status: 409,
    body: { error: "environment_mismatch", retryable: false },
  });
});

Deno.test("a local restore from another environment is a mismatch, never verified_local_restore", async () => {
  const { rpc, calls } = fakeRpc({ data: "granted", error: null });
  const out = await recordVerifiedTransaction(
    {
      ...base,
      productId: "com.perfecttap.removeads",
      appAccountToken: undefined,
    },
    caller,
    rpc,
    () => Promise.resolve("Production"),
  );
  assertEquals(out, {
    status: 409,
    body: { error: "environment_mismatch", retryable: false },
  });
  assertEquals(calls.length, 0);
});

Deno.test("an unreadable account environment fails closed", async () => {
  const { rpc } = fakeRpc({ data: "granted", error: null });
  const out = await recordVerifiedTransaction(
    base,
    caller,
    rpc,
    () => Promise.resolve(null),
  );
  assertEquals(out, { status: 500, body: { error: "environment_unassigned" } });
});

Deno.test("same environment proceeds to the ledger", async () => {
  const { rpc } = fakeRpc({ data: "granted", error: null });
  const out = await recordVerifiedTransaction(
    { ...base, productId: "com.perfecttap.coins.500" },
    caller,
    rpc,
    () => Promise.resolve(base.environment ?? "Production"),
  );
  assertEquals(out, { status: 200, body: { status: "granted" } });
});
