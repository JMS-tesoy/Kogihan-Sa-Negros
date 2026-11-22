import { SupabaseClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";

export async function hasActiveStoreSubscription(
  supabase: SupabaseClient,
  userId: string,
): Promise<boolean> {
  const now = new Date().toISOString();
  const { data, error } = await supabase.from("purchase_history")
    .select("id")
    .eq("user_id", userId)
    .eq("verification_status", "verified")
    .eq("status", "verified")
    .is("revoked_at", null)
    .lte("purchase_date", now)
    .gt("expiry_date", now)
    .limit(1);
  if (error) throw error;
  return data.length > 0;
}
