import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { test } from "node:test";
import { once } from "node:events";
import { createApp } from "./server.mjs";
import { PGlite } from "@electric-sql/pglite";

async function createTestDb() {
  const db = new PGlite();
  const actor = "00000000-0000-0000-0000-000000000001";
  await db.exec(`
    create role anon; create role authenticated; create schema auth;
    create table auth.users (id uuid, email text, email_confirmed_at timestamptz);
    create function auth.uid() returns uuid language sql stable as $$
      select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid
    $$;
    insert into auth.users values ('${actor}', 'admin@jkj.com', now());
  `);
  for (const file of [
    "setup.sql",
    "common-exam-code-upgrade.sql",
    // Run upgrade a second time to verify idempotency
    "common-exam-code-upgrade.sql",
  ]) {
    await db.exec(await readFile(new URL(file, import.meta.url), "utf8"));
  }
  await db.exec(`
    insert into jkj_private.employees (employee_code, name, department)
    values ('1045', 'Fixture One', 'CR'), ('378', 'Fixture Two', 'SALES'),
           ('1004', 'Fixture Three', 'SALES'), ('1036', 'Fixture Four', 'SALES'),
           ('1055', 'Fixture Five', 'SALES');
  `);

  const adminCall = (action, payload = {}, id = actor) =>
    db.transaction(async (tx) => {
      await tx.exec("set local role authenticated");
      await tx.query("select set_config('request.jwt.claim.sub', $1, true)", [id]);
      return (
        await tx.query("select public.jkj_portal($1, $2) as data", [
          action,
          JSON.stringify(payload),
        ])
      ).rows[0].data;
    });

  const empCall = (action, payload = {}, token = null) =>
    db.transaction(async (tx) => {
      await tx.exec("set local role anon");
      return (
        await tx.query("select public.jkj_employee_portal($1, $2, $3) as data", [
          action,
          JSON.stringify(payload),
          token,
        ])
      ).rows[0].data;
    });

  return { db, adminCall, empCall };
}

test("browser Back preserves answers and requires admin re-entry", async (t) => {
  const { db, adminCall, empCall } = await createTestDb();
  t.after(() => db.close());
  const upgrade = await readFile(new URL("exam-back-lock-upgrade.sql", import.meta.url), "utf8");
  await db.exec(upgrade);
  await db.exec(upgrade);
  await adminCall("admin.setAccessSettings", { examCode: "JKJ-8K4P2X", accessEnabled: true });
  const credentials = { employeeCode: "1045", examCode: "JKJ-8K4P2X" };
  const { token } = await empCall("exam.login", credentials);
  const started = await empCall("exam.start", { confirmed: true }, token);
  assert.equal(started.backLockEnabled, true);
  const questionId = started.attempt.questions[0].id;
  await empCall("exam.answer", { questionId, option: 2 }, token);
  assert.deepEqual(await empCall("exam.leave", {}, token), { locked: true });
  assert.deepEqual(await empCall("exam.leave", {}, token), { locked: true });
  await assert.rejects(empCall("exam.submit", {}, token), { code: "PT423" });
  assert.equal((await empCall("exam.login", credentials)).status, 423);

  const row = (await adminCall("admin.overview")).employees.find((emp) => emp.code === "1045");
  assert.equal(row.status, "not_submitted");
  assert.equal(row.exitReason, "browser_back");
  const review = await adminCall("admin.review", { id: row.attemptId });
  assert.equal(review.submittedAt, null);
  assert.equal(review.answers[questionId], 2);

  const payload = { employeeId: row.id };
  await assert.rejects(
    adminCall("admin.allowReentry", payload, "00000000-0000-0000-0000-000000000002"),
    { code: "PT403" },
  );
  await adminCall("admin.allowReentry", payload);
  await assert.rejects(empCall("exam.status", {}, token), { code: "PT401" });
  const nextLogin = await empCall("exam.login", credentials);
  const resumed = await empCall("exam.status", {}, nextLogin.token);
  assert.equal(resumed.attempt.status, "in_progress");
  assert.equal(resumed.attempt.answers[questionId], 2);
  assert.ok(Date.parse(resumed.attempt.deadline) >= Date.parse(started.attempt.deadline));
});

