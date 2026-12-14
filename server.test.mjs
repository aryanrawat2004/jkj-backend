import assert from "node:assert/strict";
import { once } from "node:events";
import { test } from "node:test";
import { createApp, generateCommonExamCode } from "./server.mjs";

test("employee tokens and Supabase admin JWTs use separate endpoints", async (t) => {
  const calls = [];
  const token = "a".repeat(64);
  const server = createApp({
    supabaseUrl: "https://example.supabase.co",
    publishableKey: "sb_publishable_test",
    origins: ["http://localhost:8082"],
    fetchImpl: async (url, options) => {
      const body = JSON.parse(options.body);
      calls.push({ path: url.pathname, headers: options.headers, body });
      if (body.action === "admin.overview") {
        if (options.headers.Authorization === "Bearer expired.two.three") {
          return new Response("Expired token", { status: 401 });
        }
        if (options.headers.Authorization === "Bearer employee.two.three") {
          return Response.json(
            { code: "PT403", message: "Administrator access is required." },
            { status: 403 },
          );
        }
        if (options.headers.Authorization === "Bearer offline.two.three") {
          return new Response("Upstream unavailable", { status: 503 });
        }
      }
      return Response.json(body.action === "exam.login" ? { token } : {});
    },
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => server.close());
  const base = `http://127.0.0.1:${server.address().port}/api`;
  const request = (endpoint, action, credential = "", payload = {}) =>
    fetch(`${base}/${endpoint}`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Authorization: credential,
        Origin: "http://localhost:8082",
      },
      body: JSON.stringify({ action, payload }),
    });
  assert.equal((await request("portal", "admin.overview", `Bearer ${token}`)).status, 401);
  assert.equal((await request("employee", "admin.overview", `Bearer ${token}`)).status, 400);
  assert.equal((await request("employee", "exam.status", "Bearer one.two.three")).status, 401);
  assert.equal(calls.length, 0);
  const login = await request("employee", "exam.login", "", {
    employeeCode: "T1",
    examCode: "JKJ-8K4P2X",
  });
  assert.deepEqual(await login.json(), { token });
  assert.equal((await request("employee", "exam.status", `Bearer ${token}`)).status, 200);
  assert.equal(calls[1].path, "/rest/v1/rpc/jkj_employee_portal");
  assert.equal(calls[1].body.session_token, token);
  assert.equal(calls[1].headers.Authorization, undefined);
  assert.equal((await request("portal", "admin.overview", "Bearer one.two.three")).status, 200);
  assert.equal(calls[2].headers.Authorization, "Bearer one.two.three");
  const denied = await request("portal", "admin.overview", "Bearer employee.two.three");
  assert.equal(denied.status, 403);
  assert.deepEqual(await denied.json(), { error: "Administrator access is required." });
  const expired = await request("portal", "admin.overview", "Bearer expired.two.three");
  assert.equal(expired.status, 401);
  const offline = await request("portal", "admin.overview", "Bearer offline.two.three");
  assert.equal(offline.status, 503);
});

test("admin.report aggregates department stats and /api/reports/pdf generates valid PDFs", async (t) => {
  const server = createApp({
    supabaseUrl: "https://example.supabase.co",
    publishableKey: "sb_publishable_test",
    origins: ["http://localhost:8082"],
    employeeDetails: {
      101: { department: "SALES", joinedOn: "2024-01-15" },
      102: { department: "ACCOUNTS", joinedOn: "2023-05-10" },
    },
    fetchImpl: async (_url, options) => {
      const body = JSON.parse(options.body);
      if (body.action === "admin.overview") {
        return Response.json({
          durationMinutes: 60,
          questions: [{ id: "q1", english: "Question 1", hindi: "" }],
          employees: [
            { id: "e1", name: "Asha", code: "101", attemptId: "a1", status: "submitted" },
            { id: "e2", name: "Vikram", code: "102", attemptId: null, status: "not_started" },
          ],
        });
      }
      if (body.action === "admin.review") {
        return Response.json({
          employee: "Asha",
          submittedAt: "2026-12-04T07:00:00Z",
          deadline: "2026-12-04T08:00:00Z",
          questions: [
            {
              id: "q1",
              english: "How do you greet a client?",
              hindi: "",
              options: [
                { english: "Wait silently", hindi: "" },
                { english: "Welcome warmly", hindi: "" },
              ],
            },
          ],
          answers: { q1: 1 },
        });
      }
      return Response.json({});
    },
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => server.close());
  const base = `http://127.0.0.1:${server.address().port}/api`;

  const reportRes = await fetch(`${base}/portal`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Authorization: "Bearer one.two.three",
      Origin: "http://localhost:8082",
    },
    body: JSON.stringify({ action: "admin.report", payload: { department: "SALES" } }),
  });
  assert.equal(reportRes.status, 200);
  const report = await reportRes.json();
  assert.equal(report.summary.total, 1);
  assert.equal(report.summary.submitted, 1);
  assert.equal(report.employees[0].answeredCount, 1);
  assert.equal(report.departments[0].department, "SALES");

  const summaryPdfRes = await fetch(`${base}/reports/pdf`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Authorization: "Bearer one.two.three",
      Origin: "http://localhost:8082",
    },
    body: JSON.stringify({ type: "summary", department: "SALES" }),
  });
  assert.equal(summaryPdfRes.status, 200);
  assert.equal(summaryPdfRes.headers.get("content-type"), "application/pdf");
  const summaryBytes = new Uint8Array(await summaryPdfRes.arrayBuffer());
  assert.equal(new TextDecoder().decode(summaryBytes.slice(0, 5)), "%PDF-");

  const indPdfRes = await fetch(`${base}/reports/pdf`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Authorization: "Bearer one.two.three",
      Origin: "http://localhost:8082",
    },
    body: JSON.stringify({ type: "individual", attemptId: "a1" }),
  });
  assert.equal(indPdfRes.status, 200);
  assert.equal(indPdfRes.headers.get("content-type"), "application/pdf");
  const indBytes = new Uint8Array(await indPdfRes.arrayBuffer());
  assert.equal(new TextDecoder().decode(indBytes.slice(0, 5)), "%PDF-");
});

