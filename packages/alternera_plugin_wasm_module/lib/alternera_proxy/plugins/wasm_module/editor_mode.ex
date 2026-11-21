defmodule AlterneraProxy.Plugins.WasmModule.EditorMode do
  @moduledoc """
  The colouring of the WebAssembly module step's configuration text in
  the proxy's code editor: a colocated hook whose module code registers
  the language `"wasm_module_config"` with the editor when app.js loads
  (`window.AlterneraProxyEditorModes`, read by the proxy's
  `assets/js/lua_editor/registered_modes.js`). The hook itself does
  nothing and no element uses it.

  A configuration is most often JSON, so the parser colours JSON: strings
  (keys apart from values), numbers, `true`, `false`, `null` and
  brackets. Anything else is left plain, since the module may read any
  text. It is this package's own, a few lines, and imports nothing.
  """

  use Phoenix.Component

  @doc false
  def hook(assigns) do
    ~H"""
    <script :type={Phoenix.LiveView.ColocatedHook} name=".WasmModuleConfigMode">
      // A CodeMirror stream parser for JSON, written for this package.
      const configParser = {
        name: "wasm_module_config",
        startState: () => ({}),
        token(stream) {
          if (stream.eatSpace()) return null;
          const ch = stream.peek();
          if (ch === '"') {
            stream.next();
            let escaped = false;
            let c;
            while ((c = stream.next()) != null) {
              if (c === '"' && !escaped) break;
              escaped = !escaped && c === "\\";
            }
            // A key is a string followed by a colon.
            return stream.match(/^\s*:/, false) ? "propertyName" : "string";
          }
          if (stream.match(/^-?\d+(\.\d+)?([eE][+-]?\d+)?/)) return "number";
          if (stream.match(/^(true|false|null)\b/)) return "atom";
          if (/[{}\[\]]/.test(ch)) {
            stream.next();
            return "bracket";
          }
          if (/[,:]/.test(ch)) {
            stream.next();
            return "punctuation";
          }
          stream.next();
          return null;
        },
        languageData: {
          closeBrackets: { brackets: ["[", "{", '"'] },
        },
      };

      const modes = (window.AlterneraProxyEditorModes ||= {});
      modes.wasm_module_config = { parser: configParser };

      export default {};
    </script>
    """
  end
end
