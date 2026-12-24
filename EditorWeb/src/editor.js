// Breve's Markdown editor: CodeMirror 6 in a WKWebView.
//
// Swift → JS: window.breve.load(noteID, text), .focus(), .setMode("edit" | "split" | "preview"),
//   .reveal(noteID, line, from, to), .showRevision(noteID, text, currentText, showChanges),
//   .replace(noteID, expected, text) → Bool   (a change made elsewhere, e.g. synced)
// JS → Swift (window.webkit.messageHandlers.breve.postMessage):
//   { type: "ready" }
//   { type: "changed", noteID, text }          at most once per animation frame; Swift
//                                              keeps the latest text and debounces saving
//   { type: "selection", line, column, words }
//   { type: "log", level, message }            console errors, for debugging in Xcode
//
// Build with `npm run build`, which writes ../Breve/Editor/editor.js.

import { EditorView, keymap, drawSelection, highlightActiveLine, rectangularSelection,
  crosshairCursor, dropCursor, highlightSpecialChars } from "@codemirror/view";
import { EditorState, Transaction, Annotation } from "@codemirror/state";
import { defaultKeymap, history, historyKeymap, indentWithTab } from "@codemirror/commands";
import { searchKeymap, highlightSelectionMatches } from "@codemirror/search";
import { syntaxHighlighting, defaultHighlightStyle, bracketMatching, indentOnInput } from "@codemirror/language";
import { closeBrackets, closeBracketsKeymap } from "@codemirror/autocomplete";
import { markdown, markdownLanguage, markdownKeymap } from "@codemirror/lang-markdown";
import { unifiedMergeView } from "@codemirror/merge";
import MarkdownIt from "markdown-it";
import taskLists from "markdown-it-task-lists";

// Preview renderer. `html: false` escapes raw HTML in notes, so nothing in a note can
// run script or inject markup; markdown-it also refuses javascript: and similar links.
// breaks: a single newline is a line break, as in Apple Notes and Obsidian.
const md = new MarkdownIt({ html: false, linkify: true, typographer: false, breaks: true })
  .use(taskLists, { enabled: false });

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
  post({ type: "selection", line: line.number, column: head - line.from + 1, words: countWords(state.doc) });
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
  ];
}

/**
 * A read-only revision. With `originalText` (the revision), the document is the current
 * text and changes read old → new, as in any diff: red is text removed since the revision,
 * green is text added since.
 */
function revisionExtensions(originalText) {
  return [
    highlightSpecialChars(),
    drawSelection(),
    syntaxHighlighting(defaultHighlightStyle, { fallback: true }),
    highlightSelectionMatches(),
    EditorView.lineWrapping,
    markdown({ base: markdownLanguage }),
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
