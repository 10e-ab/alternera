defmodule Mix.Tasks.Assistant.Eval do
  @shortdoc "Runs the assistant's tasks against a real model and summarises the results"

  @moduledoc """
  Gives the assistant eval's tasks (`AlterneraProxy.AssistantEval.Tasks`)
  to a real model through the assistant, and summarises how it did: which
  tasks it got right, and what each cost in model calls, tool calls,
  tokens and time. Research and method: `docs/LOCAL_AI_ASSISTANT_RESEARCH.md`.

      mix assistant.eval --model qwen3.6:35b-a3b-coding-nvfp4
      mix assistant.eval --model gpt-oss:20b --tasks script_fix,create_mock
      mix assistant.eval --model qwen3.6:35b-a3b-coding-nvfp4 --effort none
      mix assistant.eval --backend anthropic_api --model claude-sonnet-5-5
      mix assistant.eval --report tmp/assistant_eval/<run>.jsonl

  Options:

    * `--model` — the model id (required to run).
    * `--tools compact` — offer `Turn.ToolProfile`'s compact profile
      instead of every tool; `--tools deferred` (the `anthropic_api`
      backend) its deferred profile, the rest found by the API's tool
      search.
    * `--effort` — the reasoning level sent with every call (the
      backend's `reasoning_effort` or `effort`); `none` turns a local
      model's thinking off. Unset, the model's default applies.
    * `--backend` — `openai_api` (default: any OpenAI-compatible server,
      such as Ollama) or `anthropic_api` (reads `ANTHROPIC_API_KEY`).
    * `--base-url` — the OpenAI-compatible server, default
      `http://127.0.0.1:11434/v1` (Ollama). Ollama keeps its own context
      length (`OLLAMA_CONTEXT_LENGTH`): set it to at least 65536, or it
      drops most of the tools without saying so.
    * `--tasks` — task ids, comma-separated; all by default.
    * `--runs` — how many times to run each task (default 1). Each run
      takes minutes on a local model; three runs show how steady it is.
    * `--turn-timeout` — seconds a turn may take (default 900).
    * `--notes FILE` — the eval tenant's notes for the assistant
      (`Assistant.TenantSettings`), read from FILE: to see what notes
      cost the tasks.
    * `--disable-tools NAMES` — tools turned off for the eval tenant,
      comma-separated (`Assistant.ContextOverrides`): to score the tasks
      without a tool, as a baseline for it.
    * `--report FILE` — summarise a results file instead of running.

  Each task runs in a test of its own (`test/assistant_eval/`, tag
  `:assistant_eval`) on a tenant of its own, so it runs `mix test` in the
  test environment, always on the database partition `_assistant_eval`,
  whatever `MIX_TEST_PARTITION` says. The tasks run without the test
  sandbox's rollback, so what they write stays there; on a partition the
  suite runs on, it would collide with the suite's fixtures. Results are
  appended, one JSON line per task, to `tmp/assistant_eval/<run>.jsonl`,
  with the machine's power mode and load average, since a Mac in Low Power
  Mode or busy with other work makes a local model slower without
  changing what it answers.
  """

  use Boundary, classify_to: AlterneraProxy

  use Mix.Task

  # Bytes from which a tool result is named in the summary.
  @large_result 20_000

  @switches [
    model: :string,
    effort: :string,
    tools: :string,
    backend: :string,
    base_url: :string,
    tasks: :string,
    runs: :integer,
    turn_timeout: :integer,
    notes: :string,
    disable_tools: :string,
    report: :string
  ]

  @impl Mix.Task
  def run(args) do
    case OptionParser.parse(args, strict: @switches) do
      {opts, [], []} ->
        cond do
          opts[:report] -> report(opts[:report])
          opts[:model] -> evaluate(opts)
          true -> Mix.raise("Give --model to run, or --report FILE. See mix help assistant.eval")
        end

      {_opts, rest, invalid} ->
        Mix.raise("Unexpected arguments: #{inspect(rest ++ invalid)}")
    end
  end

  defp evaluate(opts) do
    run_id =
      "#{Calendar.strftime(DateTime.utc_now(), "%Y%m%d-%H%M%S")}-" <>
        String.replace(opts[:model], ~r/[^A-Za-z0-9._-]+/, "_")

    results = Path.join("tmp/assistant_eval", run_id <> ".jsonl")

    env =
      [
        {"MIX_ENV", "test"},
        {"MIX_TEST_PARTITION", "_assistant_eval"},
        {"ASSISTANT_EVAL_MODEL", opts[:model]},
        {"ASSISTANT_EVAL_BACKEND", opts[:backend] || "openai_api"},
        {"ASSISTANT_EVAL_RESULTS", Path.expand(results)},
        {"ASSISTANT_EVAL_RUN_ID", run_id},
        {"ASSISTANT_EVAL_TURN_TIMEOUT_MS", to_string((opts[:turn_timeout] || 900) * 1000)},
        {"ASSISTANT_EVAL_NOTES", notes_path(opts[:notes])}
      ] ++ text_options_env(opts)

    for run <- 1..(opts[:runs] || 1) do
      Mix.shell().info("Assistant eval #{run_id}, run #{run}")

      {_out, status} =
        System.cmd(
          "mix",
          ["test", "test/assistant_eval/assistant_eval_test.exs", "--only", "assistant_eval"],
          env: env,
          into: IO.stream(:stdio, :line),
          stderr_to_stdout: true
        )

      if status != 0, do: Mix.shell().error("mix test exited #{status}: a harness error")
    end

    report(results)
  end

  # The options passed through as text, empty when not given.
  defp text_options_env(opts) do
    for {var, key} <- [
          {"ASSISTANT_EVAL_EFFORT", :effort},
          {"ASSISTANT_EVAL_TOOLS", :tools},
          {"ASSISTANT_EVAL_BASE_URL", :base_url},
          {"ASSISTANT_EVAL_TASKS", :tasks},
          {"ASSISTANT_EVAL_DISABLE_TOOLS", :disable_tools}
        ],
        do: {var, opts[key] || ""}
  end

  defp notes_path(nil), do: ""
  defp notes_path(path), do: Path.expand(path)

  # ── the summary ─────────────────────────────────────────────────────────

  defp report(path) do
    rows =
      path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)

    if rows == [], do: Mix.raise("#{path} holds no results")

    passed = Enum.count(rows, & &1["passed"])

    Mix.shell().info("""

    #{path}
    #{passed} of #{length(rows)} passed (#{percent(passed, length(rows))})
    Model #{first(rows, "model")} on #{first(rows, "backend")}, effort \
    #{first(rows, "effort") || "default"}, #{first(rows, "tools") || "full"} tools; \
    #{first(rows, "tool_count")} tools offered, #{kb(first(rows, "tools_bytes"))} of tool \
    definitions and #{kb(first(rows, "system_bytes"))} of system prompt per request.
    Machine: power mode #{machine(rows, "power_mode")}, load average #{machine(rows, "load_average")}.
    """)

    header =
      ~w(task result turns calls tools errors saves checked tested guides recipes in_tokens max_in
         out_tokens model_s tool_s wall_s)

    lines =
      Enum.map(rows, fn row ->
        ([
           row["task"],
           if(row["passed"], do: "pass", else: "FAIL"),
           row["turns"],
           row["model_calls"],
           length(row["tool_calls"] || []),
           row["tool_errors"]
         ] ++
           work_cells(row) ++
           [
             row["input_tokens"],
             row["max_input_tokens"],
             row["output_tokens"],
             div(row["model_ms"] || 0, 1000),
             div(Enum.sum(for [_tool, ms] <- row["tool_ms"] || [], do: ms), 1000),
             div(row["wall_ms"] || 0, 1000)
           ])
        |> Enum.map(&to_string/1)
      end)

    table([header | lines])

    notes(rows)

    by_category =
      rows
      |> Enum.group_by(& &1["category"])
      |> Enum.map_join(", ", fn {category, rows} ->
        "#{category} #{Enum.count(rows, & &1["passed"])}/#{length(rows)}"
      end)

    Mix.shell().info("\nBy category: #{by_category}")

    unchecked(rows)
  end

  # Why each task failed, and what any task did that costs every later
  # request: a large tool result, a clearing, a compaction.
  defp notes(rows) do
    for row <- rows, not row["passed"], do: failure(row)

    # A large result rides along in every later request of the turn, so
    # name it whatever the outcome.
    for row <- rows,
        [tool, bytes] <- row["tool_bytes"] || [],
        bytes >= @large_result,
        do: Mix.shell().info("  #{row["task"]}: #{tool} returned #{div(bytes, 1024)} KB")

    for row <- rows,
        [results, before, after_bytes] <- row["clearings"] || [],
        do:
          Mix.shell().info(
            "  #{row["task"]}: cleared #{results} old tool results, " <>
              "#{div(before, 1024)} KB to #{div(after_bytes, 1024)} KB"
          )

    for row <- rows,
        [messages, before, after_bytes] <- row["compactions"] || [],
        do:
          Mix.shell().info(
            "  #{row["task"]}: compacted #{messages} messages into a note, " <>
              "#{div(before, 1024)} KB to #{max(div(after_bytes, 1024), 1)} KB"
          )
  end

  defp failure(row) do
    Mix.shell().info("  #{row["task"]}: #{row["reason"]}")

    if waiting = row["unfinished_tool"],
      do: Mix.shell().info("    waiting on #{waiting["tool"]}: #{waiting["input"]}")

    for [tool, ms] <- row["tool_ms"] || [],
        ms >= 10_000,
        do: Mix.shell().info("    #{tool} took #{div(ms, 1000)} s")
  end

  # Saves, checked saves, tested saves and guide reads; "?" for a row
  # written before the eval counted them.
  defp work_cells(row),
    do: Enum.map(~w(saves checked_saves tested_saves guide_reads recipe_reads), &(row[&1] || "?"))

  # A pass whose save nothing checked was lucky as far as the agent knew:
  # the eval's check saw the outcome, the agent did not.
  defp unchecked(rows) do
    tasks =
      for row <- rows,
          row["passed"],
          (row["saves"] || 0) > 0 and row["checked_saves"] == 0,
          do: row["task"]

    if tasks != [],
      do:
        Mix.shell().info(
          "Passed without a check before the pipeline save: #{Enum.join(tasks, ", ")}"
        )
  end

  defp table(rows) do
    widths =
      rows
      |> Enum.zip_with(& &1)
      |> Enum.map(fn column -> column |> Enum.map(&String.length/1) |> Enum.max() end)

    for row <- rows do
      row
      |> Enum.zip(widths)
      |> Enum.map_join("  ", fn {cell, width} -> String.pad_trailing(cell, width) end)
      |> then(&Mix.shell().info("  " <> &1))
    end
  end

  defp first(rows, key), do: Enum.find_value(rows, & &1[key])

  defp machine(rows, key) do
    rows |> Enum.map(&get_in(&1, ["machine", key])) |> Enum.uniq() |> Enum.join("/")
  end

  defp percent(part, whole), do: "#{round(part * 100 / whole)}%"

  defp kb(nil), do: "?"
  defp kb(bytes), do: "#{div(bytes, 1024)} KB"
end