test("server generates secure common exam codes, forwards login errors, and rate-limits failures", async (t) => {
  const sample = generateCommonExamCode();
  assert.match(sample, /^JKJ-[A-Z0-9]{6}$/);

  let receivedRpcPayload = null;
  const server = createApp({
    supabaseUrl: "https://example.supabase.co",
    publishableKey: "sb_publishable_test",
    origins: ["http://localhost:8082"],
    fetchImpl: async (_url, options) => {
      const body = JSON.parse(options.body);
      receivedRpcPayload = body;
      if (body.action === "admin.setExamCode") {
        if (options.headers.Authorization === "Bearer older.two.three") {
          return Response.json({ code: "PT400", message: "Unknown action." }, { status: 400 });
        }
        return Response.json({
          examCodeHint: "JKJ-***2X",
          examCodeVersion: 2,
          codeUpdatedAt: "2026-12-04T08:00:00Z",
        });
      }
      if (body.action === "exam.login") {
        if (body.payload.examCode === "EXPIRED") {
          return Response.json({
            ok: false,
            status: 403,
            error: "This examination code has expired.",
          });
        }
        return Response.json({
          ok: false,
          status: 401,
          error: "Invalid Employee ID or Common Exam Code.",
        });
      }
      return Response.json({});
    },
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => server.close());
  const base = `http://127.0.0.1:${server.address().port}/api`;

  const genRes = await fetch(`${base}/portal`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Authorization: "Bearer one.two.three",
      Origin: "http://localhost:8082",
    },
    body: JSON.stringify({ action: "admin.regenerateExamCode", payload: {} }),
  });
  assert.equal(genRes.status, 200);
  const genData = await genRes.json();
  assert.match(genData.generatedCode, /^JKJ-[A-Z0-9]{6}$/);
  assert.equal(receivedRpcPayload.action, "admin.setExamCode");
  assert.equal(receivedRpcPayload.payload.examCode, genData.generatedCode);
  const legacy = await fetch(`${base}/portal`, {
    method: "POST",
    headers: { "Content-Type": "application/json", Authorization: "Bearer older.two.three" },
    body: JSON.stringify({ action: "admin.generateExamCode", payload: {} }),
  });
  assert.equal(legacy.status, 503);
  assert.deepEqual(await legacy.json(), {
    error: "Run common-exam-code-upgrade.sql in Supabase to enable common exam codes.",
  });

  const expiredRes = await fetch(`${base}/employee`, {
    method: "POST",
    headers: { "Content-Type": "application/json", Origin: "http://localhost:8082" },
    body: JSON.stringify({
      action: "exam.login",
      payload: { employeeCode: "1045", examCode: "EXPIRED" },
    }),
  });
  assert.equal(expiredRes.status, 403);
  assert.deepEqual(await expiredRes.json(), { error: "This examination code has expired." });

  for (let i = 0; i < 6; i++) {
    const res = await fetch(`${base}/employee`, {
      method: "POST",
      headers: { "Content-Type": "application/json", Origin: "http://localhost:8082" },
      body: JSON.stringify({
        action: "exam.login",
        payload: { employeeCode: "1045", examCode: "BADCODE" },
      }),
    });
    assert.equal(res.status, 401);
  }
  const lockedRes = await fetch(`${base}/employee`, {
    method: "POST",
    headers: { "Content-Type": "application/json", Origin: "http://localhost:8082" },
    body: JSON.stringify({
      action: "exam.login",
      payload: { employeeCode: "1045", examCode: "BADCODE" },
    }),
  });
  assert.equal(lockedRes.status, 429);
});

