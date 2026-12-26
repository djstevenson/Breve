// GFM tables as plain data: parsing, formatting, editing and conversions. No DOM and no
// CodeMirror, so it's shared by the editor and the Apple Notes importer, and tested with
// `npm test` (node --test).
//
// A table is { header: string[], alignments: Alignment[], rows: string[][] }, where every row
// has the same number of cells and each cell is its Markdown text, trimmed: pipes are escaped
// (`\|`) and line breaks within a cell are `<br>`. Alignment is "left", "center", "right" or
// null (none given).
//
// Positions inside a table's text are (row, column, offset): row 0 is the header, row 1 the
// delimiter row, rows 2… the body; offset counts UTF-16 units into the cell's trimmed text.

// MARK: - Reading

/** The cells of a table line, with where each cell's trimmed text starts and ends. */
export function cellRanges(line) {
  // The cells are between unescaped pipes; a leading and a trailing pipe are optional.
  const pipes = [];
  for (let i = 0; i < line.length; i++) {
    if (line[i] === "\\") i++;
    else if (line[i] === "|") pipes.push(i);
  }
  const start = line.search(/\S/);
  const end = line.length - (line.length - line.trimEnd().length);
  const bounds = [];
  let from = start < 0 ? 0 : start;
  if (pipes[0] === from) {
    pipes.shift();
    from += 1;
  }
  const last = pipes.at(-1);
  const hasTrailingPipe = last !== undefined && last === end - 1;
  if (hasTrailingPipe) pipes.pop();
  for (const pipe of pipes) {
    bounds.push([from, pipe]);
    from = pipe + 1;
  }
  bounds.push([from, hasTrailingPipe ? end - 1 : Math.max(from, end)]);
  return bounds.map(([a, b]) => {
    const text = line.slice(a, b);
    const trimmed = text.trim();
    // An empty cell's position is after its first space, where typing belongs.
    const lead = trimmed === "" ? Math.min(1, text.length) : text.length - text.trimStart().length;
    return { from: a + lead, to: a + lead + trimmed.length, text: trimmed };
  });
}

/** The trimmed cells of a table line. */
export function splitRow(line) {
  return cellRanges(line).map((cell) => cell.text);
}

/** Whether `line` is a delimiter row (`| --- | :-: |`). */
export function isDelimiterRow(line) {
  // A pipe is required: a lone `---` is a horizontal rule.
  if (!line.includes("-") || !line.includes("|")) return false;
  const cells = splitRow(line);
  return cells.length > 0 && cells.every((cell) => /^:?-+:?$/.test(cell));
}

/** Whether `line` could be a table row: it has an unescaped pipe. */
export function hasPipe(line) {
  return cellRanges(line).length > 1 || /^\s*\|/.test(line);
}

function alignmentOf(cell) {
  const left = cell.startsWith(":");
  const right = cell.endsWith(":");
  return left && right ? "center" : right ? "right" : left ? "left" : null;
}

/** Parses a table from its lines (header, delimiter, body rows), or returns null. */
export function parseTable(lines) {
  if (lines.length < 2 || !isDelimiterRow(lines[1])) return null;
  const header = splitRow(lines[0]);
  const alignments = splitRow(lines[1]).map(alignmentOf);
  const rows = lines.slice(2).map(splitRow);
  const columns = Math.max(header.length, alignments.length, ...rows.map((row) => row.length), 1);
  return {
    header: pad(header, columns, ""),
    alignments: pad(alignments, columns, null),
    rows: rows.map((row) => pad(row, columns, "")),
  };
}

function pad(cells, count, value) {
  if (cells.length >= count) return cells.slice(0, count);
  return [...cells, ...Array(count - cells.length).fill(value)];
}

/**
 * The table containing line `index` of `lines`, as { start, end } (line indexes, end
 * exclusive), or null. A table is a header line, a delimiter row, and the following lines
 * that have a pipe, up to a blank line.
 */
export function findTable(lines, index) {
  if (index < 0 || index >= lines.length || !hasPipe(lines[index])) return null;
  let first = index;
  while (first > 0 && hasPipe(lines[first - 1]) && lines[first - 1].trim() !== "") first--;
  let end = index + 1;
  while (end < lines.length && hasPipe(lines[end]) && lines[end].trim() !== "") end++;
  // The header is the line before the first delimiter row in this run of lines.
  for (let i = first + 1; i < end; i++) {
    if (isDelimiterRow(lines[i])) {
      const start = i - 1;
      return index >= start ? { start, end } : null;
    }
  }
  return null;
}

// MARK: - Writing

