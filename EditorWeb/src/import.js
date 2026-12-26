// Converts Apple Notes HTML to Markdown. Runs in a hidden WKWebView (Breve/Import/import.html).
//
// Swift → JS: window.breveImport.convert(htmls) →
//   [{ markdown, markdownWithoutImages, images: [{ type, data }], imagesDropped, attachments, tables }]
//
// Images with their data in the HTML (<img src="data:image/png;base64,…">) are kept: the
// Markdown has a placeholder link for each, ![Image 1](breve-import-image://0), numbered by
// position in `images` (base64 `data` and MIME `type`), which Swift replaces with a link to an
// attachment. `markdownWithoutImages` is the note as imports before images were kept wrote it,
// to find notes imported then.
//
// Apple Notes HTML is regular: one <div> per line (<div><br></div> for a blank line),
// <h1>–<h3> headings, <b>/<i>/<u>/<strike> inline styles, <ul>/<ol> lists (nested lists are
// <ul> directly inside <ul>), and tables as <object><table> with a <div> per cell and no
// header row. Other attachments (and images without data) are dropped and counted.

import { formatTable, tableFromRows } from "./tables.js";

const BLOCK_TAGS = new Set([
  "DIV", "P", "H1", "H2", "H3", "H4", "H5", "H6", "UL", "OL", "TABLE", "OBJECT",
  "BLOCKQUOTE", "PRE", "HR",
]);

/**
 * Converts one note's body. With `keepImages`, images with data become placeholder links.
 * Without, the note comes out as earlier imports wrote it: no images, and tables unaligned
 * with a cell's lines joined by spaces.
 */
function convertBody(body, keepImages) {
  const stats = { keepImages, images: [], imagesDropped: 0, attachments: 0, tables: 0 };
  const out = new Lines();
  blocks(body, out, stats);
  return { markdown: out.finish(), stats };
}

/** Converts one note. */
function convert(html) {
  const doc = new DOMParser().parseFromString(html, "text/html");
  const { markdown, stats } = convertBody(doc.body, true);
  const withoutImages = stats.images.length > 0 || stats.tables > 0 ? convertBody(doc.body, false).markdown : markdown;
  return {
    markdown,
    markdownWithoutImages: withoutImages,
    images: stats.images,
    imagesDropped: stats.imagesDropped,
    attachments: stats.attachments,
    tables: stats.tables,
  };
}

/** A placeholder link for an image with its data in the HTML, or "" (and counted) if it has none. */
function image(node, stats) {
  const match = (node.getAttribute("src") || "").match(/^data:(image\/[\w.+-]+);base64,(.*)$/s);
  if (!stats.keepImages || !match) {
    stats.imagesDropped += 1;
    return "";
  }
  const index = stats.images.length;
  stats.images.push({ type: match[1], data: match[2].replace(/\s+/g, "") });
  return `![Image ${index + 1}](breve-import-image://${index})`;
}

// MARK: - Output

/** Collects output lines, keeping blank lines around blocks such as lists and tables. */
class Lines {
  constructor() {
    this.lines = [];
  }
  /** A line of a paragraph. */
  text(line) {
    if (this.needsBlankAfterBlock) this.blank();
    this.needsBlankAfterBlock = false;
    this.lines.push(line);
  }
  blank() {
    this.needsBlankAfterBlock = false;
    // At most two blank lines in a row.
    const n = this.lines.length;
    if (n >= 2 && this.lines[n - 1] === "" && this.lines[n - 2] === "") return;
    this.lines.push("");
  }
  /** Lines that must be separated from paragraph text (headings, lists, tables). */
  block(lines) {
    if (this.lines.length > 0 && this.lines[this.lines.length - 1] !== "") this.lines.push("");
    this.lines.push(...lines);
    this.needsBlankAfterBlock = true;
  }
  finish() {
    while (this.lines.length && this.lines[0] === "") this.lines.shift();
    while (this.lines.length && this.lines[this.lines.length - 1] === "") this.lines.pop();
    return this.lines.join("\n") + "\n";
  }
}

// MARK: - Blocks

function isBlock(node) {
  return node.nodeType === Node.ELEMENT_NODE && BLOCK_TAGS.has(node.tagName);
}

