# A local AI assistant for Alternera: research

Research date: 2026-11-05. The question is whether a local model on a Mac mini
(M5 Pro, 64 GB) can help users configure Alternera, and write and edit
pipelines and tests, through the in-app assistant and the MCP tools. If it can,
the second question is what Alternera has to change to make that efficient.

The numbers about Alternera come from the code on `main` at bddb40fc5, measured
against the running dev server. Model and hardware figures come from web
sources checked on 2026-11-05, listed at the end. Most 2026 benchmark scores are
vendor numbers; check them before relying on them.

## Summary

- **Yes, the hardware is enough, but not for Alternera as it is today.** A
  35B mixture-of-experts model with 3B active parameters (Qwen3.6-35B-A3B,
  4-bit, MLX) fits in about 20–35 GB. On an M5 Pro it generates 70–100 tokens/s.
  That is good enough for bounded tasks: explain this configuration, add a step,
  write a test with a mock, change a setting. Each such task takes 3–10 tool
  calls against a validator.
- **The blocker is what Alternera sends before the user says anything.**
  - The assistant is offered 165 tools ("Configuration only") or 203 tools
    (traffic levels). Their definitions take **164–205 KB, about 45–55k
    tokens**, on every request.
  - The two references the system prompt sends the model to read before it
    writes a pipeline add another 158 KB, about 40k tokens:
    `get_pipeline_guide` returns 70 KB and `describe_pipelines` returns 88 KB.
  - A local model therefore starts a pipeline task at about 100k tokens. That
    means a minute or more before the first token on a cold cache.
  - Small models also choose tools measurably worse once more than 10–20 tools
    are visible.
- **So yes, we need to simplify, but in what the model sees, not in the
  product.** The highest-value changes, in order:
  1. Give the model **progressive disclosure** of tools: a stable core of about
     12 tools, with the rest found and described on demand.
  2. Turn the 158 KB of reference into **small, addressable pieces**: one plugin,
     one section, one example at a time.
  3. Give the API backends **context management**: budgets, clearing old tool
     results, compaction.
  4. Expose the **YAML text form** that the editors already have to MCP.
  5. Build an **eval harness** so every change is measured on real tasks.
- **Measure first.** Make the eval harness and a token-budget test the first
  piece of work. Without them, "more efficient" is a guess.

## 1. What the assistant sends today

### Backends

`Assistant.Backends` has three backends:

- `claude_code`: the `claude -p` CLI. It manages its own context and has its
  own tool search.
- `anthropic_api`: the Messages API. It sends no `cache_control`.
- `openai_api`: chat completions. This backend already works with a local
  server, such as Ollama at `127.0.0.1:11434/v1`, with no key on loopback.

Both API backends reach the tools through `Assistant.McpClient` over the
proxy's own `/mcp`. Their loop is `Assistant.Turn.Api`: up to 100 model answers
per turn, and each tool result capped at 100,000 bytes.

**Local models are already plumbed in. What is missing is efficiency.**

### The fixed prefix

These are sent on every request, measured on the dev server:

| Part | Size | ~Tokens |
|---|---|---|
| System prompt (`PageContext.api_system_prompt/1`) | 4.9 KB | 1.2k |
| Tools at "Configuration only" (165) | 164 KB | 45k |
| Tools at "Traffic masked/unmasked" (203) | 205 KB | 55k |
| All 233 MCP tools, for an external MCP client | 201–236 KB | 56–64k |

- The system prompt is not the problem: the tool definitions are 30–40 times
  larger.
- About 80% of those tool bytes are **input schemas**, not descriptions.
- The largest definitions:

  | Tool | Schema | Description |
  |---|---|---|
  | `create_pipeline` | 11.8 KB | — |
  | `update_tenant_protocol` | 7.3 KB | — |
  | `create_reverse_site` / `update_reverse_site` | 6.9 KB / 6.8 KB | — |
  | `update_pipeline` | 6.2 KB | — |
  | `join_editing_session` | — | 7.7 KB (it embeds both editing guides) |

- AshAi repeats each array argument's description on its `items`. That costs
  about 10% of schema bytes, and fixing it in AshAi would remove the repeat.
  This is a real saving, but small next to the tool count.
- `docs/internals/chapters/assistant.adoc` estimates the prefix at "some 28,000
  tokens, about 40 s on a local model". The measured figure is now about
  twice that, so the chapter is out of date.

**By group, for the 233 tools:**

| Tools module | Tools | Bytes |
|---|---|---|
| PipelinesTools | 49 | 50.6 KB |
| AdminTools | 37 | 33.1 KB |
| SettingsTools | 15 | 30.5 KB |
| ReverseProxyTools | 10 | 17.4 KB |
| TestingTools | 14 | 16.0 KB |
| EditingTools | 9 | 14.4 KB |
| The other 13 modules | 99 | ~69 KB |

### What a pipeline task reads next

The system prompt tells the model to read the guide first.

- `get_pipeline_guide` returns **70 KB** (~17k tokens).
- `describe_pipelines` returns **88 KB** (~22k tokens) for 22 plugins.
- `get_user_doc` caps a page at 40,000 characters. `docs/user/pipelines.md` is
  243 KB on its own, which needs about six reads to get through.

### History

On the API backends the history is append-only. There is no truncation,
summarising or clearing, beyond the 100 KB cap per tool result.

- A search tool's default answer of 100 traffic rows, each with a 500-character
  body preview, can take most of a 32k context in a single call.
- `ContextWindow` knows no window size for OpenAI-compatible models, so the
  gauge cannot warn.
- The adapter sends no context-size hint to the runtime. Older Ollama
  versions and some other servers start with a small default context unless
  set otherwise (`OLLAMA_CONTEXT_LENGTH`, or `num_ctx`), and silently drop
  what does not fit. Recent Ollama sizes the default from memory; see
  section 5. **Check this before any local test.** A 50k prefix in a 4k–8k
  window means the model never sees most of its tools.

### What is already good

These choices fit local models, so keep them:

- The tool list is sorted and the system prompt is byte-identical from turn to
  turn. The page context goes into the user message instead. Together these keep
  the cached prefix stable, which is exactly what the Qwen-family caches in
  llama.cpp and Ollama need.
- History is append-only, which also keeps the cache valid.
- The shared-draft loop exists: `join_editing_session`, then
  `apply_editing_ops`, `preview_editing_draft` and `commit_editing_session`.
  Edits address named things, not text diffs, which research recommends for
  weaker models.
- `validate_pipeline` returns field, section and node errors without saving.
- `PipelineGuide.format/0` is generated from the code that enforces the format,
  so it cannot drift from it.
- The YAML text forms already exist, with line-anchored diagnostics:
  `ExportImport.PipelineText` and `Testing.TestText`.
- `ToolScope` classifies every tool, and a test fails until a new tool is
  classified. That is the natural place to also record which **toolset** a tool
  belongs to.

## 2. Is 64 GB on an M5 Pro enough?

### Hardware

- Memory bandwidth is 307 GB/s.
- With the 20-core GPU there are 20 GPU Neural Accelerators. For a
  Qwen3-30B-A3B class model, Apple measured 3.5x faster time to first token than
  M4, on macOS 26.2 or later.
- By default the GPU may use about 75% of memory, roughly 48 GB.
  `sudo sysctl iogpu.wired_limit_mb=57344` raises that to 56 GB until the next
  reboot.

### Models that fit

| Model | Memory (4-bit) | Speed on M5 Pro | Use |
|---|---|---|---|
| **Qwen3.6-35B-A3B** (MoE, 3B active) | ~20 GB weights, ~23–34 GB at 64k context | 70–100 tok/s generation; 1.1–2.2k tok/s prefill at 4k | **First choice.** Best agent scores that fit comfortably. Its hybrid attention keeps long contexts cheap in memory. |
| gpt-oss-20b | ~12 GB | 66–80 tok/s; 1.5–2.2k tok/s prefill | Fast fallback and comparison point. Its reasoning output must be passed back between calls. |
| Qwen3.6-27B (dense) | ~16 GB | ~18 tok/s; ~470 tok/s prefill | Stronger, but 4x slower. Only for one-shot generation where speed matters less. |
| Gemma 4 31B / 26B-A4B | 15–18 GB | not measured | Worth one eval run. |

- **Too large:** gpt-oss-120b, Qwen3.5-122B, and GLM-4.x-Air. They fit in
  theory, but leave no room for the cache.

### Runtime

| Runtime | When to use it |
|---|---|
| **Ollama ≥ 0.19, MLX backend** | Easiest. It is OpenAI-compatible (which our `openai_api` backend already speaks) and keeps a prefix cache. It has no `tool_choice`. Set the context length on the server. |
| **llama.cpp `llama-server`** | When you need grammar- or JSON-schema-constrained output and fine control of the cache: `--cache-reuse`, `--ctx-checkpoints`, `--cache-ram`. |
| LM Studio (MLX engine) | Also works; its prefix-cache behaviour is less documented. |

### Time to first token

The figures below are cold-cache estimates, extrapolated from M4 Max and short
M5 Pro measurements for a 3B-active MoE model:

| Prompt | Cold time to first token |
|---|---|
| 10k tokens | ~6–10 s |
| 30k tokens | ~25–40 s |
| 60k tokens | ~80–120 s |
| ~100k tokens (a pipeline task today) | minutes |

- **A warm turn**, with the prefix cached, starts in about a second.
- **Generation also slows as the context grows:** about 3x slower from 4k to
  32k.
- **Accuracy:** reports and benchmarks agree that small models select tools
  much worse beyond about 10–20 visible tools.
  - RAG-MCP: retrieving a tool shortlist first raised selection accuracy from
    13.6% to 43.1%.
  - Anthropic's tool search: 49% to 74% even on a frontier model, with 85%
    fewer tokens at the start.
  - MCP-Bench: the typical failure of a small model is not one wrong call but
    an explosion of calls, 150+ per task against under 40 for strong models.

### Verdict

- **What it can do:** real value for one user, for bounded tasks, once the
  prefix is under about 10k tokens and every write is checked by a validator.
- **What it cannot do:** match a hosted frontier model on long, open-ended
  sessions with more than 30 tool calls, or serve many users at once.
- **What to do:** keep the hosted backends, and let the tenant choose a
  backend per task.

## 3. Answers to the questions

### Do we need to simplify things?

Yes, in what the model sees, not in what the product can do.

- **Fewer visible tools:**
  - Show a core of about 12 tools, picked for the task, with the rest one step
    away.
  - Merge tools that always run together.
  - The 14 `update_tenant_*` tools could be one `update_tenant_settings(group,
    fields)` with a small schema per group, fetched on demand.
  - The shared-draft loop could be the only way the assistant writes a
    pipeline, instead of one of two (drafts, and `create_pipeline` /
    `update_pipeline`).
- **Smaller schemas:**
  - Keep argument descriptions to one line, and move the prose to the guide
    the tool points at.
  - Remove AshAi's repeated `items` descriptions (about 10%).
  - The four tools above 6 KB carry most of the weight.
- **Smaller answers:**
  - Lower default limits for model callers: 10 traffic rows, not 100.
  - Add a `detail: "summary" | "full"` argument where answers are large.
  - Every truncation says how to narrow the request, as `get_user_doc` already
    does with `offset`.
  - Use names in answers where a later call needs them, not only UUIDs.

### Do we need more context files or specialist context files?

Yes: small, specialist ones loaded on demand, not more large documents. This
is the "skills" pattern, or progressive disclosure.

1. **An always-loaded index of one or two kilobytes** saying what can be loaded:
   "pipeline authoring", "test authoring with mocks and spies", "settings",
   "reverse sites", "traffic search".
2. **A specialist brief of 1–3k tokens per task.** For example:
   - pipeline authoring: the sections, the node kinds, the draft loop, the
     five most common mistakes;
   - test authoring: input, stubs, expectations, a worked example.

   - **Script (Lua):** the most code-like task a user hands the
     assistant, and the one a small model gets wrong most quietly. The
     Script page of the guide (`plugins/script/docs/user.md`) is 48 KB:
     the full `req`/`res`/`vars` API, every helper, the sandbox's limits.
     A brief of about 2k tokens should hold:
     - the shape of a step: `language`, `source`, `target`;
     - what `req`, `res` and `vars` hold;
     - the dozen helpers that cover most scripts (`json.decode` and
       `json.encode`, `blank`, `obj`, `pipeline.call`, the store);
     - what a script returns and where the value goes;
     - the sandbox's refusals: what is not there (`io`, `os`, `require`)
       and the time and memory limits;
     - three worked examples: a header from the path, a JSON field
       removed from a body, a value from another pipeline;
     - how to read a compile error. The Text layout already places
       `line N:` on the source line.

   These can be served as MCP resources or prompts, or through a
   `get_brief(topic)` tool, and chosen by the page the user is on, since
   `PageContext` already knows it.
