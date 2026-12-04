import PDFDocument from "pdfkit";

const COLORS = {
  ocean: "#2C365A",
  oceanDeep: "#192038",
  cream: "#EEE8DF",
  creamSoft: "#FAF7F2",
  beige: "#C4BCB0",
  muted: "#5B637A",
  white: "#FFFFFF",
  submittedBg: "#2C365A",
  submittedFg: "#EEE8DF",
  inProgressBg: "#E4E8F3",
  inProgressFg: "#2C365A",
  expiredBg: "#E8DEC9",
  expiredFg: "#564324",
  notStartedBg: "#EEE8DF",
  notStartedFg: "#5B637A",
};

const STATUS_LABELS = {
  submitted: "Submitted",
  in_progress: "In progress",
  expired: "Time expired",
  not_submitted: "Not submitted",
  not_started: "Not started",
};

const STATUS_BADGE = {
  submitted: { bg: COLORS.submittedBg, fg: COLORS.submittedFg },
  in_progress: { bg: COLORS.inProgressBg, fg: COLORS.inProgressFg },
  expired: { bg: COLORS.expiredBg, fg: COLORS.expiredFg },
  not_submitted: { bg: "#FDE8EA", fg: "#881337" },
  not_started: { bg: COLORS.notStartedBg, fg: COLORS.notStartedFg },
};

const LETTERS = ["A", "B", "C", "D"];

function formatDate(value) {
  if (!value) return "—";
  const parsed = new Date(value.includes("T") ? value : `${value}T00:00:00Z`);
  if (Number.isNaN(parsed.getTime())) return String(value);
  return new Intl.DateTimeFormat("en-IN", {
    day: "2-digit",
    month: "short",
    year: "numeric",
    timeZone: "Asia/Kolkata",
  }).format(parsed);
}

function formatDateTime(value) {
  if (!value) return "—";
  const parsed = new Date(value);
  if (Number.isNaN(parsed.getTime())) return String(value);
  return new Intl.DateTimeFormat("en-IN", {
    day: "2-digit",
    month: "short",
    year: "numeric",
    hour: "2-digit",
    minute: "2-digit",
    timeZone: "Asia/Kolkata",
  }).format(parsed);
}

export function enrichEmployees(employees, employeeDetails) {
  return employees.map((entry) => {
    const details =
      entry.code && Object.hasOwn(employeeDetails, entry.code) ? employeeDetails[entry.code] : {};
    return {
      ...entry,
      department: entry.department ?? details.department ?? null,
      joinedOn: entry.joinedOn ?? details.joinedOn ?? null,
      branch: entry.branch ?? details.branch ?? null,
      designation: entry.designation ?? details.designation ?? null,
    };
  });
}

export function computeSummaryAndDepartments(employees) {
  const summary = {
    total: employees.length,
    submitted: 0,
    inProgress: 0,
    expired: 0,
    notStarted: 0,
    finished: 0,
    completionRate: 0,
  };
  const deptMap = new Map();

  for (const emp of employees) {
    if (emp.status === "submitted") summary.submitted++;
    else if (emp.status === "in_progress") summary.inProgress++;
    else if (emp.status === "expired") summary.expired++;
    else if (emp.status === "not_started") summary.notStarted++;

    const dept = emp.department?.trim() || "Unassigned";
    const entry = deptMap.get(dept) ?? {
      department: dept,
      total: 0,
      submitted: 0,
      inProgress: 0,
      expired: 0,
      notStarted: 0,
      finished: 0,
      completionRate: 0,
      answeredSum: 0,
      reviewedCount: 0,
    };
    entry.total++;
    if (emp.status === "submitted") entry.submitted++;
    else if (emp.status === "in_progress") entry.inProgress++;
    else if (emp.status === "expired") entry.expired++;
    else if (emp.status === "not_started") entry.notStarted++;

    if (emp.status === "submitted" || emp.status === "expired") {
      entry.finished++;
    }
    if (typeof emp.answeredCount === "number") {
      entry.answeredSum += emp.answeredCount;
      entry.reviewedCount++;
    }
    deptMap.set(dept, entry);
  }

  summary.finished = summary.submitted + summary.expired;
  summary.completionRate = summary.total ? Math.round((summary.finished / summary.total) * 100) : 0;

  const departments = Array.from(deptMap.values())
    .map(({ answeredSum, reviewedCount, ...dept }) => ({
      ...dept,
      completionRate: dept.total ? Math.round((dept.finished / dept.total) * 100) : 0,
      averageAnswered: reviewedCount ? Math.round((answeredSum / reviewedCount) * 10) / 10 : null,
    }))
    .sort((a, b) => b.total - a.total || a.department.localeCompare(b.department));

  const departmentNames = Array.from(
    new Set(employees.map((e) => e.department?.trim()).filter(Boolean)),
  ).sort((a, b) => a.localeCompare(b));

  return { summary, departments, departmentNames };
}

