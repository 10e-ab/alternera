// How the command palette tells apart entries of one label that do
// different things (each row's "Remove header", the Mode of two Script
// steps). Pure, so that `palette_names.test.mjs` runs it without a DOM; the
// palette reads each entry's names from the page (`qualifiers/1` in
// command_palette.js) and appends what this returns to its label.
//
// `chains` holds, per entry, the names around it, innermost first ("Mode",
// "script-1"). Each entry takes the innermost name no other entry of the
// group shares, adding the names further out while it is shared ("Mode,
// script-1"); one whose names stay shared, or that has none, is numbered as
// well, counted among the entries of that same name ("GlobalSign (2)").
// The one entry with no name at all beside named ones (a section's Add step
// beside its branches') keeps its plain label: "" is returned for it.
export function entrySuffixes(chains) {
  const depth = Math.max(0, ...chains.map((c) => c.length));
  const names = new Array(chains.length).fill(null);

  for (let d = 1; d <= depth; d++) {
    const keys = chains.map((c, i) => names[i] ?? c.slice(0, d).join(", "));
    const uses = new Map();
    keys.forEach((key) => uses.set(key, (uses.get(key) || 0) + 1));
    keys.forEach((key, i) => {
      if (names[i] === null && key && uses.get(key) === 1) names[i] = key;
    });
  }

  const nameless = chains.filter((c) => c.length === 0).length;
  const seen = new Map();
  return chains.map((chain, i) => {
    if (names[i] !== null) return ` — ${names[i]}`;
    if (chain.length === 0 && nameless === 1) return "";
    const name = chain.join(", ") || null;
    const nth = (seen.get(name) || 0) + 1;
    seen.set(name, nth);
    return name ? ` — ${name} (${nth})` : ` (${nth})`;
  });
}
