import { startEvaluationWorker, scorePdf } from "./evaluation-worker.mjs";
import { createWrittenEvaluation } from "./written-evaluation.mjs";
import { randomInt } from "node:crypto";
import { createServer } from "node:http";
import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
import {
  computeSummaryAndDepartments,
  enrichEmployees,
  filterEmployees,
  generateIndividualPdf,
  generateSummaryPdf,
  runInBatches,
} from "./reports.mjs";

const actions = new Set([
  "admin.overview",
  "admin.report",
  "admin.addEmployee",
  "admin.addEmployeeProfile",
  "admin.updateEmployee",
  "admin.authorizeRetest",
  "admin.allowReentry",
  "admin.setDuration",
  "admin.setAccessSettings",
  "admin.setExamCode",
  "admin.generateExamCode",
  "admin.regenerateExamCode",
  "admin.revokeExamCode",
  "admin.addQuestion",
  "admin.editQuestion",
  "admin.removeQuestion",
  "admin.review",
]);
const employeeActions = new Set([
  "exam.login",
  "exam.logout",
  "exam.status",
  "exam.start",
  "exam.answer",
  "exam.flag",
  "exam.submit",
  "exam.writtenSubmit",
  "exam.leave",
  "exam.logEvent",
]);
const writtenPhotoPath = "/api/employee/written-photo";
const evaluationPath = "/api/portal/written-evaluation";
const evaluationActions = new Set(["admin.listWrittenEvaluations", "admin.approveWrittenEvaluation", "admin.suggestWrittenEvaluation", "admin.writtenEvaluation"]);
const writtenImportPath = "/api/portal/written-import";
const photoBucket = "jkj-written-answers";
const maxPhotoBytes = 800_000;
const maxPhotoBase64 = Math.ceil(maxPhotoBytes / 3) * 4;
const writtenAdminActions = new Set([
  "admin.writtenSettings",
  "admin.saveWrittenSettings",
  "admin.importWrittenQuestions",
  "admin.writtenReview",
]);
const paths = new Set([
  "/api/portal",
  "/api/employee",
  "/api/reports/pdf",
  writtenPhotoPath,
  writtenImportPath,
  evaluationPath,
]);
const examAccessActions = new Set([
  "admin.setAccessSettings",
  "admin.setExamCode",
  "admin.revokeExamCode",
]);

const CODE_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";

export function generateCommonExamCode() {
  let suffix = "";
  for (let i = 0; i < 6; i++) {
    suffix += CODE_ALPHABET[randomInt(CODE_ALPHABET.length)];
  }
  return `JKJ-${suffix}`;
}

class HttpError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

async function readJson(request, limit = 16_384) {
  if (!request.headers["content-type"]?.startsWith("application/json")) {
    throw new HttpError(415, "Use application/json.");
  }
  const reader = request.iterator({ destroyOnReturn: false });
  const chunks = [];
  let size = 0;
  for await (const chunk of reader) {
    size += chunk.length;
    if (size > limit) {
      request.resume();
      throw new HttpError(413, "Request is too large.");
    }
    chunks.push(chunk);
  }
  try {
    return JSON.parse(Buffer.concat(chunks).toString("utf8"));
  } catch {
    throw new HttpError(400, "Invalid JSON.");
  }
}

async function callSupabaseRpc({
  base,
  publishableKey,
  fetchImpl,
  endpoint,
  authorization,
  payload,
  expectList = false,
}) {
  const upstream = await fetchImpl(new URL(`/rest/v1/rpc/${endpoint}`, base), {
    method: "POST",
    headers: {
      apikey: publishableKey,
      ...(authorization ? { Authorization: authorization } : {}),
      "Content-Type": "application/json",
    },
    body: JSON.stringify(payload),
    signal: AbortSignal.timeout(12_000),
  });
  const data = await upstream.json().catch(() => null);
  if (!upstream.ok) {
    if (data?.code === "PGRST202") throw new HttpError(503, "The exam database is awaiting setup.");
    if (
      data?.code === "PT400" &&
      data.message === "Unknown action." &&
      endpoint === "jkj_portal" &&
      examAccessActions.has(payload.action)
    ) {
      throw new HttpError(
        503,
        "Run common-exam-code-upgrade.sql in Supabase to enable common exam codes.",
      );
    }
    if (
      data?.code === `PT${upstream.status}` &&
      upstream.status >= 400 &&
      upstream.status < 500 &&
      typeof data.message === "string"
    ) {
      throw new HttpError(upstream.status, data.message);
    }
    if (upstream.status === 401)
      throw new HttpError(401, "Your session has expired. Sign in again.");
    if (upstream.status === 403) {
      throw new HttpError(
        403,
        endpoint === "jkj_employee_portal"
          ? "Employee access is unavailable."
          : "Administrator access is required.",
      );
    }
    if (upstream.status === 429) {
      throw new HttpError(429, "Too many requests. Wait a moment and try again.");
    }
    throw new HttpError(
      upstream.status >= 500 ? 503 : 502,
      "Supabase could not complete this request.",
    );
  }
  if (!data || typeof data !== "object" || Array.isArray(data) !== expectList) {
    throw new HttpError(502, "Supabase returned an invalid assessment response.");
  }
  return data;
}

