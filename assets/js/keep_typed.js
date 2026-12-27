// LiveView's onBeforeElUpdated: a field of a form marked data-keep-typed
// keeps what its user typed or picked, unless the server's own value for it
// changed. Without this a patch puts every field but the focused one back to
// what the server last rendered. A form that stays on the page after it was
// sent empties its field with another data-typed-round on it.
export function keepTyped(from, to) {
  if (!from.form || !from.form.hasAttribute("data-keep-typed")) return;
  if (from.dataset?.typedRound !== to.dataset?.typedRound) return;

  if (from.tagName === "TEXTAREA" || (from.tagName === "INPUT" && !["checkbox", "radio", "file"].includes(from.type))) {
    if (from.value !== from.defaultValue && to.defaultValue === from.defaultValue) to.value = from.value;
  } else if (from.tagName === "INPUT") {
    if (from.checked !== from.defaultChecked && to.defaultChecked === from.defaultChecked) to.checked = from.checked;
  } else if (from.tagName === "SELECT") {
    if (rendered(from) !== rendered(to)) {
      delete from.keptRendered;
      return;
    }
    // The patch picks the option with the attribute, so the attribute moves.
    const server = rendered(from);
    const picked = Array.from(from.selectedOptions, (option) => option.value);
    for (const option of to.options) option.toggleAttribute("selected", picked.includes(option.value));
    from.keptRendered = server;
  }
}

// The values the server rendered as selected, before any were kept.
function rendered(select) {
  if (select.keptRendered !== undefined) return select.keptRendered;
  return Array.from(select.options)
    .filter((option) => option.defaultSelected)
    .map((option) => option.value)
    .join("\n");
}
