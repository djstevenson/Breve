// Editing Markdown tables in CodeMirror: Tab/⇧Tab between cells, Return for a new row,
// ⇧Return for a line break in a cell, ⌥↑/⌥↓ to move rows, and the Table menu's commands.
//
// Tables are re-aligned when you move between cells, run a command, or leave a table you
// changed — never just because the caret passed through, so tables you only read (e.g.
// imported ones) aren't rewritten.

import { EditorView, Decoration, ViewPlugin, keymap } from "@codemirror/view";
import { Annotation, Prec, StateField, RangeSetBuilder } from "@codemirror/state";
import { syntaxTree } from "@codemirror/language";
import {
  cellRanges, hasPipe, findTable, parseTable, formatTable, insertRow, deleteRow, moveRow,
  insertColumn, deleteColumn, moveColumn, setAlignment, emptyTable, tableToDelimited,
} from "./tables.js";

/** Marks transactions that re-align a table. */
const tableFormat = Annotation.define();

// MARK: - Finding the table at a position

function inCode(state, pos) {
  for (let node = syntaxTree(state).resolveInner(pos, 1); node; node = node.parent) {
    if (node.name === "FencedCode" || node.name === "CodeBlock" || node.name === "InlineCode") return true;
  }
  return false;
}

/** Unescaped pipes in `text` before `offset`. */
function pipesBefore(text, offset) {
  let count = 0;
  for (let i = 0; i < offset && i < text.length; i++) {
    if (text[i] === "\\") i++;
    else if (text[i] === "|") count++;
  }
  return count;
}

/**
 * The table around `pos`, or null: its document range (`from`–`to`, whole lines), its
 * `lines`, and where `pos` is: `row` (0 header, 1 delimiter, 2… body), `column`, and
 * `offset` into the cell's trimmed text.
 */
export function tableAt(state, pos) {
  const doc = state.doc;
  const here = doc.lineAt(pos);
  if (!hasPipe(here.text) || inCode(state, pos)) return null;
  let first = here.number;
  while (first > 1 && doc.line(first - 1).text.trim() !== "" && hasPipe(doc.line(first - 1).text)) first--;
  let last = here.number;
  while (last < doc.lines && doc.line(last + 1).text.trim() !== "" && hasPipe(doc.line(last + 1).text)) last++;
  const lines = [];
  for (let n = first; n <= last; n++) lines.push(doc.line(n).text);
  const found = findTable(lines, here.number - first);
  if (!found) return null;
  const tableLines = lines.slice(found.start, found.end);
  const row = here.number - first - found.start;
  const offsetInLine = pos - here.from;
  const cells = cellRanges(here.text);
  const leadingPipe = /^\s*\|/.test(here.text) ? 1 : 0;
  const column = Math.max(0, Math.min(pipesBefore(here.text, offsetInLine) - leadingPipe, cells.length - 1));
  const cell = cells[column];
  return {
    from: doc.line(first + found.start).from,
    to: doc.line(first + found.end - 1).to,
    lines: tableLines,
    row,
    column,
    offset: Math.max(0, Math.min(offsetInLine - cell.from, cell.text.length)),
  };
}

export function isInTable(state) {
  return tableAt(state, state.selection.main.head) !== null;
}

// MARK: - Applying changes

/**
 * A transaction spec replacing the table at `info` with `table`, formatted, with the caret in
 * `row`/`column` at `offset` into the cell (or at its end), or selecting the cell's text.
 */
function replaceTable(info, table, { row, column, offset = "end", select = false }) {
  const lines = formatTable(table);
  const lineIndex = Math.max(0, Math.min(row, lines.length - 1));
  const cells = cellRanges(lines[lineIndex]);
  const cell = cells[Math.max(0, Math.min(column, cells.length - 1))];
  const lineStart = info.from + lines.slice(0, lineIndex).reduce((sum, line) => sum + line.length + 1, 0);
  const head = lineStart + (offset === "end" ? cell.to : Math.min(cell.from + offset, cell.to));
  return {
    changes: { from: info.from, to: info.to, insert: lines.join("\n") },
    selection: select ? { anchor: lineStart + cell.from, head: lineStart + cell.to } : { anchor: head },
    annotations: tableFormat.of(true),
    userEvent: "input.table",
    scrollIntoView: true,
  };
}

/**
 * Runs `edit(info, table)` on the table at the caret. `edit` returns { table, row, column,
 * offset? } or null to leave the table as it is. Returns false if the caret isn't in a table.
 */
function onTable(view, edit) {
  if (view.state.readOnly) return false;
  const info = tableAt(view.state, view.state.selection.main.head);
  if (!info) return false;
  const table = parseTable(info.lines);
  if (!table) return false;
  const result = edit(info, table);
  if (result) view.dispatch(replaceTable(info, result.table, result));
  return true;
}

/** The body row index of table line `row` (the header and delimiter count as before row 0). */
const bodyRow = (row) => row - 2;

// MARK: - Commands

