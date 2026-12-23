// Breve's Markdown editor: CodeMirror 6 in a WKWebView.
//
// Swift → JS: window.breve.load(noteID, text), window.breve.focus()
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
import { EditorState } from "@codemirror/state";
import { defaultKeymap, history, historyKeymap, indentWithTab } from "@codemirror/commands";
import { searchKeymap, highlightSelectionMatches } from "@codemirror/search";
import { syntaxHighlighting, defaultHighlightStyle, bracketMatching, indentOnInput } from "@codemirror/language";
import { closeBrackets, closeBracketsKeymap } from "@codemirror/autocomplete";
import { markdown, markdownLanguage, markdownKeymap } from "@codemirror/lang-markdown";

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

const notifySwift = EditorView.updateListener.of((update) => {
  // Loading a note uses setState, which doesn't reach this listener, so every
  // docChanged here is a real edit.
  if (update.docChanged) {
    scheduleChange();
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

const view = new EditorView({
  state: EditorState.create({ doc: "", extensions: extensions() }),
  parent: document.getElementById("editor"),
});

window.breve = {
  /** Shows a note. Resets undo history so undo can't cross into the previous note. */
  load(noteID, text) {
    flushChange();
    currentNoteID = noteID;
    view.setState(EditorState.create({ doc: text, extensions: extensions() }));
    // setState doesn't run update listeners, so report the initial position and word count.
    postSelection(view.state);
    view.scrollDOM.scrollTop = 0;
  },
  focus() {
    view.focus();
  },
};

post({ type: "ready" });
