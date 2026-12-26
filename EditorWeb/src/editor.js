// Breve's Markdown editor: CodeMirror 6 in a WKWebView.
//
// Swift → JS: window.breve.load(noteID, text), .focus(), .setMode("edit" | "split" | "preview"),
//   .reveal(noteID, line, from, to), .showRevision(noteID, text, currentText, showChanges),
//   .replace(noteID, expected, text) → Bool   (a change made elsewhere, e.g. synced)
//   .insertLinks(noteID, links)                (attachments chosen with Note › Attach File…)
//   .table(command) → Bool                     (Table menu; see tableEditing.js)
//   .tableCSV() → String?                      (the table at the caret, for Copy/Export as CSV)
//   .insertCSV(noteID, text) → Bool            (a CSV file as a table; false if too big)
// JS → Swift with a reply (window.webkit.messageHandlers.attach.postMessage):
//   { noteID, files: [{ name, type, data }] } → [Markdown link]   pasted or dropped files
// JS → Swift (window.webkit.messageHandlers.breve.postMessage):
//   { type: "ready" }
//   { type: "changed", noteID, text }          at most once per animation frame; Swift
//                                              keeps the latest text and debounces saving
//   { type: "selection", line, column, words, inTable }
//   { type: "log", level, message }            console errors, for debugging in Xcode
//   { type: "openAttachment", id }             open a file attachment in Quick Look
//
// Build with `npm run build`, which writes ../Breve/Editor/editor.js.

import { EditorView, Decoration, WidgetType, keymap, drawSelection, highlightActiveLine, rectangularSelection,
  crosshairCursor, dropCursor, highlightSpecialChars } from "@codemirror/view";
import { EditorState, StateField, Transaction, Annotation } from "@codemirror/state";
import { defaultKeymap, history, historyKeymap, indentWithTab, isolateHistory } from "@codemirror/commands";
import { searchKeymap, highlightSelectionMatches } from "@codemirror/search";
import { syntaxHighlighting, defaultHighlightStyle, bracketMatching, indentOnInput } from "@codemirror/language";
import { closeBrackets, closeBracketsKeymap } from "@codemirror/autocomplete";
import { markdown, markdownLanguage, markdownKeymap } from "@codemirror/lang-markdown";
import { unifiedMergeView } from "@codemirror/merge";
import MarkdownIt from "markdown-it";
import taskLists from "markdown-it-task-lists";
import { tableEditing, tableDisplay, tableAt, isInTable, runTableCommand, tableCSVAt } from "./tableEditing.js";
import {
  looksLikeTSV, tableFromDelimited, tableFromRows, formatTable, cellFromText, splitRow, isDelimiterRow,
  tableToHTML,
} from "./tables.js";

// Preview renderer. `html: false` escapes raw HTML in notes, so nothing in a note can
// run script or inject markup; markdown-it also refuses javascript: and similar links.
// breaks: a single newline is a line break, as in Apple Notes and Obsidian.
const md = new MarkdownIt({ html: false, linkify: true, typographer: false, breaks: true })
  .use(taskLists, { enabled: false });

// The one piece of raw HTML allowed: <br>, which is how a table cell holds a line break.
md.inline.ruler.before("html_inline", "breve_br", (state, silent) => {
  const match = /^<br\s*\/?>/i.exec(state.src.slice(state.pos, state.pos + 8));
  if (!match) return false;
  if (!silent) state.push("hardbreak", "br", 0);
  state.pos += match[0].length;
  return true;
});

// Tables sit in a box that scrolls sideways when wide, and within itself when long (keeping
// the header row in view).
md.renderer.rules.table_open = () => '<div class="table-wrap"><table>\n';
md.renderer.rules.table_close = () => "</table></div>\n";

function post(message) {
  window.webkit?.messageHandlers?.breve?.postMessage(message);
}

// Surface JavaScript errors in Xcode's console, since there's no web inspector by default.
window.addEventListener("error", (event) => {
  post({ type: "log", level: "error", message: `${event.message} (${event.filename}:${event.lineno})` });
});
window.addEventListener("unhandledrejection", (event) => {
  post({ type: "log", level: "error", message: `Unhandled rejection: ${event.reason}` });
});

