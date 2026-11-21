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
// (lua_editor/lua_pairs.js). Messages: {id, source, syntax} in (syntax
// "lua53", the default, or "lua54"); {id, source} or
// {id, error} out, where error is "invalid" when StyLua cannot parse the
// source and "failed" when it could not load or run (logged here).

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

// Script's Luerl runs Lua 5.3, the Lua 5.4 step 5.4 (`syntax` "lua54");
// the starter scripts indent by two spaces.
function config(syntax) {
  const cfg = Config.new();
  cfg.syntax = syntax === "lua54" ? LuaVersion.Lua54 : LuaVersion.Lua53;
  cfg.indent_type = IndentType.Spaces;
  cfg.indent_width = 2;
  return cfg;
}

self.onmessage = async ({ data }) => {
  const { id, source, syntax } = data;
  try {
    await load();
  } catch (err) {
    console.error("LuaFormatWorker: could not load StyLua", err);
    self.postMessage({ id, error: "failed" });
    return;
  }

  try {
    const formatted = formatCode(source, config(syntax), undefined, OutputVerification.Full);
    self.postMessage({ id, source: pairObjArgs(formatted) });
  } catch (err) {
    const message = String(err && err.message ? err.message : err);
    if (message.startsWith("error parsing")) {
      self.postMessage({ id, error: "invalid" });
    } else {
      console.error("LuaFormatWorker: StyLua failed", message);
      self.postMessage({ id, error: "failed" });
    }
  }
};
