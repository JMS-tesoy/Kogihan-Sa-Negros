import { sha256, verifySignature } from "../_shared/paymongo.ts";

type JsonObject = Record<string, unknown>;
type Mode = "test" | "live";

export interface WebhookDependencies {
  mode: Mode;
  webhookSecret: string;
  retrieveCheckout: (id: string) => Promise<unknown>;
  findOrderByPayment: (id: string) => Promise<string | null>;
  applyPayment: (event: JsonObject) => Promise<void>;
  applyRefund: (event: JsonObject) => Promise<void>;
}

class InvalidEvent extends Error {}
class RetryEvent extends Error {}

function object(value: unknown, name: string): JsonObject {
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    throw new InvalidEvent(`Invalid ${name}`);
  }
  return value as JsonObject;
}

function text(value: unknown, name: string): string {
  if (typeof value !== "string" || value.trim() === "") {
    throw new InvalidEvent(`Missing ${name}`);
  }
  return value;
}

function amount(value: unknown): number {
  if (typeof value !== "number" || !Number.isSafeInteger(value) || value <= 0) {
    throw new InvalidEvent("Invalid amount");
  }
  return value;
}

function timestamp(value: unknown, name: string): string {
  const millis = typeof value === "number"
    ? value * 1000
    : typeof value === "string"
    ? Date.parse(value)
    : NaN;
  if (!Number.isFinite(millis)) throw new InvalidEvent(`Invalid ${name}`);
  const date = new Date(millis);
  if (!Number.isFinite(date.getTime())) {
    throw new InvalidEvent(`Invalid ${name}`);
  }
  return date.toISOString();
}

function resourceId(value: unknown, prefix: string, name: string): string {
  const id = text(value, name);
  if (
    !id.startsWith(prefix) || id.length <= prefix.length ||
    !/^[a-zA-Z0-9_]+$/.test(id)
  ) {
    throw new InvalidEvent(`Invalid ${name}`);
  }
  return id;
}

function orderId(metadata: unknown): string {
  const values = object(metadata, "order metadata");
  const id = text(values.local_order_id ?? values.order_id, "order reference");
  if (!/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(id)) {
    throw new InvalidEvent("Invalid order reference");
  }
  return id;
}

function paidPayment(attributes: JsonObject): JsonObject | null {
  if (!Array.isArray(attributes.payments)) return null;
  const paid = attributes.payments.filter((entry) => {
    if (typeof entry !== "object" || entry === null || Array.isArray(entry)) {
      return false;
    }
    const payment = entry as JsonObject;
    const attrs = payment.attributes;
    return typeof attrs === "object" && attrs !== null &&
      !Array.isArray(attrs) && (attrs as JsonObject).status === "paid";
  });
  if (paid.length > 1) throw new InvalidEvent("Multiple paid payments");
  return paid.length === 0 ? null : object(paid[0], "payment");
}