async function buildAdminReport({
  base,
  publishableKey,
  fetchImpl,
  authorization,
  employeeDetails,
  filters = {},
  includeAnswers = false,
}) {
  const overview = await callSupabaseRpc({
    base,
    publishableKey,
    fetchImpl,
    endpoint: "jkj_portal",
    authorization,
    payload: { action: "admin.overview", payload: {} },
  });

  const allEmployees = enrichEmployees(
    Array.isArray(overview.employees) ? overview.employees : [],
    employeeDetails,
  );
  const filtered = filterEmployees(allEmployees, filters);
  const totalQuestions = Array.isArray(overview.questions) ? overview.questions.length : 0;

  const finishedRows = filtered.filter(
    (entry) => entry.attemptId && ["submitted", "expired", "not_submitted"].includes(entry.status),
  );

  const reviewByAttemptId = new Map();
  await runInBatches(finishedRows, 8, async (entry) => {
    try {
      const review = await callSupabaseRpc({
        base,
        publishableKey,
        fetchImpl,
        endpoint: "jkj_portal",
        authorization,
        payload: { action: "admin.review", payload: { id: entry.attemptId } },
      });
      reviewByAttemptId.set(entry.attemptId, review);
    } catch {
      // Keep report resilient even if a single attempt review fails.
    }
  });

  const enrichedRows = filtered.map((entry) => {
    const review = entry.attemptId ? reviewByAttemptId.get(entry.attemptId) : undefined;
    const answeredCount = review ? Object.keys(review.answers ?? {}).length : null;
    const rowTotalQuestions = review?.questions?.length ?? totalQuestions;
    return {
      ...entry,
      answeredCount,
      totalQuestions: rowTotalQuestions,
      submittedAt: review?.submittedAt ?? null,
      deadline: review?.deadline ?? null,
      ...(includeAnswers && review ? { review } : {}),
    };
  });

  const { summary, departments, departmentNames } = computeSummaryAndDepartments(enrichedRows);

  return {
    generatedAt: new Date().toISOString(),
    durationMinutes: overview.durationMinutes,
    totalQuestions,
    filters: {
      department: filters.department ?? "all",
      status: filters.status ?? "all",
      search: filters.search ?? "",
    },
    summary,
    departments,
    departmentNames,
    employees: enrichedRows,
  };
}