test("common exam code login, details confirmation, randomization, resume, security & retest flow", async (t) => {
  const { db, adminCall, empCall } = await createTestDb();
  t.after(() => db.close());

  // 1. Admin configures access settings & common exam code
  const codeSet = await adminCall("admin.setAccessSettings", {
    examName: "JKJ Employee Profitability Assessment",
    totalMarks: 100,
    durationMinutes: 60,
    accessEnabled: true,
    examCode: "JKJ-8K4P2X",
  });
  assert.equal(codeSet.examCodeVersion, 1);
  assert.ok(codeSet.examCodeHint.startsWith("JKJ"));

  const overview = await adminCall("admin.overview");
  assert.equal(overview.questions.length, 75);
  assert.equal(overview.accessSettings.hasExamCode, true);
  assert.equal(overview.accessSettings.accessEnabled, true);
  assert.equal(overview.totalMarks, 100);

  // 2. Multiple different employees log in using the SAME common code
  const login1 = await empCall("exam.login", { employeeCode: "1045", examCode: "jkj-8k4p2x" });
  const login2 = await empCall("exam.login", { employeeCode: "378", examCode: "JKJ-8K4P2X" });
  assert.match(login1.token, /^[a-f0-9]{64}$/);
  assert.match(login2.token, /^[a-f0-9]{64}$/);
  assert.equal(login1.employee.code, "1045");
  assert.equal(login1.employee.department, "CR");
  assert.equal(login2.employee.code, "378");
  assert.equal(login2.employee.department, "SALES");

  // 3. Invalid employee ID rejected without leaking employee info
  const badId = await empCall("exam.login", { employeeCode: "NOPE999", examCode: "JKJ-8K4P2X" });
  assert.equal(badId.ok, false);
  assert.equal(badId.status, 401);
  assert.equal(badId.employee, undefined);

  // 4. Incorrect exam code rejected & triggers temporary lockout after 5 failed attempts
  for (let i = 0; i < 4; i++) {
    const wrong = await empCall("exam.login", { employeeCode: "1004", examCode: "WRONG1" });
    assert.equal(wrong.ok, false);
    assert.equal(wrong.status, 401);
  }
  const fifth = await empCall("exam.login", { employeeCode: "1004", examCode: "WRONG1" });
  assert.equal(fifth.ok, false);
  assert.equal(fifth.status, 429);

  // Even valid code is blocked while temporarily locked out
  const locked = await empCall("exam.login", { employeeCode: "1004", examCode: "JKJ-8K4P2X" });
  assert.equal(locked.ok, false);
  assert.equal(locked.status, 429);

  // 5. Timer does not start during login or confirmation (exam.status has attempt: null)
  const beforeStart = await empCall("exam.status", {}, login1.token);
  assert.equal(beforeStart.attempt, null);
  assert.equal(beforeStart.totalQuestions, 75);
  assert.equal(beforeStart.totalMarks, 100);

  // 6. Details confirmation is mandatory
  await assert.rejects(empCall("exam.start", { confirmed: false }, login1.token), {
    code: "PT400",
  });

  // 7. Start exam for both employees; verify independent randomization of questions and options
  const start1 = await empCall("exam.start", { confirmed: true }, login1.token);
  const start2 = await empCall("exam.start", { confirmed: true }, login2.token);
  assert.equal(start1.attempt.status, "in_progress");
  assert.equal(start1.attempt.questions.length, 75);
  assert.equal(start2.attempt.questions.length, 75);

  const qOrder1 = start1.attempt.questions.map((q) => q.id).join(",");
  const qOrder2 = start2.attempt.questions.map((q) => q.id).join(",");
  assert.notEqual(qOrder1, qOrder2);

  // Check option shuffling preserved sourceIndex and differs on at least one question
  const optMap1 = new Map(
    start1.attempt.questions.map((q) => [q.id, q.options.map((o) => o.sourceIndex).join(",")]),
  );
  const optDiffCount = start2.attempt.questions.filter(
    (q) => optMap1.get(q.id) !== q.options.map((o) => o.sourceIndex).join(","),
  ).length;
  assert.ok(optDiffCount > 0, "Expected answer option order to be randomized across employees");

  // 8. Save answer and review flag; refresh/resume preserves exact sequence, answers, flags, and deadline
  const firstQ = start1.attempt.questions[0];
  await empCall("exam.answer", { questionId: firstQ.id, option: 2 }, login1.token);
  await empCall("exam.flag", { questionId: firstQ.id }, login1.token);

  // Regenerating exam code invalidates old code for new logins WITHOUT interrupting active attempt!
  await adminCall("admin.setAccessSettings", { examCode: "JKJ-NEW999" });
  const staleCode = await empCall("exam.login", { employeeCode: "1036", examCode: "JKJ-8K4P2X" });
  assert.equal(staleCode.ok, false);
  assert.equal(staleCode.status, 401);
  // Existing session continues seamlessly
  const resumedStatus = await empCall("exam.status", {}, login1.token);
  assert.equal(resumedStatus.attempt.questions[0].id, firstQ.id);
  assert.equal(resumedStatus.attempt.answers[firstQ.id], 2);
  assert.deepEqual(resumedStatus.attempt.reviewFlags, [firstQ.id]);
  assert.equal(resumedStatus.attempt.deadline, start1.attempt.deadline);

  // Re-login on a new session invalidates previous session token (one active session per employee)
  const relogin1 = await empCall("exam.login", { employeeCode: "1045", examCode: "JKJ-NEW999" });
  assert.equal(relogin1.hasInProgressAttempt, true);
  await assert.rejects(empCall("exam.status", {}, login1.token), { code: "PT401" });
  const resumedStart = await empCall("exam.start", { confirmed: true }, relogin1.token);
  assert.equal(resumedStart.attempt.deadline, start1.attempt.deadline);
  assert.equal(resumedStart.attempt.answers[firstQ.id], 2);

  // 9. Submit exam; subsequent login is rejected with required message
  const submitted = await empCall("exam.submit", {}, relogin1.token);
  assert.equal(submitted.attempt.status, "submitted");
  const afterSubmit = await empCall("exam.login", { employeeCode: "1045", examCode: "JKJ-NEW999" });
  assert.equal(afterSubmit.ok, false);
  assert.equal(afterSubmit.status, 409);
  assert.match(afterSubmit.error, /already completed this examination/);

  // 10. HR authorizes retest -> allows fresh attempt while archiving old attempt
  const emp1045 = overview.employees.find((e) => e.code === "1045");
  await adminCall("admin.authorizeRetest", { employeeId: emp1045.id });
  const retestLogin = await empCall("exam.login", { employeeCode: "1045", examCode: "JKJ-NEW999" });
  assert.equal(retestLogin.hasInProgressAttempt, false);
  const retestStart = await empCall("exam.start", { confirmed: true }, retestLogin.token);
  assert.equal(retestStart.attempt.status, "in_progress");

  // 11. Inactive employee rejected
  const emp1036 = overview.employees.find((e) => e.code === "1036");
  await adminCall("admin.updateEmployee", { id: emp1036.id, active: false });
  const inactiveRes = await empCall("exam.login", { employeeCode: "1036", examCode: "JKJ-NEW999" });
  assert.equal(inactiveRes.ok, false);
  assert.equal(inactiveRes.status, 403);

  // 12. Expired examination code rejected
  await adminCall("admin.setAccessSettings", { codeExpiresAt: "2020-01-01T00:00:00Z" });
  const expiredCodeRes = await empCall("exam.login", {
    employeeCode: "1055",
    examCode: "JKJ-NEW999",
  });
  assert.equal(expiredCodeRes.ok, false);
  assert.equal(expiredCodeRes.status, 403);
  assert.match(expiredCodeRes.error.toLowerCase(), /expired/);

  // 13. Expired attempt deadline finalizes instead of allowing restart
  await adminCall("admin.setAccessSettings", { codeExpiresAt: null });
  await db.query(
    "update jkj_private.attempts set deadline = clock_timestamp() - interval '1 minute' where employee_id = $1 and is_current",
    [overview.employees.find((e) => e.code === "378").id],
  );
  const expiredAttemptRes = await empCall("exam.login", {
    employeeCode: "378",
    examCode: "JKJ-NEW999",
  });
  assert.equal(expiredAttemptRes.ok, false);
  assert.equal(expiredAttemptRes.status, 409);
});

