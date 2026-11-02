// The name of an expandable row (`.main-row-content`): the label the server
// gave it (`data-expand-label`), else the text of its first cell, else null.
// The command palette offers the row by it, and the row's chevron button is
// named by it when it takes focus.
export function rowLabel(mainRowContent) {
  if (mainRowContent.dataset.expandLabel) return mainRowContent.dataset.expandLabel;
  const firstCell = mainRowContent.querySelector("[data-col-id]");
  if (!firstCell) return null;
  const clone = firstCell.cloneNode(true);
  clone.querySelectorAll("input, .sr-only, [aria-hidden='true']").forEach((n) => n.remove());
  const text = clone.textContent.replace(/\s+/g, " ").trim();
  return text && text.length < 80 ? text : null;
}
