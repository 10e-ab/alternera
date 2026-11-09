// The Lua editor's Format button (assets/js/lua_editor.js), run off the
// page: StyLua, a Lua formatter written in Rust, built to WebAssembly.
//
// It is a dedicated Web Worker on purpose. The admin pages' Content
// Security Policy (AlterneraProxyWeb.Plugs.PutCspHeaders) has no
// 'wasm-unsafe-eval', so a page may not compile WebAssembly. A worker
// loaded from a URL follows the policy its own script was served with
// (CSP Level 3), and /assets/ comes from Plug.Static in the endpoint, before
// the router's plugs add one; the pages' policy stays as it is.
//
// The .wasm is emitted next to this bundle by esbuild's file loader
// (config :esbuild, :lua_format_worker) and fetched the first time a
// message arrives. StyLua spreads a long call one argument per line;
// `obj(...)`'s keys and values are then put back in pairs
// (lua_editor/lua_pairs.js). Messages: {id, source} in; {id, source} or {id, error}
// out, where error is StyLua's parse error message.

import init, {
  Config,
  IndentType,
  LuaVersion,
  OutputVerification,
  formatCode,
} from "@johnnymorganz/stylua/web";
import wasmUrl from "@johnnymorganz/stylua/stylua_lib_bg.wasm";
import { pairObjArgs } from "./lua_editor/lua_pairs.js";

let ready = null;

function load() {
  if (!ready) {
    ready = init({ module_or_path: new URL(wasmUrl, self.location.href) }).catch((err) => {
      ready = null;
      throw err;
    });
  }
  return ready;
}

// Luerl runs Lua 5.3; the starter scripts indent by two spaces.
function config() {
  const cfg = Config.new();
  cfg.syntax = LuaVersion.Lua53;
  cfg.indent_type = IndentType.Spaces;
  cfg.indent_width = 2;
  return cfg;
}

self.onmessage = async ({ data }) => {
  const { id, source } = data;
  try {
    await load();
  } catch (err) {
    console.error("LuaFormatWorker: could not load StyLua", err);
    self.postMessage({ id, error: "The formatter could not be loaded." });
    return;
  }

  try {
    const formatted = formatCode(source, config(), undefined, OutputVerification.Full);
    self.postMessage({ id, source: pairObjArgs(formatted) });
  } catch (err) {
    self.postMessage({ id, error: String(err && err.message ? err.message : err) });
  }
};