test("stores exam codes by version and returns them only in authenticated admin settings", async (t) => {
  const { db, adminCall, empCall } = await createTestDb();
  t.after(() => db.close());
  const backLock = await readFile(new URL("exam-back-lock-upgrade.sql", import.meta.url), "utf8");
  await db.exec(backLock);
  // Supabase Vault is unavailable in PGlite. Mirror its create and read interface.
  await db.exec(`
    create schema vault;
    create table vault.decrypted_secrets (id uuid default gen_random_uuid(), decrypted_secret text, created_at timestamptz default clock_timestamp());
    create function vault.create_secret(value text) returns uuid language sql as $$
      insert into vault.decrypted_secrets (decrypted_secret) values (value) returning id
    $$;
  `);
  await adminCall("admin.setExamCode", { examCode: "JKJ-BEFORE" });
  const history = (
    await readFile(new URL("exam-code-history-upgrade.sql", import.meta.url), "utf8")
  ).replace("create extension if not exists supabase_vault with schema vault;", "");
  await db.exec(history);
  await db.exec(history);
  assert.equal((await adminCall("admin.overview", { includeExamCodes: true })).accessSettings.savedExamCode, null);
  await adminCall("admin.setExamCode", { examCode: "jkj-first" });
  await adminCall("admin.setAccessSettings", { examCode: "jkj-second", durationMinutes: 60 });
  const overview = await adminCall("admin.overview");
  assert.equal(overview.accessSettings.savedExamCode, undefined);
  assert.ok(overview.activityLogs.every((log) => !log.savedExamCode));
  const settings = await adminCall("admin.overview", { includeExamCodes: true });
  assert.equal(settings.accessSettings.savedExamCode, "JKJ-SECOND");
  assert.deepEqual(
    settings.activityLogs.filter((log) => log.eventType === "code_updated").map((log) => log.savedExamCode),
    ["JKJ-SECOND", "JKJ-FIRST", undefined],
  );
  await assert.rejects(
    adminCall("admin.overview", { includeExamCodes: true }, "00000000-0000-0000-0000-000000000002"),
    { code: "PT403" },
  );
  await assert.rejects(db.transaction(async (tx) => {
    await tx.exec("set local role anon");
    await tx.query("select public.jkj_portal('admin.overview', '{\"includeExamCodes\":true}')");
  }), { code: "42501" });
  const solutionsUpgrade = (
    await readFile(new URL("exam-question-solutions-upgrade.sql", import.meta.url), "utf8")
  ).replace("create extension if not exists supabase_vault with schema vault;", "");
  await db.exec(solutionsUpgrade);
  await db.exec(solutionsUpgrade);
  assert.equal((await adminCall("admin.overview", { includeExamCodes: true })).accessSettings.savedExamCode, "JKJ-SECOND");
  const question = {
    english: "Fixture solution question?",
    options: ["One", "Two", "Three", "Four"].map((english) => ({ english })),
  };
  await assert.rejects(adminCall("admin.addQuestion", { ...question, correctOption: 4 }), { code: "PT400" });
  await adminCall("admin.addQuestion", { ...question, correctOption: 0, explanation: "Fixture explanation" });
  const saved = (await adminCall("admin.overview")).questions.find((entry) => entry.english === question.english);
  assert.deepEqual([saved.correctOption, saved.explanation], [0, "Fixture explanation"]);
  await adminCall("admin.editQuestion", { ...question, id: saved.id, correctOption: 3, explanation: "Edited explanation" });
  const edited = (await adminCall("admin.overview")).questions.find((entry) => entry.id === saved.id);
  assert.deepEqual([edited.correctOption, edited.explanation], [3, "Edited explanation"]);
  const login = await empCall("exam.login", { employeeCode: "1045", examCode: "JKJ-SECOND" });
  assert.equal(typeof login.token, "string");
  assert.equal(login.savedExamCode, undefined);
  const codeListUpgrade = await readFile(new URL("exam-code-list-upgrade.sql", import.meta.url), "utf8");
  await db.exec(codeListUpgrade);
  await db.exec(codeListUpgrade);
  await db.exec(`
    insert into jkj_private.exam_activity_logs (event_type)
    select 'monitor_tab_hidden' from generate_series(1, 55);
  `);
  const olderCodes = await adminCall("admin.overview", { includeExamCodes: true });
  assert.equal(olderCodes.activityLogs.some((entry) => entry.eventType === "code_updated"), false);
  assert.deepEqual(
    olderCodes.examCodeHistory.map((entry) => entry.savedExamCode),
    ["JKJ-SECOND", "JKJ-FIRST", null],
  );
  assert.equal((await adminCall("admin.overview")).examCodeHistory, undefined);
  assert.equal(olderCodes.questionSolutions, true);
  const exam = await empCall("exam.start", { confirmed: true }, login.token);
  assert.equal(exam.attempt.questions.length, 76);
  assert.ok(exam.attempt.questions.every((entry) => !("correctOption" in entry) && !("explanation" in entry)));
  await adminCall("admin.editQuestion", { ...question, id: saved.id, correctOption: null, explanation: "" });
  const cleared = (await adminCall("admin.overview")).questions.find((entry) => entry.id === saved.id);
  assert.deepEqual([cleared.correctOption, cleared.explanation], [null, null]);
  await adminCall("admin.revokeExamCode");
  const revoked = await adminCall("admin.overview", { includeExamCodes: true });
  assert.equal(revoked.accessSettings.savedExamCode, null);
  assert.ok(revoked.examCodeHistory.some((log) => log.savedExamCode === "JKJ-SECOND"));
});

