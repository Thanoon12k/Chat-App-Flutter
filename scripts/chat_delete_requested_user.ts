// Administrative staging-only account deletion tool. Never run against live
// data until the migration and deletion release gate have been validated
// in an isolated project with synthetic accounts.
// Usage: deno run --allow-env=SUPABASE_URL,SUPABASE_SERVICE_ROLE_KEY
// --allow-net scripts/chat_delete_requested_user.ts --user=<uuid> --project=<url>
// Add --execute=<same-uuid> only for a verified deletion request.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const arg = (name: string) => Deno.args.find(a => a.startsWith("--" + name + "="))?.split("=").slice(1).join("=");
const uid = arg("user") || "";
const project = arg("project") || "";
const execute = arg("execute") === uid;
const url = Deno.env.get("SUPABASE_URL") || "";
const secret = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(uid) ||
    !url || project !== url || !secret) throw new Error("Explicit matching project URL, service key and valid user ID required");
const db = createClient(url, secret, {auth:{persistSession:false,autoRefreshToken:false}});
const {data: request, error: re} = await db.from("chat_deletion_requests")
  .select("user_id").eq("user_id",uid).maybeSingle();
if (re || !request) throw new Error("No verified in-app deletion request (or request lookup failed)");
const {data: authData, error: ae} = await db.auth.admin.getUserById(uid);
if (ae || !authData.user || authData.user.id !== uid) throw new Error("Account lookup failed");
const bucket = db.storage.from("chat-media");
async function listMedia() {
  const names: string[] = [];
  let offset=0;
  for (;;) {
    const {data,error}=await bucket.list(uid,{limit:100,offset,sortBy:{column:"name",order:"asc"}});
    if(error) throw new Error("Media inventory failed");
    for(const item of data ?? []) {
      // This app stores flat generated message/avatar image paths only.
      // Unknown or nested paths need a human review, never a broad wildcard.
      if(!item.id || !/^(msg|avatar)-[0-9]+\.(jpg|png|webp|gif)$/.test(item.name)) {
        throw new Error("Unexpected storage entry; review ownership and paths before applying");
      }
      names.push(uid+"/"+item.name);
    }
    if((data?.length??0)<100) return names;
    offset+=100;
  }
}
const names=await listMedia();
console.log("Verified request; media object count:",names.length);
if(!execute) {
  console.log("Dry run only; no records removed");
  Deno.exit(0);
}
// Requires tested write freeze, stale-token checks, backup policy, and
// successful scope inventory of the live schema before use.
for(let i=0;i<names.length;i+=50) {
  const {error}=await bucket.remove(names.slice(i,i+50));
  if(error) throw new Error("Storage cleanup failed; keep request open and retry after investigation");
}
if((await listMedia()).length!==0) throw new Error("Storage cleanup incomplete; keep request open");
const {error: de}=await db.auth.admin.deleteUser(uid,false);
if(de) throw new Error("Authentication account removal failed; keep request open and verify storage ownership");
console.log("Account delete API acknowledged. Verify relational cascade, storage owner inventory, stale tokens, and backup disposition before notifying the requester.");