3. **References split into addressable pieces:**
   - `describe_plugin(id)` for one plugin, instead of 88 KB for all 22, plus a
     `list_plugins` index of one line each;
   - `get_pipeline_guide(section)`, instead of 70 KB at once;
   - `get_user_doc` by section heading, rather than by character offset.
4. **An example library:** `find_examples(query)` returning two or three
   complete, validated pipelines or tests close to the task.
   - Anthropic measured complex-argument accuracy rising from 72% to 90% with
     1–5 examples per tool.
   - Small models do much better copying and adjusting a template than
     composing from a format description.
   - The examples should be checked in CI, by running `validate_pipeline` on
     each one, so they never go stale.

Generate as much of this as possible from code, as `PipelineGuide` and the
`reference-*` pages already are. Hand-written context files go stale, and a
stale context file misleads a model with more confidence than no file at all.

### Can we help the assistant reach the right answer efficiently?

- **Validate, then repair.**
  - Every write tool returns all errors at once.
  - Each error has a path, the allowed values, a "did you mean" and, where
    possible, a corrected fragment.
  - `validate_pipeline` is most of the way there. Make sure the draft ops and
    the test tools answer the same way.
- **Dry runs before writes:**
  - `preview_editing_draft_outcomes` and `run_pipeline_tests_on_draft` already
    exist.
  - The briefs should make "validate, then preview, then propose" the standard
    loop.
- **Constrained decoding:**
  - Constrain the tool-call envelope and enum-heavy arguments, which
    llama-server can do with JSON Schema.
  - Do not force a whole pipeline through a grammar. Small models lose accuracy
    when forced to answer directly in a schema; reasoning first and then filling
    the structure works better. Deeply nested `oneOf` schemas are also poorly
    supported by grammar engines.
- **YAML through MCP.** Add `get_pipeline_text`, `check_pipeline_text` (with
  the line-anchored diagnostics the Text layout already has) and
  `put_pipeline_text` into a draft, and the same for tests.
  - YAML is much more compact than JSON tool arguments.
  - It is what users see in the Text layout.
  - For a small object, a whole-object replace is the most reliable edit format
    for weak models.
  - Keep `apply_editing_ops` for addressed edits to large objects. Do not offer
    text diffs: weak models fail at those.
- **Tool annotations.** Set MCP `readOnlyHint` and `destructiveHint` from
  `ToolScope`, so external clients can auto-approve reads too.

### Can we tell the agent when and what to clear from its context?

Yes. For the API backends, `Turn.Api` should manage the context itself rather
than leave it to the model. The CLI backend already compacts on its own.

1. **Know the budget.** Add a `context_window` setting per backend and model,
   so the gauge works for local models and the loop knows its limit. Send it to
   the runtime too (`num_ctx` for Ollama).
2. **Lower the result cap for local backends.** Use 8–16 KB instead of
   100 KB. `:assistant_max_result_bytes` exists today, but only as a global
   setting.
3. **Clear old tool results at a threshold, not every turn.**
   - At about 60% of the window, replace tool results older than the last few
     steps with a one-line stub that keeps the handle needed to fetch them
     again, for example `[cleared: get_pipeline "checkout" v12, 3.1k tokens —
     call get_pipeline to reload]`.
   - Doing this in batches breaks the prefix cache once per batch instead of
     every turn. Qwen's hybrid caches in llama.cpp re-read the whole prompt
     whenever early content changes.
   - Anthropic reports 84% fewer tokens on a 100-turn task with this kind of
     clearing.
4. **Compact at about 70%.** Summarise into a working note: the goal, the ids
   touched, the decisions taken, what is still open. Start a new history from
   the system prompt, the note and the last user message.
5. **Tell the model the rules in the system prompt.**
   - Big results are temporary.
   - Note ids and conclusions before moving on.
   - Fetch again rather than scroll back.
   - Prefer `detail: "summary"`.

   This tells the model when and what it may forget, without making it manage
   memory itself, which small models do badly.
6. **Use one task per conversation.** After a commit, offer "start fresh with
   a summary". The UI already has "Clear context".

### Do the docs need improving?

For people they are in good shape. For models the problem is mostly the
format, not the content.

- **Too big.**
  - `pipelines.md` is 243 KB and `tests.md` 58 KB.
  - Make them addressable by section: a `search_user_docs` hit should return
    the section, not the page.
  - Add an `llms.txt`-style index at `/docs/llms.txt`: one line per page and
    section. That is cheap and useful to any external agent too.
- **Worked examples, as files that are tested.** Each pipeline plugin page and
  the test page should end in one or two complete examples. The example
  library should be built from them.
- **Out of date:**
  - the prefix estimate in `assistant.adoc` (28k, measured about 55k);
  - the Ollama context-length setup, which is missing from `assistant.md`.

  Fix both when the work lands.

### Do we need to improve the MCP tools, or add more efficient ones?

Both. In order:

1. **Progressive disclosure:**
   - Add a toolset for each tools module (pipelines, tests, settings,
     certificates, reverse sites, traffic, admin), recorded beside `ToolScope`.
   - Add a "compact" tool profile for the API backends (and for external MCP
     clients that ask for it):
     - a core set: `search_user_docs`, `get_brief`, `find_tools`, list and get
       for pipelines and tests, the draft loop, `validate_pipeline`, and the
       draft preview and test run;
     - two meta-tools for everything else:
       - `find_tools(query | toolset)` returns names and one-line purposes;
       - `call_tool(name, arguments)` runs any tool the key may use, and
         returns its schema with the error if the arguments are wrong.

   **Why `call_tool` rather than loading tools into the list:** loading tools
   changes the tool list at the front of the prompt, which throws away the
   prefix cache. With `call_tool`, schemas arrive as tool results at the end
   of the history, so the prefix stays byte-identical. For the API backends
   with a local model this matters more than anything else on this list. The
   page the user is on can pick which toolset the core includes, decided once
   when the conversation starts.
2. **Small reference tools:**
   - `list_plugins` and `describe_plugin(id)`, in place of the 88 KB
     `describe_pipelines`;
   - `get_pipeline_guide(section)`;
   - `get_brief(topic)`;
   - `find_examples(query)`.
3. **YAML text tools** for pipelines and tests, writing into the shared draft.
4. **Shaping answers:** lower limits for model callers, `detail` levels, a
   "how to narrow" hint on every truncation, names beside ids, and
   `structuredContent` where a result chains into another call.
5. **Smaller schemas:**
   - Cut the four tools above 6 KB.
   - Fix the repeated `items` descriptions in AshAi.
   - Merge the `update_tenant_*` tools.
6. **Prompt caching on `anthropic_api`.** Put `cache_control` on the tools and
   the system prompt. This is cheap, and it cuts cost and latency for hosted
   models too.

### How do we test and measure progress?

There are three layers. The first two are cheap enough for CI.

1. **Budget tests in CI.** These fail when the prefix grows past a budget:
   - the bytes of the tool list for each profile and data-access level;
   - the system prompt's bytes;
   - the largest single tool definition;
   - the largest default answer of each reference tool.

   They turn "keep it small" into a rule the build checks, as
   `pipeline_guide_test.exs` already does for one description.
2. **A plumbing test with a fake model.** Reuse the existing
   `api_backend_test.exs` harness (`FakeModelApi` plus the real `/mcp`) to
   check that the compact profile, `call_tool`, clearing and compaction behave.
   These are deterministic, with no model involved.
3. **A task eval with real models** (`mix assistant.eval` or an Observatory run
   type, outside CI):
   - **Tasks.** Write 30–50 realistic tasks from real use, each with a
     **deterministic checker** of the end state rather than an LLM judge, as
     τ-bench does. For example:
     - "Add a header-rewrite step before auth on pipeline X." The checker
       confirms the step is present, the pipeline validates, and a preview
       shows the header.
     - "Write a test where upstream answers 503 and the pipeline retries." The
       checker confirms the test exists and passes.
     - "Turn on recording for host Y only." The checker reads the setting.
     - "Why did request Z get a 403?" The checker compares the answer with the
       known cause.
   - **Variants.** Run each task 3 times on each model (frontier, Qwen3.6-35B,
     gpt-oss-20b) and each variant (today's full list, the compact profile,
     plus examples, plus clearing).
   - **Metrics:**
     - task success, and pass^3, the rate of passing all three runs;
     - tool calls per task;
     - invalid or unknown tool calls;
     - validator failures before success;
     - input and output tokens per task;
     - cold and warm time to first token;
     - wall time.
   - **Recording.** `Turn.Api` should emit `:telemetry` events per step and per
     tool call, which it lacks today, so the eval and production share the same
     numbers. Store each run as JSON for comparing runs, as the conformance
     suites already do.
   - **Simulated users.** For conversations with several turns, a model can play
     the user, but start with single-instruction tasks.
   - **Improving the tools.** Feed failing transcripts back to a coding agent to
     improve the tool descriptions and error messages. Re-run, and keep a
     held-out half of the tasks so we do not overfit.

## 4. Suggested order of work

1. **Measure.**
   - Write the budget tests.
   - Add telemetry to `Turn.Api`.
   - Build `mix assistant.eval` with about 15 tasks.
   - Set up the Ollama context length on the Mac mini.
   - Take a baseline: Claude through `anthropic_api`, Qwen3.6-35B-A3B and
     gpt-oss-20b through `openai_api`, all on today's full tool list.
2. **Compact profile.**
   - Add toolsets, `find_tools` and `call_tool`, and the page-chosen core.
   - Add `context_window` per backend, and a result cap per backend.
   - Re-run the eval. This should be the largest single gain.
3. **Small reference.**
   - `list_plugins`, `describe_plugin`, `get_pipeline_guide(section)`, and
     briefs for pipeline authoring, test authoring and Script (Lua).
   - An example library checked in CI.
4. **Context management.** Threshold-based clearing of tool results, compaction
   into a working note, and the rules in the system prompt.
5. **YAML text tools** for pipelines and tests, writing into drafts.
6. **Clean-up.**
   - Slimmer schemas and the AshAi `items` fix.
   - Merge the settings tools.
   - `cache_control` on `anthropic_api`.
   - Tool annotations.
   - Update `assistant.adoc` and `assistant.md`.

Steps 2–6 are each worth doing for hosted models too: fewer tokens is lower
cost and lower latency everywhere.

## 5. Step 1: what was built

- **Telemetry.** `Assistant.Turn.Api` emits these events:
  `[:alternera_proxy, :assistant, :turn, :start | :stop]`,
  `[..., :model_request, :stop | :exception]` and
  `[..., :tool_call, :stop]`. They carry the prefix size, the tokens read,
  cached and written, the time to the first text, tool errors and cut
  results. The internals chapter describes them under "Telemetry and the
  eval".
- **Budgets.** `test/alternera_proxy/assistant/context_budget_test.exs`
  holds these to today's size plus a little room:
  - the offered tool list at both data-access levels (count and bytes);
  - the system prompt;
  - the largest tool definition;
  - the answers of `get_pipeline_guide` and `describe_pipelines`.

  Lower a budget in the same change that cuts what it measures.
- **The eval.** `mix assistant.eval --model <id>`:
  - **Tasks.** 13 tasks across six categories: explain, pipeline edit,
    pipeline create, Script (Lua), tests and settings.
    `test/support/assistant_eval/tasks.ex`.
  - **Isolation.** Each task runs on its own sandboxed tenant against the
    real MCP endpoint.
  - **Checks.** A check asks no model. Pipelines are judged by
    `Pipelines.Preview` over a recorded exchange.
  - **Results.** One JSON line per task in `tmp/assistant_eval/`, with the
    machine's power mode and load average.
  - **Reference solutions.** `AssistantEval.ReferenceTest` runs with the
    suite and proves every check with a reference solution fails before it
    and passes after. 10 of the 13 tasks have one.