test("229 simultaneous employee sessions log in, save, and submit through the API", async (t) => {
  const { db, adminCall, empCall } = await createTestDb();
  t.after(() => db.close());
  await db.exec(await readFile(new URL("exam-back-lock-upgrade.sql", import.meta.url), "utf8"));
  const employeeCount = 229;
  const examCode = "JKJ-LOAD-TEST";
  await db.exec(`
    insert into jkj_private.employees (employee_code, name)
    select 'LOAD-' || n, 'Load fixture ' || n from generate_series(1, 229) as n;
  `);
  await adminCall("admin.setAccessSettings", { examCode, accessEnabled: true });
  const server = createApp({
    supabaseUrl: "https://example.supabase.co",
    publishableKey: "sb_publishable_test",
    origins: ["http://localhost:8082"],
    fetchImpl: async (_url, request) => {
      const { action, payload, session_token } = JSON.parse(request.body);
      return Response.json(await empCall(action, payload, session_token));
    },
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => server.close());
  const base = `http://127.0.0.1:${server.address().port}`;
  assert.deepEqual(await (await fetch(base + "/ready")).json(), { ok: true });
  const request = async (action, payload = {}, token) => {
    const response = await fetch(base + "/api/employee", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Origin: "http://localhost:8082",
        ...(token ? { Authorization: `Bearer ${token}` } : {}),
      },
      body: JSON.stringify({ action, payload }),
    });
    const data = await response.json();
    assert.equal(response.status, 200, `${action}: ${data.error ?? "unexpected response"}`);
    return data;
  };
  const concurrent = (fn) => Promise.all(Array.from({ length: employeeCount }, (_, index) => fn(index)));
  const logins = await concurrent((index) => request("exam.login", {
    employeeCode: `LOAD-${index + 1}`,
    examCode,
  }));
  assert.equal(new Set(logins.map(({ token }) => token)).size, employeeCount);
  const exams = await concurrent((index) => request("exam.start", { confirmed: true }, logins[index].token));
  const answers = await concurrent((index) => request("exam.answer", {
    questionId: exams[index].attempt.questions[0].id,
    option: 0,
    compact: true,
  }, logins[index].token));
  assert.ok(answers.every(({ attempt }) => !attempt.questions && Object.values(attempt.answers)[0] === 0));
  const submissions = await concurrent((index) => request("exam.submit", { compact: true }, logins[index].token));
  assert.ok(submissions.every(({ attempt }) => attempt.status === "submitted"));
  assert.equal(
    (await request("exam.submit", { compact: true }, logins[0].token)).attempt.status,
    "submitted",
  );
  const stored = (await db.query(`
    select count(*)::int as count from jkj_private.attempts
    where submitted_at is not null and answers <> '{}'::jsonb
  `)).rows[0];
  assert.equal(stored.count, employeeCount);
});