// Tab and ⇧Tab select the cell they move to, as in a spreadsheet: typing replaces it.
function nextCell(view) {
  return onTable(view, ({ row, column }, table) => {
    const line = row === 1 ? 0 : row;
    if (column < table.header.length - 1) return { table, row: line, column: column + 1, select: true };
    const next = line === 0 ? 2 : line + 1;
    // From the last cell, add a row.
    const grown = bodyRow(next) >= table.rows.length ? insertRow(table, table.rows.length) : table;
    return { table: grown, row: next, column: 0, select: true };
  });
}

function previousCell(view) {
  return onTable(view, ({ row, column }, table) => {
    const line = row === 1 ? 0 : row;
    if (column > 0) return { table, row: line, column: column - 1, select: true };
    if (line >= 2) return { table, row: line === 2 ? 0 : line - 1, column: table.header.length - 1, select: true };
    return { table, row: 0, column: 0, select: true };
  });
}

/** Return: a new row below. On an empty last row, removes it and leaves the table. */
function newRow(view) {
  const info = tableAt(view.state, view.state.selection.main.head);
  if (!info || view.state.readOnly) return false;
  const table = parseTable(info.lines);
  if (!table) return false;
  const body = bodyRow(info.row);
  const isLast = body === table.rows.length - 1;
  if (body >= 0 && isLast && table.rows[body].every((cell) => cell === "")) {
    // A blank line ends the table; otherwise the next line would be another row.
    const insert = formatTable(deleteRow(table, body)).join("\n") + "\n\n";
    view.dispatch({
      changes: { from: info.from, to: info.to, insert },
      selection: { anchor: info.from + insert.length },
      annotations: tableFormat.of(true),
      userEvent: "input.table",
      scrollIntoView: true,
    });
    return true;
  }
  const at = body < 0 ? 0 : body + 1;
  view.dispatch(replaceTable(info, insertRow(table, at), { row: at + 2, column: info.column, offset: 0 }));
  return true;
}

/** ⇧Return: a line break within the cell, stored as <br>. */
function lineBreakInCell(view) {
  if (view.state.readOnly || !isInTable(view.state)) return false;
  view.dispatch(view.state.replaceSelection("<br>"), { userEvent: "input", scrollIntoView: true });
  return true;
}

function moveRowBy(delta) {
  return (view) => onTable(view, ({ row, column, offset }, table) => {
    // The header and delimiter stay put; rows don't move past them.
    if (row < 2) return null;
    const moved = moveRow(table, bodyRow(row), delta);
    return moved === table ? null : { table: moved, row: row + delta, column, offset };
  });
}

const commands = {
  format: (view) => onTable(view, ({ row, column, offset }, table) => ({ table, row, column, offset })),
  insertRowAbove: (view) => onTable(view, ({ row, column }, table) => {
    const at = Math.max(0, bodyRow(row));
    return { table: insertRow(table, at), row: at + 2, column, offset: 0 };
  }),
  insertRowBelow: (view) => onTable(view, ({ row, column }, table) => {
    const at = row < 2 ? 0 : bodyRow(row) + 1;
    return { table: insertRow(table, at), row: at + 2, column, offset: 0 };
  }),
  deleteRow: (view) => onTable(view, ({ row, column }, table) => {
    if (row < 2) return null;
    const remaining = deleteRow(table, bodyRow(row));
    const line = Math.min(row, remaining.rows.length + 1);
    return { table: remaining, row: line < 2 ? 0 : line, column };
  }),
  insertColumnLeft: (view) => onTable(view, ({ row, column }, table) =>
    ({ table: insertColumn(table, column), row: row === 1 ? 0 : row, column, offset: 0 })),
  insertColumnRight: (view) => onTable(view, ({ row, column }, table) =>
    ({ table: insertColumn(table, column + 1), row: row === 1 ? 0 : row, column: column + 1, offset: 0 })),
  deleteColumn: (view) => onTable(view, ({ row, column }, table) => {
    const remaining = deleteColumn(table, column);
    return remaining === table ? null : { table: remaining, row, column: Math.min(column, remaining.header.length - 1) };
  }),
  moveRowUp: moveRowBy(-1),
  moveRowDown: moveRowBy(1),
  moveColumnLeft: (view) => onTable(view, ({ row, column, offset }, table) => {
    const moved = moveColumn(table, column, -1);
    return moved === table ? null : { table: moved, row, column: column - 1, offset };
  }),
  moveColumnRight: (view) => onTable(view, ({ row, column, offset }, table) => {
    const moved = moveColumn(table, column, 1);
    return moved === table ? null : { table: moved, row, column: column + 1, offset };
  }),
  alignLeft: (view) => align(view, "left"),
  alignCenter: (view) => align(view, "center"),
  alignRight: (view) => align(view, "right"),
  alignNone: (view) => align(view, null),
  insertTable,
};

function align(view, alignment) {
  return onTable(view, ({ row, column, offset }, table) =>
    ({ table: setAlignment(table, column, alignment), row, column, offset }));
}

