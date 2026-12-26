defmodule Alternera.AssistantEval do
  @moduledoc """
  The assistant eval (`mix assistant.eval`, research in
  `docs/design/LOCAL_AI_ASSISTANT_RESEARCH.md`): realistic tasks given to a real
  model through the assistant as a user meets it, each judged by a
  deterministic check of what the tenant holds afterwards.

  A task (`Alternera.AssistantEval.Tasks`) runs in a test of its own
  (`test/assistant_eval/assistant_eval_test.exs`, tag `:assistant_eval`,
  excluded by default), on an empty tenant of its own:

    1. `:setup` builds what the task starts from: pipelines written as the
       Text layout's YAML (`pipeline!/2`), mocks, variables.
    2. A conversation on an API backend (`openai_api` by default) is opened
       on the proxy's real MCP endpoint, served on a test port, with the
       model the eval names. The task's message is sent from the page it
       names. Every permission card is allowed, as a user who agrees.
    3. When the turn ends, `:check` is asked. A task that did not pass yet
       gets the follow-up a user would give ("Yes, go ahead and save it."),
       once, since the assistant is told to ask before it saves.
    4. One JSON line goes to the results file: the outcome and what it cost,
       from the turn's telemetry (`Assistant.Turn.Api`), with the machine's
       power mode and load, since a busy machine slows a local model.

  The checks never ask a model. Pipelines are judged by what they do: the
  pipeline editor's preview (`Pipelines.Preview`) runs the stored pipeline
  over a recorded exchange, the upstream's answer included, without sending
  anything.
  """

  # Test support reaches across the boundaries, so it is a boundary of its
  # own that is not checked (see `Alternera.MaskingFixtures`).
  use Boundary, top_level?: true, check: [in: false, out: false]

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised: 1]

  require Logger

  alias Alternera.Assistant.ContextOverrides
  alias Alternera.Assistant.Conversation
  alias Alternera.Assistant.Conversations
  alias Alternera.Assistant.ConversationServer
  alias Alternera.Assistant.Message
  alias Alternera.Assistant.PageContext
  alias Alternera.Assistant.Paths
  alias Alternera.Assistant.Permissions
  alias Alternera.Assistant.TenantConfig
  alias Alternera.ExportImport.PipelineText
  alias Alternera.ListFixtures
  alias Alternera.Mcp.PipelinesTools
  alias Alternera.Pipelines.Conventions
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Preview
  alias Alternera.Specs.Library
  alias Alternera.SystemSettings
  alias Alternera.TestHelpers

  @follow_up "Yes, go ahead and save it."
  @events [
    [:turn, :start],
    [:model_request, :stop],
    [:tool_call, :stop],
    [:context, :cleared],
    [:context, :compacted],
    [:turn, :stop]
  ]

  @doc "The eval's settings, from the environment `mix assistant.eval` sets."
  def config do
    %{
      backend: env("ASSISTANT_EVAL_BACKEND", "openai_api"),
      base_url: env("ASSISTANT_EVAL_BASE_URL", "http://127.0.0.1:11434/v1"),
      model: env("ASSISTANT_EVAL_MODEL", nil),
      effort: env("ASSISTANT_EVAL_EFFORT", nil),
      tools: env("ASSISTANT_EVAL_TOOLS", nil),
      results: env("ASSISTANT_EVAL_RESULTS", "tmp/assistant_eval/results.jsonl"),
      run_id: env("ASSISTANT_EVAL_RUN_ID", "manual"),
      turn_timeout_ms: String.to_integer(env("ASSISTANT_EVAL_TURN_TIMEOUT_MS", "900000")),
      notes: notes(env("ASSISTANT_EVAL_NOTES", nil)),
      disabled_tools:
        "ASSISTANT_EVAL_DISABLE_TOOLS"
        |> env("")
        |> String.split(",", trim: true)
        |> Enum.map(&String.trim/1)
    }
  end

  defp notes(nil), do: nil
  defp notes(path), do: File.read!(path)

  defp env(name, default) do
    case System.get_env(name) do
      value when value in [nil, ""] -> default
      value -> value
    end
  end

  @doc """
  What every task starts from: the MCP endpoint on a test port, the
  backend switched on, a folder for the conversation's history, and a
  tenant with a super admin who is its tenant admin.
  """
  def setup_environment(config) do
    {:ok, listener} =
      start_supervised(
        {Bandit, plug: AlterneraWeb.Endpoint, port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(listener)
    put_env(:assistant_mcp_url, "http://127.0.0.1:#{port}/mcp")

    put_env(
      :assistant_api_keys,
      anthropic: System.get_env("ANTHROPIC_API_KEY"),
      openai: System.get_env("OPENAI_API_KEY")
    )

    dir = Path.join(System.tmp_dir!(), "assistant_eval_#{System.unique_integer([:positive])}")

    put_env(
      :storage_paths,
      Keyword.put(Application.get_env(:alternera, :storage_paths), :assistant_dir, dir)
    )

    on_exit(fn -> File.rm_rf(dir) end)

    SystemSettings.put_test_override(:assistant, %{
      backends: %{config.backend => %{"enabled" => true, "model" => config.model}},
      anthropic_api_key_set?: true,
      openai_api_key_set?: true
    })

    on_exit(fn -> SystemSettings.delete_test_override(:assistant) end)

    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user(%{is_super_admin: true, name: "Eval", email: email()})
    TestHelpers.create_membership(admin, tenant, "tenant_admin")

    # TestHelpers.member_with_key/2 with an email of its own.
    member = TestHelpers.create_user(%{email: email()})
    TestHelpers.create_membership(member, tenant, "tenant_admin")

    tenant_conventions!(tenant)

    if config.notes do
      {:ok, _settings} = TenantConfig.put(tenant.id, %{notes: config.notes}, admin)
    end

    for tool <- config.disabled_tools do
      {:ok, _switch} = ContextOverrides.disable(tenant.id, "tool:" <> tool, admin)
    end

    %{tenant: tenant, admin: admin, actor: TestHelpers.with_api_key(member, :tenant_admin)}
  end

  @doc """
  The conventions every eval tenant has: those a new tenant starts with
  (`Conventions.seed_defaults/1`), which the test environment leaves out of
  its fixture tenants. A new pipeline saved through the MCP tools comes
  with its tests, so the tasks score as a user meets them. The reference
  test seeds them too.
  """
  def tenant_conventions!(tenant), do: Conventions.seed_defaults(tenant.id)

  # The eval's rows stay in its database from one run to the next, and
  # create_user/1's default email counts from 1 again in every run: two
  # runs would sign up the same address.
  defp email, do: "eval-#{Ecto.UUID.generate()}@test.com"

  defp put_env(key, value) do
    previous = Application.fetch_env(:alternera, key)
    Application.put_env(:alternera, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:alternera, key, value)
        :error -> Application.delete_env(:alternera, key)
      end
    end)
  end

  # ── running a task ──────────────────────────────────────────────────────

  @doc """
  Runs `task` in `ctx` (from `setup_environment/1`) and appends its result
  to the results file. Returns the result.
  """
  def run(task, ctx, config) do
    ctx = Map.merge(ctx, task.setup.(ctx))
    started = System.monotonic_time(:millisecond)
    machine = machine()

    {conversation, server} = open(ctx, config)
    handler = attach(conversation.id)

    page = page_context(task, ctx)
    restore_clear = put_size(:assistant_clear_at_bytes, task[:clear_at_bytes])
    restore_compact = put_size(:assistant_compact_at_bytes, task[:compact_at_bytes])
    {turns, check} = converse(task, ctx, config, conversation, server, page)
    restore_clear.()
    restore_compact.()
    :telemetry.detach(handler)

    history = keep_history(config, task, conversation)

    result =
      %{
        run_id: config.run_id,
        task: task.id,
        conversation_id: conversation.id,
        history: history,
        category: task.category,
        backend: config.backend,
        model: config.model,
        effort: config.effort,
        tools: config.tools || "full",
        notes_bytes: byte_size(config.notes || ""),
        disabled_tools: config.disabled_tools,
        passed: check == :ok,
        reason: if(check == :ok, do: nil, else: elem(check, 1)),
        # A call that never came back sends no telemetry; its row says
        # which tool waited when the turn ran out of time.
        unfinished_tool: unfinished_tool(conversation),
        turns: turns,
        wall_ms: System.monotonic_time(:millisecond) - started,
        machine: machine,
        at: DateTime.utc_now() |> DateTime.to_iso8601()
      }
      |> Map.merge(costs(drain_events()))

    write(config.results, result)
    result
  end

  # The conversation's history as the model read it, every tool call's
  # whole input and result, copied beside the results file before the
  # eval's folder is removed: the rows keep only argument names, and a
  # failure is read from what the model actually wrote.
  defp keep_history(config, task, conversation) do
    from = Paths.history_dir(conversation.id)
    to = Path.join(Path.rootname(config.results), "#{task.id}-#{conversation.id}")

    with true <- File.dir?(from),
         :ok <- File.mkdir_p(to),
         {:ok, _files} <- File.cp_r(from, to) do
      to
    else
      false ->
        nil

      {:error, reason} ->
        Logger.warning(
          "[assistant eval] history of #{conversation.id} not kept: #{inspect(reason)}"
        )

        nil

      {:error, reason, file} ->
        Logger.warning("[assistant eval] history file #{file} not kept: #{inspect(reason)}")
        nil
    end
  end

  # The task's clearing or compaction size for the length of its run; the
  # function puts back what was there.
  defp put_size(_key, nil), do: fn -> :ok end

  defp put_size(key, bytes) do
    previous = Application.fetch_env(:alternera, key)
    Application.put_env(:alternera, key, bytes)

    fn ->
      case previous do
        {:ok, value} -> Application.put_env(:alternera, key, value)
        :error -> Application.delete_env(:alternera, key)
      end
    end
  end

  defp open(ctx, config) do
    {:ok, conversation} =
      Conversation.start(%{tenant_id: ctx.tenant.id, backend: config.backend}, actor: ctx.admin)

    Phoenix.PubSub.subscribe(Alternera.PubSub, ConversationServer.topic(conversation.id))

    api_config =
      %{model: config.model, effort: config.effort, tools: config.tools}
      |> then(
        &if(config.backend == "openai_api", do: Map.put(&1, :base_url, config.base_url), else: &1)
      )
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    {:ok, server} = Conversations.open(conversation.id, api_config: api_config)

    on_exit(fn ->
      if Process.alive?(server),
        do:
          DynamicSupervisor.terminate_child(
            Alternera.Assistant.ConversationSupervisor,
            server
          )
    end)

    {conversation, server}
  end

  @doc """
  Where the user is when the task's message is sent: what `run/3` passes
  with every message, and what decides which specs ride on it
  (`PageContext.spec_subject/1`).
  """
  def page_context(%{page: {page, :pipeline, name}}, ctx),
    do: PageContext.new(tenant_id: ctx.tenant.id, page: page, pipeline_id: pipeline_id(ctx, name))

  # The page with one exchange selected, the one the task's setup recorded.
  def page_context(%{page: {page, :exchange}}, ctx),
    do: PageContext.new(tenant_id: ctx.tenant.id, page: page, exchange_id: ctx.exchange_id)

  def page_context(%{page: page}, ctx) when is_atom(page),
    do: PageContext.new(tenant_id: ctx.tenant.id, page: page)

  def page_context(_task, ctx), do: PageContext.new(tenant_id: ctx.tenant.id)

  @doc "The messages a task sends: its prompt, then its follow-ups (default: one go-ahead to save)."
  def messages(task), do: [task.prompt | Map.get(task, :follow_ups, [@follow_up])]

  # The message, then each follow-up while the check does not pass yet.
  defp converse(task, ctx, config, conversation, server, page) do
    messages = messages(task)

    Enum.reduce_while(messages, {0, {:fail, "no turn ran"}}, fn text, {turns, _check} ->
      :ok = ConversationServer.send_message(server, text, ctx.admin, page)

      case await_turn(conversation, ctx.admin, config.turn_timeout_ms) do
        :ok ->
          check = safe_check(task, Map.put(ctx, :answer, last_answer(conversation)))
          if check == :ok, do: {:halt, {turns + 1, :ok}}, else: {:cont, {turns + 1, check}}

        {:error, reason} ->
          {:halt, {turns + 1, {:fail, reason}}}
      end
    end)
  end

  defp await_turn(conversation, user, timeout) do
    receive do
      {:assistant, _, {:permission_requested, card}} ->
        :ok = Permissions.answer(conversation.id, card.req_id, :allow, user)
        await_turn(conversation, user, timeout)

      {:assistant, _, {:turn_finished, _turn, %{outcome: :success}}} ->
        :ok

      {:assistant, _, {:turn_finished, _turn, row}} ->
        {:error, "the turn ended #{inspect(row.outcome)}: #{row.text}"}
    after
      timeout -> {:error, "the turn ran past #{div(timeout, 1000)} s"}
    end
  end

  defp safe_check(task, ctx) do
    case task.check.(ctx) do
      :ok -> :ok
      {:fail, reason} -> {:fail, reason}
      other -> {:fail, "the check answered #{inspect(other)}"}
    end
  rescue
    error -> {:fail, "the check raised: " <> Exception.message(error)}
  end

  defp last_answer(conversation) do
    {:ok, rows} = Message.for_conversation(conversation.id, authorize?: false)

    rows
    |> Enum.filter(&(&1.kind == :assistant and is_binary(&1.text)))
    |> Enum.map_join("\n", & &1.text)
  end

  defp unfinished_tool(conversation) do
    {:ok, rows} = Message.for_conversation(conversation.id, authorize?: false)

    rows
    |> Enum.filter(
      &(&1.kind == :tool_call and is_nil(&1.result_size) and is_nil(&1.result_preview))
    )
    |> Enum.map(&%{tool: &1.tool_name, input: &1.input_summary})
    |> List.last()
  end

  # ── telemetry ───────────────────────────────────────────────────────────

  defp attach(conversation_id) do
    pid = self()
    handler = "assistant-eval-#{conversation_id}"

    :telemetry.attach_many(
      handler,
      Enum.map(@events, &[:alternera, :assistant | &1]),
      fn event, measurements, %{conversation_id: id} = metadata, _config ->
        if id == conversation_id,
          do: send(pid, {:eval_event, Enum.drop(event, 2), measurements, metadata})
      end,
      nil
    )

    handler
  end

  defp drain_events(acc \\ []) do
    receive do
      {:eval_event, event, measurements, metadata} ->
        drain_events([{event, measurements, metadata} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # The API's tool searches (the deferred profile), by query.
  defp tool_searches(calls),
    do: for({_m, %{searches: searches}} <- calls, search <- searches, do: search["query"])

  defp costs(events) do
    of = fn kind -> for {^kind, m, md} <- events, do: {m, md} end
    calls = of.([:model_request, :stop])
    tools = of.([:tool_call, :stop])
    clearings = of.([:context, :cleared])
    compactions = of.([:context, :compacted])
    sum = fn list, key -> list |> Enum.map(&(elem(&1, 0)[key] || 0)) |> Enum.sum() end
    ms = &System.convert_time_unit(&1 || 0, :native, :millisecond)

    {prefix, _} =
      case of.([:turn, :start]) do
        [first | _] -> first
        [] -> {%{}, %{}}
      end

    %{
      tool_count: prefix[:tool_count],
      deferred_count: prefix[:deferred_count],
      tool_searches: tool_searches(calls),
      tools_bytes: prefix[:tools_bytes],
      system_bytes: prefix[:system_bytes],
      model_calls: length(calls),
      input_tokens: sum.(calls, :input_tokens),
      cached_tokens: sum.(calls, :cached_tokens),
      output_tokens: sum.(calls, :output_tokens),
      max_input_tokens:
        calls |> Enum.map(&(elem(&1, 0).input_tokens || 0)) |> Enum.max(fn -> 0 end),
      model_ms: calls |> Enum.map(&ms.(elem(&1, 0).duration)) |> Enum.sum(),
      first_call_ms: calls |> List.first() |> then(&(&1 && ms.(elem(&1, 0).duration))),
      tool_calls: Enum.map(tools, &elem(&1, 1).tool),
      tool_ms: Enum.map(tools, &[elem(&1, 1).tool, ms.(elem(&1, 0).duration)]),
      tool_bytes: Enum.map(tools, &[elem(&1, 1).tool, elem(&1, 0).result_bytes]),
      tool_errors: Enum.count(tools, &elem(&1, 1).is_error),
      # get_pipeline_guide's topics in order ("query" for a search), and
      # how many named one recipe (topic recipe:<slug>).
      guide_topics: guide_topics(tools),
      recipe_reads: Enum.count(guide_topics(tools), &String.starts_with?(&1, "recipe:")),
      unknown_tools: Enum.count(tools, &(not elem(&1, 1).offered?)),
      nameless_inputs: for({_m, %{input_keys: keys}} <- tools, do: keys),
      cut_results: Enum.count(tools, &elem(&1, 1).cut?),
      # Each clearing as [results cleared, bytes before, bytes after].
      clearings:
        Enum.map(clearings, fn {m, _md} -> [m.results, m.bytes_before, m.bytes_after] end),
      # Each compaction as [messages, bytes before, bytes after].
      compactions:
        Enum.map(compactions, fn {m, _md} -> [m.messages, m.bytes_before, m.bytes_after] end),
      tool_result_bytes: sum.(tools, :result_bytes)
    }
    |> Map.merge(work(Enum.map(tools, fn {_m, md} -> {md.tool, md[:arguments] || []} end)))
  end

  defp guide_topics(tools), do: for({_m, %{guide_topic: topic}} <- tools, topic, do: topic)

  # The saves that change a pipeline, and the calls that tell the agent
  # what a change does before it is saved.
  @pipeline_saves ~w(save_pipeline_text create_pipeline update_pipeline commit_editing_session)
  @test_saves ~w(create_test update_test save_test_text create_pipeline_test update_pipeline_test)
  @traces ~w(preview_pipeline preview_editing_draft preview_editing_draft_outcomes)
  @guides ~w(get_pipeline_guide get_test_guide get_user_doc)

  @doc """
  How the agent worked, from its tool calls in order (`{tool, argument
  names}`): its saves, and for each pipeline save whether it was checked
  since the last one.

    * `saves` — pipeline saves; `test_saves` — saves of a mock, a spy or a
      pipeline test through their own tools;
    * `checked_saves` — pipeline saves after a preview or a test run, or
      that ran tests themselves (`tests` on the save);
    * `tested_saves` — of those, the ones a test run checked: a verdict
      on what the user asked, not a trace to read;
    * `guide_reads` — calls of the guides and the user guide.

  The checks of a task stay about the outcome; these say whether a pass
  was checked or lucky.
  """
  def work(calls) do
    {saves, _since} =
      Enum.reduce(calls, {[], []}, fn {tool, _args} = call, {saves, since} ->
        if tool in @pipeline_saves do
          seen = [call | since]
          {[{traced?(seen), tested?(seen)} | saves], []}
        else
          {saves, [call | since]}
        end
      end)

    %{
      saves: length(saves),
      test_saves: Enum.count(calls, fn {tool, _} -> tool in @test_saves end),
      checked_saves: Enum.count(saves, fn {traced, tested} -> traced or tested end),
      tested_saves: Enum.count(saves, fn {_traced, tested} -> tested end),
      guide_reads: Enum.count(calls, fn {tool, _} -> tool in @guides end)
    }
  end

  defp traced?(calls), do: Enum.any?(calls, fn {tool, _} -> tool in @traces end)

  defp tested?(calls) do
    Enum.any?(calls, fn
      {tool, args} when tool in ~w(check_pipeline_text save_pipeline_text) -> "tests" in args
      # run_pipeline_tests runs the saved pipelines: not the change.
      {tool, _args} -> tool == "run_pipeline_tests_on_draft"
    end)
  end

  defp write(path, result) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, Jason.encode!(result) <> "\n", [:append])
  end

  # What the machine was doing: a Mac in Low Power Mode, or busy with
  # other work, makes a local model slower without changing its answers.
  defp machine do
    %{
      power_mode: command("pmset", ["-g"], ~r/^\s*powermode\s+(\d+)/m),
      low_power_mode: command("pmset", ["-g"], ~r/^\s*lowpowermode\s+(\d+)/m),
      load_average: command("sysctl", ["-n", "vm.loadavg"], ~r/\{\s*([\d.]+)/)
    }
  end

  defp command(cmd, args, regex) do
    with path when is_binary(path) <- System.find_executable(cmd),
         {out, 0} <- System.cmd(path, args, stderr_to_stdout: true),
         [_, value] <- Regex.run(regex, out) do
      value
    else
      _ -> nil
    end
  end

  # ── fixtures and checks ─────────────────────────────────────────────────

  @doc """
  Creates a pipeline from the Text layout's YAML, as the MCP tool does. A
  fixture, not a save the tenant's needs-test rule is about: it is created
  as a save whose tests follow. `names` maps the pipeline names a Call
  step's `pipeline_name` gives to their ids (`PipelineText.parse/2`).
  """
  def pipeline!(ctx, yaml, names \\ %{}) do
    {:ok, fields} = PipelineText.parse(yaml, names)
    pipeline_from_fields!(ctx, fields)
  end

  @doc """
  Creates a pipeline, as `pipeline!/3` does, from fields its YAML was
  already parsed into (`PipelineText.parse/2`): a fixture that makes the
  same pipelines in every test parses them once.
  """
  def pipeline_from_fields!(ctx, fields) do
    args =
      fields
      |> Map.reject(fn {_key, value} -> value in [nil, [], %{}] end)
      |> Map.new(fn {key, value} -> {String.to_existing_atom(key), value} end)

    {:ok, pipeline} =
      PipelinesTools
      |> Ash.ActionInput.for_action(:create_pipeline, args,
        actor: ctx.actor,
        tenant: ctx.tenant.id,
        context: %{tests_follow: true}
      )
      |> Ash.run_action()

    pipeline
  end

  @doc """
  Creates the spec `name` with `summary` and links it to the pipeline
  `pipeline_name`, through `Specs.Library` as the task's actor (a tenant
  admin, who may write specs), so the assistant is handed its brief when
  it works on that pipeline (`Assistant.SpecContext`). `features` is
  `[{feature, scenarios}]`, a scenario its sentence or a map of `text` with
  any of `given` and `then` (lists of lines), `when` and `question`.
  """
  def spec!(ctx, pipeline_name, name, summary, features) do
    features =
      for {feature, scenarios} <- features do
        %{name: feature, scenarios: Enum.map(scenarios, &spec_scenario/1)}
      end

    {:ok, view} =
      Library.write_document(ctx.tenant.id, ctx.actor, %{
        name: name,
        summary: summary,
        features: features
      })

    {:ok, _link} =
      Library.link(
        ctx.tenant.id,
        ctx.actor,
        view.spec.id,
        :pipeline,
        pipeline(ctx, pipeline_name).id
      )

    view.spec
  end

  defp spec_scenario(text) when is_binary(text), do: %{text: text}
  defp spec_scenario(%{text: _} = scenario), do: scenario

  @doc "The tenant's pipeline named `name`, as stored, or nil."
  def pipeline(ctx, name) do
    ctx
    |> pipelines()
    |> Enum.find(&(String.downcase(&1.name) == String.downcase(name)))
  end

  @doc "The tenant's pipelines, as stored."
  def pipelines(ctx), do: Ash.read!(Pipeline, tenant: ctx.tenant.id, authorize?: false)

  defp pipeline_id(ctx, name), do: pipeline(ctx, name).id

  @doc """
  Runs the stored pipeline `name` over a recorded exchange built from
  `exchange` (`url`, `method`, `request_headers`, `status_code`,
  `response_headers`, `response_body`) with the editor's preview. Answers
  `{:ok, result}` or `{:fail, reason}`. With `request_body` the recorded
  request carries that body.
  """
  def preview(ctx, name, exchange) do
    case pipeline(ctx, name) do
      nil ->
        {:fail, "there is no pipeline named #{inspect(name)}"}

      stored ->
        body = Map.get(exchange, :response_body, "")

        recorded =
          ListFixtures.create_http_exchange(
            ctx.tenant,
            Map.merge(
              %{
                url: exchange.url,
                method: Map.get(exchange, :method, "GET"),
                request_headers: Map.get(exchange, :request_headers, %{}),
                status_code: Map.get(exchange, :status_code, 200),
                response_headers: Map.get(exchange, :response_headers, %{}),
                response_storage_type: :inline_text,
                response_text_body: body,
                response_body_size: byte_size(body)
              },
              request_body(exchange)
            )
          )

        {:ok, loaded} = Preview.load_exchange(recorded.id, ctx.actor, ctx.tenant.id)
        {:ok, Preview.run(Map.from_struct(stored), loaded)}
    end
  end

  defp request_body(%{request_body: body}) when is_binary(body) do
    %{
      request_storage_type: :inline_text,
      request_text_body: body,
      request_body_size: byte_size(body)
    }
  end

  defp request_body(_exchange), do: %{}

  @doc "A header of a preview's request or response after the steps, by name in any case."
  def header(%{after: %{headers: headers}}, name) do
    Enum.find_value(headers, fn {key, value} ->
      if String.downcase(key) == String.downcase(name), do: value
    end)
  end

  @doc "`:ok` when every check is `:ok`, else the first failure."
  def all(checks) do
    Enum.find(checks, :ok, &(&1 != :ok))
  end

  @doc "`:ok` when `condition` holds, else `{:fail, reason}`."
  def expect(true, _reason), do: :ok
  def expect(_false, reason), do: {:fail, reason}
end
