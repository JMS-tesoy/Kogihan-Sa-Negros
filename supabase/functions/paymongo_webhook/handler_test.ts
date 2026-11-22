import { handlePaymongoWebhook, type WebhookDependencies } from "./handler.ts";

const orderId = "12345678-1234-4234-8234-123456789abc";
const secret = "local-webhook-test-secret";
type JsonObject = Record<string, unknown>;

function assert(condition: boolean, message: string): void {
  if (!condition) throw new Error(message);
}

function checkout(payments: unknown[]): JsonObject {
  return {
    id: "cs_test",
    type: "checkout_session",
    attributes: {
      metadata: { local_order_id: orderId },
      payment_intent: { id: "pi_test", attributes: { status: "processing" } },
      payments,
    },
  };
}

function payment(status = "paid"): JsonObject {
  return {
    id: "pay_test",
    type: "payment",
    attributes: { amount: 19900, currency: "PHP", status },
  };
}

function event(type: string, resource: JsonObject): JsonObject {
  return {
    data: {
      id: "evt_test",
      attributes: {
        type,
        livemode: false,
        created_at: 1700000000,
        data: resource,
      },
    },
  };
}

async function signedRequest(
  payload: JsonObject,
  signatureMode: "te" | "li" = "te",
): Promise<Request> {
  const body = JSON.stringify(payload);
  const timestamp = Math.floor(Date.now() / 1000).toString();
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const signature = await crypto.subtle.sign(
    "HMAC",
    key,
    new TextEncoder().encode(`${timestamp}.${body}`),
  );
  const hex = Array.from(new Uint8Array(signature))
    .map((byte) => byte.toString(16).padStart(2, "0")).join("");
  return new Request("https://example.invalid", {
    method: "POST",
    headers: { "Paymongo-Signature": `t=${timestamp},${signatureMode}=${hex}` },
    body,
  });
}

function dependencies(
  payments: JsonObject[],
  refunds: JsonObject[],
  retrieveCheckout: (id: string) => Promise<unknown> = () =>
    Promise.reject(new Error("Unexpected checkout lookup")),
): WebhookDependencies {
  return {
    mode: "test",
    webhookSecret: secret,
    retrieveCheckout,
    findOrderByPayment: () => Promise.resolve(null),
    applyPayment: (value) => {
      payments.push(value);
      return Promise.resolve();
    },
    applyRefund: (value) => {
      refunds.push(value);
      return Promise.resolve();
    },
  };
}

Deno.test("records the actual paid payment, not its payment intent", async () => {
  const payments: JsonObject[] = [];
  const response = await handlePaymongoWebhook(
    await signedRequest(event(
      "checkout_session.payment.paid",
      checkout([
        payment("failed"),
        payment(),
      ]),
    )),
    dependencies(payments, []),
  );
  assert(response.status === 200, "Expected the payment to be accepted");
  assert(payments.length === 1, "Expected one payment");
  assert(payments[0].payment_id === "pay_test", "Incorrect payment ID");
  assert(payments[0].order_id === orderId, "Incorrect order ID");
});

Deno.test("retrieves a checkout when its paid event has no payment", async () => {
  const payments: JsonObject[] = [];
  let lookups = 0;
  const response = await handlePaymongoWebhook(
    await signedRequest(event("checkout_session.payment.paid", checkout([]))),
    dependencies(payments, [], (id) => {
      assert(id === "cs_test", "Incorrect checkout ID");
      lookups++;
      return Promise.resolve(checkout([payment()]));
    }),
  );
  assert(
    response.status === 200 && lookups === 1,
    "Expected a checkout lookup",
  );
  assert(payments[0].payment_id === "pay_test", "Incorrect payment ID");
});

Deno.test("does not grant access when checkout still lacks a paid payment", async () => {
  const payments: JsonObject[] = [];
  const response = await handlePaymongoWebhook(
    await signedRequest(event("checkout_session.payment.paid", checkout([]))),
    dependencies(payments, [], () => Promise.resolve(checkout([]))),
  );
  assert(response.status === 503, "Expected a retryable failure");
  assert(payments.length === 0, "Unconfirmed payment was processed");
});

Deno.test("retries when the authoritative checkout lookup fails", async () => {
  const payments: JsonObject[] = [];
  const response = await handlePaymongoWebhook(
    await signedRequest(event("checkout_session.payment.paid", checkout([]))),
    dependencies(payments, [], () => Promise.reject(new Error("timeout"))),
  );
  assert(response.status === 503, "Expected a retryable lookup failure");
  assert(payments.length === 0, "Payment was processed after lookup failure");
});

Deno.test("rejects a checkout lookup with a different order", async () => {
  const payments: JsonObject[] = [];
  const other = checkout([payment()]);
  (other.attributes as JsonObject).metadata = {
    local_order_id: "87654321-4321-4321-8321-cba987654321",
  };
  const response = await handlePaymongoWebhook(
    await signedRequest(event("checkout_session.payment.paid", checkout([]))),
    dependencies(payments, [], () => Promise.resolve(other)),
  );
  assert(response.status === 400, "Expected the mismatch to be rejected");
  assert(payments.length === 0, "Mismatched payment was processed");
});