/** How many monospaced columns `text` takes: CJK and emoji count as two. */
export function displayWidth(text) {
  let width = 0;
  for (const { segment } of new Intl.Segmenter().segment(text)) {
    width += isWide(segment) ? 2 : 1;
  }
  return width;
}

const WIDE = /\p{Extended_Pictographic}|[ᄀ-ᅟ⺀-〾ぁ-㏿㐀-䶿一-鿿ꀀ-꓏가-힣豈-﫿︰-﹏＀-｠￠-￦\u{20000}-\u{3FFFD}]/u;

function isWide(grapheme) {
  return WIDE.test(grapheme);
}

function padCell(text, width, alignment) {
  const space = width - displayWidth(text);
  if (space <= 0) return text;
  if (alignment === "right") return " ".repeat(space) + text;
  if (alignment === "center") {
    const left = Math.floor(space / 2);
    return " ".repeat(left) + text + " ".repeat(space - left);
  }
  return text + " ".repeat(space);
}

function delimiter(width, alignment) {
  switch (alignment) {
    case "left": return ":" + "-".repeat(width - 1);
    case "right": return "-".repeat(width - 1) + ":";
    case "center": return ":" + "-".repeat(width - 2) + ":";
    default: return "-".repeat(width);
  }
}

/** The table's lines, with every column padded to the same width. */
export function formatTable(table) {
  const columns = table.header.length;
  const widths = Array.from({ length: columns }, (_, c) =>
    Math.max(3, ...[table.header, ...table.rows].map((row) => displayWidth(row[c])))
  );
  const line = (cells) => "| " + cells.join(" | ") + " |";
  return [
    line(table.header.map((cell, c) => padCell(cell, widths[c], table.alignments[c]))),
    line(widths.map((width, c) => delimiter(width, table.alignments[c]))),
    ...table.rows.map((row) => line(row.map((cell, c) => padCell(cell, widths[c], table.alignments[c])))),
  ];
}

// MARK: - Editing
// Each returns a new table; `row` is a body row index (0 = first body row).

const clone = (table) => ({
  header: [...table.header],
  alignments: [...table.alignments],
  rows: table.rows.map((row) => [...row]),
});

export function insertRow(table, at) {
  const result = clone(table);
  result.rows.splice(Math.max(0, Math.min(at, result.rows.length)), 0, Array(table.header.length).fill(""));
  return result;
}

export function deleteRow(table, row) {
  if (row < 0 || row >= table.rows.length) return table;
  const result = clone(table);
  result.rows.splice(row, 1);
  return result;
}

export function moveRow(table, row, delta) {
  const to = row + delta;
  if (row < 0 || row >= table.rows.length || to < 0 || to >= table.rows.length) return table;
  const result = clone(table);
  const [moved] = result.rows.splice(row, 1);
  result.rows.splice(to, 0, moved);
  return result;
}

export function insertColumn(table, at) {
  const index = Math.max(0, Math.min(at, table.header.length));
  const result = clone(table);
  result.header.splice(index, 0, "");
  result.alignments.splice(index, 0, null);
  for (const row of result.rows) row.splice(index, 0, "");
  return result;
}

export function deleteColumn(table, column) {
  if (table.header.length <= 1 || column < 0 || column >= table.header.length) return table;
  const result = clone(table);
  result.header.splice(column, 1);
  result.alignments.splice(column, 1);
  for (const row of result.rows) row.splice(column, 1);
  return result;
}

export function moveColumn(table, column, delta) {
  const to = column + delta;
  if (column < 0 || column >= table.header.length || to < 0 || to >= table.header.length) return table;
  const move = (cells) => {
    const [moved] = cells.splice(column, 1);
    cells.splice(to, 0, moved);
  };
  const result = clone(table);
  move(result.header);
  move(result.alignments);
  for (const row of result.rows) move(row);
  return result;
}

export function setAlignment(table, column, alignment) {
  if (column < 0 || column >= table.header.length) return table;
  const result = clone(table);
  result.alignments[column] = alignment ?? null;
  return result;
}

/** A new table with `columns` columns and `rows` empty body rows. */
export function emptyTable(columns = 3, rows = 2) {
  return {
    header: Array.from({ length: columns }, (_, c) => `Column ${c + 1}`),
    alignments: Array(columns).fill(null),
    rows: Array.from({ length: rows }, () => Array(columns).fill("")),
  };
}

// MARK: - Conversions

/** A cell's Markdown from plain text: pipes escaped, line breaks as <br>, lines trimmed. */
export function cellFromText(text) {
  return text
    .replace(/\r\n?/g, "\n")
    .split("\n")
    .map((line) => line.replace(/\t/g, " ").trim())
    .filter((line, i, lines) => line !== "" || (i > 0 && i < lines.length - 1))
    .join("<br>")
    .replace(/\|/g, "\\|");
}