export function filterEmployees(employees, filters = {}) {
  const deptFilter = typeof filters.department === "string" ? filters.department.trim() : "all";
  const statusFilter = typeof filters.status === "string" ? filters.status.trim() : "all";
  const search = typeof filters.search === "string" ? filters.search.trim().toLocaleLowerCase() : "";

  return employees.filter((emp) => {
    const matchesStatus = !statusFilter || statusFilter === "all" || emp.status === statusFilter;
    const empDept = emp.department?.trim() || "Unassigned";
    const matchesDept =
      !deptFilter ||
      deptFilter === "all" ||
      empDept.toLocaleLowerCase() === deptFilter.toLocaleLowerCase();
    const matchesSearch =
      !search ||
      emp.name?.toLocaleLowerCase().includes(search) ||
      emp.code?.toLocaleLowerCase().includes(search) ||
      emp.department?.toLocaleLowerCase().includes(search) ||
      emp.branch?.toLocaleLowerCase().includes(search);
    return matchesStatus && matchesDept && matchesSearch;
  });
}

export async function runInBatches(items, batchSize, worker) {
  const results = [];
  for (let i = 0; i < items.length; i += batchSize) {
    const slice = items.slice(i, i + batchSize);
    const settled = await Promise.all(slice.map(worker));
    results.push(...settled);
  }
  return results;
}

function collectPdfBuffer(buildFn) {
  return new Promise((resolve, reject) => {
    const doc = new PDFDocument({
      size: "A4",
      margin: 40,
      bufferPages: true,
      info: {
        Title: "Staff Assessment Report",
        Author: "Staff Assessment System",
      },
    });
    const chunks = [];
    doc.on("data", (chunk) => chunks.push(chunk));
    doc.on("end", () => resolve(Buffer.concat(chunks)));
    doc.on("error", reject);
    buildFn(doc);
    doc.end();
  });
}

function drawFooter(doc) {
  const range = doc.bufferedPageRange();
  for (let i = range.start; i < range.start + range.count; i++) {
    doc.switchToPage(i);
    const y = doc.page.height - 28;
    doc
      .save()
      .strokeColor(COLORS.beige)
      .lineWidth(0.75)
      .moveTo(40, y - 6)
      .lineTo(doc.page.width - 40, y - 6)
      .stroke()
      .font("Helvetica")
      .fontSize(8)
      .fillColor(COLORS.muted)
      .text("Staff Assessment Report · Confidential", 40, y, { width: 300, align: "left" })
      .text(`Page ${i + 1} of ${range.count}`, doc.page.width - 140, y, {
        width: 100,
        align: "right",
      })
      .restore();
  }
}

function drawSummaryTableHeader(doc, y, columns) {
  doc.rect(40, y, doc.page.width - 80, 22).fill(COLORS.ocean);
  doc.font("Helvetica-Bold").fontSize(8).fillColor(COLORS.cream);
  let x = 46;
  for (const col of columns) {
    doc.text(col.label, x, y + 7, { width: col.width - 6, align: col.align ?? "left" });
    x += col.width;
  }
  return y + 22;
}