/** Converts the children of `parent` as a sequence of blocks and lines. */
function blocks(parent, out, stats) {
  let inline = [];
  const flush = () => {
    if (inline.length === 0) return;
    const nodes = inline;
    inline = [];
    // Whitespace between blocks (e.g. the newline after </div>) isn't content.
    if (nodes.every((n) => n.nodeType === Node.TEXT_NODE && !n.textContent.trim())) return;
    paragraphLines(nodes, out, stats);
  };

  for (const node of parent.childNodes) {
    if (!isBlock(node)) {
      inline.push(node);
      continue;
    }
    flush();
    switch (node.tagName) {
      case "H1": case "H2": case "H3": case "H4": case "H5": case "H6": {
        const level = Number(node.tagName[1]);
        const text = inlineText(node.childNodes, stats).replace(/\n+/g, " ").trim();
        if (text) out.block(["#".repeat(level) + " " + text]);
        else out.blank();
        break;
      }
      case "UL": case "OL":
        out.block(listLines(node, 0, stats));
        break;
      case "TABLE":
        out.block(tableLines(node, stats));
        break;
      case "OBJECT": {
        const table = node.querySelector("table");
        if (table) out.block(tableLines(table, stats));
        else stats.attachments += 1;
        break;
      }
      case "HR":
        out.block(["---"]);
        break;
      case "PRE":
        out.block(["```", ...node.textContent.replace(/\n$/, "").split("\n"), "```"]);
        break;
      case "BLOCKQUOTE": {
        const inner = new Lines();
        blocks(node, inner, stats);
        out.block(inner.finish().trimEnd().split("\n").map((l) => (l ? "> " + l : ">")));
        break;
      }
      default:
        // DIV / P: a line of text, or a container of blocks (e.g. a table).
        if ([...node.childNodes].some(isBlock)) blocks(node, out, stats);
        else paragraphLines(node.childNodes, out, stats);
    }
  }
  flush();
}

/** One Notes line (a <div>'s inline content); <br> inside it starts a new line. */
function paragraphLines(nodes, out, stats) {
  const text = inlineText(nodes, stats);
  // A trailing <br> just ends the line; a div holding only <br> is a blank line.
  const lines = text.replace(/\n$/, "").split("\n");
  for (const line of lines) {
    if (line.trim() === "") out.blank();
    else out.text(escapeLineStart(line.replace(/\s+$/, "")));
  }
}

// MARK: - Lists

function listLines(list, depth, stats) {
  const lines = [];
  const ordered = list.tagName === "OL";
  const checklist = /checklist/i.test(list.className);
  const indent = "    ".repeat(depth);
  let number = Number(list.getAttribute("start")) || 1;

  for (const child of list.children) {
    if (child.tagName === "UL" || child.tagName === "OL") {
      // Notes puts nested lists directly inside the parent list, after the item they belong to.
      lines.push(...listLines(child, depth + 1, stats));
      continue;
    }
    if (child.tagName !== "LI") continue;

    const nested = [...child.children].filter((c) => c.tagName === "UL" || c.tagName === "OL");
    const content = [...child.childNodes].filter((c) => !nested.includes(c));
    let marker = ordered ? `${number++}. ` : "- ";
    if (checklist) marker += child.className.includes("checked") ? "[x] " : "[ ] ";
    const text = inlineText(content, stats).replace(/\n+$/, "");
    const [first, ...rest] = text.split("\n");
    lines.push(indent + marker + escapeLineStart(first.trim()));
    const continuation = indent + " ".repeat(marker.length);
    for (const line of rest) lines.push(line.trim() ? continuation + line.trim() : "");
    for (const sub of nested) lines.push(...listLines(sub, depth + 1, stats));
  }
  return lines;
}

// MARK: - Tables

/** A GFM table. Notes tables have no header row, so the first row becomes the header. */
function tableLines(table, stats) {
  stats.tables += 1;
  const rows = [...table.querySelectorAll("tr")].map((tr) =>
    [...tr.children]
      .filter((cell) => cell.tagName === "TD" || cell.tagName === "TH")
      .map((cell) => tableCell(cell, stats))
  );
  if (rows.length === 0) return [];
  if (!stats.keepImages) {
    // As earlier imports wrote tables (see convertBody).
    const columns = Math.max(...rows.map((r) => r.length), 1);
    const pad = (row) => [...row, ...Array(columns - row.length).fill("")];
    const line = (cells) => "| " + pad(cells).join(" | ") + " |";
    return [line(rows[0]), line(Array(columns).fill("---")), ...rows.slice(1).map(line)];
  }
  return formatTable(tableFromRows(rows));
}