test("written sections snapshot settings, lock MCQs and retain uploaded photos", async (t) => {
  const { db, adminCall, empCall } = await createTestDb();
  t.after(() => db.close());
  await db.exec(`
    create schema storage;
    create table storage.buckets (
      id text primary key, name text, public boolean, file_size_limit integer, allowed_mime_types text[]
    );
    create table storage.objects (bucket_id text, name text, primary key (bucket_id, name));
    insert into auth.users values ('00000000-0000-0000-0000-000000000002', 'employee@example.com', now());
  `);
  for (const file of ["exam-back-lock-upgrade.sql", "written-section-upgrade.sql", "written-section-upgrade.sql"]) {
    await db.exec(await readFile(new URL(file, import.meta.url), "utf8"));
  }
  await db.exec(`update jkj_private.written_settings set questions = '["Old prompt", "", "  "]';`);
  await db.exec(await readFile(new URL("written-section-upgrade.sql", import.meta.url), "utf8"));
  const adminWritten = async (action, payload = {}, viewer = "00000000-0000-0000-0000-000000000001") =>
    db.transaction(async (tx) => {
      await tx.exec("set local role authenticated");
      await tx.query("select set_config('request.jwt.claim.sub', $1, true)", [viewer]);
      return (await tx.query("select public.jkj_admin_written($1, $2) as data", [
        action, JSON.stringify(payload),
      ])).rows[0].data;
    });
  await adminCall("admin.setAccessSettings", { examCode: "JKJ-8K4P2X", accessEnabled: true });
  const initial = await adminWritten("admin.writtenSettings");
  assert.equal(initial.enabled, false);
  assert.deepEqual(initial.questionBank.map(({ english }) => english), ["Old prompt"]);
  assert.ok(initial.questionBank[0].id);
  await assert.rejects(adminWritten("admin.writtenSettings", {}, "00000000-0000-0000-0000-000000000002"), {
    code: "PT403",
  });

  const signIn = async (employeeCode) => {
    const { token } = await empCall("exam.login", { employeeCode, examCode: "JKJ-8K4P2X" });
    return token;
  };
  const legacy = await signIn("1045");
  await empCall("exam.start", { confirmed: true }, legacy);
  const questions = Array.from({ length: 12 }, (_, index) => `Written question ${index + 1}`);
  await adminWritten("admin.saveWrittenSettings", { enabled: true, questions, durationMinutes: 20 });
  assert.equal((await empCall("exam.submit", {}, legacy)).attempt.status, "submitted");

  await db.exec("alter table jkj_private.attempts alter column written_answer_sheet drop default");
  const token = await signIn("378");
  const started = await empCall("exam.start", { confirmed: true }, token);
  await db.exec("alter table jkj_private.attempts alter column written_answer_sheet set default true");
  assert.equal(started.attempt.questions.length, 50);
  assert.equal(Date.parse(started.attempt.deadline) - Date.parse(started.attempt.startedAt), 1_800_000);
  assert.deepEqual(started.attempt.written, { started: false, answerSheet: false, questions: [], localizedQuestions: [], savedQuestions: [] });
  assert.equal(started.writtenQuestionCount, questions.length);
  assert.equal(started.writtenDurationMinutes, 20);
  await assert.rejects(empCall("exam.writtenUploadSlot", { questionIndex: 0 }, token), { code: "PT409" });
  await adminWritten("admin.saveWrittenSettings", { enabled: true, questions: ["New", ...questions.slice(1)], durationMinutes: 15 });

  const questionId = started.attempt.questions[0].id;
  await empCall("exam.answer", { questionId, option: 0 }, token);
  const written = await empCall("exam.submit", {}, token);
  assert.equal(Date.parse(written.attempt.deadline) - Date.parse(written.serverTime), 1_200_000);
  assert.deepEqual(written.attempt.written.questions, questions);
  assert.equal((await empCall("exam.submit", {}, token)).attempt.deadline, written.attempt.deadline);
  const unchanged = await empCall("exam.answer", { questionId, option: 1 }, token);
  assert.equal(unchanged.attempt.answers[questionId], 0);
  await assert.rejects(empCall("exam.writtenSubmit", {}, token), { code: "PT409" });
  await assert.rejects(empCall("exam.writtenSave", { questionIndex: 0 }, token), { code: "PT409" });

  let attemptId;
  await assert.rejects(empCall("exam.writtenUploadSlot", { questionIndex: questions.length }, token), { code: "PT400" });
  for (let questionIndex = 0; questionIndex < questions.length; questionIndex++) {
    const { path } = await empCall("exam.writtenUploadSlot", { questionIndex }, token);
    attemptId = path.split("/")[0];
    await db.query("insert into storage.objects values ('jkj-written-answers', $1)", [path]);
    const saved = await empCall("exam.writtenSave", { questionIndex }, token);
    assert.ok(saved.attempt.written.savedQuestions.includes(questionIndex));
    if (questionIndex === 4) {
      await assert.rejects(empCall("exam.writtenSubmit", {}, token), { code: "PT409" });
    }
  }
  const resumed = await empCall("exam.status", {}, token);
  assert.deepEqual(resumed.attempt.written.savedQuestions, questions.map((_, index) => index));
  assert.equal((await empCall("exam.writtenSubmit", {}, token)).attempt.status, "submitted");
  assert.equal((await empCall("exam.writtenSubmit", {}, token)).attempt.status, "submitted");
  const { answers: review } = await adminWritten("admin.writtenReview", { id: attemptId });
  assert.deepEqual(review.map(({ question }) => question), questions);
  assert.equal(review[11].path, attemptId + "/11.jpg");

  const remainingToken = await signIn("1004");
  await empCall("exam.start", { confirmed: true }, remainingToken);
  const expire = () => db.exec(`
    update jkj_private.attempts set deadline = clock_timestamp() - interval '1 second'
    where employee_id = (select id from jkj_private.employees where employee_code = '1004')
  `);
  await expire();
  const automatic = await empCall("exam.status", {}, remainingToken);
  assert.equal(automatic.attempt.written.started, true);
  assert.equal(automatic.attempt.status, "in_progress");
  await expire();
  assert.equal((await empCall("exam.status", {}, remainingToken)).attempt.status, "expired");
  await assert.rejects(empCall("exam.writtenSave", { questionIndex: 0 }, remainingToken), { code: "PT409" });

  await assert.rejects(
    adminWritten("admin.saveWrittenSettings", { sectionAEnabled: false, enabled: false }),
    { code: "PT400" },
  );
  const savedQuestions = await adminWritten("admin.saveWrittenSettings", { questions });
  assert.equal(savedQuestions.sectionAEnabled, true);
  assert.equal(savedQuestions.enabled, true);
  assert.equal(savedQuestions.durationMinutes, 15);
  const addPayload = {
    createId: "00000000-0000-0000-0000-000000000099",
    question: { id: "", english: "Explain the process.", hindi: "प्रक्रिया समझाएँ।", hinglish: "Process samjhayen." },
  };
  await adminWritten("admin.saveWrittenSettings", addPayload);
  const added = await adminWritten("admin.saveWrittenSettings", addPayload);
  const localized = added.questionBank.at(-1);
  assert.equal(added.questionBank.length, questions.length + 1);
  assert.equal(localized.hindi, "प्रक्रिया समझाएँ।");
  await adminWritten("admin.saveWrittenSettings", {
    question: { ...localized, hinglish: "Process bataiye." },
  });
  await db.exec("update jkj_private.questions set active = false;");
  const writtenOnly = await adminWritten("admin.saveWrittenSettings", {
    sectionAEnabled: false, enabled: true, durationMinutes: 25,
  });
  const expandedQuestions = [...questions, localized.english];
  assert.deepEqual(writtenOnly.questions, expandedQuestions);
  const writtenOnlyToken = await signIn("1036");
  const details = await empCall("exam.status", {}, writtenOnlyToken);
  assert.equal(details.sectionAEnabled, false);
  assert.equal(details.totalQuestions, 0);
  assert.equal(details.writtenQuestionCount, expandedQuestions.length);
  await assert.rejects(empCall("exam.start", { confirmed: true, photoStorageUnavailable: true }, writtenOnlyToken), { code: "PT409" });
  assert.equal((await empCall("exam.status", {}, writtenOnlyToken)).attempt, null);
  const direct = await empCall("exam.start", { confirmed: true }, writtenOnlyToken);
  assert.equal(direct.attempt.questions.length, 0);
  assert.deepEqual(direct.attempt.written.questions, expandedQuestions);
  assert.equal(direct.attempt.written.localizedQuestions.at(-1).hinglish, "Process bataiye.");
  assert.equal(direct.attempt.written.started, true);
  assert.equal(Date.parse(direct.attempt.deadline) - Date.parse(direct.attempt.startedAt), 1_500_000);
  await adminWritten("admin.saveWrittenSettings", { sectionAEnabled: true, enabled: false });
  const afterRemove = await adminWritten("admin.saveWrittenSettings", { removeQuestionId: localized.id });
  assert.deepEqual(afterRemove.questions, questions);
  const reloaded = await empCall("exam.status", {}, writtenOnlyToken);
  assert.equal(reloaded.sectionAEnabled, false);
  assert.equal(reloaded.attempt.deadline, direct.attempt.deadline);
  assert.deepEqual(reloaded.attempt.written.questions, expandedQuestions);
  const mcqOnly = await empCall("exam.status", {}, await signIn("1055"));
  assert.equal(mcqOnly.sectionAEnabled, true);
  assert.equal(mcqOnly.writtenDurationMinutes, null);

  const importRow = {
    id: "10000000-0000-0000-0000-000000000001",
    english: "Explain how you greet a guest.",
    hindi: "बताइए कि आप मेहमान का स्वागत कैसे करते हैं।",
    hinglish: "Batayein ki aap guest ka swagat kaise karte hain.",
  };
  await adminWritten("admin.importWrittenQuestions", { importQuestions: [importRow] });
  const imported = await adminWritten("admin.importWrittenQuestions", { importQuestions: [importRow] });
  assert.equal(imported.questionBank.length, questions.length + 1);
  assert.deepEqual(imported.questionBank.at(-1), importRow);
  await assert.rejects(adminWritten("admin.importWrittenQuestions", {
    importQuestions: [importRow, { ...importRow, english: "" }],
  }), { code: "PT400" });
  const emptied = await adminWritten("admin.saveWrittenSettings", { removeAllWrittenQuestions: true });
  assert.deepEqual(emptied.questionBank, []);
  assert.deepEqual((await empCall("exam.status", {}, writtenOnlyToken)).attempt.written.questions, expandedQuestions);
});