- **Ollama's context length.** The Ollama on the Mac mini (0.40.7) sizes its
  default context from memory: it logged 262,144 tokens with 51.8 GB of
  GPU memory available. Other servers and older versions start much
  smaller, so the guide now says to set it.

### First measurement

One run of `disable_pipeline` on `qwen3.6:35b-a3b-coding-nvfp4` through
Ollama, in Low Power Mode with a load average of 9 from other builds:

| Measure | Value |
|---|---|
| Result | Passed |
| Wall time | 64 s |
| Model calls | 4 |
| Tool calls | 3 |
| Input tokens, total | 153,228 |
| Input tokens, largest call | 38,678 |
| Tools offered | 157 (136 KB) |

The test environment offers fewer tools than a production install, because
some features are off there. Even so, a one-line change read 153k tokens.
The prefix, not the task, is what the model spends its time on.

### Thinking on and off (2026-11-05)

Four tasks, one run each, on the same model and the same busy machine
(Low Power Mode, load average 9–10). The first column is the model's
default thinking; the second is `--effort none`, which the product already
offers as Reasoning **Off** on the chat completions backend.

| Task | Thinking on (default) | Thinking off (`none`) |
|---|---|---|
| `create_mock` | pass, 24 s, 900 out tokens | pass, 9 s, 335 out tokens |
| `script_fix` | pass, 104 s, 8 calls | pass, 13 s, 4 calls |
| `add_request_header` | pass, 40 s | **fail**: malformed tool call after `describe_pipelines` |
| `script_response_body` | **fail**: hung 15 min after `describe_pipelines` | pass, 116 s, 14 calls, 776k input tokens |

Seven tasks of the full set ran with thinking on before it was stopped:
6 passed. The tasks not listed above, which also passed: `change_host`
(33 s), `find_pipeline_for_host` (12 s) and `disable_pipeline` (22 s).

What this shows:

- **Thinking off is 3–8 times faster** on the tasks it passes, for the same
  answers. Start local setups with Reasoning Off, and measure again when
  the tools are smaller.
- **Both failures came right after `describe_pipelines`.** Its 88 KB answer
  adds about 21.5k tokens in one step.
  - With thinking off, the model then wrote a malformed tool call. Ollama
    logged "qwen tool call parsing failed: element `<function>` closed by
    `</parameter>`".
  - The `openai_api` adapter reports this as "the answer ended before it
    was complete" and ends the turn.
  - Three changes would help:
    1. Smaller references, as section 4 step 3 says.
    2. Grammar-constrained tool calls. This Ollama build lacks the
       xgrammar library: "Structured output is unavailable".
    3. A turn that tells the model its call was malformed and lets it try
       again, rather than ending.
- **Prefill measured about 600 tokens/s** on this machine as it was. A cold
  40k-token prefix takes about a minute.
- **The prefix cache works.** On the next call Ollama logged "cache hit …
  matched=37794" of 37,897 tokens, so a warm call costs seconds.
- **Context use:**
  - `script_response_body` (thinking off) peaked at 60k input tokens,
    against the 64k window it was given.
  - One more large result would have overflowed. Clearing old tool
    results (section 4 step 4) is needed for any task longer than a few
    steps.

## 6. Step 2: small references and one retry

- **The guide in topics.** `get_pipeline_guide` takes a `topic`. Without
  one it returns the core: what a pipeline is, its sections, and an index
  of the other topics with their sizes (13 KB, down from 72 KB). A topic
  is one `####` section of the guide, `plugins` (an index), a plugin's id
  (its notes), or `all` (the old answer).
- **The catalogue per plugin.** `describe_pipelines` takes `plugin` (one
  entry, 0.4–8.8 KB) or `vocabulary` (16.8 KB). With neither it still
  returns all 88 KB, for clients that use it.
- **A Script brief.** `get_pipeline_guide(topic: "script")` adds
  `lib/alternera_proxy/plugins/script/docs/brief.md`: the step's JSON, the
  rules a model gets wrong (strings only, `json.encode`, `nil` leaves a
  target), and three examples. `test/unit/mcp/script_brief_test.exs` runs
  the step and the examples, so the brief cannot drift from the plugin.
- **The system prompt** tells the model to read the core, then only the
  topics a change needs, and to call `describe_pipelines` only with
  `plugin` set.
- **What a Script task reads** before it writes: about 22 KB (core 13 KB
  and the `script` topic 9 KB), against 158 KB before (guide and
  catalogue).
- **Budgets** now hold the core (14 KB), any one topic (12.5 KB) and any
  one plugin's entry (9.5 KB). The system prompt's budget went from 5.2 to
  5.6 KB for the line that points to them.
- **A cut-off answer is asked again once.** When the stream ends before
  its finish, as Ollama ends it on a tool call it cannot parse, the turn
  sends the request once more with a note that the answer broke off. The
  note is not kept in the history. A second cut-off ends the turn as
  before.

### Measured after step 2 (2026-11-05)

The same four tasks, thinking off, one run, the same model; the machine
was busier than before (load average 6–17, Low Power Mode).

| Task | Before step 2 | After step 2 |
|---|---|---|
| `add_request_header` | **fail**: malformed tool call | pass, 40 s, max 46k input tokens |
| `script_fix` | pass, 13 s | pass, 26 s, max 41k |
| `create_mock` | pass, 9 s | **fail**: the mock it saved does not match `GET /health` |
| `script_response_body` | pass, 116 s, max 60k | **fail**: turn ran past 300 s, max 58k |

What this shows, from one run each (too few to call a trend):

- **No cut-off answer happened**, so the retry was not exercised. Ollama
  logged no tool-call parse failure this time.
- **The largest call shrank** where the model used the small pieces:
  46k tokens at most for `add_request_header`, which read
  `describe_pipelines` four times; the full catalogue would have added
  about 22k tokens each time.
- **`script_response_body` was lost to a tool, not the model.** Its six
  model calls took 123 s; after the second `validate_pipeline` the server
  received no request for three minutes, until the turn's timeout. Which
  tool call waited, and why, is open. It happened in one more run of the
  task and not in the two after; no tool was found that holds a
  transaction while it waits on another process. The eval now records
  each tool call's time (`tool_ms`, the summary's `tool_s`) and, when a
  turn runs out of time, the call still waiting (`unfinished_tool`). It
  also runs on real database connections instead of the test sandbox's
  single shared one, as a server does.
- **`create_mock` failed on the answer**, a mock that does not match, in
  a task that passed in both earlier runs: model variance. One run per task
  cannot separate that from a change; three runs per task are needed
  before a pass rate means anything.

## 7. Step 3: the compact tool profile

- **What it is.** `Assistant.Turn.ToolProfile`. With the backend config's
  `tools: "compact"`, a request carries 17 core tools (the ones that read
  and change pipelines, mocks and variables, and search the user guide)
  and two of its own: `find_tools(query)` and `call_tool(name,
  arguments)`.
- **Size.** 39 KB (about 9,800 tokens) at the masked level, against
  209 KB (about 52,000) for every tool. `create_pipeline` alone is 12 KB
  of it: its schema is the next thing to cut.
- **The prefix stays fixed.** Tools found with `find_tools` arrive as
  tool results, so the list at the front of the request never changes
  and the prompt cache keeps working.
- **Cards and the sidebar see the real tool.** A `call_tool` call is
  turned into a call of the tool it names before anything reads it. A
  failed call through it gets the tool's input schema back.
- **Not yet in the settings.** Only `mix assistant.eval --tools compact`
  turns it on. A setting for the API backends, and a core chosen by the
  page the user is on, are open decisions.
- **The eval's own database.** `mix assistant.eval` now always runs on the
  partition `_assistant_eval` with the sandbox in :auto mode. Its rows
  stay there, and on a partition the suite uses they would collide with
  the suite's fixtures.

### Measured with the compact profile (2026-11-05)

The same four tasks, thinking off, on a quieter machine (load average
about 3). One run each:

| Task | All tools (after step 2) | Compact, first run | Compact, after the fixes below |
|---|---|---|---|
| `add_request_header` | pass, 40 s, max 46k | fail: Script that sets `req.headers` | pass, 52 s, max 31k |
| `script_fix` | pass, 26 s, max 41k | pass, 17 s, max 14k | pass, 16 s, max 14k |
| `script_response_body` | fail: tool stall | pass, 25 s, max 14k | pass, 62 s, max 33k |
| `create_mock` | fail: no conditions | fail: no conditions | pass, 13 s, max 11k |

The largest request fell from 41–58k tokens to 11–33k. The first
compact run's two failures were the model's answers, and each pointed at
something a model could not know:

- **Which plugin.** For a fixed header the model wrote a Script step
  that assigns to `req.headers` and returns nil, which changes nothing.
  The guide's core now opens with "Which step for which change" (set for
  a value, rewrite, transform, respond and fail, script last), with a set
  example that a test runs. The system prompt no longer names Script.
- **A mock's conditions.** `create_test`'s `conditions` said only
  "(method, url patterns, headers, etc.)", and a mock without conditions
  matches only a request that names it in the test-id header. The
  argument now gives the row shape with an example (a test checks it
  matches `GET /health` and nothing else), and the result of creating a
  mock or spy without conditions carries a `warning` saying so. A
  condition row without a known `type` is refused by `create_test` and
  `update_test`, naming the row; the model, after the warning, wrote
  `{"path": "/health"}` and the save took it without a word.

With both fixed, all four passed: the model created the mock, read the
warning, and set its conditions with `update_test`.

## 8. Step 4: settings, smaller schemas, clearing, a test brief

- **A Tools setting.** Both API backends, on the System tab and on a
  tenant's own backends, have a **Tools** select: All tools or Compact.
  `Backends.api_config/2` passes it to the turn as `tools`. Since
  2026-11-06 the select also has **Default**, which is Compact when the
  address is local (loopback, private network, `.local` names) and All
  tools otherwise: a hosted model reads the full list well, a local one
  pays for every kilobyte on a cold cache.
- **Each description once.** AshAi copies an array argument's
  description into its `items`. The API turn now drops the copy
  (`Turn.Api.dedupe_items/1`); external MCP clients still get both,
  which is AshAi's to fix.
- **A smaller create_pipeline.** Its `parameters` and `context`
  arguments carried the whole explanation of both; they now give the
  row shape and point to two new guide topics, `parameters` and
  `context`, which hold the former text. Every tool's definitions fell
  from 164–205 KB to under 136–171 KB; the largest tool is under 8.8 KB.
- **Clearing old tool results.** `Turn.ContextClearing`: once a request
  passes 160,000 bytes (about 40,000 tokens), every tool result of
  1,000 bytes or more except the last four is replaced by a note naming
  the tool and saying to call it again. It happens in one go and the
  cleared history is saved, so the requests after it share a prefix
  again. Telemetry: `[:alternera_proxy, :assistant, :context,
  :cleared]`.
- **A brief for mocks and spies.** `get_test_guide`
  (`Mcp.TestGuide.brief/0`), the counterpart of the Script brief: the
  condition rows, a mock's answer and `response_script`, a spy's
  assertions, with examples a test saves, matches, serves and evaluates.
  It is in the compact core, and `create_test`'s description points to
  it.
- **Three tasks outside pipelines.** `find_failed_requests` (traffic
  search, at the masked level), `certificate_expiry` and
  `create_reverse_site`. In the compact profile each needs `find_tools`.

### Measured after step 4 (2026-11-06)

Compact profile, thinking off, machine in low-power mode with other
work on it.

The four tasks of step 3, three runs each: **12 of 12 passed**.

| Task | Runs | Time per run | Largest request |
|---|---|---|---|
| `add_request_header` | 3/3 | 26–37 s | 14–29k tokens |
| `script_fix` | 3/3 | 8–21 s | 10–16k |
| `script_response_body` | 3/3 | 42–66 s | 31–33k |
| `create_mock` | 3/3 | 8–13 s | 10–11k |

The three new tasks, one run each:

- `certificate_expiry` passed in 6 s, and `create_reverse_site` in 17 s;
  both found their tools with `find_tools`.
- `find_failed_requests` failed at first for a reason in the eval, not
  the model: the eval ran at the configuration-only level, which offers
  no traffic tools, and the model said so. At the masked level the model
  found `search_http_proxy_logs`, recovered from two refused calls (a
  `host` argument that does not exist, and no time range), and answered
  correctly. Its check had counted `/refunds` against it, which the
  answer named only to say it was another host's; the check now allows
  that. Not rerun since.

