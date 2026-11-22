import { serve } from "https://deno.land/std@0.224.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";
import { basicAuth, paymongoConfig } from "../_shared/paymongo.ts";
import { handlePaymongoWebhook } from "./handler.ts";

const supabase = createClient(
  Deno.env.get("SUPABASE_URL") ?? "",
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "",
);

serve((request) => {
  const config = paymongoConfig();
  const mode = Deno.env.get("PAYMONGO_WEBHOOK_MODE");
  if (
    (mode !== "test" && mode !== "live") ||
    !config.webhookSecret ||
    !config.secretKey.startsWith(mode === "test" ? "sk_test_" : "sk_live_")
  ) {
    console.error("PayMongo webhook environment is not configured");
    return Response.json({ error: "Webhook is not configured" }, {
      status: 503,
    });
  }

  return handlePaymongoWebhook(request, {
    mode,
    webhookSecret: config.webhookSecret,
    retrieveCheckout: async (id) => {
      const response = await fetch(
        `https://api.paymongo.com/v1/checkout_sessions/${id}`,
        {
          headers: { Authorization: basicAuth(config.secretKey) },
          signal: AbortSignal.timeout(8000),
        },
      );
      if (!response.ok) {
        throw new Error(`Checkout lookup failed (${response.status})`);
      }
      const result = await response.json();
      return result?.data;
    },
    findOrderByPayment: async (id) => {
      const { data, error } = await supabase.from("billing_payments")
        .select("order_id")
        .eq("provider_payment_id", id)
        .maybeSingle();
      if (error) throw error;
      return data?.order_id ?? null;
    },
    applyPayment: async (event) => {
      const { error } = await supabase.rpc("apply_paymongo_event", { event });
      if (error) throw error;
    },
    applyRefund: async (event) => {
      const { error } = await supabase.rpc("apply_paymongo_refund_event", {
        event,
      });
      if (error) throw error;
    },
  });
});