export async function generateSummaryPdf(report) {
  return collectPdfBuffer((doc) => {
    const pageWidth = doc.page.width - 80;
    const filtersLabel = [
      `Department: ${report.filters?.department && report.filters.department !== "all" ? report.filters.department : "All"}`,
      `Status: ${report.filters?.status && report.filters.status !== "all" ? (STATUS_LABELS[report.filters.status] ?? report.filters.status) : "All"}`,
      report.filters?.search ? `Search: "${report.filters.search}"` : null,
    ]
      .filter(Boolean)
      .join("   |   ");

    // Top Deep Ocean Banner
    doc.roundedRect(40, 36, pageWidth, 74, 8).fill(COLORS.ocean);
    doc
      .font("Helvetica-Bold")
      .fontSize(18)
      .fillColor(COLORS.cream)
      .text("Staff Assessment Report", 56, 50);
    doc
      .font("Helvetica")
      .fontSize(9)
      .fillColor(COLORS.beige)
      .text(`Generated: ${formatDateTime(report.generatedAt)}`, 56, 74)
      .text(filtersLabel, 56, 88, { width: pageWidth - 32 });

    // KPI Grid
    let y = 124;
    const cards = [
      { label: "Total Staff", value: String(report.summary.total) },
      { label: "Submitted", value: String(report.summary.submitted) },
      { label: "In Progress", value: String(report.summary.inProgress) },
      { label: "Expired", value: String(report.summary.expired) },
      { label: "Not Started", value: String(report.summary.notStarted) },
      { label: "Completion", value: `${report.summary.completionRate}%` },
    ];
    const gap = 8;
    const cardW = (pageWidth - gap * 5) / 6;
    cards.forEach((card, idx) => {
      const cx = 40 + idx * (cardW + gap);
      doc.roundedRect(cx, y, cardW, 48, 6).fillAndStroke(COLORS.creamSoft, COLORS.beige);
      doc
        .font("Helvetica")
        .fontSize(7.5)
        .fillColor(COLORS.muted)
        .text(card.label, cx + 6, y + 8, { width: cardW - 12 });
      doc
        .font("Helvetica-Bold")
        .fontSize(14)
        .fillColor(COLORS.oceanDeep)
        .text(card.value, cx + 6, y + 22, { width: cardW - 12 });
    });

    y += 64;

    // Department Breakdown Table
    if (report.departments.length > 0) {
      doc
        .font("Helvetica-Bold")
        .fontSize(11)
        .fillColor(COLORS.oceanDeep)
        .text("Department-Wise Summary", 40, y);
      y += 16;

      const deptCols = [
        { label: "Department", width: 155 },
        { label: "Total", width: 55, align: "right" },
        { label: "Submitted", width: 65, align: "right" },
        { label: "In Progress", width: 65, align: "right" },
        { label: "Expired", width: 55, align: "right" },
        { label: "Not Started", width: 65, align: "right" },
        { label: "Done %", width: pageWidth - 460, align: "right" },
      ];
      y = drawSummaryTableHeader(doc, y, deptCols);

      report.departments.forEach((dept, idx) => {
        if (y > doc.page.height - 70) {
          doc.addPage();
          y = 40;
          y = drawSummaryTableHeader(doc, y, deptCols);
        }
        if (idx % 2 === 1) {
          doc.rect(40, y, pageWidth, 19).fill(COLORS.creamSoft);
        }
        doc
          .strokeColor(COLORS.beige)
          .lineWidth(0.4)
          .moveTo(40, y + 19)
          .lineTo(40 + pageWidth, y + 19)
          .stroke();

        const values = [
          dept.department,
          String(dept.total),
          String(dept.submitted),
          String(dept.inProgress),
          String(dept.expired),
          String(dept.notStarted),
          `${dept.completionRate}%`,
        ];
        let x = 46;
        deptCols.forEach((col, cIdx) => {
          doc
            .font(cIdx === 0 ? "Helvetica-Bold" : "Helvetica")
            .fontSize(8)
            .fillColor(COLORS.oceanDeep)
            .text(values[cIdx], x, y + 5, {
              width: col.width - 6,
              align: col.align ?? "left",
              ellipsis: true,
              lineBreak: false,
            });
          x += col.width;
        });
        y += 19;
      });
      y += 18;
    }

    // Employee Roster Table
    if (y > doc.page.height - 100) {
      doc.addPage();
      y = 40;
    }
    doc
      .font("Helvetica-Bold")
      .fontSize(11)
      .fillColor(COLORS.oceanDeep)
      .text(`Employee Details (${report.employees.length})`, 40, y);
    y += 16;

    const empCols = [
      { label: "Employee Name", width: 145 },
      { label: "Code", width: 48 },
      { label: "Department", width: 92 },
      { label: "Joined", width: 65 },
      { label: "Status", width: 78 },
      { label: "Answered", width: pageWidth - 428, align: "right" },
    ];
    y = drawSummaryTableHeader(doc, y, empCols);

    report.employees.forEach((emp, idx) => {
      if (y > doc.page.height - 56) {
        doc.addPage();
        y = 40;
        y = drawSummaryTableHeader(doc, y, empCols);
      }
      if (idx % 2 === 1) {
        doc.rect(40, y, pageWidth, 20).fill(COLORS.creamSoft);
      }
      doc
        .strokeColor(COLORS.beige)
        .lineWidth(0.4)
        .moveTo(40, y + 20)
        .lineTo(40 + pageWidth, y + 20)
        .stroke();

      const answeredLabel =
        typeof emp.answeredCount === "number"
          ? `${emp.answeredCount}/${emp.totalQuestions ?? report.totalQuestions}`
          : "—";

      const cells = [
        emp.name || "—",
        emp.code || "—",
        emp.department || "—",
        formatDate(emp.joinedOn),
        STATUS_LABELS[emp.status] ?? emp.status,
        answeredLabel,
      ];

      let x = 46;
      empCols.forEach((col, cIdx) => {
        if (cIdx === 4) {
          const badge = STATUS_BADGE[emp.status] ?? STATUS_BADGE.not_started;
          doc.roundedRect(x, y + 3, col.width - 8, 14, 4).fill(badge.bg);
          doc
            .font("Helvetica-Bold")
            .fontSize(7)
            .fillColor(badge.fg)
            .text(cells[cIdx], x + 4, y + 6.5, {
              width: col.width - 16,
              align: "center",
              lineBreak: false,
            });
        } else {
          doc
            .font(cIdx === 0 ? "Helvetica-Bold" : "Helvetica")
            .fontSize(8)
            .fillColor(COLORS.oceanDeep)
            .text(cells[cIdx], x, y + 6, {
              width: col.width - 6,
              align: col.align ?? "left",
              ellipsis: true,
              lineBreak: false,
            });
        }
        x += col.width;
      });
      y += 20;
    });

    drawFooter(doc);
  });
}