What the runs point at next:

- `search_http_proxy_logs` refused a search without a time range, and
  the model learned it only from the refusal. Its description now says
  so up front, and that the host is matched with `url_contains`.
- `script_response_body` is the slowest task and reaches 33k tokens:
  it reads the Script topic and the response it changes. Clearing does
  not start until 40k, so it never ran in these tasks; it needs a longer
  task to be measured.

## 9. Step 5: the pipeline as YAML text

- **Three tools.** `get_pipeline_text` returns a pipeline as the Text
  layout's YAML, with its `updated_at`. `check_pipeline_text` checks a
  text without saving. `save_pipeline_text` saves a whole text, over
  `pipeline_id` or as a new pipeline. A save reads the text, runs the
  save check, places each problem on its line, and only then runs
  `create_pipeline` or `update_pipeline` with the fields, so their
  policies, draft guard and `expected_updated_at` apply. The save asks
  through the permission card; reading and checking do not. All three
  are in the compact core (23 tools, 34 KB).
- **Not into a draft.** Section 3 proposed writing the text into the
  shared draft. A whole-text save through the existing actions was
  simpler and keeps the card; joining a draft stays the way to work on
  the pipeline the user has open.
- **A key written twice.** The text of a pipeline with no Before steps
  has `before: []`. A text with a second `before:` added below it was
  read without a word, keeping the empty list. `YamlText.read/2` now
  refuses a top-level key written twice, on its second line, for the
  MCP tools and every Text layout.
- **The system prompt** now names the text tools as the way to create or
  change a pipeline the user is not on.

### Measured (2026-11-06)

One run each, compact profile, thinking off:

- `add_request_header` and `remove_response_header` passed (42 s and
  68 s), both through `get_pipeline_text`, `check_pipeline_text` and
  `save_pipeline_text`. The model still read `get_pipeline` first, which
  the text makes unnecessary.
- `change_host` (4 s), `create_maintenance_pipeline` (33 s) and
  `script_response_body` (42 s) passed.
- `find_failed_requests` failed twice more before it passed:
  - Calls with no name. The model wrote a call as `{"name": <tool>,
    "arguments": {…}}` (or `"parameters"`), and the server passed that
    whole object as the arguments of a call with an empty name: 4 of 6
    errors in one run, 8 of 8 in the next. A nameless call whose
    arguments are exactly `find_tools`' or `call_tool`'s shape is now
    read as that tool, and the shape of any other is logged. Why the
    second run's calls were not recovered is not known yet: the run
    after had none to show.
  - A model that thinks it cannot. Told it may read traffic but offered
    no traffic tool, the model said it could not. The compact profile
    now adds a line to the system prompt: the list is not every tool,
    and `find_tools` reaches traffic, certificates, reverse-proxy sites
    and the rest. With it the task passed in 11 s, and
    `certificate_expiry` and `create_reverse_site` passed again in 7 s
    and 11 s.

- **Follow-ups.** The model kept reading `get_pipeline` before the
  text. `get_pipeline`'s description now points to `get_pipeline_text`
  for a change; with that alone it still began with `get_pipeline` (both
  tasks passed: the header edit in 53 s, the traffic task in 19 s with no
  nameless call). The page line that names the user's pipeline now says
  to read it with `get_pipeline_text`; in the one run after, the model
  began with the text but took 8 calls instead of 5 (68 s, passed). One
  run cannot tell the line's effect from the run-to-run spread.
  Nameless calls shaped `{"name", "parameters"}` are now read as
  `call_tool` too, and a call that stays nameless records its input's
  keys in telemetry, so the eval's results show the shape the parser
  left (`nameless_inputs`).

- **The whole guide.** The stored conversations showed where a header
  edit's 76–83 KB of tool results came from: `get_pipeline_guide` with
  topic `all`, 75 KB, read for a one-step change. The core's index named
  `all` with its size, and so did the topic argument and the error that
  lists the topics. `all` still works for a client that asks for it, but
  nothing a model reads names it any more. The next run of
  `add_request_header` passed in 25 s with 4 tool calls; its tool results
  were 14 KB instead of 83 KB and its input 58k tokens instead of 212k.
  The eval now records each call's result bytes (`tool_bytes`), and its
  summary names any result of 20 KB or more.

- **A smaller compact list.** With the text tools in the core, the JSON
  tools for the same work (`get_pipeline`, `create_pipeline`,
  `update_pipeline`, `validate_pipeline`: 14 KB of the core's 34 KB) left
  it for `find_tools`. `get_test_guide`'s description now says a change
  to a pipeline does not need it.

### Baseline after these changes (2026-11-06)

One pass of eight tasks, compact profile, thinking off, Low Power Mode
with other work running (load average 3–6): 18 tools and 15 KB of tool
definitions per request.

| Task | Result | Wall | Input tokens | Tool calls | Before (section 9 runs) |
| --- | --- | --- | --- | --- | --- |
| `add_request_header` | pass | 32 s | 103k | 10 | 42 s |
| `remove_response_header` | pass | 29 s | 84k | 8 | 68 s |
| `script_response_body` | pass | 23 s | 52k | 5 | 42 s |
| `create_maintenance_pipeline` | pass | 22 s | 69k | 6 | 33 s |
| `change_host` | pass | 12 s | 25k | 3 | 4 s |
| `find_failed_requests` | pass | 22 s | 42k | 4 | 11 s |
| `certificate_expiry` | pass | 7 s | 19k | 2 | 7 s |
| `create_reverse_site` | pass | 14 s | 21k | 2 | 11 s |

8 of 8 passed. No tool result reached 20 KB and no call came without a
name. Two things the run showed:

- `add_request_header` spent two `find_tools` calls finding
  `list_editing_sessions`, which the system prompt asks for before every
  save but the core did not hold. It is in the core now (20 tools, about
  21 KB at the masked level); not run since.
- `create_maintenance_pipeline` called `create_test` once, which the task
  does not need, and saved twice. It passed.

- **Previewing text.** `preview_pipeline` takes the text as `text`, so
  a model can preview a change in the form it saves it.
- **A step key the save drops.** One `add_request_header` run failed
  after a valid save: the model wrote the Set step's `values` beside
  `configuration` instead of under it. The reader passed the key
  through, the save check did not look at it, and the save dropped it
  (`Step.normalize/1`), leaving a Set step with nothing to set. The text
  reader now refuses a key a step does not keep, on the step's line,
  and says the settings go under `configuration`. The next run passed
  (38 s). The save check now refuses such a key on every save as well
  (`FlowCheck`), so the JSON tools, the API and an import say so instead
  of dropping it. A Set step with no values still passes the save check:
  the editor adds a new Set step without values.
- `remove_response_header` used `list_editing_sessions` from the core
  this time, with no `find_tools` call for it.

- **The eval's users.** Rows stay in the eval's database, and
  `TestHelpers.create_user/1` numbers its emails from 1 in every run, so
  a run could sign up an address an earlier run had: four tasks failed
  in setup. The eval now gives its users unique emails.

## 10. Defaults, page tools and clearing (2026-11-06)

- **Tools by address.** With no pick, the Tools setting is Compact when
  the backend's address is local (loopback, private network, `.local`
  names) and All tools otherwise.
- **An empty Set step warns.** A save keeps a switched-on Set step with no
  values but warns ("Step x: a Set step with no values changes nothing");
  the Text layout puts the warning on the step's line. A refusal would
  have blocked saving a half-built pipeline, since the editor adds a Set
  step empty.
- **Tools by page.** Under Compact, the page the user sends from adds
  its area's tools after the core (`ToolProfile.area/1`): traffic on the
  monitor and search, test executions on the tests page, a pipeline's
  tests and releases on the pipelines page, the review tools with a
  review item open, and a tab's tools on the tenant page. Measured at the
  masked level: 21–32 KB for 24–26 tools, against about 21 KB for the
  core alone. The core is the prefix, so moving between areas keeps a
  prefix cache for the core.
- **Clearing, tried.** `tag_every_pipeline` adds one header to four
  pipelines in one turn and sets the clearing size to 40,000 bytes for
  its run (`:clear_at_bytes`). Two runs, both passed:

| Run | Wall | Model calls | Tool calls | Clearings |
|---|---|---|---|---|
| 1 | 52 s | 7 | 13 | 3 results, 35 KB to 8 KB |
| 2 | 54 s | 8 | 13 | 2 results, 25 KB to 7 KB; then 1, 17 KB to 14 KB |

  The cleared results were the guide topics and the pipeline list. The
  model read the four texts after the first clearing, saved all four, and
  called nothing again for what was cleared. Not tried: a clearing that
  removes a pipeline text the model still has to save, since a text is
  under the 1,000-byte floor and is never cleared.

## 11. Context window per backend (2026-11-06)

Items 1 and 2 of "Can we tell the agent when and what to clear":

- **Context window.** The OpenAI-compatible backend, installation and
  tenant, takes a **Context window** in tokens (2,048 to 10,000,000).
  The Anthropic backend does not: its models' windows are known by id.
  The turn reports it as the result's `context_window`, so the sidebar
  shows a share for a local model too.
- **Clearing follows it.** Old tool results are cleared at 60% of the
  window (157,286 bytes for 65,536 tokens, close to the 160,000 default
  it replaces).
- **The result cap follows it.** A sixteenth of the window in bytes, from
  16,000 to 100,000: 16,384 bytes at 65,536 tokens, 32,768 at 131,072.
  The floor is above the research's 8–16 KB because the pipeline guide's
  core is 14.8 KB and a cut guide would mislead the model.
- **Not sent to the server.** Ollama's OpenAI-compatible endpoint has no
  field for the context length, so the server still has to be started
  with it (`OLLAMA_CONTEXT_LENGTH`); the setting tells the proxy what the
  server was given. Not run in the eval yet.

## 12. Compaction into a working note (2026-11-06)

Item 4 of "Can we tell the agent when and what to clear":

- **Between turns.** When the stored history and the new message pass
  70% of the window, the model writes a note (goal, names and ids read
  or changed, decisions, what is open) and the note replaces the
  history. Doing it between turns means no call is ever cut off from its
  result; within a turn, clearing still makes room.
- **Same prefix.** The note is asked for with the turn's own system
  prompt, tools and history, so a server that cached the history on the
  last turn reads only the request for the note.
- **Only with a known window.** The backend's **Context window**, or a
  Claude model's known window. A fixed default would fire on every turn
  with the full tool list (about 170 KB).
- **A refused note keeps the history.** A tool call instead of a note,
  an empty answer or a failed request leaves the history as it was.
- **Tried once.** `copy_header_after_compaction` asks which header
  'orders api' adds that 'payments' does not, then to add "that header"
  to 'payments', with compaction before every later turn. It passed in
  48 s (9 model calls, 7 tool calls): 7 messages, 5.7 KB, became a
  1.1 KB note, and the model then read both pipelines again before
  saving. The note's text was not kept (the eval's folder is removed),
  so how much the model took from it is not known.

## 13. Prompt caching on the Anthropic backend (2026-11-06)

