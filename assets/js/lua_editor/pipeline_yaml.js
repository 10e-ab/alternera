// The Text layouts' colouring: YAML, with a block scalar of Lua coloured
// as Lua (a pipeline's, PipelinesLive.Editor.TextMode: a Script step's
// `source: |`; a test's, TestsLive.Editor.TextMode: a mock's
// `response_script: |`). A legacy stream mode for CodeMirror's
// StreamLanguage, built from the legacy YAML and Lua modes: YAML
// throughout, except the block scalar under the Lua key, whose lines go to
// the Lua mode until one is indented no deeper than the key.
import { yaml } from "@codemirror/legacy-modes/mode/yaml";
import { lua } from "@codemirror/legacy-modes/mode/lua";
import { LUA_KEY } from "./pipeline_completions";
import { LUA_KEY as TEST_LUA_KEY } from "./test_completions";

// The mode, its Lua block under the key `luaKey` matches.
const yamlWithLua = (name, luaKey) => ({
  name,

  startState() {
    // `lua`: the Lua mode's state while in a source block, else null;
    // `luaCol`: the indentation of the key that opened it; `pendingCol`:
    // a key's indentation on the line before the block's first.
    return { yaml: yaml.startState(), lua: null, luaCol: 0, pendingCol: null };
  },

  copyState(state) {
    return {
      yaml: { ...state.yaml },
      lua: state.lua && { ...state.lua },
      luaCol: state.luaCol,
      pendingCol: state.pendingCol,
    };
  },

  token(stream, state) {
    if (stream.sol()) {
      const indent = stream.indentation();
      if (state.lua && indent <= state.luaCol) state.lua = null;

      if (!state.lua && state.pendingCol !== null) {
        if (indent > state.pendingCol) {
          state.lua = lua.startState();
          state.luaCol = state.pendingCol;
          state.yaml.literal = false;
        }
        state.pendingCol = null;
      }

      if (!state.lua && luaKey.test(stream.string)) state.pendingCol = indent;
    }

    if (state.lua) return lua.token(stream, state.lua);
    return yaml.token(stream, state.yaml);
  },

  languageData: yaml.languageData,
});

export const pipelineYaml = yamlWithLua("pipeline-yaml", LUA_KEY);
export const testYaml = yamlWithLua("test-yaml", TEST_LUA_KEY);