export async function generateIndividualPdf({ employee, review, generatedAt }) {
  return collectPdfBuffer((doc) => {
    const pageWidth = doc.page.width - 80;
    const answeredCount = Object.keys(review.answers ?? {}).length;
    const total = review.questions?.length ?? 0;

    doc.roundedRect(40, 36, pageWidth, 84, 8).fill(COLORS.ocean);
    doc
      .font("Helvetica-Bold")
      .fontSize(17)
      .fillColor(COLORS.cream)
      .text("Candidate Assessment Report", 56, 48);
    doc
      .font("Helvetica")
      .fontSize(10)
      .fillColor(COLORS.beige)
      .text(
        `${review.employee}${employee?.code ? `  ·  Code: ${employee.code}` : ""}${employee?.department ? `  ·  ${employee.department}` : ""}`,
        56,
        72,
      )
      .fontSize(8.5)
      .text(
        `Answered: ${answeredCount} of ${total}   |   ${review.exitReason === "browser_back" ? "Not submitted - Browser Back" : `Submitted: ${formatDateTime(review.submittedAt)}`}   |   Generated: ${formatDateTime(generatedAt)}`,
        56,
        92,
      );

    let y = 136;

    (review.questions ?? []).forEach((item, index) => {
      const pos = review.answers?.[item.id];
      const selected = pos === undefined ? null : item.options?.[pos];
      const qText = `${index + 1}. ${item.english || ""}`;
      const ansText =
        selected && pos !== undefined
          ? `Selected (${LETTERS[pos] ?? pos + 1}): ${selected.english}`
          : "Unanswered";

      doc.font("Helvetica-Bold").fontSize(9.5);
      const qHeight = doc.heightOfString(qText, { width: pageWidth - 24 });
      doc.font("Helvetica").fontSize(9);
      const aHeight = doc.heightOfString(ansText, { width: pageWidth - 36 });
      const blockHeight = qHeight + aHeight + 28;

      if (y + blockHeight > doc.page.height - 48) {
        doc.addPage();
        y = 40;
      }

      doc.roundedRect(40, y, pageWidth, blockHeight, 6).fillAndStroke(COLORS.creamSoft, COLORS.beige);
      doc
        .font("Helvetica-Bold")
        .fontSize(9.5)
        .fillColor(COLORS.oceanDeep)
        .text(qText, 52, y + 10, { width: pageWidth - 24 });

      const ansY = y + 14 + qHeight;
      if (selected && pos !== undefined) {
        doc
          .roundedRect(52, ansY, pageWidth - 24, aHeight + 10, 4)
          .fill(COLORS.cream);
        doc
          .font("Helvetica-Bold")
          .fontSize(8.5)
          .fillColor(COLORS.ocean)
          .text(ansText, 60, ansY + 5, { width: pageWidth - 40 });
      } else {
        doc
          .font("Helvetica-Oblique")
          .fontSize(8.5)
          .fillColor(COLORS.muted)
          .text(ansText, 52, ansY + 2, { width: pageWidth - 24 });
      }

      y += blockHeight + 8;
    });

    drawFooter(doc);
  });
}
