// The plain parts of text edited in place (InlineEdit in record_page.js,
// ProseEdit in prose_edit.js), apart so they are tested without a page
// (prose_edit_state.test.mjs).

// What `inline_save` sends: {field, value}, plus every data-value-* of the
// element (data-value-id as `id`, data-value-kind as `kind`).
export function inlinePayload(dataset, value) {
  const payload = { field: dataset.field, value };
  for (const [key, val] of Object.entries(dataset)) {
    if (key.startsWith("value") && key.length > 5) {
      payload[key.charAt(5).toLowerCase() + key.slice(6)] = val;
    }
  }
  return payload;
}

// A long text as it is saved: no blank lines before it, no space after it.
// Spaces at the start of the first line stay (four make a code block), as
// do the text's own line breaks.
export function normalizeProse(text) {
  return String(text || "")
    .replace(/\r\n?/g, "\n")
    .replace(/^(?:[ \t]*\n)+/, "")
    .replace(/\s+$/, "");
}

// Whether a click on the shown text starts the editing: not a click on a
// link (it is followed) and not the end of a drag that selected text in it
// (that is for copying).
export function startsEditing({ onLink, selectedText }) {
  return !onLink && !(selectedText && selectedText.length > 0);
}

// Where the link popover goes in its editor: under the caret, kept inside
// the editor's width. All in pixels, relative to the editor's box.
export function popoverPlace(caret, box, width) {
  if (!caret) return { top: 48, left: 12 };
  const top = Math.round(caret.bottom - box.top + 6);
  const room = Math.max(0, box.width - width - 8);
  const left = Math.round(Math.min(Math.max(8, caret.left - box.left - 12), room));
  return { top, left };
}

// Whether the server's text, `now`, is another than the one the editing
// began from or last knew of: someone else saved it meanwhile.
export function changedOutside(known, now) {
  return normalizeProse(known) !== normalizeProse(now);
}