/** A cell's plain text: escaped pipes restored and <br> as a line break. */
export function textFromCell(cell) {
  return cell.replace(/<br\s*\/?>/gi, "\n").replace(/\\\|/g, "|");
}

/** A table from rows of cell Markdown; the first row is the header. */
export function tableFromRows(rows) {
  const nonEmpty = rows.length > 0 ? rows : [[""]];
  const columns = Math.max(...nonEmpty.map((row) => row.length), 1);
  return {
    header: pad(nonEmpty[0], columns, ""),
    alignments: Array(columns).fill(null),
    rows: nonEmpty.slice(1).map((row) => pad(row, columns, "")),
  };
}

/**
 * Parses delimited text (CSV or TSV) into rows of fields. Fields may be quoted with `"`,
 * with `""` for a quote; quoted fields can contain the delimiter and line breaks.
 */
export function parseDelimited(text, delimiter) {
  const rows = [];
  let row = [];
  let field = "";
  let quoted = false;
  let atFieldStart = true;
  for (let i = 0; i < text.length; i++) {
    const char = text[i];
    if (quoted) {
      if (char === '"' && text[i + 1] === '"') {
        field += '"';
        i++;
      } else if (char === '"') {
        quoted = false;
      } else {
        field += char;
      }
    } else if (char === '"' && atFieldStart) {
      quoted = true;
      atFieldStart = false;
    } else if (char === delimiter) {
      row.push(field);
      field = "";
      atFieldStart = true;
    } else if (char === "\n" || char === "\r") {
      if (char === "\r" && text[i + 1] === "\n") i++;
      row.push(field);
      rows.push(row);
      row = [];
      field = "";
      atFieldStart = true;
    } else {
      field += char;
      atFieldStart = false;
    }
  }
  if (field !== "" || row.length > 0) {
    row.push(field);
    rows.push(row);
  }
  return rows;
}

/** A table from CSV or TSV text, or null if it has no fields. */
export function tableFromDelimited(text, delimiter) {
  const rows = parseDelimited(text, delimiter).filter((row) => row.some((field) => field.trim() !== ""));
  if (rows.length === 0) return null;
  return tableFromRows(rows.map((row) => row.map(cellFromText)));
}

/**
 * Whether pasted plain text is cells copied from a spreadsheet: at least two lines, each with
 * the same number of tab-separated fields (at least two). Lines that all start with a tab are
 * indented text (code), not cells.
 */
export function looksLikeTSV(text) {
  if (!text.includes("\t")) return false;
  const lines = text.replace(/\r\n?/g, "\n").replace(/\n+$/, "").split("\n");
  if (lines.length < 2 || lines.every((line) => line.startsWith("\t"))) return false;
  const rows = parseDelimited(text, "\t").filter((row) => row.some((field) => field !== ""));
  return rows.length >= 2 && rows[0].length >= 2 && rows.every((row) => row.length === rows[0].length);
}

function delimitedField(text, delimiter) {
  return text.includes(delimiter) || /["\n\r]/.test(text) ? `"${text.replace(/"/g, '""')}"` : text;
}

/** The table as CSV (or TSV with `delimiter` "\t"), header first, lines ending in CRLF. */
export function tableToDelimited(table, delimiter = ",") {
  return [table.header, ...table.rows]
    .map((row) => row.map((cell) => delimitedField(textFromCell(cell), delimiter)).join(delimiter))
    .join("\r\n") + "\r\n";
}

function escapeHTML(text) {
  return text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
}

/**
 * The table as HTML. `renderCell` turns a cell's Markdown into inline HTML; by default the
 * text is escaped, with line breaks. With `header: false`, the header row is an ordinary row
 * (for copied rows that didn't include the header).
 */
export function tableToHTML(
  table,
  renderCell = (cell) => escapeHTML(textFromCell(cell)).replace(/\n/g, "<br>"),
  { header = true } = {}
) {
  const style = (c) => (table.alignments[c] ? ` style="text-align: ${table.alignments[c]}"` : "");
  const cells = (row, tag) => row.map((cell, c) => `<${tag}${style(c)}>${renderCell(cell)}</${tag}>`).join("");
  const body = (header ? table.rows : [table.header, ...table.rows]).map((row) => "<tr>" + cells(row, "td") + "</tr>");
  return "<table>" + (header ? "<thead><tr>" + cells(table.header, "th") + "</tr></thead>" : "")
    + "<tbody>" + body.join("") + "</tbody></table>";
}
