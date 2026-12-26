import { test } from "node:test";
import assert from "node:assert/strict";
import {
  cellRanges, splitRow, isDelimiterRow, parseTable, findTable, formatTable, displayWidth,
  insertRow, deleteRow, moveRow, insertColumn, deleteColumn, moveColumn, setAlignment,
  cellFromText, textFromCell, parseDelimited, tableFromDelimited, looksLikeTSV,
  tableToDelimited, tableToHTML, emptyTable,
} from "../src/tables.js";

const table = (text) => parseTable(text.trim().split("\n"));
const format = (t) => formatTable(t).join("\n");

test("splits rows on unescaped pipes, with optional outer pipes", () => {
  assert.deepEqual(splitRow("| a | b |"), ["a", "b"]);
  assert.deepEqual(splitRow("a | b"), ["a", "b"]);
  assert.deepEqual(splitRow("| a \\| x | b"), ["a \\| x", "b"]);
  assert.deepEqual(splitRow("|  | b |"), ["", "b"]);
  assert.deepEqual(splitRow("| a | b \\\\|"), ["a", "b \\\\"]);
});

test("cell ranges point at the trimmed text", () => {
  const line = "|  ab | c  |";
  const [first, second] = cellRanges(line);
  assert.equal(line.slice(first.from, first.to), "ab");
  assert.equal(line.slice(second.from, second.to), "c");
  // An empty cell's position is after the space following its pipe.
  assert.equal(cellRanges("| a |     |")[1].from, 6);
});

test("recognises delimiter rows", () => {
  assert.ok(isDelimiterRow("| --- | :-: | --: |"));
  assert.ok(isDelimiterRow("---|---"));
  assert.ok(!isDelimiterRow("| a | b |"));
  assert.ok(!isDelimiterRow("---"));
});

test("formats with padded columns and alignment markers", () => {
  const t = table(`
| Name | Qty |
| :-- | --: |
| Pancakes | 3 |
| Tea | 12 |`);
  assert.equal(format(t), [
    "| Name     | Qty |",
    "| :------- | --: |",
    "| Pancakes |   3 |",
    "| Tea      |  12 |",
  ].join("\n"));
  // Formatting is stable.
  assert.equal(format(table(format(t))), format(t));
});

test("pads ragged rows and counts wide characters as two columns", () => {
  const t = table("a | b\n--- | ---\n日本 | x | extra");
  assert.deepEqual(t.header, ["a", "b", ""]);
  assert.equal(displayWidth("日本"), 4);
  assert.equal(displayWidth("🥞"), 2);
  assert.equal(format(t).split("\n")[2], "| 日本 | x   | extra |");
});

test("finds the table around a line", () => {
  const lines = ["Intro", "", "| a | b |", "| - | - |", "| 1 | 2 |", "", "after | pipe"];
  assert.deepEqual(findTable(lines, 4), { start: 2, end: 5 });
  assert.deepEqual(findTable(lines, 2), { start: 2, end: 5 });
  assert.equal(findTable(lines, 0), null);
  assert.equal(findTable(lines, 6), null);
});

test("edits rows and columns", () => {
  const t = table("| a | b |\n| - | - |\n| 1 | 2 |\n| 3 | 4 |");
  assert.deepEqual(insertRow(t, 1).rows, [["1", "2"], ["", ""], ["3", "4"]]);
  assert.deepEqual(deleteRow(t, 0).rows, [["3", "4"]]);
  assert.deepEqual(moveRow(t, 1, -1).rows, [["3", "4"], ["1", "2"]]);
  assert.equal(moveRow(t, 0, -1), t);
  const wider = insertColumn(t, 1);
  assert.deepEqual(wider.header, ["a", "", "b"]);
  assert.deepEqual(wider.rows[0], ["1", "", "2"]);
  assert.deepEqual(deleteColumn(t, 0).header, ["b"]);
  assert.equal(deleteColumn(deleteColumn(t, 0), 0).header.length, 1);
  assert.deepEqual(moveColumn(t, 0, 1).rows[1], ["4", "3"]);
  assert.deepEqual(setAlignment(t, 1, "center").alignments, [null, "center"]);
  assert.equal(emptyTable().header.length, 3);
});

test("cells keep line breaks as <br> and escape pipes", () => {
  assert.equal(cellFromText(" one\n two | three \n"), "one<br>two \\| three");
  assert.equal(textFromCell("one<br>two \\| three"), "one\ntwo | three");
});

test("parses CSV with quotes, doubled quotes and line breaks", () => {
  assert.deepEqual(parseDelimited('a,"b, c","say ""hi"""\r\n1,"two\nlines",3\n', ","), [
    ["a", "b, c", 'say "hi"'],
    ["1", "two\nlines", "3"],
  ]);
  const t = tableFromDelimited('Name,Note\nTea,"hot\nstrong"\n', ",");
  assert.deepEqual(t.rows, [["Tea", "hot<br>strong"]]);
});

test("detects spreadsheet cells but not indented text", () => {
  assert.ok(looksLikeTSV("Name\tQty\nTea\t2\n"));
  assert.ok(!looksLikeTSV("Name\tQty"));
  assert.ok(!looksLikeTSV("\tlet a = 1\n\tlet b = 2"));
  assert.ok(!looksLikeTSV("a\tb\nc"));
});

test("converts to CSV, TSV and HTML", () => {
  const t = table('| Name | Note |\n| :- | - |\n| Tea | hot<br>"strong" |');
  assert.equal(tableToDelimited(t), 'Name,Note\r\nTea,"hot\n""strong"""\r\n');
  assert.equal(tableToDelimited(t, "\t"), 'Name\tNote\r\nTea\t"hot\n""strong"""\r\n');
  assert.equal(
    tableToHTML(t),
    '<table><thead><tr><th style="text-align: left">Name</th><th>Note</th></tr></thead>'
      + '<tbody><tr><td style="text-align: left">Tea</td><td>hot<br>&quot;strong&quot;</td></tr></tbody></table>'
  );
  assert.equal(
    tableToHTML(table("| a |\n| - |\n| b |"), undefined, { header: false }),
    "<table><tbody><tr><td>a</td></tr><tr><td>b</td></tr></tbody></table>"
  );
});
