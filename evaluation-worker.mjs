import PDFDocument from "pdfkit";

export function startEvaluationWorker({ base, storageKey, fetchImpl, evaluate, callSupabaseRpc }) {
  let running = false;
  const rpc = (action, payload = {}) => callSupabaseRpc({
    base, publishableKey: storageKey, fetchImpl,
    endpoint: "jkj_worker_evaluation", payload: { action, payload },
  });
  async function processNext() {
    if (running) return;
    running = true;
    try {
      const job = await rpc("claim");
      if (!job.attempt_id) return;
      const scope = { id: job.attempt_id, token: job.job_token };
      try {
        const photos = job.evidence.source === "imported" ? job.evidence.photos :
          await Promise.all(job.evidence.pages.map(async ({ path }) => {
            if (!new RegExp(`^${job.attempt_id}/[0-9]+\\.jpg$`).test(path))
              throw new Error("A stored page was not associated with this attempt.");
            const response = await fetchImpl(new URL(`/storage/v1/object/jkj-written-answers/${path}`, base), {
              headers: { apikey: storageKey }, signal: AbortSignal.timeout(15_000),
            });
            if (!response.ok) throw new Error("A stored answer sheet page is unavailable.");
            return Buffer.from(await response.arrayBuffer()).toString("base64");
          }));
        const { answers } = await evaluate("admin.suggestWrittenEvaluation", { id: scope.id, photos, prompts: job.prompts });
        await rpc("finish", { ...scope, questions: answers.map((answer) => ({
          ...answer, suggestedMark: answer.mark, reason: answer.remark,
          reviewStatus: answer.mark === null ? "needs_review" : "provisional",
        })) });
      } catch (error) {
        await rpc("fail", { ...scope, error: error instanceof Error ? error.message : "Evaluation failed." });
      }
    } catch (error) {
      if (error?.status !== 503) console.error("Written evaluation worker could not access its queue.");
    } finally {
      running = false;
    }
  }
  const timer = setInterval(() => void processNext(), 2500);
  timer.unref();
  return () => clearInterval(timer);
}

export function scorePdf({ title, header, rows }) {
  return new Promise((resolve, reject) => {
    const doc = new PDFDocument({ margin: 36, layout: "landscape", size: "A4" });
    const chunks = [];
    doc.on("data", (chunk) => chunks.push(chunk));
    doc.on("end", () => resolve(Buffer.concat(chunks).toString("base64")));
    doc.on("error", reject);
    doc.fillColor("#2C365A").font("Helvetica-Bold").fontSize(16).text(title);
    doc.moveDown();
    const width = (doc.page.width - 72) / header.length;
    function writeRow(cells, bold) {
      doc.font(bold ? "Helvetica-Bold" : "Helvetica").fontSize(8);
      const height = Math.max(...cells.map((cell) => doc.heightOfString(String(cell), { width: width - 6 }))) + 9;
      if (doc.y + height > doc.page.height - 50) {
        doc.addPage();
        if (!bold) writeRow(header, true);
      }
      const y = doc.y;
      cells.forEach((cell, index) => doc.text(String(cell), 36 + index * width, y, { width: width - 6 }));
      doc.y = y + height;
    }
    writeRow(header, true);
    rows.forEach((row) => writeRow(row, false));
    doc.end();
  });
}