test("103 simultaneous hybrid exams save two answer sheet pages each and submit", async (t) => {
  const { db, adminCall, empCall } = await createTestDb();
  t.after(() => db.close());
  const employeeCount = 103;
  const writtenCount = 5;
  const pageCount = 2;
  const examCode = "JKJ-HYBRID-LOAD";
  await db.exec(`
    create schema storage;
    create table storage.buckets (
      id text primary key, name text, public boolean, file_size_limit integer, allowed_mime_types text[]
    );
    create table storage.objects (bucket_id text, name text, primary key (bucket_id, name));
    insert into jkj_private.employees (employee_code, name)
    select 'HYBRID-' || n, 'Hybrid load fixture ' || n from generate_series(1, ${employeeCount}) as n;
  `);
  for (const file of ["exam-back-lock-upgrade.sql", "written-section-upgrade.sql"]) {
    await db.exec(await readFile(new URL(file, import.meta.url), "utf8"));
  }
  await adminCall("admin.setAccessSettings", { examCode, accessEnabled: true });
  await db.query("update jkj_private.written_settings set enabled = true, questions = $1", [
    JSON.stringify(Array.from({ length: writtenCount }, (_, index) => ({
      id: String(index + 1), english: `Load question ${index + 1}`,
    }))),
  ]);

  const jpeg = Buffer.alloc(256 * 1024, 17);
  jpeg.set([255, 216, 255], 0);
  jpeg.set([255, 217], jpeg.length - 2);
  const photo = jpeg.toString("base64");
  let concurrentStorageWrites = 0;
  let peakStorageWrites = 0;
  const server = createApp({
    supabaseUrl: "https://example.supabase.co",
    publishableKey: "sb_publishable_test",
    storageSecretKey: "sb_secret_load_fixture",
    origins: [],
    fetchImpl: async (url, request) => {
      const path = url.pathname;
      if (path === "/storage/v1/bucket/jkj-written-answers") {
        return Response.json({ public: false });
      }
      const prefix = "/storage/v1/object/jkj-written-answers/";
      if (path.startsWith(prefix)) {
        assert.equal(request.body.length, jpeg.length);
        concurrentStorageWrites++;
        peakStorageWrites = Math.max(peakStorageWrites, concurrentStorageWrites);
        try {
          await db.query("insert into storage.objects values ('jkj-written-answers', $1)", [
            path.slice(prefix.length),
          ]);
        } finally {
          concurrentStorageWrites--;
        }
        return Response.json({});
      }
      const { action, payload, session_token } = JSON.parse(request.body);
      return Response.json(await empCall(action, payload, session_token));
    },
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(() => server.close());

  const base = `http://127.0.0.1:${server.address().port}/api/employee`;
  async function request(action, payload, token) {
    const response = await fetch(base + (action === "exam.writtenUpload" ? "/written-photo" : ""), {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        ...(token ? { Authorization: `Bearer ${token}` } : {}),
      },
      body: JSON.stringify({ action, payload }),
    });
    const data = await response.json();
    assert.equal(response.status, 200, `${action}: ${data.error ?? "unexpected response"}`);
    return data;
  }
  const all = (fn) => Promise.all(Array.from({ length: employeeCount }, (_, index) => fn(index)));
  const logins = await all((index) => request("exam.login", {
    employeeCode: `HYBRID-${index + 1}`, examCode,
  }));
  assert.equal(new Set(logins.map(({ token }) => token)).size, employeeCount);
  const exams = await all((index) => request("exam.start", { confirmed: true }, logins[index].token));
  assert.ok(exams.every((exam) => exam.attempt.questions.length === 50 && exam.writtenQuestionCount === writtenCount));
  await all((index) => request("exam.answer", {
    questionId: exams[index].attempt.questions[0].id, option: 0, compact: true,
  }, logins[index].token));
  const transitioned = await all((index) => request("exam.submit", { compact: true }, logins[index].token));
  assert.ok(transitioned.every((exam) => exam.attempt.written.started && exam.attempt.written.answerSheet && exam.attempt.written.questions.length === writtenCount));

  for (let questionIndex = 0; questionIndex < pageCount; questionIndex++) {
    const uploaded = await all((index) => request("exam.writtenUpload", { questionIndex, photo }, logins[index].token));
    assert.ok(uploaded.every(({ attempt }) => attempt.written.savedQuestions.length === questionIndex + 1));
  }
  const completed = await all((index) => request("exam.writtenSubmit", {}, logins[index].token));
  assert.ok(completed.every(({ attempt }) => attempt.status === "submitted"));
  assert.ok(peakStorageWrites > 0 && peakStorageWrites <= 16);
  const totals = await db.query(`
    select (select count(*)::int from storage.objects) as photos,
           (select count(*)::int from jkj_private.attempts
             where submitted_at is not null and answers <> '{}'::jsonb
               and (select count(*) from jsonb_object_keys(written_uploads)) = ${pageCount}) as submissions
  `);
  assert.deepEqual(totals.rows[0], { photos: employeeCount * pageCount, submissions: employeeCount });
});
