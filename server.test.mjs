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