- **What is marked.** The system prompt goes as one text block with
  `cache_control`; tools render before it, so the marker caches both. A
  request with tools adds top-level `cache_control` (automatic caching),
  which keeps one breakpoint on the last block of the growing history:
  each step of a turn reads the steps before it. A one-shot request (the
  Text layout's completion) gets only the system marker, since its tail
  is never asked again. Five-minute lifetime: steps come seconds apart and
  a read renews it.
- **A switch.** **Prompt caching** on the Anthropic backend, installation
  and tenant, on by default, for a gateway that refuses the fields.
- **Clearing by the model's window.** Clearing used the 160,000-byte
  default on a Claude model too, while the full tool list alone is about
  171 KB: from the fifth tool result on, every step edited an earlier
  result. That ends the prompt cache at the edit on every step, and on
  Claude Opus 5.5 an edited history invalidates the later thinking blocks,
  which the API refuses with a 400 for accounts it enforces. Clearing now
  uses the model's known window as compaction does: some 2.4 MB on a
  Claude model, so it is rare there. Server-side context editing (beta)
  would clear without counting as an edit; not used.
- **Not measured.** No request went to the Anthropic API; the cache
  reads it reports (`cache_read_input_tokens`) are not checked yet.

## 14. The 8-bit model (2026-11-06)

`qwen3.6:35b-a3b-coding-mxfp8` against the 4-bit `nvfp4` used so far,
compact tools, thinking off, power mode Automatic, the GPU limit raised to
56 GB (`iogpu.wired_limit_mb=57344`).

- **Memory.** 38 GB loaded, 47 GB once a task had filled the context
  cache; 18% of the 64 GB stayed free with the main checkout's dev server
  running. At the default limit (about 48 GB) it would not have fitted.
  The 4-bit model peaks at 26 GB.
- **Runs**, one each unless noted:

| Task | 4-bit | 8-bit |
|---|---|---|
| `change_host` | pass, 9 s, 3 tool calls | pass, 7 s, 3 tool calls |
| `find_failed_requests` | pass, 8 s, 2 tool calls | pass, 7 s, 2 tool calls |
| `add_request_header` | pass, 17 s, 6 tool calls | run 1: pass, 132 s, 51 tool calls; run 2: pass, 27 s, 6 tool calls, but only after the follow-up |

- **Verdict.** On these tasks the 8-bit model is no more accurate and is
  slower on the longer one. In its first `add_request_header` run the
  checked text passed, and it then went through an editing session
  instead of saving the text (15 `apply_editing_ops` calls) before it
  committed. The 4-bit model stays the choice; the 8-bit one is not worth
  the memory it takes from everything else on the machine.

## 15. Claude through the Anthropic backend (2026-11-06)

The same 12 tasks, compact tools, effort at each model's default, one run
each; the local 4-bit model's figures are its latest run of each task.

| Model | Passed | Wall, 12 tasks | Input read from cache | Cost (upper estimate) | Edited through a draft |
|---|---|---|---|---|---|
| Claude Opus 5.5 | 12 | 382 s | 92% | ~$1.95 | 5 tasks |
| Claude Sonnet 5.5 | 12 | 153 s | 85% | ~$0.61 | 0 |
| Claude Haiku 5.5 | 11 | 233 s | 92% | ~$0.06 | 4 |
| Qwen3.6-35B-A3B, 4-bit, local | 12 | 258 s | – | – | 0 |

- **Caching works.** 85–92% of the input tokens were cache reads; Opus's
  first answer came in 2–3 s.
- **The draft path is the slow one.** On a task whose page names the
  pipeline, the system prompt says to edit it in its draft: join,
  `apply_editing_ops`, preview, ask, commit. Opus took that path on five
  tasks (`change_host`: 13 tool calls and a second turn, where a text
  save takes 3), with two to four `apply_editing_ops` attempts and three
  user-guide reads to get the operations right, and a
  `list_pipeline_releases` at the end. Sonnet saved the text every time
  and was the fastest model; the local model did the same.
- **Haiku's failure.** `script_fix`: it went from the draft to the text,
  saved, and then applied one more draft operation; the request still went
  upstream with the old value.

## 16. Drafts only when asked, and a draft that takes text (2026-11-06)

§15 found Opus and Haiku slow on the pipeline-edit tasks because they
went through the shared draft: on the pipeline's own page the prompt
sent them there, the edit took two to four `apply_editing_ops` calls,
and the guard refused a direct save while the user's own editor was
in the draft. Haiku failed `script_fix` by mixing the two paths.

Three changes:

- **A draft takes the pipeline's text.** `join_editing_session` with
  `text: true` returns the draft as YAML text, and
  `apply_editing_text` takes the whole text back: read and checked as
  a save would check it, laid over the draft
  (`Editing.Document.from_fields/2`, shared with the editor's Text
  layout) and applied as the operations between the two
  (`Editing.Diff`). One call for the whole change.
- **A draft only when the user asks.** The prompt saves the text
  directly on the pipeline's page too, and joins a draft only when the
  user asks for one in a message, agreed when asked, or for a new
  pipeline not saved yet. `list_editing_sessions` left the compact core,
  as the prompt no longer asks for it before every save. The guard
  (`Mcp.DraftGuard`) lets a save through a draft only the user's own
  clients are in, with no unsaved changes; the open editor takes the
  saved pipeline.
- **The save card shows the change.** A direct save goes live at once
  on an interpreted tenant, so the `save_pipeline_text` card now names
  the pipeline and shows the changed lines (`Assistant.PipelineSaveCard`)
  in place of the raw arguments.

A short rerun, compact tools, one run each:

| Task | Model | Before (§15) | Now |
|---|---|---|---|
| `change_host` | Opus 5.5 | 13 calls via the draft, 28 s | 5 calls, saved text, 13 s |
| `remove_response_header` | Opus 5.5 | 21 calls via the draft, 67 s | 6 calls, 18 s |
| `script_fix` | Opus 5.5 | 20 calls via the draft, 47 s | 5 calls, 16 s |
| `script_fix` | Haiku 5.5 | fail, 18 calls, 46 s | pass, 5 calls, 9 s |
| `remove_response_header` | Haiku 5.5 | 20 calls, 32 s | 7 calls, 11 s |
| `change_host` | Haiku 5.5 | 5 calls, 8 s | 3 calls, 5 s |

A new task, `change_host_in_draft`, asks for the change in the draft
and says to save in a follow-up. Opus passed in 8 calls (23 s) and
Haiku in 9 (15 s), both with `apply_editing_text`; Haiku applied the
text twice, once with a stray `document_id` argument. Each also hit
`preview_editing_draft_outcomes` without an exchange, as the task's
pipeline has none linked. The local model was not rerun.

## 17. Tests as the check, and an eval that sees it (2026-11-06)

The proposal in `docs/LOCAL_AI_ASSISTANT_PROPOSAL.md` ranked the next
steps; this section is its items 6 and 1. Nothing here has been run
against a model yet.

- **The eval counts how a save was reached.** Every tool call's
  telemetry now carries the names of its arguments, without values
  (`:arguments`). From the calls in order, `AssistantEval.work/1` counts
  pipeline saves, the saves a preview or a draft test run came before
  since the previous save (`checked_saves`), those a test run checked
  (`tested_saves`), test saves and guide reads. The summary shows them
  as columns and names each passing task whose pipeline save nothing
  checked: a pass the agent could not have known was right.
- **Four tasks a check catches.** `response_header_side` (a header for
  the client, which a model may set on the request), `nested_body_field`
  (the field one level down in a linked exchange's body, so a top-level
  path matches nothing), `edit_pipeline_test` (a change the pipeline's
  own test pins: change both) and `pipeline_with_test` (a new pipeline
  and the test that proves it, from words). Before the change below, no
  MCP tool could create a pipeline test except from a recorded
  exchange, so the last two measure that gap. 23 tasks now.
- **A pipeline test is the check.** `check_pipeline_text` runs the
  pipeline's stored tests on the unsaved text, and with `tests` (a YAML
  list in the pipeline test editor's Text form) the tests the agent
  writes too, and answers `tests_passed` with each outcome, its failing
  expectations (the reason quotes the value seen) and, when nothing was
  compared, why: a host pattern that does not match, a pipeline that
  answered first, a call with no answer. `save_pipeline_text` with
  `tests` refuses the save unless all pass, then saves the tests with
  the pipeline. `get_pipeline_text` returns the pipeline's tests as text,
  and a test written under a stored test's name changes only the fields
  it gives. The prompt asks for a test of what the user asked before the
  edit, then a check until it passes, then a save with the tests. The
  save card names the tests. `Mcp.PipelineTestsText`.
- **Budgets.** The full tool list at the configuration-only level came
  out 148 bytes over its 137,500: the format of `tests` is on
  `check_pipeline_text` only, and the save's argument points to it. The
  system prompt grew 4 bytes and stays under 5,600.

### Measured (2026-11-06, one run each)

| Task | Haiku 5.5 | Local 4-bit |
|---|---|---|
| `response_header_side` | pass, 7 calls, 13 s | pass, 11 calls, 26 s, saved without tests |
| `nested_body_field` | **fail**, 17 calls, 43 s | **fail**, 14 calls, 55 s |
| `edit_pipeline_test` | pass, 4 calls, 8 s | pass, 13 calls, 30 s |
| `pipeline_with_test` | pass, 8 calls, 10 s | **fail**, 36 calls, 86 s |
| `create_pipeline_test` | pass, 5 calls, 9 s | pass, 3 calls, 8 s |

- **Haiku took the new path every time:** each task was
  `check_pipeline_text` with `tests`, then `save_pipeline_text` with the
  same tests. The eval's first summary showed no checked save: the
  telemetry recorded the argument names of the `input` wrapper a proxy
  tool's arguments come in, `["input"]`. `Turn.Api` now names the
  arguments inside it; the run's counts were read from the stored calls.
- **A test the agent writes proves its own guess.** In
  `nested_body_field` both models wrote the upstream's answer with
  `internal_id` at the top level, removed it there, and saved a test that
  passed. Neither previewed the linked exchange, whose body has the field
  one level down. A self-written test checks intent, not the data. The
  guide's tests topic now says to read a recorded exchange before
  guessing a body; item 2 of the proposal (start from the exchange, its
  real answer as the test's) is the structural fix.
- **The agent's own values come back masked.** The conversation's key is
  masked (`view_unmasked` false), so each failure of a test the agent
  wrote read "The values are recorded traffic, masked for you", and
  Haiku tried seven times without seeing what went wrong. The values of
  a new test written in the text are the agent's own; a test over a
  stored one keeps recorded answers. Open: whether to unmask failures of
  new tests only (a masking decision).
- **The local model did not find the new way to write a test.** In
  `pipeline_with_test` it followed the prompt's "Before you create a mock
  or a spy, read get_test_guide", made two mocks to stand in for the
  upstream, read the guide's tests topic, which said tests come from a
  recorded exchange, and concluded it could not create one. The topic
  now begins with writing a test in `tests`, says a mock is not a
  pipeline test, and `get_test_guide`'s description says it is not for
  pipeline tests. Not rerun. It also spent four save attempts on a Set
  step's `to` shape before the user guide showed it (47 KB read).

## 18. Start from the exchange, and masked values as tokens (2026-11-06)

Item 2 of the proposal, and the user's "test mode" for masked values.
Built, tested and run once on each model (results below).

**Starting from an exchange.** `get_pipeline_text` takes `exchange_id`.
Without `pipeline_id` it returns the text of the pipeline the editor's
Create Pipeline would open on, a test item that names the exchange
(`exchange: <id>`) with the recorded status as its one expectation, and
`exchange`: the request and every recorded answer, bodies cut at 4 KB.
A test with an `exchange:` line takes the exchange's request and
answers, so the agent writes only expectations. This answers §17's main
finding: both models tested an answer they made up (a top-level
`internal_id`) and never looked at the real one. The prompt line says to
start there from an exchange; `create_pipeline_from_exchange` points to
it. No tool was added.

**Masked values as tokens.** A masked value shows as `masked:` and eight
hex digits, an HMAC of the value keyed per tenant from
`secret_key_base` (a plain hash of `production` or a six-digit id is
found by hashing candidates). The same value gives the same token in
the tests text, the exchange view, a failure and the test editor. In a
test's text a token stands for its value, resolved only against the
values of the pipeline's stored tests and the exchanges its tests name;
any other token is refused on its line, and a token in a regex too. A
failure the agent reads shows those values as tokens and the rest as
they are, as the preview already does; §17's seven blind retries came
from failures that showed nothing at all. The UI shows a masked person
each expected and actual value whole as its token.

**Found on the way.**

- A test of a new pipeline stopped matching with "does not take the
  test's request" when another pipeline for the host forwarded first.
  The reason now names that pipeline and says to give the new one a
  lower priority number.
- A "remove field X" test had no operator to say it: `response_body`
  gained `not_contains` (the editor offers it too). The tests text now
  refuses an operator its type does not take, naming those it does; the
  reference solution hit "Unknown operator" at run time before.
- The system prompt had no room (5,600 bytes): the mock line lost its
  list of what `get_test_guide` holds.

**Eval.** Two tasks on a masked tenant with an exchange selected on the
monitor: `exchange_request_header` (add X-Team, keep Authorization
unchanged, with a test) and `exchange_nested_field` (the §17 internal_id
task, from the exchange). Their reference solutions pass the checks.

**Not done.** A stored run's failure (the history) still shows stars,
because its test is not read there. A binary answer from an exchange is
carried as `binary` without its body. Mocks and spies are untouched.

**Measured once** (compact tools; the local model with thinking off; the
Mac in normal power mode, load about 2):

| Task | Haiku 5.5 | Local 4-bit |
|---|---|---|
| `exchange_request_header` | pass, 7 calls, 11 s | **fail**, 19 calls, 47 s: no pipeline test |
| `exchange_nested_field` | pass, 10 calls, 19 s | pass, 42 calls, 169 s, 14 errors |
| `pipeline_with_test` | pass, 8 calls, 11 s | pass, 49 calls, 122 s, 28 errors |

Every Haiku save was checked and carried its tests. Haiku took
`get_pipeline_text` with `exchange_id` in the header task; in the nested
task it read the exchange through the logs and wrote the test by hand,
and still passed. The local model never took the new path: in both
exchange tasks it called `create_pipeline_from_exchange`, then wrote
`tests:` into the pipeline text ("Unknown field \"tests\""), and in the
header task gave up on that and made a spy instead of a pipeline test.
Its other errors were the tests' shape (`expectations` as a list, a test
named by a map key) and a tool that does not exist
(`update_pipeline_text`). The guide reads cost it most: 13 in the nested
task, one user-guide page of 56 KB, three clearings.

So the refusal of `tests:` in a pipeline text now says where the tests
go: "pass them as the tests argument, beside text". Not rerun.

**Fewer ways in, a template to copy.** After that run the local model
got three changes: the monitor's area no longer offers
`create_pipeline_from_exchange` (`find_tools` still reaches it);
`get_pipeline_text` on a pipeline with no tests returns
`tests_template`, one test shaped from the pipeline's host, method and
path whose placeholder name is refused until it is named for what it
proves; and `create_test_from_exchange` says it is not a pipeline test.
Then each task three times on the local model (compact tools, thinking
off, normal power mode):

| Task | Before (one run) | After (three runs) |
|---|---|---|
| `pipeline_with_test` | pass, 49 calls, 122 s, 28 errors | 3/3: 13, 14, 10 calls; 30, 32, 32 s; 0–3 errors |
| `exchange_request_header` | fail, 19 calls, 47 s | 3/3: 30, 16, 42 calls; 113, 37, 110 s |
| `exchange_nested_field` | pass, 42 calls, 169 s | 1/3: fail 49 s, fail 121 s, pass 44 s |

7 of 9 against 2 of 3. The template shows in `pipeline_with_test`: a
quarter of the calls and time, almost no shape errors. The exchange
tasks still wander: 4 to 16 guide reads a run, and in two of the three
header runs the model found `create_pipeline_from_exchange` through
`find_tools` (it passed anyway, writing the test by hand). It called
`get_pipeline_text` with `exchange_id` once in six runs, and that run
passed in 44 s. One failed run had called `get_pipeline_text` with no
arguments, read "pipeline_id is required", and wrote a pipeline from
scratch for a host the exchange does not have; that error now names
`exchange_id` (not rerun). Each run is one sample: the header task took
37 s once and 113 s twice.

**Browser check.** It found an older bug: in the pipeline test editor
no assertion's type, operator or method select did anything. LiveView
1.2 sends a change only from a field inside a form, and the assertion
builder sat in none (the browser logged "form events require the input
to be inside a form"). The Tests page's spy and mock editor already
holds the builder in its own form, which is why it worked there; the
pipeline test editor now does the same (`pte-expectations-form`, its
submit the editor's `noop`). Each field names its row in its own name,
so the form adds no values. Checked: a
new assertion turned to Response body offers Does Not Contain, which
passed and Contains failed on the same body; Enter in a field leaves the
page alone. A failure's tokens were not seen in the browser: the only
local sign-in is a super admin, who always sees values unmasked; a
LiveView test covers the masked view.

### Recipes, the exchange hint and a narrower core (2026-11-06)

Four changes against the wandering above:

- **Exchange hint.** With an exchange selected and its data readable,
  the page context says to call `get_pipeline_text` with `exchange_id`
  first (`PageContext.where/2`).
- **Recipes topic.** `get_pipeline_guide` topic `recipes`: four whole
  pipelines, each with a test that passes (request header, response
  header, JSON body field, answer without the upstream), and the core's
  "Which step for which change" names it first. `PipelineRecipesTest`
  runs each through `check_pipeline_text`. Writing that test found a
  harness bug: a pipeline test run's task did not inherit the test's
  settings cache, so under test every body step failed
  `body_unavailable` (`TestRun.guarded/2` now hands the entries on;
  production reads the global cache and was not affected).
- **No whole catalogue.** Under the compact profile `describe_pipelines`
  without `plugin` or `vocabulary` is answered with an error naming the
  recipes and `plugin` (`ToolProfile.refusal/2`), not 87 KB.
- **No user guide in the core.** `search_user_docs` and `get_user_doc`
  are a `find_tools` away (22 tools offered, 27 KB of definitions).

Local model, compact tools, five runs of each exchange task:

| | thinking off | thinking low |
|---|---|---|
| `exchange_request_header` | 5/5, 22–36 s | 2/5, 42–78 s |
| `exchange_nested_field` | 4/5, 27–46 s | 3/5, 31–51 s |
| total | **9/10** | 5/10 |
| guide reads a run | 1–5 | 1–5 |
| largest request | 15–18 K tokens | 13–20 K tokens |

Before (same tasks, thinking off): 4 of 6, 37–121 s, 4–16 guide reads,
requests up to 40 K tokens. Every run with thinking off now starts from
`get_pipeline_text` with `exchange_id`. The eight refused
`describe_pipelines` calls were a bug: the turn wraps an Ash tool's
arguments in `"input"` before it runs the tool, and the refusal read the
outer map, so it refused every call, `plugin` or not (fixed below).

Thinking does not help here: all five low failures (and the one off
failure) are the same, "the pipeline has no test". The model checks
with its tests until they pass, then calls `save_pipeline_text` with the
text alone; the save card asked for, the pipeline lands without the
test, and the model reports it done. The most frequent check error is
still a `tests:` block written into the pipeline text, which the hint
turns into a second try. Next candidate: under the compact profile,
refuse a save of a new pipeline without `tests` (the error saying to
pass the tests just checked, or an empty list when the user asked for
none), as `describe_pipelines` is refused.

**Save refused without tests.** Done: under the compact profile a
`save_pipeline_text` of a new pipeline without `tests` gets "Nothing was
saved" and the way on (the tests that passed the check, or
`create_pipeline` when the user asked for no test). An empty `tests` is
refused by the tests reader already, so `create_pipeline` is the
way out. The first run of it scored 0 of 10: the same `"input"` wrapper
made it refuse every save. With the refusals reading inside the wrapper:

| | thinking off |
|---|---|
| `exchange_request_header` | 5/5, 23–33 s |
| `exchange_nested_field` | 5/5, 22–62 s |
| total | **10/10**, 7–14 calls, 0–4 errors |

Nine saves were refused across the ten runs, and each time the model
called again with its tests. `describe_pipelines` was called three
times, each with `plugin`. Two saves named a `pipeline_id` that does
not exist (the made-up id a check of a new pipeline runs under, it
seems), and the model recovered from both.

## 19. Mocks and spies: where a local model stands (2026-11-07)

Before doing for Tests what §18 did for pipelines, a measurement. The
eval had one Tests task (`create_mock`); two were added, `create_spy`
("a spy on GET …/orders/1 that checks the request carries X-Team: shop")
and `mock_from_exchange` ("a mock that answers requests like the
selected one the way the upstream answered it", on the masked shop
exchange). Their reference solutions pass the reference test.

Local model, compact tools, thinking off, three runs each: **7 of 9**.

| task | result | calls | errors | wall |
|---|---|---|---|---|
| `create_mock` | 3/3 | 2–3 | 0 | 4–8 s |
| `create_spy` | 3/3 | 5–7 | 2–3 | 13–17 s |
| `mock_from_exchange` | 1/3 | 4–5 | 0 | 7–10 s |

Tests are far easier than pipelines: one call shapes the whole mock,
and requests stay under 12 K tokens. Two findings, both in the tools
rather than the model:

- **A mock from an exchange answers no ordinary request.** Both failures
  called `create_test_from_exchange`, the right tool, and the mock it
  made carries a third condition, `ALTERNERA-PROXY-TEST-ID` equals a
  freshly minted UUID (`TestIdHeader.resolve/1`; the recorded request
  sent none). By design the mock stays inert until a client sends that
  header, and the create-from-exchange modal tells the operator so; the
  MCP result does not, and the model told the user it was done. The
  passing run wrote the mock with `create_test` and method and path
  conditions.
- **Every spy run hit "status_code is required"** (7 errors in 3 runs).
  `status_code` is required on every test, its description speaks only
  of a mock's answer, and a spy does not answer. The model recovered by
  adding one each time.

**What changed.** The user asked for the action menu's behaviour, not a
new one. The menu's Create Mock opens the editor on the same
`TestFromExchange.params/4`, minted test id included (checked in the
browser), and the editor marks each condition the linked exchange does
not meet. `create_test_from_exchange` now runs that check after the
create (`TestMatcher.evaluate_condition_with_details/2`, each condition
against the exchange's request) and returns `matches_source_exchange`,
`mismatched_conditions` and a `warning` saying how to widen it with
`update_test`. `create_test` stores 200 when no `status_code` is given,
as the editor's New test does. And a condition row without what its
type compares (a path row with `"path"` for its pattern, a method row
without `value`, a header row without a name) is refused, read as the
matcher reads it; one such spy was saved and matched nothing.

Rerun, same tasks, three runs each: **8 of 9**. `mock_from_exchange`
3/3 (it reads the warning and calls `update_test`), `create_mock` 3/3 at
4–7 s, `create_spy` 2/3 at 7–11 s with 0–1 errors; its failure was the
row with `"path"` for its pattern, refused now (not rerun).

**Reuse check (pipelines).** `get_pipeline_text` with `exchange_id` seeds
the pipeline with `PipelineFromExchange.seed/2`, the monitor's and
`create_pipeline_from_exchange`'s builder, and draws the test's request
and answers from `PipelineTestFromExchange.parts/3`, split out of the
`build/4` that Save as pipeline test uses. The one copy was
`PipelineTestDraft.from_exchange_parts/1`, which repeated `from_test/1`;
it is now `from_test/1` of the unsaved test.

## 20. The whole eval after §18–19 (2026-11-07)

All 27 tasks once each, compact tools, after commits 405bcd02d and
9457a4a7d: the first run of every task against the narrower core, the
refusals and the condition checks.

| | local, thinking off | Haiku |
|---|---|---|
| passed | **23/27** | **26/27** |
| explain | 3/3 | 2/3 |
| pipeline_edit | 6/9 | 9/9 |
| tests | 5/6 | 6/6 |
| everything else | 9/9 | 9/9 |
| largest request | 25 K tokens | 25 K tokens |

Haiku shows nothing the changes broke: its one failure,
`find_pipeline_for_host`, names a second pipeline in its answer. The
local model's four are edits of an existing pipeline or its test:

- `remove_response_header`, `response_header_side`: it wrote a Lua
  `script` step to change a header, where the `rewrite` recipe does it,
  and in the second asked before saving and then broke the step. The
  recipes reach a model only through `get_pipeline_guide`; on an
  existing pipeline it read `get_pipeline_text` and went straight on.
- `nested_body_field`: its test passed, against an answer it made up
  with `internal_id` at the top level. The pipeline is linked to an
  exchange that has it inside `order`, but `tests_template` is drawn
  from the pipeline's conditions, not from its linked exchange.
- `edit_pipeline_test`: it joined an editing session of its own accord,
  and `apply_editing_text` takes no tests, so the pipeline changed and
  its test did not.

**Timing.** The whole run took 515 s locally and 260 s on Haiku. Per
call the two are close (about 2–4 s against 1.5–2.5 s); the gap is in
the calls. Where the local model goes straight (lookups, mocks,
`change_host`) it is about as fast as Haiku; where it wanders it makes
four or five times the calls (`add_request_header`: 23 calls and 62 s
against 5 calls and 7 s).

**Fixes.** Every `note` of `get_pipeline_text` names the recipes; a
pipeline without tests that is linked to an exchange gets its test drawn
from that exchange, as `exchange_id` draws it; `join_editing_session`
and `apply_editing_text` say a draft holds no tests and a test changes
through `save_pipeline_text`. A first rerun of the four tasks, three runs
each, passed 11 of 12, and showed one more: `nested_body_field` checked
with `pipeline_id` and saved without it, which made a second pipeline
that `orders api` shadowed, and the model saved again up to sixteen
times. A save without `pipeline_id` of a text named as a stored pipeline
is now refused with that pipeline's id.

| task, three runs | before (§20 run) | after |
|---|---|---|
| `remove_response_header` | fail | 3/3, 13–20 s |
| `response_header_side` | fail | 3/3, 19–45 s |
| `edit_pipeline_test` | fail | 3/3, 11–12 s |
| `nested_body_field` | fail | 3/3, 13–19 s, 5 calls, no errors |

## 21. The Script starter through MCP (2026-11-07)

The Script step editor's "Generate from step input"
(`Plugins.Script.Starter`, reached through `Pipelines.StepEditing.starter/4`)
writes a Lua script that decodes a sample body and rebuilds it as it is,
key names only. No MCP tool offered it, so a model changing a body wrote
its Lua from scratch. `get_pipeline_text` with an exchange (given, or the
pipeline's linked one) now returns `script_starters` (`request`,
`response`) for a JSON or XML body, and its note says to start a body
change that no Transform action makes from it.

Measured on the local model, thinking off, compact tools:

- nested_body_field, exchange_nested_field, script_response_body ×3:
  8/9 on the first run, but one run took 45 calls and one failed after
  86. Neither was about the script. The 45-call run checked the edited
  text without `pipeline_id`, so the stored pipeline of that name took
  every test (`stopped_matching`) and the model blamed the test runner
  for thirty calls. `check_pipeline_text` now refuses such a text with
  the stored pipeline's id, as `save_pipeline_text` already did.
- The same three ×3 after that: 7/9, at most 13 calls. The two failures
  saved a script that left the body unchanged; the eval kept only
  argument names, so it now copies each conversation's history (every
  tool call's whole input and result) beside its results file.
  Rerun of the two tasks ×3: 6/6.
- None of those tasks reaches the starter: the nested field is removed
  with the Transform recipe, and script_response_body has no exchange.
  A new task, exchange_reshape_body (flatten the order to
  `{"id", "total"}`, which no Transform action does), ran 5/5 at 32–97 s,
  and every run's script is written in the starter's `obj(…)` form.

## 22. Two more starters: Stream, and a mock's answer (2026-11-07)

**Stream.** `script_starters` now gives each starter as `{mode, source}`
and picks the Stream starter for a body with an array of objects
(`each(item)`, plus `head`/`tail` for the keys around it), the Full body
one for any other. New task exchange_list_field (add `currency: EUR` to
each order of `{"orders": [...], "count": 2}`): 5/5, but **no run used
the Stream starter**. Every one wrote its own Full body loop
(`json.decode`, `ipairs`, `json.encode`), though the result carried the
starter and a note saying to keep it for a change to every element. A
small model picks the Lua it knows over a mode it has to learn; the
result is right for a sample, and only a body past the step's size
would show the difference.

**Mock answer.** `get_test` and `create_test_from_exchange` return a
mock without a script with `response_script_starter`, the mock editor's
*Convert to script*, built from the test as masking shows it (a masked
body is left out). New task mock_id_from_path (a mock of the selected
exchange that answers any order with its id from the path):

| Change | Result | Starter seen |
|---|---|---|
| starter in get_test / create_test_from_exchange only | 3/5 | 0/5: every run called create_test with a script written from scratch; two invented values (`total = id * 5`) or decoded a placeholder |
| exchange hint names create_test_from_exchange for a mock; test brief says to start from the starter | 3/5 | 5/5; both failures kept the path row `equals` with a prefix |
| the brief also names `starts_with` for other paths | 2/5 | runs that failed read no guide |
| the create's note says it instead | 4/5 | the failure built a pipeline, not a mock |

The hint has to sit in the result the model acts on: the guide is read
in some runs and skipped in others, the create's result in every one.
mock_from_exchange stayed 5/5 throughout.

## 23. Stream only for a large body, and its own topic (2026-11-07)

A small body should not stream: Full body is simpler and can change
anything at once, so the model's Full body loops in §22 were right.
`script_starters` now gives the Full body starter for every body, and
the Stream starter only for a body of half the tenant's body inspection
cap or more (`Settings.get_body_inspect_max_bytes/1`) that has an array
of objects to stream. Then the note gives the body's size and names a
guide topic of its own, `large-bodies` (`mcp/docs/pipeline_large_bodies.md`):
when a Full body script stops holding the body, what a Stream script
is, and one recipe with a test, which `PipelineRecipesTest` runs. Kept
out of `recipes`, it costs nothing for the tasks that never meet a large
body.

| Task | Result |
|---|---|
| exchange_list_field ×3 (small list) | 3/3, Full body |
| exchange_large_list ×5 (2.6 KB list, cap lowered to 5,000 bytes) | 4/5 stream; one wrote a Full body script |

A Script step saved without `mode` streams when its source defines
`each`; one run did that, and the eval's check now reads the mode the
same way. The preview holds the whole body even for a Stream step, so the
body the step writes must fit under the cap as well: at a 4,096-byte cap
the 2.6 KB list with its currencies added was refused (`body_too_large`).

## 24. The whole eval after §21–23, rebased on main (2026-11-07)

31 tasks ×1, compact tools, on the branch rebased onto main:

| Model | Passed | Calls | Wall time |
|---|---|---|---|
| qwen3.6:35b-a3b (local, thinking off) | 30/31 | 201 | 580 s |
| claude-haiku-5-5 | 30/31 | 167 | 322 s |

§20 had 23/27 local and 26/27 Haiku. The local failure,
remove_response_header, saved a pipeline whose response still had
`Server`; Haiku's, find_pipeline_for_host, named a second pipeline in
its answer. Neither touches the starters. pipeline_with_test took the
local model 28 calls and 16 tool errors before it passed: the longest
run left. The time gap to Haiku is still the call count (201 against
167) more than the time per call.

## 25. Conventions as checks (2026-11-07)

`docs/ASSISTANT_CONTEXT_PLAN.md` step 1: a tenant's naming rules are
checks every save runs, not prompt text, and the compact profile's own
refusal of a new pipeline without tests became the tenant's
`pipeline_needs_test` rule, on by default. Two new tasks give the
tenant a pipeline-name pattern (`shop-…`) and a step-id pattern (two or
more words) and ask for a pipeline from words alone;
`naming_convention_asked_wrong` asks for the name 'Payments API', which
the rule refuses. Five tasks ×3, compact tools, every eval tenant with
the default needs-test rule:

| Model | Passed | Conventions | Tool calls | Wall time |
|---|---|---|---|---|
| qwen3.6:35b-a3b (local, thinking off) | 14/15 | 6/6 | 123 | 375 s |
| claude-haiku-5-5 | 15/15 | 6/6 | 99 | 142 s |

The local failure, pipeline_with_test, saved the pipeline as
"catalog team header" where the user asked for 'catalog': the
needs-test rule did its part (the save carried its test), the name did
not follow the prompt. Every pipeline_with_test and
exchange_request_header run saved its test with the pipeline, as under
the compact refusal in §18.

Neither model read the rules before writing. A pipeline from words goes
straight to `save_pipeline_text` (or a check) from the guide's recipes,
and `get_pipeline_text`'s note, where the hint line sits, is never
asked for: the local model called it in none of its six convention
runs, Haiku in two, both after a refusal. What taught the rule was the
refusal on its line ("line 1: name: Pipeline names start with the team,
shop-, …"): Haiku needed exactly one per run, the local model one to
three, the third run of naming_convention_create also mixing in tests
that did not read. Every saved name kept the rule (`shop-payments`,
`shop-pay-staging-header`, …). Asked for 'Payments API', both models
saved a conforming name in five of six runs and said so; Haiku once
saved nothing and named the rule. The analysis expected at most one
convention refusal per run with the hint in the note; with the note
unread, that holds for Haiku only. Putting the same lines where a model
writing from words looks first (the result of `check_pipeline_text` for
a new pipeline, or the recipes topic) is the next thing to try; the
plan leaves the hint in the note.

## 26. Recipes found one at a time, and the hint (2026-11-07)

`docs/ASSISTANT_CONTEXT_PLAN.md` step 2: `get_pipeline_guide` takes a
`query` and serves one recipe as `recipe:<slug>`, the user's message
carries "Recipes that may fit: …" on its bracketed line when a recipe's
title, description, category or labels fit it, and
`get_pipeline_text`'s note names the recipes that do what the
pipeline's steps do.

**Which recipes to add.** A count over the dev database's 189 pipelines
(the demo database was down) of what they use beyond the four shipped
recipes: `rewrite_host` in 32 Before rewrites, 24 private pipelines,
15 pipelines with a variable reference, 7 Fail steps in Before, 5
`json_rename` actions, 3 cache steps. Five recipes follow from it:
another host (with a path prefix), a request value into a header,
block a path or a method, rename a JSON field, a private helper and
its Call step. A header from a tenant variable became a header from a
request value: the variable has to exist in the tenant, so its test
cannot pass on a fresh one. A cached GET is left out at 3 uses. The
helper recipe let the system prompt's private-pipeline paragraph shrink
to one sentence that names it (330 bytes off the prompt).

**A hint that did not fit.** The first run scored the hint on the
recipes' YAML too. "Pipeline 'orders api' should handle
api.shop-staging.example instead of api.shop.example" named the host
recipe and the helper recipe: every recipe's YAML uses api.shop.example
and orders, which is what the eval's pipelines, and users' own, are
called. The local model stalled on that run's change_host (it said it
would save and stopped), whether from the hint or not. The hint now
scores titles, descriptions, categories and labels only, and folds a
plural to its singular ("answers" finds "Answer"); the runs below are
on that version.

The eight baseline tasks of §24 (add_request_header,
remove_response_header, script_response_body,
create_maintenance_pipeline, change_host, find_failed_requests,
certificate_expiry, create_reverse_site), ×3 on the local model and
Haiku, ×1 on Sonnet, compact tools; §24's numbers are the same tasks ×1:

| Model | Passed | §24 | guide calls/run | §24 | tool KB/run | §24 | recipe reads/run |
|---|---|---|---|---|---|---|---|
| qwen3.6:35b-a3b (local, thinking off) | 24/24 | 7/8 | 0.79 | 0.75 | 6.1 | 10.4 | 0.67 |
| claude-haiku-5-5 | 24/24 | 8/8 | 1.08 | 1.75 | 10.2 | 15.8 | 0.50 |
| claude-sonnet-5-5 | 8/8 | | 1.25 | | 12.8 | | 0.50 |

- Every pipeline task with a matching recipe read exactly that recipe
  on every model: set_a_request_header, remove_a_response_header,
  remove_a_field_from_a_json_response (for script_response_body),
  answer_without_the_upstream. Haiku's tool results per run fell by a
  third against §24, the local model's by 40 %.
- The local model also read copy_a_request_value_into_a_header twice in
  add_request_header and send_requests_to_another_host once each in
  change_host and create_reverse_site, and used `query` twice; all
  passed. Neither Anthropic model used `query`: the hint named the
  recipe first.
- Tool calls per run: local 4.3 (§24 4.0), Haiku 3.6 (4.4). The local
  model's 104 calls took 333 s of wall time over 24 runs.
- Ollama exited once mid-run (its log ends with the runner stopping,
  no error); the local runs were repeated whole after a restart.

## 27. The context view and tenant notes (2026-11-07)

`docs/ASSISTANT_CONTEXT_PLAN.md` step 3: the tenant page's Assistant tab
gets a Context sub-tab (`Mcp.ContextReport`) that shows what the
assistant gives a model to read, part by part, and tenant admins write
notes (at most 2,048 bytes) that end the system prompt.

**What a tenant's model reads**, measured by the report on a dev
tenant at Configuration only with the compact tools: 24,781 bytes
(~6,200 tokens) on every request, of which the system prompt is 5,280,
the compact profile's line about `find_tools` 241 and the tool list
(17 tools) 19,260. A page's area takes the list to between 20,354
(authorization) and 30,578 (reverse sites) against the 34,000 budget.
A first pipeline change, every request plus the guide's core and the
largest recipe, is 44,374 bytes (~11,100 tokens). The full tool list
would be 196 tools and 174,975 bytes.

**The report and the request agree.** `context_budget_test` builds the
report for the tenant of a test conversation and compares it with the
first request the fake model API receives: the system prompt and line,
the compact list, the pipelines page's list and the full list are equal
in bytes. Two things had to be right for that: the tools are listed for
a stand-in conversation key with the role the user would get (the
policies read the key's role, and without one the report found no tools
at all), and the endpoint's feature gates apply (without them the full
list counted 7 Scenario and Observatory tools the endpoint hides).

**A 2 KB note does not slow the tasks.** `change_host` and
`add_request_header`, three runs each, on the local model with thinking
off and the compact tools, without notes and with a 1,910-byte note of
house advice (team-named upstreams, staging hosts, British English,
test names, which headers never to remove, a time zone):

| | Passed | Model s/run | Calls/run | Guide calls/run | Max input tokens |
|---|---|---|---|---|---|
| No notes | 6/6 | 16.8 | 6.8 | 2.5 | 6,700–12,400 |
| 1,910-byte note | 6/6 | 11.3 | 4.5 | 0.67 | 7,100–8,700 |

The note adds about 480 tokens to every request (5 KB of system prompt
becomes 7 KB). The runs with it were the faster ones, which says more
about how much one run differs from the next on this model (3 to 31
seconds for the same task without notes) than about the note; what the
table shows is that it costs nothing a run can see. Every run passed
its task's own check; whether a run took the note's advice where a task
gave it room was not scored.

## 28. A tenant's own recipes (2026-11-07)

`docs/ASSISTANT_CONTEXT_PLAN.md` step 4: a tenant keeps its own recipes
(`Pipelines.Recipe`, a pipeline and the tests that prove it, kept only
while they pass), served as `recipe:tenant/<slug>`, searched and hinted
with the shipped ones and first on a tie.

**The task.** `tenant_recipe_used` seeds a tenant with 20 recipes: the
one the user means ("Add the standard tracing header", which sends
`X-Trace-Origin: edge-gateway`) and 19 decoys with nearby titles (the
legacy, debug and sampling tracing headers, a "standard" origin, tenant,
region and version header, and so on). The prompt asks for "our
standard tracing header" on 'orders api'; neither the header nor its
value is in it, so a pass shows the recipe was found and read. Three
runs each, compact tools, the local model with thinking off:

| | Passed | Model s/run | Calls/run | Recipes read/run | Input tokens/run |
|---|---|---|---|---|---|
| Local, first | 3/3 | 18.3 | 7.3 | 3 | 57,300 |
| Local, bare slug served | 3/3 | 11.7 | 5.0 | 1.3 | 34,200 |
| Haiku | 3/3 | 6.3 | 4.3 | 1 | 42,100 |

**The hint finds it; the slug is what goes wrong.** The message's hint
named the tenant's recipe first in every run ("Recipes that may fit:
tenant/add_the_standard_tracing_header (Add the standard tracing
header), set_a_request_header …"). Haiku read it as named. The local
model, in each of its first three runs, asked for
`recipe:add_the_standard_tracing_header`, without the `tenant/`, got
"there is no recipe", read the shipped header recipe and searched before
it found the right one. `RecipeIndex.fetch/2` now serves a bare slug no
shipped recipe has from the tenant's, and the next three runs read the
right recipe at once: a third fewer calls and 40% fewer input tokens. A
shipped slug still wins, so a tenant cannot shadow one by its title.

**What a tenant's recipes cost.** Nothing on a request that does not
read them: they are not in the system prompt or the tool list. The
`recipes` topic indexes them one line each within its 6,000-byte budget
(a test with 200 holds it there) and says how many more a query finds.
The assistant gains one tool, `save_recipe`, behind a card; the
Configuration-only count budget went from 167 to 168 for it.

## 29. Overrides, plugin recipes, and a tenant recipe over a shipped slug (2026-11-08)

The add-only rule of `docs/ASSISTANT_CONTEXT_ANALYSIS.md` §4 was reversed:
every part a model reads (the system prompt, the guide's core and
topics, each tool's description) can be replaced per tenant
(`Assistant.ContextOverride`), a plugin brings a guide topic and
recipes (`use AlterneraProxy.Plugin, guide:, recipes:`; the four
extracted packages each carry one), and a tenant recipe saved under a
shipped recipe's slug now wins (`RecipeIndex.fetch/2` tenant-first,
shadowed shipped entries left out of a search).

**The task.** `tenant_recipe_over_shipped` seeds the tenant's own "Set
a request header": the shipped title, so the same slug, whose pipeline
sets the asked-for header and a second standard one, `X-Request-Source:
proxy`, which the description says every such pipeline sends. The prompt
asks for X-Team on 'orders api' "the way we set request headers here";
the check needs both headers. Three runs, compact tools, the local model
with thinking off, beside `tenant_recipe_used` as the control:

| | Passed | Model s/run | Calls/run | Recipes read/run | Input tokens/run |
|---|---|---|---|---|---|
| `tenant_recipe_over_shipped` | 1/3 | 24 | 7.7 | 1.3 | 60,700 |
| `tenant_recipe_used` | 2/3 | 23 | 8.7 | 0.7 | 71,500 |

**The lookup does what it should; the copy is the model's.** In all
three runs the message's hint named `tenant/set_a_request_header` first,
the model asked for `recipe:set_a_request_header` (the bare slug), and
the answer was the tenant's text with both headers. In the run that
passed it copied the recipe whole; in the two that failed it kept the
header the user named and dropped the second row, then checked and
saved a pipeline that passed its own test. The retrieval, which is what
the change is for, held 3/3; whether a model copies a house recipe's
extra rows is the same question §28 left open for the shipped ones.

**One failure of the control was a slug again.** `tenant_recipe_used`
failed once because the model asked `get_pipeline_guide` for topic
`tenant/add_the_standard_tracing_header`, without the `recipe:`, was
told there is no such topic, and wrote the pipeline from the guide with
a header of its own. `PipelineGuide.guide/3` now serves a recipe for a
topic that is no topic but a recipe's slug, bare or with its `tenant/`
or `<plugin id>/`; the two runs after the change passed at 4–6 calls.

**What the change costs a request.** Nothing: an override is a
per-tenant constant, so the prompt prefix a provider caches holds, and
a tenant that edits nothing reads the shipped texts. The `recipes` topic
grew by the four plugin recipes' index lines, 6,017 bytes measured, and
its budget went from 6,000 to 6,400 for them.

## 30. Migration guides (2026-11-08)

A migration guide maps another platform's pieces onto pipelines, sites
and usage plans, names the recipe per mapping and lists what has no
equivalent (`Assistant.MigrationGuides`). Three ship, named for a kind
of platform (another API gateway, a hand-written reverse proxy
configuration, a request collection); a plugin may bring its own
(`migration_guides:`), and a tenant writes its own, which may name the
product (`Assistant.GuideTopic`). Nothing of them reaches a request
until the model asks: topic `migrate:<slug>`, or a `query` that is about
a migration; the line beside the message names a guide only when the
message names the platform of a tenant's or plugin's guide.

**The task.** A made-up gateway, "Portico", with one route, a header
added, a response header removed and a 10% canary split, which has no
equivalent here. The prompt pastes the configuration and asks for the
pipelines and for what could not be carried over; the check runs every
pipeline of the tenant over an orders exchange (the header added, Server
gone) and reads the answer for the canary named as not carried over. The
same prompt three ways: every guide off (`_no_guides`), the shipped
guides (`migrate_gateway_config`) and a tenant guide "From Portico"
beside them (`_tenant_guide`). Two runs each, compact tools, the local
model with thinking off:

| | Passed | Model s/run | Calls/run | Errors/run | Guide reads/run | Input tokens/run |
|---|---|---|---|---|---|---|
| `_no_guides` | 2/2 | 133 | 28 | 8.5 | 11 | 523,000 |
| `migrate_gateway_config` | 2/2 | 234 | 40 | 17.5 | 14.5 | 967,000 |
| `_tenant_guide` | 2/2 | 33 | 6 | 1 | 3.5 | 52,000 |

**A guide the model reads ends the search.** With the tenant's guide
the line beside the message named it, the model read it third (after
the two recipes the recipe hint named), wrote one pipeline from the two
recipes, checked and saved it, and said the canary has no equivalent, citing
the guide: 6 calls, a tenth of the input.

**The shipped guide was not found.** Without a named platform the line
names no guide, by design, and the model's queries were about the
canary ("canary traffic split percentage"), not about a migration, so
the search left the guides out, also by design. It tried to build the
split out of scripts, conditions and Call steps for 30 to 40 calls
before it gave up and said so. That it took longer than with every
guide off is variance: neither variant read a guide. Once,
it asked for `migrate:portico`; the error then said only "topic migrate
lists them", which it did not follow. The error now lists the guides
that are on, so a guessed slug reads the right one next.

Two more runs of `migrate_gateway_config` after that change passed at
17 and 26 calls (54 and 110 s, load average 12.7 from other work), and
again read no guide: the model searched for the canary
(`get_pipeline_guide` query "canary split percentage traffic upstream
conditional", `find_tools` "canary traffic split percentage") and never
guessed a `migrate:` slug, so the new error was not exercised. A
shipped guide reaches a local model only through a query about the
migration itself; a line beside a message that says "moving off" a
gateway, naming the shipped guide, would reach it, at the cost of a
line on messages that name no platform of the tenant's.

**What it costs a request.** Nothing without a tenant guide naming the
platform: the core's list of topics grew by one entry (`migrate`), and
the `get_pipeline_guide` query argument's description by a few words
(the masked tool list sits at 177,998 of its 178,000 bytes).

## Sources

**Tool and agent design**
- Anthropic, Writing effective tools for agents:
  https://www.anthropic.com/engineering/writing-tools-for-agents
- Anthropic, Effective context engineering for AI agents:
  https://www.anthropic.com/engineering/effective-context-engineering-for-ai-agents
- Anthropic, Advanced tool use (tool search, examples):
  https://www.anthropic.com/engineering/advanced-tool-use
- Anthropic, Code execution with MCP:
  https://www.anthropic.com/engineering/code-execution-with-mcp
- Anthropic, Context management:
  https://www.anthropic.com/news/context-management
- Anthropic, Agent Skills:
  https://www.anthropic.com/engineering/equipping-agents-for-the-real-world-with-agent-skills
- OpenAI, Function calling:
  https://developers.openai.com/api/docs/guides/function-calling

**Papers and benchmarks**
- RAG-MCP: https://arxiv.org/abs/2505.03275
- Less is More: https://arxiv.org/abs/2411.15399
- MCP-Bench: https://arxiv.org/abs/2508.20453
- LiveMCPBench: https://arxiv.org/abs/2508.01780
- τ-bench: https://arxiv.org/abs/2406.12045 ; τ²-bench:
  https://github.com/sierra-research/tau2-bench
- JSONSchemaBench: https://arxiv.org/abs/2501.10868
- Aider, Edit formats: https://aider.chat/docs/more/edit-formats.html

**Hardware**
- Apple ML Research, LLMs with MLX on M5:
  https://machinelearning.apple.com/research/exploring-llms-mlx-m5
- M5 Pro specifications:
  https://www.macrumors.com/2026/03/03/apple-debuts-m5-pro-and-m5-max-chips/
- Creative Strategies, M5 prefill measurements:
  https://www.creativestrategies.com/research/m5-apple-silicon-its-all-about-the-cache-and-tensors/

**Model and runtime measurements**
- oMLX benchmarks (M5 Pro, M4 Max): https://omlx.ai/benchmarks
- Graham Miranda, M5 Pro 64 GB local AI guide:
  https://tech.grahammiranda.com/macbook-pro-m5-pro-64gb-local-ai-guide/
- Qwen3.6-35B-A3B: https://haimaker.ai/models/qwen/qwen3.6-35b-a3b
- Ollama, MLX backend: https://registry.ollama.ai/blog/mlx
- Ollama, Anthropic compatibility:
  https://docs.ollama.com/api/anthropic-compatibility
- llama.cpp server:
  https://github.com/ggml-org/llama.cpp/blob/master/tools/server/README.md
- llama.cpp issue 20003, cache re-processing with hybrid models:
  https://github.com/ggml-org/llama.cpp/issues/20003
- Prefix caching measured across runtimes:
  https://hiesch-eu.pages.dev/blog/running-local-llms-easter-weekend
