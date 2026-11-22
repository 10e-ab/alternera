defmodule AlterneraProxy.Plugins.Lua54.EditorMode do
  @moduledoc """
  The Lua 5.4 step's colouring in the proxy's code editor: a colocated hook
  whose module code registers the language `"lua54"` with the editor when
  app.js loads (`window.AlterneraProxyEditorModes`, read by the proxy's
  `assets/js/lua_editor/registered_modes.js`), with `formatSyntax: "lua54"`
  so Format parses Lua 5.4. The hook itself does nothing and no element
  uses it.

  The parser is CodeMirror's legacy Lua mode, the one Script's editor uses,
  copied into this module with its MIT notice: a package's hooks cannot
  import the proxy's npm packages (esbuild does not look in the proxy's
  `node_modules` for them), and a plugin ships what it needs. The mode
  imports nothing, so it brings no CodeMirror into app.js.
  """

  use Phoenix.Component

  @doc false
  def hook(assigns) do
    ~H"""
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Lua54Mode">
      // The Lua mode of @codemirror/legacy-modes 6.5.4 (mode/lua.js), copied
      // whole but for its export, under its licence:
      //
      // MIT License
      //
      // Copyright (C) 2018-2021 by Marijn Haverbeke <marijn@haverbeke.berlin> and others
      //
      // Permission is hereby granted, free of charge, to any person obtaining a copy
      // of this software and associated documentation files (the "Software"), to deal
      // in the Software without restriction, including without limitation the rights
      // to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
      // copies of the Software, and to permit persons to whom the Software is
      // furnished to do so, subject to the following conditions:
      //
      // The above copyright notice and this permission notice shall be included in
      // all copies or substantial portions of the Software.
      //
      // THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
      // IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
      // FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
      // AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
      // LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
      // OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
      // THE SOFTWARE.

      function prefixRE(words) {
        return new RegExp("^(?:" + words.join("|") + ")", "i");
      }
      function wordRE(words) {
        return new RegExp("^(?:" + words.join("|") + ")$", "i");
      }

      // long list of standard functions from lua manual
      var builtins = wordRE([
        "_G","_VERSION","assert","collectgarbage","dofile","error","getfenv","getmetatable","ipairs","load",
        "loadfile","loadstring","module","next","pairs","pcall","print","rawequal","rawget","rawset","require",
        "select","setfenv","setmetatable","tonumber","tostring","type","unpack","xpcall",

        "coroutine.create","coroutine.resume","coroutine.running","coroutine.status","coroutine.wrap","coroutine.yield",

        "debug.debug","debug.getfenv","debug.gethook","debug.getinfo","debug.getlocal","debug.getmetatable",
        "debug.getregistry","debug.getupvalue","debug.setfenv","debug.sethook","debug.setlocal","debug.setmetatable",
        "debug.setupvalue","debug.traceback",

        "close","flush","lines","read","seek","setvbuf","write",

        "io.close","io.flush","io.input","io.lines","io.open","io.output","io.popen","io.read","io.stderr","io.stdin",
        "io.stdout","io.tmpfile","io.type","io.write",

        "math.abs","math.acos","math.asin","math.atan","math.atan2","math.ceil","math.cos","math.cosh","math.deg",
        "math.exp","math.floor","math.fmod","math.frexp","math.huge","math.ldexp","math.log","math.log10","math.max",
        "math.min","math.modf","math.pi","math.pow","math.rad","math.random","math.randomseed","math.sin","math.sinh",
        "math.sqrt","math.tan","math.tanh",

        "os.clock","os.date","os.difftime","os.execute","os.exit","os.getenv","os.remove","os.rename","os.setlocale",
        "os.time","os.tmpname",

        "package.cpath","package.loaded","package.loaders","package.loadlib","package.path","package.preload",
        "package.seeall",

        "string.byte","string.char","string.dump","string.find","string.format","string.gmatch","string.gsub",
        "string.len","string.lower","string.match","string.rep","string.reverse","string.sub","string.upper",

        "table.concat","table.insert","table.maxn","table.remove","table.sort"
      ]);
      var keywords = wordRE(["and","break","elseif","false","nil","not","or","return",
                             "true","function", "end", "if", "then", "else", "do",
                             "while", "repeat", "until", "for", "in", "local" ]);

      var indentTokens = wordRE(["function", "if","repeat","do", "\\(", "{"]);
      var dedentTokens = wordRE(["end", "until", "\\)", "}"]);
      var dedentPartial = prefixRE(["end", "until", "\\)", "}", "else", "elseif"]);

      function readBracket(stream) {
        var level = 0;
        while (stream.eat("=")) ++level;
        stream.eat("[");
        return level;
      }

      function normal(stream, state) {
        var ch = stream.next();
        if (ch == "-" && stream.eat("-")) {
          if (stream.eat("[") && /[\[=]/.test(stream.peek()))
            return (state.cur = bracketed(readBracket(stream), "comment"))(stream, state);
          stream.skipToEnd();
          return "comment";
        }
        if (ch == "\"" || ch == "'")
          return (state.cur = string(ch))(stream, state);
        if (ch == "[" && /[\[=]/.test(stream.peek()))
          return (state.cur = bracketed(readBracket(stream), "string"))(stream, state);
        if (/\d/.test(ch)) {
          stream.eatWhile(/[\w.%]/);
          return "number";
        }
        if (/[\w_]/.test(ch)) {
          stream.eatWhile(/[\w\\\-_.]/);
          return "variable";
        }
        return null;
      }

      function bracketed(level, style) {
        return function(stream, state) {
          var curlev = null, ch;
          while ((ch = stream.next()) != null) {
            if (curlev == null) {if (ch == "]") curlev = 0;}
            else if (ch == "=") ++curlev;
            else if (ch == "]" && curlev == level) { state.cur = normal; break; }
            else curlev = null;
          }
          return style;
        };
      }

      function string(quote) {
        return function(stream, state) {
          var escaped = false, ch;
          while ((ch = stream.next()) != null) {
            if (ch == quote && !escaped) break;
            escaped = !escaped && ch == "\\";
          }
          if (!escaped) state.cur = normal;
          return "string";
        };
      }

      const lua = {
        name: "lua",

        startState: function() {
          return {basecol: 0, indentDepth: 0, cur: normal};
        },

        token: function(stream, state) {
          if (stream.eatSpace()) return null;
          var style = state.cur(stream, state);
          var word = stream.current();
          if (style == "variable") {
            if (keywords.test(word)) style = "keyword";
            else if (builtins.test(word)) style = "builtin";
          }
          if ((style != "comment") && (style != "string")){
            if (indentTokens.test(word)) ++state.indentDepth;
            else if (dedentTokens.test(word)) --state.indentDepth;
          }
          return style;
        },

        indent: function(state, textAfter, cx) {
          var closing = dedentPartial.test(textAfter);
          return state.basecol + cx.unit * (state.indentDepth - (closing ? 1 : 0));
        },

        languageData: {
          indentOnInput: /^\s*(?:end|until|else|\)|\})$/,
          commentTokens: {line: "--", block: {open: "--[[", close: "]]--"}}
        }
      };

      // Registered for the proxy's code editor (assets/js/lua_editor/registered_modes.js):
      // colouring for `data-language="lua54"`, and Format told to parse Lua 5.4.
      const modes = (window.AlterneraProxyEditorModes ||= {});
      modes.lua54 = { parser: lua, formatSyntax: "lua54" };

      export default {};
    </script>
    """
  end
end