let currentNoteID = null;
let changeFrame = null;

/** Sends the current text if an edit is waiting for the next animation frame. */
function flushChange() {
  if (changeFrame === null) return;
  cancelAnimationFrame(changeFrame);
  changeFrame = null;
  post({ type: "changed", noteID: currentNoteID, text: view.state.doc.toString() });
}

/** Coalesces bursts of edits (e.g. key repeat) into one message per frame. */
function scheduleChange() {
  if (changeFrame !== null) return;
  changeFrame = requestAnimationFrame(() => {
    changeFrame = null;
    post({ type: "changed", noteID: currentNoteID, text: view.state.doc.toString() });
  });
}

function countWords(doc) {
  let words = 0;
  for (const line of doc.iterLines()) {
    const matches = line.match(/[\p{L}\p{N}'’_-]+/gu);
    if (matches) words += matches.length;
  }
  return words;
}

function postSelection(state) {
  const head = state.selection.main.head;
  const line = state.doc.lineAt(head);
  post({
    type: "selection",
    line: line.number,
    column: head - line.from + 1,
    words: countWords(state.doc),
    inTable: !state.readOnly && isInTable(state),
  });
}

/** Marks a transaction that applies a change made elsewhere, which Swift already has. */
const fromElsewhere = Annotation.define();

const notifySwift = EditorView.updateListener.of((update) => {
  // Loading a note uses setState, which doesn't reach this listener, so every
  // docChanged here is a real edit, or a change from elsewhere (not sent back).
  if (update.docChanged) {
    if (!update.transactions.some((tr) => tr.annotation(fromElsewhere))) scheduleChange();
    schedulePreview();
  }
  if (update.docChanged || update.selectionSet) {
    postSelection(update.state);
  }
});

const theme = EditorView.theme({
  "&": { height: "100%", fontSize: "13px" },
  "&.cm-focused": { outline: "none" },
  ".cm-scroller": {
    fontFamily: "ui-monospace, 'SF Mono', Menlo, monospace",
    lineHeight: "1.55",
    padding: "16px 0",
  },
  ".cm-content": { padding: "0 24px", maxWidth: "80ch" },
  ".cm-cursor": { borderLeftColor: "var(--breve-text)" },
});

function extensions() {
  return [
    highlightSpecialChars(),
    history(),
    drawSelection(),
    dropCursor(),
    EditorState.allowMultipleSelections.of(true),
    indentOnInput(),
    syntaxHighlighting(defaultHighlightStyle, { fallback: true }),
    bracketMatching(),
    closeBrackets(),
    rectangularSelection(),
    crosshairCursor(),
    highlightActiveLine(),
    highlightSelectionMatches(),
    EditorView.lineWrapping,
    // GitHub-flavoured Markdown: tables, task lists, strikethrough, autolinks.
    markdown({ base: markdownLanguage }),
    tableEditing(),
    keymap.of([
      ...closeBracketsKeymap,
      ...markdownKeymap,
      ...defaultKeymap,
      ...searchKeymap,
      ...historyKeymap,
      indentWithTab,
    ]),
    theme,
    notifySwift,
    attachmentPreviews,
    attachFiles,
  ];
}

/**
 * A read-only revision. With `originalText` (the revision), the document is the current
 * text and changes read old → new, as in any diff: red is text removed since the revision,
 * green is text added since.
 */
function revisionExtensions(originalText) {
  return [
    attachmentPreviews,
    highlightSpecialChars(),
    drawSelection(),
    syntaxHighlighting(defaultHighlightStyle, { fallback: true }),
    highlightSelectionMatches(),
    EditorView.lineWrapping,
    markdown({ base: markdownLanguage }),
    tableDisplay(),
    keymap.of([...defaultKeymap, ...searchKeymap]),
    EditorState.readOnly.of(true),
    theme,
    EditorView.updateListener.of((update) => {
      if (update.selectionSet) postSelection(update.state);
    }),
    ...(originalText === null
      ? []
      : [unifiedMergeView({
          original: originalText,
          mergeControls: false,
          gutter: true,
          collapseUnchanged: { margin: 3, minSize: 6 },
        })]),
  ];
}

// MARK: Attachments

// Links to attachments: ![name](breve-attachment://<id>) for images, [name](…) for files.
const ATTACHMENT_LINK = /(!?)\[((?:\\.|[^\]\\])*)\]\(breve-attachment:\/\/([0-9A-Fa-f-]{36})\)/g;

function attachmentURL(id) {
  return `breve-attachment://${id}`;
}

/** A thumbnail (images) or a file chip, shown under a line that links to an attachment. */
class AttachmentWidget extends WidgetType {
  constructor(id, name, isImage, from, to) {
    super();
    this.id = id;
    this.name = name;
    this.isImage = isImage;
    // Where the link is, so clicking the widget can select it.
    this.from = from;
    this.to = to;
  }
  eq(other) {
    return other.id === this.id && other.isImage === this.isImage && other.name === this.name
      && other.from === this.from && other.to === this.to;
  }
  toDOM(view) {
    const box = document.createElement("div");
    box.className = this.isImage ? "cm-attachment cm-attachment-image" : "cm-attachment cm-attachment-file";
    box.title = this.isImage
      ? `${this.name} — click to select the link, double-click to open`
      : `${this.name} — double-click to open`;
    if (this.isImage) {
      const img = document.createElement("img");
      img.src = attachmentURL(this.id);
      img.alt = this.name;
      // A missing attachment (e.g. not synced yet) shows its name instead of a broken image.
      img.onerror = () => { box.textContent = `⚠︎ ${this.name}`; box.classList.add("cm-attachment-missing"); };
      box.appendChild(img);
    } else {
      box.textContent = `📎 ${this.name}`;
    }
    box.addEventListener("mousedown", (event) => {
      event.preventDefault();
      view.dispatch({ selection: { anchor: this.from, head: this.to } });
      view.focus();
    });
    box.addEventListener("dblclick", (event) => {
      event.preventDefault();
      post({ type: "openAttachment", id: this.id });
    });
    return box;
  }
  ignoreEvent() {
    return true;
  }
}

function attachmentDecorations(doc) {
  const widgets = [];
  for (let n = 1; n <= doc.lines; n++) {
    const line = doc.line(n);
    if (!line.text.includes("breve-attachment://")) continue;
    for (const match of line.text.matchAll(ATTACHMENT_LINK)) {
      const from = line.from + match.index;
      const name = match[2].replace(/\\(.)/g, "$1");
      widgets.push(Decoration.widget({
        widget: new AttachmentWidget(match[3], name, match[1] === "!", from, from + match[0].length),
        block: true,
        side: 1,
      }).range(line.to));
    }
  }
  return Decoration.set(widgets);
}

/** Shows attachments under the lines that link to them. Block widgets must come from a field. */
const attachmentPreviews = StateField.define({
  create: (state) => attachmentDecorations(state.doc),
  update: (decorations, tr) => (tr.docChanged ? attachmentDecorations(tr.state.doc) : decorations),
  provide: (field) => EditorView.decorations.from(field),
});

/** Base64 of a file's bytes, in chunks (String.fromCharCode can't take millions of args). */
function base64(buffer) {
  const bytes = new Uint8Array(buffer);
  let binary = "";
  for (let i = 0; i < bytes.length; i += 0x8000) {
    binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
  }
  return btoa(binary);
}

/** Inserts links at `pos`, each on its own line, and puts the caret after them. */
function insertLinksAt(links, pos) {
  if (links.length === 0) return;
  const doc = view.state.doc;
  pos = Math.min(Math.max(pos, 0), doc.length);
  const line = doc.lineAt(pos);
  let text = links.join("\n");
  if (pos > line.from) text = "\n" + text;
  if (pos < line.to) text += "\n";
  view.dispatch({
    changes: { from: pos, insert: text },
    selection: { anchor: pos + text.length },
    scrollIntoView: true,
  });
  view.focus();
}

/** Sends files to Swift to store as attachments of the current note, then links them at `pos`. */
async function attach(fileList, pos) {
  const noteID = currentNoteID;
  if (previewOverride !== null || !noteID) return;
  // CSV files go in as tables (unless they're too big).
  const others = [];
  for (const file of fileList) {
    const isCSV = /\.csv$/i.test(file.name) || file.type === "text/csv";
    const table = isCSV && file.size <= CSV_MAX_BYTES ? tableFromCSV(await file.text()) : null;
    if (table && noteID === currentNoteID && previewOverride === null) {
      insertBlock(view, table, { from: pos, to: pos });
      pos = view.state.selection.main.head;
    } else {
      others.push(file);
    }
  }
  if (others.length === 0) return;
  const files = await Promise.all(others.map(async (file) => ({
    // A pasted screenshot is just "image.png".
    name: file.name && file.name !== "image.png" ? file.name : "Pasted image.png",
    type: file.type,
    data: base64(await file.arrayBuffer()),
  })));
  const links = await window.webkit?.messageHandlers?.attach?.postMessage({ noteID, files });
  // Only if the same note is still showing.
  if (noteID === currentNoteID && previewOverride === null && Array.isArray(links)) {
    insertLinksAt(links, pos);
  }
}

/** Whether pasted content is files to attach rather than text. Copying from Numbers, Word or a
 *  web page often adds a picture of the copied text, which should paste as text; a screenshot
 *  has no text, and files copied in Finder include non-image files. */
function shouldAttach(data) {
  const files = [...(data?.files ?? [])];
  if (files.length === 0) return false;
  const hasText = [...data.types].includes("text/plain");
  return !hasText || files.some((file) => !file.type.startsWith("image/"));
}

let dropTargetTimer = null;

/** Outlines the editor as a drop target. dragover repeats while hovering, so the outline also
 *  goes if it stops (e.g. the drag is cancelled with Escape, which doesn't always send dragleave). */
function showDropTarget(view) {
  view.dom.classList.add("cm-drop-target");
  clearTimeout(dropTargetTimer);
  dropTargetTimer = setTimeout(() => hideDropTarget(view), 300);
}

function hideDropTarget(view) {
  clearTimeout(dropTargetTimer);
  view.dom.classList.remove("cm-drop-target");
}

/** Paste or drop files (screenshots, photos, PDFs…) into the editor to attach them. */
const attachFiles = EditorView.domEventHandlers({
  paste(event, view) {
    if (shouldAttach(event.clipboardData)) {
      event.preventDefault();
      attach(event.clipboardData.files, view.state.selection.main.head).catch((error) => console.error(error));
      return true;
    }
    return pasteTable(event, view);
  },
  copy(event, view) {
    return copyTable(event, view, false);
  },
  cut(event, view) {
    return copyTable(event, view, true);
  },
  dragover(event, view) {
    if (![...(event.dataTransfer?.types ?? [])].includes("Files")) return false;
    // Accept file drops (otherwise WebKit would open the file in place of the editor), show the
    // "+" copy badge on the pointer, and outline the editor while files are over it.
    event.preventDefault();
    event.dataTransfer.dropEffect = previewOverride === null && currentNoteID ? "copy" : "none";
    if (event.dataTransfer.dropEffect === "copy") showDropTarget(view);
    return false;
  },
  dragleave(event, view) {
    // Leaving for a child element also fires dragleave; only clear when leaving the editor.
    if (!view.dom.contains(event.relatedTarget)) hideDropTarget(view);
    return false;
  },
  drop(event, view) {
    hideDropTarget(view);
    const files = event.dataTransfer?.files;
    if (!files || files.length === 0) return false;
    event.preventDefault();
    const pos = view.posAtCoords({ x: event.clientX, y: event.clientY }) ?? view.state.selection.main.head;
    attach(files, pos).catch((error) => console.error(error));
    return true;
  },
});

// MARK: Tables on the clipboard

/** CSV files bigger than this, or with more rows, are attached as files instead. */
const CSV_MAX_BYTES = 1_000_000;
const CSV_MAX_ROWS = 2000;

/** A CSV file's text as a formatted table, or null if it's empty or too big. */
function tableFromCSV(text) {
  const table = tableFromDelimited(text.replace(/^\uFEFF/, ""), ",");
  if (!table || table.rows.length > CSV_MAX_ROWS) return null;
  return formatTable(table).join("\n");
}

/** Marks HTML that Breve put on the clipboard, so pasting it back uses the Markdown. */
const CLIPBOARD_MARKER = '<meta name="generator" content="Breve">';

/**
 * Inserts `block` (Markdown lines) in place of `range` (by default the selection), on lines
 * of its own: blank lines separate it from text around it. The caret goes after it.
 */
function insertBlock(view, block, range = null, extra = {}) {
  const { state } = view;
  const { from, to } = range ?? state.selection.main;
  const startLine = state.doc.lineAt(from);
  const endLine = state.doc.lineAt(to);
  const textBefore = state.doc.sliceString(startLine.from, from);
  const textAfter = state.doc.sliceString(to, endLine.to);
  const previousLine = startLine.number > 1 ? state.doc.line(startLine.number - 1).text : "";
  const nextLine = endLine.number < state.doc.lines ? state.doc.line(endLine.number + 1).text : "";
  const before = textBefore.trim() !== "" ? "\n\n" : textBefore === "" && previousLine.trim() !== "" ? "\n" : "";
  const after = textAfter.trim() !== "" ? "\n\n" : nextLine.trim() !== "" ? "\n" : "";
  view.dispatch({
    changes: { from, to, insert: before + block + after },
    selection: { anchor: from + before.length + block.length },
    userEvent: "input.paste",
    scrollIntoView: true,
    ...extra,
  });
}

/** Text of an HTML node: <br> and block elements start lines; other whitespace collapses. */
function htmlText(node) {
  if (node.nodeType === Node.TEXT_NODE) return node.textContent.replace(/\s+/g, " ");
  if (node.nodeType !== Node.ELEMENT_NODE) return "";
  const tag = node.tagName;
  if (["STYLE", "SCRIPT", "HEAD", "TITLE", "META"].includes(tag)) return "";
  if (tag === "BR") return "\n";
  const inner = [...node.childNodes].map(htmlText).join("");
  return /^(P|DIV|LI|TR|H[1-6]|BLOCKQUOTE|PRE|UL|OL|SECTION|ARTICLE|BODY)$/.test(tag) ? `\n${inner}\n` : inner;
}

/** A pasted HTML <table> as a formatted Markdown table. Merged cells are padded with blanks. */
function tableFromHTML(element) {
  const rows = [...element.rows].map((row) => [...row.cells].flatMap((cell) =>
    [cellFromText(htmlText(cell)), ...Array(Math.max(0, cell.colSpan - 1)).fill("")]
  ));
  const filled = rows.filter((row) => row.some((cell) => cell !== ""));
  return filled.length > 0 ? formatTable(tableFromRows(filled)).join("\n") : null;
}

/** Pasted HTML with tables, as Markdown: the tables converted, the text around them kept. */
function markdownFromHTML(html) {
  const doc = new DOMParser().parseFromString(html, "text/html");
  const tables = [...doc.querySelectorAll("table")].filter((table) => !table.parentElement?.closest("table"));
  if (tables.length === 0) return null;
  const converted = tables.map(tableFromHTML);
  tables.forEach((table, i) => table.replaceWith(doc.createTextNode(`\u0000${i}\u0000`)));
  const text = htmlText(doc.body)
    .split("\n")
    .map((line) => line.trim())
    .join("\n")
    .replace(/\u0000(\d+)\u0000/g, (_, i) => (converted[i] ? `\n\n${converted[i]}\n\n` : ""))
    .replace(/\n{3,}/g, "\n\n")
    .trim();
  return text === "" ? null : text;
}

/**
 * Cells from a spreadsheet (tab-separated text) or tables in HTML (Safari, Mail, Notes,
 * Word) paste as Markdown tables. The raw paste comes first, as its own undo step, so ⌘Z
 * gives the plain text instead.
 */
function pasteTable(event, view) {
  const data = event.clipboardData;
  if (!data || view.state.readOnly) return false;
  const text = data.getData("text/plain");
  const html = data.getData("text/html");
  if (html.includes(CLIPBOARD_MARKER)) return false;
  let markdown = null;
  if (looksLikeTSV(text)) {
    const table = tableFromDelimited(text, "\t");
    markdown = table && formatTable(table).join("\n");
  } else if (/<table[\s>]/i.test(html)) {
    markdown = markdownFromHTML(html);
  }
  if (!markdown) return false;
  event.preventDefault();
  const from = view.state.selection.main.from;
  view.dispatch(view.state.replaceSelection(text), { userEvent: "input.paste", scrollIntoView: true });
  insertBlock(view, markdown, { from, to: from + text.length }, {
    annotations: isolateHistory.of("before"),
  });
  return true;
}

/**
 * Copying table rows also puts an HTML table on the clipboard, so they paste as a table into
 * Numbers, Mail or Pages. A selection that spans text and whole tables gets HTML for all of it.
 */
function copyTable(event, view, cut) {
  const { state } = view;
  const selection = state.selection.main;
  if (selection.empty || !event.clipboardData) return false;
  const text = state.sliceDoc(selection.from, selection.to);
  let html = null;
  const info = tableAt(state, selection.from);
  if (info && selection.to <= info.to) {
    // Within one table: the rows touched, if more than one.
    const first = state.doc.lineAt(selection.from).number;
    const last = state.doc.lineAt(selection.to).number;
    if (last === first) return false;
    const lines = [];
    for (let n = first; n <= last; n++) {
      const line = state.doc.line(n).text;
      if (!isDelimiterRow(line)) lines.push(splitRow(line));
    }
    const includesHeader = first === state.doc.lineAt(info.from).number;
    html = tableToHTML(tableFromRows(lines), (cell) => md.renderInline(cell), { header: includesHeader });
  } else if (text.split("\n").some(isDelimiterRow)) {
    html = md.render(text);
  }
  if (html === null) return false;
  event.preventDefault();
  event.clipboardData.setData("text/plain", text);
  event.clipboardData.setData("text/html", CLIPBOARD_MARKER + html);
  if (cut) view.dispatch({ changes: selection, userEvent: "delete.cut", scrollIntoView: true });
  return true;
}

// MARK: Preview

const layout = document.getElementById("layout");
const preview = document.getElementById("preview");
let mode = "edit";
let previewFrame = null;
/** While a revision is showing, the preview renders it rather than the editor's document. */
let previewOverride = null;

function previewVisible() {
  return mode !== "edit";
}

function renderPreview() {
  previewFrame = null;
  if (!previewVisible()) return;
  preview.innerHTML = md.render(previewOverride ?? view.state.doc.toString());
}

/** Re-renders at most once per frame, and only while the preview is showing. */
function schedulePreview() {
  if (!previewVisible() || previewFrame !== null) return;
  previewFrame = requestAnimationFrame(renderPreview);
}

// In Split mode, keep the preview at the same relative position as the editor.
let syncingScroll = false;
function syncScroll(from, to) {
  if (mode !== "split" || syncingScroll) return;
  const range = from.scrollHeight - from.clientHeight;
  const ratio = range > 0 ? from.scrollTop / range : 0;
  syncingScroll = true;
  to.scrollTop = ratio * (to.scrollHeight - to.clientHeight);
  requestAnimationFrame(() => { syncingScroll = false; });
}

const view = new EditorView({
  state: EditorState.create({ doc: "", extensions: extensions() }),
  parent: document.getElementById("editor"),
});

view.scrollDOM.addEventListener("scroll", () => syncScroll(view.scrollDOM, preview));
preview.addEventListener("scroll", () => syncScroll(preview, view.scrollDOM));

// In the preview, a link to an attachment (or a double-clicked attached image) opens it in
// Quick Look, rather than navigating.
function attachmentID(url) {
  const match = /^breve-attachment:\/\/([0-9A-Fa-f-]{36})/.exec(url ?? "");
  return match ? match[1] : null;
}
preview.addEventListener("click", (event) => {
  const link = event.target.closest("a");
  const id = attachmentID(link?.getAttribute("href"));
  if (!id) return;
  event.preventDefault();
  post({ type: "openAttachment", id });
});
preview.addEventListener("dblclick", (event) => {
  const id = event.target.tagName === "IMG" ? attachmentID(event.target.getAttribute("src")) : null;
  if (id) post({ type: "openAttachment", id });
});

window.breve = {
  /** Shows a note. Resets undo history so undo can't cross into the previous note. */
  load(noteID, text) {
    flushChange();
    currentNoteID = noteID;
    previewOverride = null;
    view.setState(EditorState.create({ doc: text, extensions: extensions() }));
    // setState doesn't run update listeners, so report the initial position and word count.
    postSelection(view.state);
    view.scrollDOM.scrollTop = 0;
    preview.scrollTop = 0;
    renderPreview();
  },
  focus() {
    if (mode !== "preview") view.focus();
  },
  /**
   * Applies a change made elsewhere (synced from another Mac, or saved by another window),
   * keeping the cursor, scroll position and undo history. Only the differing middle of the
   * text is replaced, and undo doesn't revert it. Does nothing and returns false unless the
   * editor still holds `expected`: if the user has typed since, their edit wins when saved.
   */
  replace(noteID, expected, text) {
    if (noteID !== currentNoteID || previewOverride !== null) return false;
    const doc = view.state.doc.toString();
    if (doc !== expected) {
      flushChange();
      return false;
    }
    let start = 0;
    const max = Math.min(doc.length, text.length);
    while (start < max && doc.charCodeAt(start) === text.charCodeAt(start)) start++;
    let end = 0;
    while (end < max - start
      && doc.charCodeAt(doc.length - 1 - end) === text.charCodeAt(text.length - 1 - end)) end++;
    view.dispatch({
      changes: { from: start, to: doc.length - end, insert: text.slice(start, text.length - end) },
      annotations: [fromElsewhere.of(true), Transaction.addToHistory.of(false)],
    });
    return true;
  },
  /** Inserts attachment links (Note › Attach File…) at the caret, if `noteID` is showing. */
  insertLinks(noteID, links) {
    if (noteID !== currentNoteID || previewOverride !== null) return;
    insertLinksAt(links, view.state.selection.main.head);
  },
  /**
   * Selects a search match: `line` is 1-based, `from`/`to` are UTF-16 offsets in the line.
   * Ignored if a different note is showing.
   */
  reveal(noteID, line, from, to) {
    if (noteID !== currentNoteID) return;
    const doc = view.state.doc;
    const target = doc.line(Math.min(Math.max(line, 1), doc.lines));
    const anchor = target.from + Math.min(from, target.length);
    const head = target.from + Math.min(to, target.length);
    view.dispatch({
      selection: { anchor, head },
      effects: EditorView.scrollIntoView(anchor, { y: "center" }),
    });
  },
  /**
   * Shows a revision of `noteID`, read-only. With `showChanges`, shows the current text
   * with the changes made since the revision; otherwise the revision's text. The preview
   * always shows the revision. Calling `load` returns to editing.
   */
  showRevision(noteID, text, currentText, showChanges) {
    flushChange();
    currentNoteID = noteID;
    previewOverride = text;
    view.setState(EditorState.create({
      doc: showChanges ? currentText : text,
      extensions: revisionExtensions(showChanges ? text : null),
    }));
    postSelection(view.state);
    view.scrollDOM.scrollTop = 0;
    preview.scrollTop = 0;
    renderPreview();
  },
  /** Runs a Table menu command at the caret (see tableEditing.js). */
  table(command) {
    if (previewOverride !== null) return false;
    const applied = runTableCommand(view, command);
    if (applied) view.focus();
    return applied;
  },
  /** The table at the caret as CSV, or null. */
  tableCSV() {
    return tableCSVAt(view.state);
  },
  /** Inserts CSV text as a table at the caret; false if it's empty or too big. */
  insertCSV(noteID, text) {
    if (noteID !== currentNoteID || previewOverride !== null) return false;
    const table = tableFromCSV(text);
    if (!table) return false;
    insertBlock(view, table);
    view.focus();
    return true;
  },
  /** Shows the editor, the preview, or both side by side. The editor keeps its state. */
  setMode(newMode) {
    if (!["edit", "split", "preview"].includes(newMode)) return;
    mode = newMode;
    layout.className = `mode-${mode}`;
    renderPreview();
    if (mode !== "preview") {
      view.requestMeasure();
      view.focus();
    }
  },
};

post({ type: "ready" });