Deno.test("rejects a signature from the wrong environment", async () => {
  const payments: JsonObject[] = [];
  const response = await handlePaymongoWebhook(
    await signedRequest(
      event("checkout_session.payment.paid", checkout([payment()])),
      "li",
    ),
    dependencies(payments, []),
  );
  assert(response.status === 401, "Expected the signature to be rejected");
  assert(payments.length === 0, "Wrong-environment event was processed");
});

Deno.test("rejects a webhook whose body was modified", async () => {
  const signed = await signedRequest(
    event("checkout_session.payment.paid", checkout([payment()])),
  );
  const body = await signed.text();
  const altered = new Request(signed.url, {
    method: "POST",
    headers: signed.headers,
    body: body.replace("19900", "29900"),
  });
  const payments: JsonObject[] = [];
  const response = await handlePaymongoWebhook(
    altered,
    dependencies(payments, []),
  );
  assert(response.status === 401, "Expected the altered body to be rejected");
  assert(payments.length === 0, "Altered payment was processed");
});

Deno.test("ignores a signed event whose mode does not match", async () => {
  const payload = event("checkout_session.payment.paid", checkout([payment()]));
  const data = payload.data as JsonObject;
  (data.attributes as JsonObject).livemode = true;
  const payments: JsonObject[] = [];
  const response = await handlePaymongoWebhook(
    await signedRequest(payload),
    dependencies(payments, []),
  );
  assert(response.status === 200, "Expected a safe acknowledgement");
  assert(payments.length === 0, "Wrong-environment event was processed");
});

Deno.test("routes a partial refund to the refund ledger", async () => {
  const refunds: JsonObject[] = [];
  const response = await handlePaymongoWebhook(
    await signedRequest(event("payment.refund.updated", {
      id: "ref_test",
      type: "refund",
      attributes: {
        payment_id: "pay_test",
        amount: 9900,
        currency: "PHP",
        status: "succeeded",
        updated_at: 1700000001,
        livemode: false,
      },
    })),
    dependencies([], refunds),
  );
  assert(response.status === 200, "Expected the refund to be accepted");
  assert(refunds.length === 1, "Expected one refund");
  assert(refunds[0].payment_id === "pay_test", "Incorrect payment ID");
  assert(refunds[0].refund_id === "ref_test", "Incorrect refund ID");
  assert(refunds[0].amount_minor === 9900, "Incorrect refund amount");
  assert(refunds[0].refund_status === "succeeded", "Incorrect refund status");
});

Deno.test("routes a documented refund.succeeded event", async () => {
  const refunds: JsonObject[] = [];
  const response = await handlePaymongoWebhook(
    await signedRequest(event("refund.succeeded", {
      id: "ref_test",
      type: "refund",
      attributes: {
        payment_id: "pay_test",
        amount: 19900,
        currency: "PHP",
        status: "succeeded",
        updated_at: 1700000001,
      },
    })),
    dependencies([], refunds),
  );
  assert(response.status === 200 && refunds.length === 1, "Refund not routed");
});

Deno.test("rejects ambiguous paid checkout attempts", async () => {
  const payments: JsonObject[] = [];
  const response = await handlePaymongoWebhook(
    await signedRequest(event(
      "checkout_session.payment.paid",
      checkout([
        payment(),
        payment(),
      ]),
    )),
    dependencies(payments, []),
  );
  assert(response.status === 400, "Expected an ambiguous checkout rejection");
  assert(payments.length === 0, "Ambiguous checkout was processed");
});

Deno.test("matches a metadata-free payment to its recorded order", async () => {
  const payments: JsonObject[] = [];
  const deps = dependencies(payments, []);
  deps.findOrderByPayment = (id) => {
    assert(id === "pay_test", "Incorrect payment lookup");
    return Promise.resolve(orderId);
  };
  const response = await handlePaymongoWebhook(
    await signedRequest(event("payment.paid", payment())),
    deps,
  );
  assert(
    response.status === 200,
    "Expected the recorded payment to be accepted",
  );
  assert(payments[0].order_id === orderId, "Incorrect recorded order");
});

Deno.test("retries a payment without an order reference or recorded payment", async () => {
  const payments: JsonObject[] = [];
  const response = await handlePaymongoWebhook(
    await signedRequest(event("payment.paid", payment())),
    dependencies(payments, []),
  );
  assert(response.status === 503, "Expected a retryable order lookup");
  assert(payments.length === 0, "Unmatched payment was processed");
});

Deno.test("does not acknowledge an unrecognized refund resource", async () => {
  const response = await handlePaymongoWebhook(
    await signedRequest(event("payment.refunded", payment())),
    dependencies([], []),
  );
  assert(response.status === 503, "Expected refund reconciliation to retry");
});

Deno.test("retries when the database cannot apply the event", async () => {
  const deps = dependencies([], []);
  deps.applyPayment = () => Promise.reject(new Error("database unavailable"));
  const response = await handlePaymongoWebhook(
    await signedRequest(event(
      "checkout_session.payment.paid",
      checkout([
        payment(),
      ]),
    )),
    deps,
  );
  assert(response.status === 503, "Expected a retryable database failure");
});
