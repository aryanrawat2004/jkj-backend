import { once } from "node:events";
import { createApp } from "./server.mjs";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { PGlite } from "@electric-sql/pglite";
const db = new PGlite();
const id="10000000-0000-4000-8000-000000000001";
const actor="20000000-0000-4000-8000-000000000001";
await db.exec(`
create role anon; create role authenticated; create role service_role;
create schema auth; create schema jkj_private;
create function auth.uid() returns uuid language sql as $$ select '${actor}'::uuid $$;
create table jkj_private.attempts(id uuid primary key, written_questions jsonb);
insert into jkj_private.attempts values('${id}','["Prompt"]');
create function public.jkj_admin_written(action text,payload jsonb) returns jsonb language sql as $$
  select jsonb_build_object('answers',jsonb_build_array(jsonb_build_object('path','${id}/0.jpg')))
$$;
`);
const migration = await readFile(new URL("./section-b-evaluation-upgrade.sql", import.meta.url),"utf8");
await db.exec(migration);
await db.exec(migration);
const rpc = async (fn, action, payload={}) => (await db.query(`select public.${fn}($1,$2::jsonb) result`, [action,JSON.stringify(payload)])).rows[0].result;
const admin = (action,payload={}) => rpc("jkj_admin_evaluation",action,{id,...payload});
const worker = (action,payload={}) => rpc("jkj_worker_evaluation",action,{id,...payload});
const photos=["/9j/2Q=="];
const imported=await admin("import",{source:"imported",photos});
assert.equal((await admin("import",{source:"imported",photos})).revision,imported.revision);
assert.equal((await admin("queue",{source:"current"})).status,"queued");
assert.equal((await admin("queue",{source:"current"})).status,"queued");
const job=await worker("claim");
assert.equal(job.attempt_id,id);
assert.deepEqual(await worker("claim"),{});
await worker("fail",{token:job.job_token,error:"fixture"});
assert.equal((await admin("list"))[0].status,"failed");
await admin("queue",{source:"current",retry:true});
const retry=await worker("claim");
await worker("finish",{token:retry.job_token, questions:[8,7,8,null,9].map(mark=>({mark,suggestedMark:mark,transcription:"text",remark:"why",reviewStatus:"provisional"}))});
const result=(await admin("detail")).evaluation;
assert.equal(result.questions[3].mark,null);
await assert.rejects(admin("approve",{revision:result.revision,verified:true,questions:result.questions}),{code:"PT400"});
const draft=await admin("draft",{revision:result.revision,questions:result.questions.map((row,i)=>({...row,mark:i===3?6:row.mark}))});
assert.equal(draft.questions[3].suggestedMark,null);
const approved=await admin("approve",{revision:draft.revision,verified:true,questions:draft.questions});
assert.equal(approved.status,"approved");
assert.equal(approved.questions.reduce((total,row)=>total+row.mark,0),38);
const audit=(await admin("detail")).audit;
assert.equal(audit[0].actor,actor);
assert.equal((await admin("list")).length,1);
await assert.rejects(admin("queue",{source:"current",retry:true}),{code:"PT409"});
const reopened=await admin("queue",{source:"current",retry:true,reopen:true,revision:approved.revision});
assert.equal(reopened.status,"queued");
assert.equal(reopened.approved_at,null);
console.log("Migration rerun, queue claim, failure, retry, missing answer, draft, approval and audit passed.");
await db.close();