/** Inserts an empty table on its own lines at the caret, with the first header selected. */
function insertTable(view) {
  if (view.state.readOnly) return false;
  const { state } = view;
  const { from, to } = state.selection.main;
  const lines = formatTable(emptyTable());
  const startLine = state.doc.lineAt(from);
  const endLine = state.doc.lineAt(to);
  const before = state.doc.sliceString(startLine.from, from).trim() !== ""
    ? "\n\n"
    : from === startLine.from && startLine.number > 1 && state.doc.line(startLine.number - 1).text.trim() !== "" ? "\n" : "";
  const after = state.doc.sliceString(to, endLine.to).trim() !== "" ? "\n\n" : "";
  const start = from + before.length;
  const firstCell = cellRanges(lines[0])[0];
  view.dispatch({
    changes: { from, to, insert: before + lines.join("\n") + after },
    selection: { anchor: start + firstCell.from, head: start + firstCell.to },
    annotations: tableFormat.of(true),
    userEvent: "input.table",
    scrollIntoView: true,
  });
  return true;
}

/** Runs a Table menu command by name. Returns whether it applied. */
export function runTableCommand(view, name) {
  const command = commands[name];
  return command ? command(view) : false;
}

/** The table at the caret as CSV, or null. */
export function tableCSVAt(state) {
  const info = tableAt(state, state.selection.main.head);
  const table = info && parseTable(info.lines);
  return table ? tableToDelimited(table, ",") : null;
}

// MARK: - Re-aligning a table you've left

/** Where the table being edited starts (mapped through changes), or null. */
const editedTable = StateField.define({
  create: () => null,
  update(value, tr) {
    if (tr.annotation(tableFormat)) return null;
    let result = value === null ? null : tr.changes.mapPos(value);
    // Typing (not changes from elsewhere, which aren't added to history) in a table marks it.
    if (tr.docChanged && ["input", "delete", "move"].some((event) => tr.isUserEvent(event))) {
      tr.changes.iterChangedRanges((_fromA, _toA, fromB) => {
        const info = tableAt(tr.state, fromB);
        if (info) result = info.from;
      });
    }
    return result;
  },
});

const alignOnLeave = ViewPlugin.fromClass(class {
  update(update) {
    const start = update.state.field(editedTable);
    if (start === null || !(update.selectionSet || update.docChanged) || update.view.composing) return;
    const view = update.view;
    const info = tableAt(update.state, Math.min(start, update.state.doc.length));
    const head = update.state.selection.main.head;
    if (info && head >= info.from && head <= info.to) return;
    // Can't dispatch during an update.
    queueMicrotask(() => {
      if (view.state.field(editedTable) !== start) return;
      const current = tableAt(view.state, Math.min(start, view.state.doc.length));
      const table = current && parseTable(current.lines);
      const formatted = table && formatTable(table).join("\n");
      view.dispatch(formatted && formatted !== view.state.doc.sliceString(current.from, current.to)
        ? { changes: { from: current.from, to: current.to, insert: formatted }, annotations: tableFormat.of(true), userEvent: "input.table" }
        : { annotations: tableFormat.of(true) });
    });
  }
});

// MARK: - Wide tables don't wrap

const tableLine = Decoration.line({ class: "cm-table-line" });

const tableLines = ViewPlugin.fromClass(class {
  constructor(view) { this.decorations = this.build(view); }
  update(update) {
    if (update.docChanged || update.viewportChanged || syntaxTree(update.startState) !== syntaxTree(update.state)) {
      this.decorations = this.build(update.view);
    }
  }
  build(view) {
    const builder = new RangeSetBuilder();
    let lastLine = -1;
    for (const { from, to } of view.visibleRanges) {
      syntaxTree(view.state).iterate({
        from, to,
        enter(node) {
          if (node.name !== "Table") return;
          for (let pos = node.from; pos <= node.to;) {
            const line = view.state.doc.lineAt(pos);
            if (line.number > lastLine) {
              builder.add(line.from, line.from, tableLine);
              lastLine = line.number;
            }
            pos = line.to + 1;
          }
          return false;
        },
      });
    }
    return builder.finish();
  }
}, { decorations: (plugin) => plugin.decorations });

const tableTheme = EditorView.baseTheme({
  // Rows stay on one line, so columns line up; wide tables scroll sideways.
  "&.cm-editor .cm-lineWrapping .cm-table-line, .cm-lineWrapping .cm-table-line": {
    whiteSpace: "pre",
    wordBreak: "normal",
    overflowWrap: "normal",
  },
});

/** Everything for editing tables, for an editable note. */
export function tableEditing() {
  return [
    Prec.high(keymap.of([
      { key: "Tab", run: nextCell },
      { key: "Shift-Tab", run: previousCell },
      { key: "Enter", run: newRow },
      { key: "Shift-Enter", run: lineBreakInCell },
      { key: "Alt-ArrowUp", run: moveRowBy(-1) },
      { key: "Alt-ArrowDown", run: moveRowBy(1) },
    ])),
    editedTable,
    alignOnLeave,
    tableLines,
    tableTheme,
  ];
}

/** Table display for read-only views (revisions). */
export function tableDisplay() {
  return [tableLines, tableTheme];
}