export async function handlePaymongoWebhook(
  request: Request,
  dependencies: WebhookDependencies,
): Promise<Response> {
  if (request.method !== "POST") {
    return new Response("Method not allowed", { status: 405 });
  }

  try {
    const rawBody = await request.text();
    const signature = request.headers.get("Paymongo-Signature") ?? "";
    if (
      !await verifySignature(
        rawBody,
        signature,
        dependencies.webhookSecret,
        dependencies.mode,
      )
    ) {
      return Response.json({ error: "Invalid signature" }, { status: 401 });
    }

    let payload: unknown;
    try {
      payload = JSON.parse(rawBody);
    } catch (error) {
      if (error instanceof SyntaxError) throw new InvalidEvent("Invalid JSON");
      throw error;
    }
    const event = object(object(payload, "payload").data, "event");
    const eventId = text(event.id, "event ID");
    const attributes = object(event.attributes, "event attributes");
    const eventType = text(
      attributes.type ?? attributes.event_type,
      "event type",
    );
    if (typeof attributes.livemode !== "boolean") {
      throw new InvalidEvent("Missing event environment");
    }
    if (attributes.livemode !== (dependencies.mode === "live")) {
      console.warn("Ignored PayMongo event from the wrong environment");
      return Response.json({ received: true, ignored: "environment" });
    }
    const eventTime = timestamp(attributes.created_at, "event time");
    const common = {
      event_id: eventId,
      event_type: eventType,
      event_time: eventTime,
      raw_body_hash: await sha256(rawBody),
    };

    if (
      eventType === "payment.refund.updated" ||
      eventType === "payment.refunded" ||
      eventType === "refund.succeeded"
    ) {
      const resource = object(attributes.data, "refund resource");
      if (resource.type !== "refund") {
        throw new RetryEvent("Refund event does not contain a refund resource");
      }
      const values = object(resource.attributes, "refund attributes");
      if (
        values.livemode !== undefined &&
        values.livemode !== attributes.livemode
      ) {
        throw new InvalidEvent("Refund environment mismatch");
      }
      const status = text(values.status, "refund status");
      if (!["pending", "processing", "succeeded", "failed"].includes(status)) {
        throw new InvalidEvent("Unsupported refund status");
      }
      if (eventType === "refund.succeeded" && status !== "succeeded") {
        throw new RetryEvent("Refund status does not match the event");
      }
      await dependencies.applyRefund({
        ...common,
        refund_id: resourceId(resource.id, "ref_", "refund ID"),
        payment_id: resourceId(values.payment_id, "pay_", "payment ID"),
        amount_minor: amount(values.amount),
        currency: text(values.currency, "currency"),
        refund_status: status,
        refund_updated_at: timestamp(values.updated_at, "refund update time"),
      });
      return Response.json({ received: true });
    }

    if (
      !["checkout_session.payment.paid", "payment.paid", "payment.failed"]
        .includes(eventType)
    ) {
      console.warn(`Ignored unsupported PayMongo event type: ${eventType}`);
      return Response.json({ received: true, ignored: "event_type" });
    }

    let resource = object(attributes.data, "payment resource");
    let values = object(resource.attributes, "payment attributes");
    let payment: JsonObject;
    let metadata: unknown;
    if (eventType === "checkout_session.payment.paid") {
      if (resource.type !== "checkout_session") {
        throw new InvalidEvent("Invalid checkout resource");
      }
      const checkoutId = resourceId(resource.id, "cs_", "checkout ID");
      metadata = values.metadata;
      const originalOrder = orderId(metadata);
      let candidate = paidPayment(values);
      if (candidate === null) {
        resource = object(
          await dependencies.retrieveCheckout(checkoutId),
          "retrieved checkout",
        );
        if (
          resource.id !== checkoutId || resource.type !== "checkout_session"
        ) {
          throw new InvalidEvent("Retrieved checkout does not match");
        }
        values = object(resource.attributes, "retrieved checkout attributes");
        if (
          values.livemode !== undefined &&
          values.livemode !== attributes.livemode
        ) {
          throw new InvalidEvent("Checkout environment mismatch");
        }
        if (orderId(values.metadata) !== originalOrder) {
          throw new InvalidEvent("Checkout order reference mismatch");
        }
        candidate = paidPayment(values);
      }
      if (candidate === null) {
        throw new RetryEvent("Checkout has no confirmed paid payment");
      }
      payment = candidate;
    } else {
      if (resource.type !== "payment") {
        throw new InvalidEvent("Invalid payment resource");
      }
      payment = resource;
      metadata = values.metadata;
    }

    const paymentAttributes = object(payment.attributes, "payment attributes");
    const expectedStatus = eventType === "payment.failed" ? "failed" : "paid";
    if (paymentAttributes.status !== expectedStatus) {
      throw new RetryEvent("Payment status does not match the event");
    }
    if (
      paymentAttributes.livemode !== undefined &&
      paymentAttributes.livemode !== attributes.livemode
    ) {
      throw new InvalidEvent("Payment environment mismatch");
    }
    const paymentId = resourceId(payment.id, "pay_", "payment ID");
    const metadataValues = typeof metadata === "object" && metadata !== null &&
        !Array.isArray(metadata)
      ? metadata as JsonObject
      : null;
    let resolvedOrderId: string;
    if (
      metadataValues?.local_order_id !== undefined ||
      metadataValues?.order_id !== undefined
    ) {
      resolvedOrderId = orderId(metadataValues);
    } else {
      const found = await dependencies.findOrderByPayment(paymentId);
      if (found === null) {
        throw new RetryEvent("Payment order has not been recorded");
      }
      resolvedOrderId = orderId({ order_id: found });
    }
    await dependencies.applyPayment({
      ...common,
      order_id: resolvedOrderId,
      payment_id: paymentId,
      amount_minor: amount(paymentAttributes.amount),
      currency: text(paymentAttributes.currency, "currency"),
      status: expectedStatus,
    });
    return Response.json({ received: true });
  } catch (error) {
    console.error("PayMongo webhook processing failed", error);
    if (error instanceof InvalidEvent) {
      return Response.json({ error: "Invalid event" }, { status: 400 });
    }
    return Response.json({ error: "Event processing failed" }, { status: 503 });
  }
}