const server = createApp({
  supabaseUrl: "https://fixture.supabase.co",
  publishableKey: "sb_publishable_fixture",
  storageSecretKey: "sb_secret_fixture",
  lovableGatewayKey: "fixture_key",
  origins: [],
  fetchImpl: async (input, options) => {
    const url = new URL(input);
    assert.equal(url.hostname, "fixture.supabase.co");
    if (url.pathname.includes("/storage/v1/bucket/")) return Response.json({ public: false });
    if (url.pathname.includes("/storage/v1/object/list/")) return Response.json([]);
    assert.equal(options.headers.Authorization, "Bearer fixture.admin.token");
    if (url.pathname.endsWith("/jkj_admin_written")) return Response.json({});
    if (url.pathname.endsWith("/jkj_admin_evaluation")) {
      const body = JSON.parse(options.body);
      if (body.action === "list") return Response.json([]);
      assert.equal(body.action, "queue");
      return Response.json({ status: "queued" });
    }
    throw new Error("Unexpected upstream request");
  },
});
server.listen(0, "127.0.0.1");
await once(server,"listening");
try {
  const endpoint=`http://127.0.0.1:${server.address().port}/api/portal/written-evaluation`;
  assert.equal((await fetch(endpoint,{method:"POST"})).status,401);
  const response=await fetch(endpoint,{method:"POST",headers:{Authorization:"Bearer fixture.admin.token","Content-Type":"application/json"},
    body:JSON.stringify({action:"admin.writtenEvaluation",payload:{operation:"queue",source:"stored",id}})});
  assert.equal(response.status,200);
  assert.deepEqual(await response.json(),{status:"queued"});
  const listing = await fetch(endpoint,{method:"POST",headers:{Authorization:"Bearer fixture.admin.token","Content-Type":"application/json"},
    body:JSON.stringify({action:"admin.writtenEvaluation",payload:{operation:"list"}})});
  assert.equal(listing.status,200);
  assert.deepEqual(await listing.json(),{evaluations:[],legacy:[],aiAvailable:true});
  console.log("The authenticated queue route returns without calling the AI provider.");
} finally {
  await new Promise((resolve) => server.close(resolve));
}

const geminiRequests = [];
const geminiServer = createApp({
  supabaseUrl: "https://fixture.supabase.co",
  publishableKey: "sb_publishable_fixture",
  storageSecretKey: "sb_secret_fixture",
  geminiApiKey: "fixture_gemini_key",
  origins: [],
  fetchImpl: async (input, options) => {
    const url = new URL(input);
    if (url.hostname === "generativelanguage.googleapis.com") {
      geminiRequests.push({ url: url.toString(), headers: options.headers, body: JSON.parse(options.body) });
      return Response.json({
        candidates: [
          {
            content: {
              parts: [
                { thought: true, text: "thinking..." },
                {
                  text: JSON.stringify({
                    answers: [1, 2, 3, 4, 5].map((question) => ({
                      question,
                      transcription: `Answer ${question}`,
                      mark: question === 4 ? null : question + 4,
                      remark: `Remark ${question}`,
                    })),
                  }),
                },
              ],
            },
          },
        ],
      });
    }
    assert.equal(url.hostname, "fixture.supabase.co");
    if (url.pathname.includes("/storage/v1/bucket/")) return Response.json({ public: false });
    if (url.pathname.includes("/storage/v1/object/list/")) return Response.json([]);
    assert.equal(options.headers.Authorization, "Bearer fixture.admin.token");
    if (url.pathname.endsWith("/jkj_admin_written")) return Response.json({ answers: [] });
    if (url.pathname.endsWith("/jkj_admin_evaluation")) return Response.json([]);
    throw new Error(`Unexpected upstream request: ${url}`);
  },
});
geminiServer.listen(0, "127.0.0.1");
await once(geminiServer, "listening");
try {
  const endpoint = `http://127.0.0.1:${geminiServer.address().port}/api/portal/written-evaluation`;
  const listing = await fetch(endpoint, {
    method: "POST",
    headers: { Authorization: "Bearer fixture.admin.token", "Content-Type": "application/json" },
    body: JSON.stringify({ action: "admin.writtenEvaluation", payload: { operation: "list" } }),
  });
  assert.equal(listing.status, 200);
  assert.deepEqual(await listing.json(), { evaluations: [], legacy: [], aiAvailable: true });

  const suggest = await fetch(endpoint, {
    method: "POST",
    headers: { Authorization: "Bearer fixture.admin.token", "Content-Type": "application/json" },
    body: JSON.stringify({
      action: "admin.suggestWrittenEvaluation",
      payload: { id, photos: ["/9j/2Q=="], prompts: ["Q1"] },
    }),
  });
  assert.equal(suggest.status, 200);
  const suggested = await suggest.json();
  assert.equal(suggested.answers.length, 5);
  assert.equal(suggested.answers[0].mark, 5);
  assert.equal(suggested.answers[3].mark, null);
  assert.equal(geminiRequests.length, 1);
  assert.equal(geminiRequests[0].headers["x-goog-api-key"], "fixture_gemini_key");
  assert.equal(geminiRequests[0].body.contents[0].parts[1].inlineData.data, "/9j/2Q==");
  console.log("Gemini API evaluation route passed.");
} finally {
  await new Promise((resolve) => geminiServer.close(resolve));
}