/** A table cell's text on one line: a cell's lines are joined with <br>, | is escaped. */
function tableCell(cell, stats) {
  const parts = [];
  const collect = (node) => {
    for (const child of node.childNodes) {
      if (isBlock(child) && child.tagName !== "OBJECT") collect(child);
      else parts.push(inlineText([child], stats));
    }
  };
  collect(cell);
  return parts
    .join("\n")
    .split("\n")
    .map((s) => s.trim())
    .filter(Boolean)
    .join(stats.keepImages ? "<br>" : " ")
    .replace(/\|/g, "\\|");
}

// MARK: - Inline

/** Inline Markdown for a run of nodes. <br> becomes "\n". */
function inlineText(nodes, stats) {
  let s = "";
  for (const node of nodes) s += inline(node, stats);
  return s;
}

function inline(node, stats) {
  if (node.nodeType === Node.TEXT_NODE) {
    // Newlines in HTML source are just spaces; non-breaking spaces become plain spaces.
    return escapeInline(node.textContent.replace(/[\r\n\t]+/g, " ").replace(/\u00a0/g, " "));
  }
  if (node.nodeType !== Node.ELEMENT_NODE) return "";
  const inner = () => inlineText(node.childNodes, stats);
  switch (node.tagName) {
    case "BR": return "\n";
    case "B": case "STRONG": return wrap(inner(), "**");
    case "I": case "EM": return wrap(inner(), "*");
    case "STRIKE": case "S": case "DEL": return wrap(inner(), "~~");
    case "CODE": case "TT": return code(node.textContent);
    case "A": return link(node, inner());
    case "IMG": return image(node, stats);
    case "OBJECT": stats.attachments += 1; return "";
    case "SCRIPT": case "STYLE": return "";
    default: return inner(); // U, SPAN, FONT, SUB, SUP… keep the text
  }
}

/** Wraps text in an emphasis marker, keeping surrounding spaces outside it, per line. */
function wrap(text, marker) {
  return text
    .split("\n")
    .map((part) => {
      const match = part.match(/^(\s*)(.*?)(\s*)$/s);
      return match[2] ? match[1] + marker + match[2] + marker + match[3] : part;
    })
    .join("\n");
}

function code(text) {
  const t = text.replace(/[\r\n]+/g, " ");
  const ticks = t.includes("`") ? "``" : "`";
  return ticks + (ticks.length > 1 ? " " + t + " " : t) + ticks;
}

function link(node, text) {
  const href = node.getAttribute("href") || "";
  if (!/^(https?|mailto):/i.test(href)) return text;
  const target = /[\s()<>]/.test(href) ? `<${href.replace(/[<>]/g, encodeURIComponent)}>` : href;
  const plain = node.textContent.trim();
  if (plain === href || plain === href.replace(/^mailto:/i, "")) return `<${href.replace(/^mailto:/i, "")}>`;
  return `[${text.trim() || href}](${target})`;
}

/** Escapes characters that would otherwise start Markdown emphasis or code. */
function escapeInline(text) {
  return text
    .replace(/\\(?=[!-/:-@[-`{-~])/g, "\\\\")
    .replace(/([*`~])/g, "\\$1")
    // _ only matters at word boundaries (GFM ignores it inside words).
    .replace(/(^|[^\p{L}\p{N}])_|_(?=[^\p{L}\p{N}]|$)/gu, (m) => m.replace("_", "\\_"));
}

/** Escapes text at the start of a line that Markdown would read as a heading, list, quote… */
function escapeLineStart(line) {
  return line
    .replace(/^(\s*)(#{1,6})(\s|$)/, "$1\\$2$3")
    .replace(/^(\s*)([-+])(\s)/, "$1\\$2$3")
    .replace(/^(\s*)>/, "$1\\>")
    .replace(/^(\s*)(\d+)([.)])(\s|$)/, "$1$2\\$3$4")
    .replace(/^(\s*)(=+|-{3,})\s*$/, "$1\\$2");
}

window.breveImport = {
  convert(htmls) {
    return htmls.map((html) => {
      try {
        return convert(html);
      } catch (error) {
        return { error: String(error) };
      }
    });
  },
};