test("written photo route sends only JPEG bytes to private storage and resumes duplicate uploads", async (t) => {
  const token = "a".repeat(64);
  const path = "f0000000-0000-0000-0000-000000000001/10.jpg";
  const photo = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0xff, 0xd9]);
  const calls = [];
  const server = createApp({
    supabaseUrl: "https://example.supabase.co",
    publishableKey: "sb_publishable_test",
    storageSecretKey: "sb_secret_test",
    origins: [],
    fetchImpl: async (url, options) => {
      calls.push(url.pathname);
      if (url.pathname.startsWith("/storage/")) {
        assert.equal(options.headers.apikey, "sb_secret_test");
        if (url.pathname.startsWith("/storage/v1/bucket/")) {
          return Response.json({ public: false });
        }
        if (url.pathname.includes("/sign/")) {
          return Response.json({ signedURL: "/object/sign/jkj-written-answers/" + path + "?token=test" });
        }
        assert.deepEqual(options.body, photo);
        return Response.json({ error: "Duplicate" }, { status: 400 });
      }
      const body = JSON.parse(options.body);
      assert.equal(options.headers.apikey, "sb_publishable_test");
      switch (body.action) {
        case "exam.writtenUploadSlot":
          assert.deepEqual(body.payload, { questionIndex: 10 });
          assert.equal(body.session_token, token);
          return Response.json({ path, saved: false });
        case "exam.writtenSave":
          return Response.json({ attempt: { questions: [], written: { savedQuestions: [0] } } });
        case "admin.writtenReview":
          assert.equal(url.pathname, "/rest/v1/rpc/jkj_admin_written");
          assert.equal(options.headers.Authorization, "Bearer admin.jwt.fixture");
          return Response.json({ answers: [{ question: "Prompt", path }] });
      }
    },
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => server.close());
  const post = (route, credential, action, payload) =>
    fetch(`http://127.0.0.1:${server.address().port}/api/${route}`, {
      method: "POST",
      headers: { "Content-Type": "application/json", Authorization: `Bearer ${credential}` },
      body: JSON.stringify({ action, payload }),
    });
  const payload = { questionIndex: 10, photo: photo.toString("base64") };
  assert.equal((await post("employee/written-photo", "", "exam.writtenUpload", payload)).status, 401);
  assert.equal(calls.length, 0);
  const uploaded = await post("employee/written-photo", token, "exam.writtenUpload", payload);
  assert.equal(uploaded.status, 200);
  assert.deepEqual(await uploaded.json(), { attempt: { written: { savedQuestions: [0] } } });
  const review = await post("portal", "admin.jwt.fixture", "admin.writtenReview", { id: "fixture" });
  assert.equal(review.status, 200);
  assert.deepEqual(await review.json(), [{
    question: "Prompt",
    url: "https://example.supabase.co/storage/v1/object/sign/jkj-written-answers/" + path + "?token=test",
  }]);
});

test("written settings require a reachable private storage bucket before enabling Section B", async (t) => {
  for (const [secret, isPublic, expected] of [
    [undefined, false, "missing_key"],
    ["sb_secret_test", true, "public_bucket"],
    ["sb_secret_test", false, "ready"],
  ]) {
    await t.test(expected, async (st) => {
      let writes = 0;
      let storageChecks = 0;
      const server = createApp({
        supabaseUrl: "https://example.supabase.co",
        publishableKey: "sb_publishable_test",
        storageSecretKey: secret,
        origins: [],
        fetchImpl: async (url, options) => {
          if (url.pathname === "/storage/v1/bucket/jkj-written-answers") {
            assert.equal(options.headers.apikey, secret);
            storageChecks++;
            return Response.json({ public: isPublic });
          }
          const { action } = JSON.parse(options.body);
          if (action === "admin.saveWrittenSettings") writes++;
          return Response.json({ enabled: writes > 0 });
        },
      });
      server.listen(0, "127.0.0.1");
      await once(server, "listening");
      st.after(() => server.close());
      const post = (action, payload = {}) => fetch(`http://127.0.0.1:${server.address().port}/api/portal`, {
        method: "POST",
        headers: { "Content-Type": "application/json", Authorization: "Bearer admin.jwt.fixture" },
        body: JSON.stringify({ action, payload }),
      });
      const status = await (await post("admin.writtenSettings")).json();
      assert.equal(status.storageStatus, expected);
      assert.equal(status.uploadsReady, expected === "ready");
      const save = await post("admin.saveWrittenSettings", { enabled: true });
      assert.equal(save.status, expected === "ready" ? 200 : 503);
      assert.equal(writes, expected === "ready" ? 1 : 0);
      assert.equal(storageChecks, secret ? 1 : 0);
    });
  }
});
