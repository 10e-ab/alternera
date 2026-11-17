// Find in the editor's text, for the find box beside it (the EditorFind
// hook, `<.editor_find>`): every case-insensitive match of the term is
// marked, the current one more strongly and scrolled to.
//
// The matches are worked out from the document's text, not from the DOM as
// a find over a rendered <pre> does: CodeMirror draws only the lines on
// screen, so a match further down has no node to point at. They are marked
// with decorations, kept in a StateField; an edit looks again only at the
// lines it touched (a term is one line: the box is a text input), and
// `onFound({total, index})` reports the count after each change.
import { StateField, StateEffect } from "@codemirror/state";
import { EditorView, Decoration } from "@codemirror/view";

// The text in lower case, each character kept at its length: one whose
// lower case is longer or shorter ("İ" is two code units lowered) stays as
// it is, so an offset in the folded text is the same offset in the text.
export function fold(text) {
  return text.replace(/[\s\S]/gu, (ch) => {
    const lower = ch.toLowerCase();
    return lower.length === ch.length ? lower : ch;
  });
}

// Every case-insensitive match of `term` in `text`, as [from, to] offsets
// (plus `offset`), non-overlapping, in order.
export function findMatches(text, term, offset = 0) {
  if (!term) return [];
  const haystack = fold(text);
  const needle = fold(term);
  const matches = [];
  for (let at = haystack.indexOf(needle); at !== -1; at = haystack.indexOf(needle, at + needle.length)) {
    matches.push([offset + at, offset + at + needle.length]);
  }
  return matches;
}

// The match to make current: `index` kept within the list (the last one
// when it shrank), or 0 with none.
export function clampIndex(index, total) {
  return total ? Math.min(Math.max(index, 0), total - 1) : 0;
}

// {term, index}: the term to find and the match to make current.
export const setFindEffect = StateEffect.define();

const matchMark = Decoration.mark({ class: "cm-find-match" });
const currentMark = Decoration.mark({ class: "cm-find-current" });

function found(term, index, doc) {
  const matches = findMatches(doc.toString(), term);
  return { term, index: clampIndex(index, matches.length), matches };
}

// After an edit: the matches outside the lines it touched, moved with the
// text, and the touched lines searched again.
function refound(value, tr) {
  const doc = tr.state.doc;
  const dirty = [];
  tr.changes.iterChangedRanges((_fromA, _toA, fromB, toB) => {
    const from = doc.lineAt(fromB).from;
    const to = doc.lineAt(toB).to;
    const last = dirty[dirty.length - 1];
    if (last && from <= last[1]) last[1] = Math.max(last[1], to);
    else dirty.push([from, to]);
  });
  const touched = (from, to) => dirty.some(([a, b]) => from <= b && to >= a);

  const kept = [];
  for (const [from, to] of value.matches) {
    const a = tr.changes.mapPos(from, 1);
    const b = tr.changes.mapPos(to, -1);
    if (b - a === to - from && !touched(a, b)) kept.push([a, b]);
  }
  const fresh = dirty.flatMap(([from, to]) => findMatches(doc.sliceString(from, to), value.term, from));
  const matches = kept.concat(fresh).sort((x, y) => x[0] - y[0]);
  return { term: value.term, index: clampIndex(value.index, matches.length), matches };
}

export const findField = StateField.define({
  create: () => ({ term: "", index: 0, matches: [] }),
  update(value, tr) {
    for (const effect of tr.effects) {
      if (effect.is(setFindEffect)) return found(effect.value.term, effect.value.index, tr.state.doc);
    }
    return tr.docChanged && value.term ? refound(value, tr) : value;
  },
  provide: (field) =>
    EditorView.decorations.from(field, ({ matches, index }) =>
      Decoration.set(matches.map(([from, to], i) => (i === index ? currentMark : matchMark).range(from, to))),
    ),
});

// The colours of the find box in the monitor's payloads: amber, the current
// one darker, dark text on both themes.
const findTheme = EditorView.baseTheme({
  ".cm-find-match": { backgroundColor: "#fde68a", color: "#1f2328" },
  ".cm-find-current": { backgroundColor: "#f59e0b", color: "#1f2328" },
});

// The extension, reporting {total, index} to `onFound` whenever they change.
export function findExtension(onFound) {
  let last = null;
  return [
    findField,
    findTheme,
    EditorView.updateListener.of((update) => {
      if (!onFound) return;
      const { term, index, matches } = update.state.field(findField);
      const now = { term, total: matches.length, index };
      if (last && last.term === now.term && last.total === now.total && last.index === now.index) return;
      last = now;
      onFound({ total: now.total, index: now.index });
    }),
  ];
}

// Finds `term` and makes match `index` current, scrolled to the middle of
// the editor; returns {total, index}.
export function find(view, term, index) {
  view.dispatch({ effects: setFindEffect.of({ term: term || "", index: index || 0 }) });
  const { matches, index: current } = view.state.field(findField);
  if (!matches.length) return { total: 0, index: 0 };

  reveal(view, matches[current][0]);
  return { total: matches.length, index: current };
}

// Scrolls the editor's own scroller to `pos`. Not
// `EditorView.scrollIntoView`: that scrolls every ancestor as well, and
// moved the whole page under the Workbench.
function reveal(view, pos) {
  const scroller = view.scrollDOM;
  const block = view.lineBlockAt(pos);
  const top = block.top + view.documentTop - scroller.getBoundingClientRect().top + scroller.scrollTop;
  if (top < scroller.scrollTop || top + block.height > scroller.scrollTop + scroller.clientHeight) {
    scroller.scrollTop = top - (scroller.clientHeight - block.height) / 2;
  }

  // Sideways once the line is drawn: back to the start when the match fits
  // there, so a short line is not left cut off by an earlier long one;
  // else the match a third of the way in.
  view.requestMeasure({
    read: () => ({ at: view.coordsAtPos(pos), box: scroller.getBoundingClientRect() }),
    write: ({ at, box }) => {
      if (!at) return;
      const gutters = view.dom.querySelector(".cm-gutters");
      const left = box.left + (gutters ? gutters.offsetWidth : 0);
      const width = box.right - left;
      const into = at.left - left + scroller.scrollLeft;
      scroller.scrollLeft = into + (at.right - at.left) < width * 0.8 ? 0 : into - width / 3;
    },
  });
}
