import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";
import { hasActiveStoreSubscription } from "./store_subscription.ts";

function clientWithFetch(fetch: typeof globalThis.fetch) {
  return createClient("https://example.invalid", "test-key", {
    auth: { persistSession: false },
    global: { fetch },
  });
}

Deno.test("checks only the user's active verified store purchases", async () => {
  const before = Date.now();
  const client = clientWithFetch((input) => {
    const url = new URL(input.toString());
    const expected: Record<string, string> = {
      user_id: "eq.test-user",
      verification_status: "eq.verified",
      status: "eq.verified",
      revoked_at: "is.null",
      limit: "1",
    };
    for (const [key, value] of Object.entries(expected)) {
      if (url.searchParams.get(key) !== value) {
        throw new Error(`Unexpected ${key} filter`);
      }
    }
    const expiry = url.searchParams.get("expiry_date");
    const purchase = url.searchParams.get("purchase_date");
    const cutoff = expiry?.startsWith("gt.")
      ? Date.parse(expiry.slice(3))
      : NaN;
    if (!Number.isFinite(cutoff) || cutoff < before || cutoff > Date.now()) {
      throw new Error("Missing current expiry filter");
    }
    if (purchase !== `lte.${expiry?.slice(3)}`) {
      throw new Error("Purchase and expiry filters must use the same time");
    }
    return Promise.resolve(new Response(JSON.stringify([{ id: "purchase" }])));
  });

  if (!await hasActiveStoreSubscription(client, "test-user")) {
    throw new Error("Expected an active subscription");
  }
});

Deno.test("allows checkout when no active purchase is returned", async () => {
  const client = clientWithFetch(() =>
    Promise.resolve(new Response("[]"))
  );
  if (await hasActiveStoreSubscription(client, "test-user")) {
    throw new Error("Unexpected active subscription");
  }
});

Deno.test("surfaces purchase lookup failures", async () => {
  const client = clientWithFetch(() =>
    Promise.resolve(new Response(
      JSON.stringify({ message: "database unavailable" }),
      { status: 503 },
    ))
  );
  let failed = false;
  try {
    await hasActiveStoreSubscription(client, "test-user");
  } catch {
    failed = true;
  }
  if (!failed) throw new Error("Expected the lookup to fail");
});