export function createApp({
  supabaseUrl,
  publishableKey,
  storageSecretKey,
  geminiApiKey,
  geminiModel,
  lovableGatewayKey,
  enableEvaluationWorker = false,
  origins,
  employeeDetails = {},
  fetchImpl = fetch,
}) {
  const base = new URL(supabaseUrl);
  if (base.protocol !== "https:" || !publishableKey?.startsWith("sb_publishable_")) {
    throw new Error("Configure an HTTPS SUPABASE_URL and a SUPABASE_PUBLISHABLE_KEY.");
  }
  const configuredStorageKey = storageSecretKey?.trim();
  const configuredGeminiKey = geminiApiKey?.trim();
  const configuredGatewayKey = lovableGatewayKey?.trim();
  const aiConfigured = Boolean(configuredGeminiKey || configuredGatewayKey);
  const evaluate = createWrittenEvaluation({
    base,
    storageKey: configuredStorageKey,
    geminiKey: configuredGeminiKey,
    geminiModel,
    gatewayKey: configuredGatewayKey,
    fetchImpl,
    HttpError,
    runInBatches,
  });
  const stopWorker = enableEvaluationWorker && configuredStorageKey && aiConfigured
    ? startEvaluationWorker({ base, storageKey: configuredStorageKey, fetchImpl, evaluate, callSupabaseRpc })
    : undefined;
  let storageCheck;
  let activePhotoUploads = 0;
  const waitingPhotoUploads = [];
  const loginBuckets = new Map();
  const RATE_WINDOW_MS = 15 * 60 * 1000;
  const MAX_FAILS_PER_CLIENT_ID = 6;
  const MAX_FAILS_PER_IP = 250;

  function getClientIp(request) {
    const forwarded = request.headers["x-forwarded-for"];
    if (typeof forwarded === "string" && forwarded.trim()) {
      return forwarded.split(",")[0].trim();
    }
    return request.socket?.remoteAddress ?? "unknown";
  }

  function checkRateLimit(key, maxCount, now) {
    const entry = loginBuckets.get(key);
    if (!entry) return;
    if (now - entry.windowStart >= RATE_WINDOW_MS) {
      loginBuckets.delete(key);
      return;
    }
    if (entry.count >= maxCount) {
      throw new HttpError(
        429,
        "Too many failed login attempts. Please wait 15 minutes and try again.",
      );
    }
  }

  function recordFailure(key, now) {
    const entry = loginBuckets.get(key);
    if (!entry || now - entry.windowStart >= RATE_WINDOW_MS) {
      loginBuckets.set(key, { windowStart: now, count: 1 });
      return;
    }
    entry.count += 1;
  }

  function writtenStorageStatus() {
    if (!configuredStorageKey?.startsWith("sb_secret_")) return Promise.resolve("missing_key");
    const now = Date.now();
    if (storageCheck && now < storageCheck.expiresAt) return storageCheck.result;
    const result = (async () => {
      try {
        const response = await fetchImpl(new URL(`/storage/v1/bucket/${photoBucket}`, base), {
          headers: { apikey: configuredStorageKey },
          signal: AbortSignal.timeout(5_000),
        });
        if (response.status === 401 || response.status === 403) return "invalid_key";
        const bucket = await response.json().catch(() => null);
        if (
          response.status === 404 ||
          bucket?.statusCode === "404" ||
          bucket?.code === "NoSuchBucket"
        ) {
          return "missing_bucket";
        }
        if (!response.ok || typeof bucket?.public !== "boolean") return "unavailable";
        return bucket.public ? "public_bucket" : "ready";
      } catch {
        return "unavailable";
      }
    })();
    storageCheck = { expiresAt: now + 15_000, result };
    return result;
  }

  async function storageRequest(path, body, contentType) {
    if ((await writtenStorageStatus()) !== "ready") {
      throw new HttpError(503, "Private answer photo storage is unavailable.");
    }
    return fetchImpl(new URL(`/storage/v1/object/${path}`, base), {
      method: "POST",
      headers: { apikey: configuredStorageKey, "Content-Type": contentType },
      body,
      signal: AbortSignal.timeout(12_000),
    });
  }

  async function uploadWrittenPhoto(payload, token) {
    if (
      !Number.isInteger(payload?.questionIndex) ||
      payload.questionIndex < 0 ||
      payload.questionIndex > 2_147_483_647 ||
      typeof payload.photo !== "string" ||
      payload.photo.length > maxPhotoBase64 ||
      !/^[A-Za-z0-9+/]+={0,2}$/.test(payload.photo)
    ) {
      throw new HttpError(400, "Choose a valid question and JPEG answer photo.");
    }
    const photo = Buffer.from(payload.photo, "base64");
    if (photo.length > maxPhotoBytes) throw new HttpError(413, "Answer photo is too large.");
    if (
      photo.length < 5 ||
      photo[0] !== 0xff ||
      photo[1] !== 0xd8 ||
      photo[2] !== 0xff ||
      photo.at(-2) !== 0xff ||
      photo.at(-1) !== 0xd9
    ) {
      throw new HttpError(400, "Choose a JPEG answer photo.");
    }

    const call = (action) =>
      callSupabaseRpc({
        base,
        publishableKey,
        fetchImpl,
        endpoint: "jkj_employee_portal",
        payload: {
          action,
          payload: { questionIndex: payload.questionIndex },
          session_token: token,
        },
      });
    const { path, saved } = await call("exam.writtenUploadSlot");
    if (
      !/^[0-9a-f-]{36}\/[0-9]+\.jpg$/.test(path ?? "") ||
      !path.endsWith(`/${payload.questionIndex}.jpg`)
    ) {
      throw new HttpError(502, "No upload location was returned for this question.");
    }
    if (!saved) {
      const upload = await storageRequest(`${photoBucket}/${path}`, photo, "image/jpeg");
      if (!upload.ok && upload.status !== 409) {
        const error = await upload.json().catch(() => null);
        const duplicate =
          upload.status === 400 &&
          (error?.code === "ResourceAlreadyExists" || error?.error === "Duplicate");
        if (!duplicate) throw new HttpError(503, "Could not upload the answer photo. Try again.");
      }
    }
    return call("exam.writtenSave");
  }

  async function handleWrittenPhoto(request, response, send, token) {
    if (activePhotoUploads < 16) {
      activePhotoUploads++;
    } else {
      if (waitingPhotoUploads.length >= 128) {
        request.resume();
        throw new HttpError(429, "Photo uploads are busy. Try again in a moment.");
      }
      await new Promise((resolve) => waitingPhotoUploads.push(resolve));
    }
    try {
      if (response.destroyed) return;
      const body = await readJson(request, maxPhotoBase64 + 1024);
      if (body?.action !== "exam.writtenUpload")
        throw new HttpError(400, "Invalid upload request.");
      const data = await uploadWrittenPhoto(body.payload, token);
      if (data.attempt) delete data.attempt.questions;
      send(200, data);
    } finally {
      const next = waitingPhotoUploads.shift();
      if (next) next();
      else activePhotoUploads--;
    }
  }

  async function getWrittenPhotoLinks(answers) {
    return runInBatches(answers, 8, async ({ question, path }) => {
      if (!path) return { question, url: null };
      const result = await storageRequest(
        `sign/${photoBucket}/${path}`,
        JSON.stringify({ expiresIn: 300 }),
        "application/json",
      );
      if (!result.ok) throw new HttpError(503, "Could not open answer photos. Try again.");
      const { signedURL } = await result.json();
      if (typeof signedURL !== "string" || !signedURL.startsWith(`/object/sign/${photoBucket}/`)) {
        throw new HttpError(502, "No answer photo link was returned.");
      }
      return { question, url: new URL(`/storage/v1${signedURL}`, base).href };
    });
  }

  const server = createServer(async (request, response) => {
    const origin = request.headers.origin;
    response.setHeader("Vary", "Origin");
    response.setHeader("Cache-Control", "no-store");
    response.setHeader("X-Content-Type-Options", "nosniff");
    if (origin && origins.includes(origin)) {
      response.setHeader("Access-Control-Allow-Origin", origin);
      response.setHeader("Access-Control-Expose-Headers", "Content-Disposition");
    }
    const send = (status, body) => {
      response.writeHead(status, { "Content-Type": "application/json; charset=utf-8" });
      response.end(JSON.stringify(body));
    };
    try {
      if (origin && !origins.includes(origin)) throw new HttpError(403, "Origin is not allowed.");
      if (request.method === "OPTIONS" && paths.has(request.url)) {
        response
          .writeHead(204, {
            "Access-Control-Allow-Methods": "POST, OPTIONS",
            "Access-Control-Allow-Headers": "Authorization, Content-Type",
            "Access-Control-Max-Age": "600",
            "Access-Control-Expose-Headers": "Content-Disposition",
          })
          .end();
        return;
      }
      if (request.method === "GET" && request.url === "/ready") {
        send(200, { ok: true });
        return;
      }
      if (request.method === "GET" && request.url === "/health") {
        const upstream = await fetchImpl(new URL("/auth/v1/health", base), {
          headers: { apikey: publishableKey },
          signal: AbortSignal.timeout(8_000),
        });
        if (!upstream.ok) throw new HttpError(503, "Supabase is unavailable.");
        send(200, { ok: true, supabaseAuth: "reachable" });
        return;
      }
      if (request.method !== "POST" || !paths.has(request.url)) {
        throw new HttpError(404, "Endpoint not found.");
      }

      const authorization = request.headers.authorization;
      const writtenPhoto = request.url === writtenPhotoPath;
      const employee = request.url === "/api/employee" || writtenPhoto;
      const pdfReport = request.url === "/api/reports/pdf";

      if (
        !employee &&
        (!authorization ||
          !/^Bearer [A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/.test(authorization))
      ) {
        throw new HttpError(401, "Sign in to continue.");
      }

      if (writtenPhoto) {
        const token = authorization?.match(/^Bearer ([a-f0-9]{64})$/)?.[1];
        if (!token) throw new HttpError(401, "Sign in to continue.");
        await handleWrittenPhoto(request, response, send, token);
        return;
      }
      if (request.url === evaluationPath) {
        await callSupabaseRpc({ base, publishableKey, fetchImpl, authorization,
          endpoint: "jkj_admin_written", payload: { action: "admin.writtenSettings", payload: {} } });
        const body = await readJson(request, 13_000_000);
        if (!evaluationActions.has(body?.action) || !body.payload || typeof body.payload !== "object") {
          throw new HttpError(400, "Invalid evaluation request.");
        }
        if (body.action === "admin.writtenEvaluation") {
          const { operation, ...input } = body.payload;
          if (operation === "pdf") {
            await callSupabaseRpc({ base, publishableKey, fetchImpl, authorization, endpoint: "jkj_portal",
              payload: { action: "admin.overview", payload: {} } });
            if (!Array.isArray(input.header) || input.header.length < 1 || input.header.length > 14 ||
              !Array.isArray(input.rows) || input.rows.length > 500 ||
              ![input.header, ...input.rows].every((row) => Array.isArray(row) && row.length === input.header.length &&
                row.every((cell) => typeof cell === "number" || (typeof cell === "string" && cell.length <= 500))) ||
              typeof input.title !== "string" || input.title.length > 100)
              throw new HttpError(400, "Invalid results export.");
            send(200, { pdf: await scorePdf(input) });
            return;
          }
          if (operation === "queue" && (!aiConfigured || !configuredStorageKey)) {
            throw new HttpError(503, "The written evaluation worker needs GEMINI_API_KEY and private storage keys.");
          }
          const result = await callSupabaseRpc({ base, publishableKey, fetchImpl, authorization,
            endpoint: "jkj_admin_evaluation", payload: { action: operation, payload: input }, expectList: operation === "list" });
          if (operation === "list") {
            const legacy = await evaluate("admin.listWrittenEvaluations", {});
            send(200, { evaluations: result, aiAvailable: aiConfigured, legacy: legacy.reviews });
          } else {
            send(200, result);
          }
          return;
        }
        const listing = body.action === "admin.listWrittenEvaluations";
        if (!listing && (typeof body.payload.id !== "string" || body.payload.id.length !== 36))
          throw new HttpError(400, "Select a valid attempt.");
        await callSupabaseRpc({
          base, publishableKey, fetchImpl, authorization,
          endpoint: listing ? "jkj_portal" : "jkj_admin_written",
          payload: listing
            ? { action: "admin.overview", payload: {} }
            : { action: "admin.writtenReview", payload: { id: body.payload.id } },
        });
        send(200, await evaluate(body.action, body.payload));
        return;
      }
      const writtenImport = request.url === writtenImportPath;
      const body = await readJson(request, writtenImport ? 1_048_576 : undefined);
      if (writtenImport && body?.action !== "admin.importWrittenQuestions") {
        throw new HttpError(400, "Invalid written question import request.");
      }

      if (pdfReport) {
        const type = body?.type === "individual" ? "individual" : "summary";
        if (type === "individual") {
          const attemptId = typeof body?.attemptId === "string" ? body.attemptId.trim() : "";
          if (!attemptId) {
            throw new HttpError(400, "Select a submitted attempt to export.");
          }
          const [overview, review] = await Promise.all([
            callSupabaseRpc({
              base,
              publishableKey,
              fetchImpl,
              endpoint: "jkj_portal",
              authorization,
              payload: { action: "admin.overview", payload: {} },
            }),
            callSupabaseRpc({
              base,
              publishableKey,
              fetchImpl,
              endpoint: "jkj_portal",
              authorization,
              payload: { action: "admin.review", payload: { id: attemptId } },
            }),
          ]);
          const enriched = enrichEmployees(
            Array.isArray(overview.employees) ? overview.employees : [],
            employeeDetails,
          );
          const matchedEmployee = enriched.find((item) => item.attemptId === attemptId) ?? null;
          const pdfBuffer = await generateIndividualPdf({
            employee: matchedEmployee,
            review,
            generatedAt: new Date().toISOString(),
          });
          const slug = (review.employee || "candidate")
            .toLowerCase()
            .replace(/[^a-z0-9]+/g, "-")
            .replace(/^-|-$/g, "");
          response.writeHead(200, {
            "Content-Type": "application/pdf",
            "Content-Disposition": `attachment; filename="assessment-${slug || "candidate"}.pdf"`,
            "Content-Length": String(pdfBuffer.length),
          });
          response.end(pdfBuffer);
          return;
        }

        const report = await buildAdminReport({
          base,
          publishableKey,
          fetchImpl,
          authorization,
          employeeDetails,
          filters: {
            department: body?.department,
            status: body?.status,
            search: body?.search,
          },
          includeAnswers: false,
        });
        const pdfBuffer = await generateSummaryPdf(report);
        const deptSlug =
          body?.department && body.department !== "all"
            ? `-${String(body.department)
                .toLowerCase()
                .replace(/[^a-z0-9]+/g, "-")
                .replace(/^-|-$/g, "")}`
            : "";
        response.writeHead(200, {
          "Content-Type": "application/pdf",
          "Content-Disposition": `attachment; filename="assessment-report${deptSlug}.pdf"`,
          "Content-Length": String(pdfBuffer.length),
        });
        response.end(pdfBuffer);
        return;
      }

      if (
        !body ||
        !(employee
          ? employeeActions.has(body.action)
          : actions.has(body.action) || writtenAdminActions.has(body.action)) ||
        !body.payload ||
        typeof body.payload !== "object" ||
        Array.isArray(body.payload)
      ) {
        throw new HttpError(400, "Invalid portal request.");
      }

      if (!employee && body.action === "admin.report") {
        const report = await buildAdminReport({
          base,
          publishableKey,
          fetchImpl,
          authorization,
          employeeDetails,
          filters: body.payload,
          includeAnswers: Boolean(body.payload.includeAnswers),
        });
        send(200, report);
        return;
      }

      const token = authorization?.match(/^Bearer ([a-f0-9]{64})$/)?.[1];
      if (employee && body.action !== "exam.login" && !token) {
        throw new HttpError(401, "Sign in to continue.");
      }

      const now = Date.now();
      const clientIp = getClientIp(request);
      const loginEmpCode =
        employee && body.action === "exam.login"
          ? String(body.payload.employeeCode ?? body.payload.code ?? "")
              .trim()
              .toUpperCase()
          : "";
      const clientEmpRateKey = loginEmpCode ? `ipemp:${clientIp}:${loginEmpCode}` : "";
      const clientIpRateKey = `ip:${clientIp}`;

      if (employee && body.action === "exam.login") {
        checkRateLimit(clientIpRateKey, MAX_FAILS_PER_IP, now);
        if (clientEmpRateKey) {
          checkRateLimit(clientEmpRateKey, MAX_FAILS_PER_CLIENT_ID, now);
        }
      }

      let rpcAction = body.action;
      let rpcPayload = body.payload;
      let generatedCode = null;
      if (
        !employee &&
        (body.action === "admin.generateExamCode" || body.action === "admin.regenerateExamCode")
      ) {
        generatedCode = generateCommonExamCode();
        rpcAction = "admin.setExamCode";
        rpcPayload = { ...body.payload, examCode: generatedCode };
      }

      const writtenAdmin = !employee && writtenAdminActions.has(rpcAction);
      if (
        rpcAction === "admin.saveWrittenSettings" &&
        rpcPayload.enabled === true &&
        (await writtenStorageStatus()) !== "ready"
      ) {
        throw new HttpError(
          503,
          "Private answer photo storage is unavailable. Recheck storage in Exam settings before enabling Section B.",
        );
      }
      const endpoint = employee
        ? "jkj_employee_portal"
        : writtenAdmin
          ? "jkj_admin_written"
          : "jkj_portal";
      const payload = employee
        ? { action: rpcAction, payload: rpcPayload, session_token: token ?? null }
        : { action: rpcAction, payload: rpcPayload };

      if (employee && rpcAction === "exam.start" && (await writtenStorageStatus()) !== "ready") {
        const preview = await callSupabaseRpc({
          base,
          publishableKey,
          fetchImpl,
          endpoint,
          payload: { ...payload, action: "exam.status", payload: {} },
        });
        if (
          !preview.attempt &&
          (preview.sectionAEnabled === false ||
            preview.writtenDurationMinutes ||
            preview.writtenQuestionCount)
        ) {
          throw new HttpError(
            503,
            "Photo storage is unavailable. The exam timer has not started. Try again or contact HR.",
          );
        }
        payload.payload = { ...rpcPayload, photoStorageUnavailable: true };
      }

      const data = await callSupabaseRpc({
        base,
        publishableKey,
        fetchImpl,
        endpoint,
        authorization: !employee ? authorization : undefined,
        payload,
      });

      if (employee && body.action === "exam.login") {
        if (data.ok === false && typeof data.status === "number") {
          if (data.status === 401 || data.status === 403 || data.status === 429) {
            recordFailure(clientIpRateKey, now);
            if (clientEmpRateKey && data.status === 401) {
              recordFailure(clientEmpRateKey, now);
            }
          }
          throw new HttpError(
            data.status,
            data.error || "Invalid Employee ID or Common Exam Code.",
          );
        }
        if (!data.token) {
          recordFailure(clientIpRateKey, now);
          if (clientEmpRateKey) recordFailure(clientEmpRateKey, now);
          throw new HttpError(
            401,
            "Invalid Employee ID or Common Exam Code. Check your details and try again.",
          );
        }
        if (clientEmpRateKey) loginBuckets.delete(clientEmpRateKey);
      }

      if (writtenAdmin) {
        if (rpcAction === "admin.writtenReview") {
          send(200, await getWrittenPhotoLinks(data.answers));
        } else {
          const storageStatus = await writtenStorageStatus();
          send(200, { ...data, storageStatus, uploadsReady: storageStatus === "ready" });
        }
        return;
      }

      if (generatedCode) {
        if (!Number.isInteger(data.examCodeVersion)) {
          throw new HttpError(502, "Supabase did not confirm that the exam code was saved.");
        }
        data.generatedCode = generatedCode;
      }

      if (!employee && body.action === "admin.overview" && Array.isArray(data.employees)) {
        data.employees = enrichEmployees(data.employees, employeeDetails);
        const { summary, departments, departmentNames } = computeSummaryAndDepartments(
          data.employees,
        );
        data.summary = summary;
        data.departments = departments;
        data.departmentNames = departmentNames;
      }
      if (
        employee &&
        body.payload.compact === true &&
        data.attempt &&
        ["exam.answer", "exam.flag", "exam.submit", "exam.writtenSubmit"].includes(body.action)
      ) {
        delete data.attempt.questions;
      }
      send(200, data);
    } catch (error) {
      if (error instanceof HttpError) send(error.status, { error: error.message });
      else send(503, { error: "The assessment service is temporarily unavailable." });
    }
  });
  if (stopWorker) server.once("close", stopWorker);
  return server;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  let employeeDetails = {};
  try {
    employeeDetails = JSON.parse(
      readFileSync(new URL("./employee-details.local.json", import.meta.url), "utf8"),
    );
  } catch (error) {
    if (error.code !== "ENOENT") throw error;
  }
  const origins = (process.env.FRONTEND_ORIGINS ?? "http://localhost:8082,http://127.0.0.1:8082")
    .split(",")
    .map((origin) => origin.trim());
  if (process.env.RENDER_EXTERNAL_HOSTNAME === "jkj-backend.onrender.com") {
    origins.push("https://jkj-exam.vercel.app");
  }
  const server = createApp({
    employeeDetails,
    supabaseUrl: process.env.SUPABASE_URL,
    publishableKey: process.env.SUPABASE_PUBLISHABLE_KEY,
    storageSecretKey: process.env.SUPABASE_SECRET_KEY,
    geminiApiKey: process.env.GEMINI_API_KEY,
    geminiModel: process.env.GEMINI_MODEL,
    lovableGatewayKey: process.env.LOVABLE_API_KEY,
    enableEvaluationWorker: true,
    origins,
  });
  const port = Number(process.env.PORT ?? 8083);
  server.listen(port, process.env.HOST ?? "127.0.0.1", () => {
    console.log(`Assessment API listening on port ${port}`);
  });
}
