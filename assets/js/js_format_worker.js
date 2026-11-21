// The code editor's Format button for a JavaScript step's source
// (assets/js/lua_editor.js, language "javascript"), run off the page:
// Prettier's standalone build with its acorn parser, plain JavaScript.
// Kept out of every other bundle (~130 KB gzipped), it is fetched the first
// time Format is pressed on such a step; a worker, like the Lua one
// (lua_format_worker.js), so a large source never stalls the page.
//
// The source is a function body: a top-level `return` gives the step's
// result, which acorn accepts as Prettier calls it. Prettier's defaults
// (two spaces, double quotes, semicolons, 80 columns).
//
// Messages: {id, source} in; {id, source} or {id, error} out, where error
// is "invalid" when the source does not parse and "failed" when the
// formatter could not run (logged here).

import { format } from "prettier/standalone";
import * as estree from "prettier/plugins/estree";
import * as acorn from "prettier/plugins/acorn";

self.onmessage = async ({ data }) => {
  const { id, source } = data;
  try {
    const formatted = await format(source, { parser: "acorn", plugins: [estree, acorn] });
    self.postMessage({ id, source: formatted });
  } catch (err) {
    // A parse error carries the place it stopped at.
    if (err && err.loc) {
      self.postMessage({ id, error: "invalid" });
    } else {
      console.error("JsFormatWorker: the formatter failed", err);
      self.postMessage({ id, error: "failed" });
    }
  }
};
