defmodule Alternera.Mcp.PipelineTextTools do
  @moduledoc """
  A pipeline as YAML text through MCP: `get_pipeline_text` and
  `save_pipeline_text` (`Mcp.PipelinesTools`), the text the flow's Text
  layout shows (`ExportImport.PipelineText`).

  The text is the whole pipeline, so a model reads it in one piece, much
  smaller than the JSON of `get_pipeline`, and writes it back whole: the
  edit format a small model gets right most often. A save reads the text
  (a line it cannot read is refused with its number), checks it as a save
  would (`Pipelines.Validation`, each error on the line of the step or
  field it is about) and only then hands the fields to `create_pipeline`
  or `update_pipeline`, so the policies, the draft guard and the
  `expected_updated_at` check are theirs.

  A list the text leaves out is saved empty and `private` false, as the
  Text layout reads it; a scalar field left out (a description, a
  deadline) keeps its stored value on an update.

  The pipeline's tests come with it (`Mcp.PipelineTestsText`):
  `get_pipeline_text` returns them as text beside the pipeline's,
  `check_pipeline_text` runs them on the checked text, the stored ones and
  any written in `tests`, and `save_pipeline_text` with `tests` runs them
  all before the save, saves nothing unless every one passes, and saves
  the tests written after the pipeline. A save without `tests` saves the
  pipeline as before.

  `get_pipeline_text` with `exchange_id` starts from a recorded exchange,
  the way a user usually starts: the text of a new pipeline that matches
  requests like it (`Pipelines.PipelineFromExchange.seed/2`), or of the
  stored pipeline with `pipeline_id`, and in `tests` a test drawn from the
  exchange, written as an `exchange: <id>` line and an expectation of the
  recorded status. The request and the recorded answers come as
  `exchange`, a masked value as its token (`Alternera.MaskToken`), so
  the agent writes what must be true against what the upstream really
  answers, not against an answer it made up.
  With a request draft among the arguments (`Mcp.RequestDrafts.target/2`)
  the same reads and checks are about a request's draft of the pipeline: its
  text, its tests, run on that request's drafts. The save is
  `RequestDrafts.save/2`'s.

  For a JSON or XML body of the request or the upstream answer, it also
  returns `script_starters`: the Script step's starter in Full body mode,
  the body rebuilt as it is, to start a body change from.
  """

  require Logger

  # The plugin whose starter `get_pipeline_text` offers for a body.
  @script "script"

  # Every read of a pipeline names the recipes: a model editing a stored
  # pipeline read its text and went on without the guide, and wrote a Lua
  # script for a header change a Rewrite step makes. Those that fit the
  # pipeline's steps, or the exchange's answer, by name (`recipes_hint/1`);
  # this line when none does.
  @recipes_hint "For a common change, get_pipeline_guide with query (a few words of the " <>
                  "change) names whole pipelines with passing tests to copy."

  alias Alternera.Assistant.ContextOverrides
  alias Alternera.Assistant.Folders
  alias Alternera.Assistant.RequestWork
  alias Alternera.Assistant.SpecContext
  alias Alternera.Editing.Document
  alias Alternera.ExportImport.PipelineText
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Mcp.PipelinesTools
  alias Alternera.Mcp.PipelineTestsText
  alias Alternera.Mcp.RequestDrafts
  alias Alternera.Pipelines.Changes.ValidateSections
  alias Alternera.Pipelines.Conventions
  alias Alternera.Pipelines.Explore
  alias Alternera.Pipelines.Node
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineFromExchange
  alias Alternera.Pipelines.Private
  alias Alternera.Pipelines.RecipeIndex
  alias Alternera.Pipelines.StepEditing
  alias Alternera.Pipelines.Validation
  alias Alternera.Plugins.Configuration.StepDefaults
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Settings
  alias Alternera.Testing.PipelineTestApi
  alias Alternera.Testing.PipelineTests

  # The recording kept a body of the exchange only in part: the drawn test
  # holds that part, and the user should hear so.
  defp cut_hint(%{warning: warning}) when is_binary(warning),
    do: " Tell the user: " <> warning

  defp cut_hint(_drawn), do: ""

  @doc """
  `arguments` with `pipeline_id` taken from `pipeline`, a pipeline's name
  or id (`Pipelines.Explore.find_pipeline/2`), when no `pipeline_id` is
  given: an agent that knows a pipeline by its name reads it without
  listing every pipeline for the id first (the review eval's runs each
  spent a 64 KB `list_pipelines` on that).
  """
  @spec named(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def named(%{pipeline: name} = arguments, context) when is_binary(name) and name != "" do
    case arguments[:pipeline_id] do
      blank when blank in [nil, ""] ->
        with {:ok, pipeline} <- Explore.find_pipeline(pipelines(context), name),
             do: {:ok, Map.put(arguments, :pipeline_id, to_string(pipeline.id))}

      _id ->
        {:ok, arguments}
    end
  end

  def named(arguments, _context), do: {:ok, arguments}

  @doc """
  `get_pipeline_text`: the pipeline `pipeline_id` as text, with its
  `updated_at` and its tests as text (`tests`, nil when it has none).
  """
  @spec get(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def get(%{exchange_id: exchange_id} = arguments, context) when is_binary(exchange_id) do
    with {:ok, exchange} <- exchange(exchange_id, context),
         {:ok, pipeline} <- from_exchange(arguments, exchange, context),
         {:ok, drawn} <- exchange_test(exchange_id, context) do
      stored_tests = if pipeline.id, do: stored_tests_text(pipeline, arguments, context)

      {:ok,
       %{
         pipeline_id: pipeline.id,
         updated_at: Map.get(pipeline, :updated_at),
         text: render(pipeline, context),
         tests: (stored_tests || "") <> exchange_item(drawn.draft, exchange_id, exchange),
         exchange: drawn.shown,
         note:
           "tests ends with a test drawn from this exchange: its exchange: line gives it the " <>
             "request the client sent and the answers recorded below, so write only what must " <>
             "be true once the pipeline does what the user asked, in its expectations. Then " <>
             "check_pipeline_text with the text and these tests until tests_passed. A value " <>
             "masked for you shows as masked:…; in an expectation it stands for that value. " <>
             recipes_hint(exchange_words(exchange), context) <>
             cut_hint(drawn)
       }
       |> with_script_starters(drawn.draft, context.tenant)
       |> with_rules(context.tenant, if(pipeline.id, do: :stored, else: :new))
       |> with_specs(pipeline.id, context)
       |> whose(arguments, context)}
    end
  end

  def get(arguments, context) do
    with {:ok, id} <- pipeline_id(arguments),
         {:ok, pipeline} <- source(id, arguments, context) do
      tests = stored_tests_text(pipeline, arguments, context)

      case linked_exchange_test(tests, pipeline, arguments, context) do
        {:ok, drawn} ->
          {:ok, drawn}

        nil ->
          {:ok,
           pipeline
           |> stored_text(tests, context)
           |> with_rules(context.tenant, :stored)
           |> with_specs(pipeline.id, context)
           |> whose(arguments, context)}
      end
    end
  end

  # The pipeline as the request draft among the arguments says it, else as
  # it is saved.
  defp source(_id, %{request_draft: %{pipeline: pipeline}}, _context), do: {:ok, pipeline}
  defp source(id, _arguments, context), do: stored(id, context)

  defp whose(result, %{request_draft: target}, context),
    do: RequestDrafts.shown(result, target, context)

  defp whose(result, _arguments, context),
    do:
      RequestDrafts.put_elsewhere(
        result,
        result.pipeline_id,
        context,
        "request_drafts lists the open requests that hold a draft of this pipeline: a change " <>
          "for one of them goes in its request draft (read and save with its id as request), not " <>
          "in the pipeline."
      )

  defp stored_text(pipeline, tests, context) do
    ids_to_names = context |> pipelines() |> Map.new(&{to_string(&1.id), &1.name})

    text =
      pipeline
      |> Map.from_struct()
      |> PipelineText.render(ids_to_names)

    tests
    |> with_tests(pipeline, context)
    |> Map.merge(%{pipeline_id: pipeline.id, updated_at: pipeline.updated_at, text: text})
  end

  # A pipeline without tests that is linked to a recorded exchange (the
  # editor's Connected Exchange) is read as with exchange_id: its test is
  # drawn from that exchange, so the agent writes expectations against what
  # the upstream really answered instead of filling a template with an
  # answer it makes up. A model that did put internal_id at the top of a
  # made-up body, where the linked exchange had it inside `order`, and its
  # test passed on a pipeline that did not do what was asked. An exchange
  # that cannot be read leaves the template.
  defp linked_exchange_test(
         tests,
         %{source_exchange_id: exchange_id} = pipeline,
         arguments,
         context
       )
       when tests in [nil, ""] and is_binary(exchange_id) do
    from = %{exchange_id: exchange_id, pipeline_id: pipeline.id}

    case get(Map.merge(from, Map.take(arguments, [:request_draft])), context) do
      {:ok, drawn} ->
        {:ok, drawn}

      {:error, reason} ->
        Logger.warning(
          "get_pipeline_text: pipeline #{pipeline.id}'s linked exchange #{exchange_id} gave no " <>
            "test, the template stands in: #{inspect(reason)}"
        )

        nil
    end
  end

  defp linked_exchange_test(_tests, _pipeline, _arguments, _context), do: nil

  # The Script step's starter (`Pipelines.StepEditing.starter/4`, the
  # editor's "Generate from step input") for each recorded body it can
  # rebuild, key names only, never values, as `%{mode, source}`. A local
  # model asked to change a nested field wrote its Lua from scratch, and
  # read the field at the top of the body where the exchange had it inside
  # an object; the starter has every key in its place.
  #
  # Full body, the simpler mode that can change anything at once, unless
  # the body is large: at half the tenant's body inspection size or more
  # (`Settings.get_body_inspect_max_bytes/1`, what a Full body step holds),
  # a body with an array of objects to stream gets the Stream starter, and
  # the note names the large-bodies topic. Offered for every list, the
  # Stream starter went unused: a model wrote a Full body loop each time,
  # which is right for a small body. A body the starter can only pass on
  # (`return res.body`) gives none.
  defp with_script_starters(result, draft, tenant_id) do
    upstream = Enum.find(draft["stubs"] || [], &(&1["kind"] == "upstream"))
    large_at = div(Settings.get_body_inspect_max_bytes(tenant_id), 2)

    starters =
      [
        request: script_starter(draft["input"]["body"], :request, large_at),
        response: script_starter(upstream && upstream["response_text_body"], :response, large_at)
      ]
      |> Enum.reject(fn {_side, starter} -> is_nil(starter) end)
      |> Map.new()

    if starters == %{} do
      result
    else
      result
      |> Map.put(:script_starters, starters)
      |> Map.update!(:note, &(&1 <> starters_note(starters)))
    end
  end

  defp starters_note(starters) do
    " To change a body that no transform action changes, add a script step on that side " <>
      "with configuration {mode: <its mode>, source: <its source>} from script_starters: it " <>
      "rebuilds the body as it is, every key in its place; change only what the user asked." <>
      Enum.map_join(starters, fn
        {side, %{mode: "stream", bytes: bytes}} ->
          " The #{side} body is #{div(bytes, 1024)} KB, near what a full_body script can " <>
            "hold, so its starter streams: read get_pipeline_guide topic large-bodies first."

        _full_body ->
          ""
      end)
  end

  defp script_starter(body, side, large_at) when is_binary(body) and body != "" do
    with :error <- large_starter(body, side, large_at),
         {:ok, %{source: source}} <- StepEditing.starter(@script, body, side, :full_body),
         false <- String.trim(source) in ["return req.body", "return res.body"] do
      %{mode: "full_body", source: source}
    else
      {:ok, starter} -> starter
      _none -> nil
    end
  end

  defp script_starter(_body, _side, _large_at), do: nil

  # The Stream starter for a large body with an array of objects to
  # stream. For a body without one, the plugin answers the bare Stream
  # template, the one it gives a body with no array at all (`{}`).
  defp large_starter(body, side, large_at) when byte_size(body) >= large_at do
    with {:ok, %{source: source}} <- StepEditing.starter(@script, body, side, :stream),
         {:ok, %{source: template}} <- StepEditing.starter(@script, "{}", side, :stream),
         false <- source == template do
      {:ok, %{mode: "stream", source: source, bytes: byte_size(body)}}
    else
      _no_list -> :error
    end
  end

  defp large_starter(_body, _side, _large_at), do: :error

  # The tenant's conventions (`Pipelines.Conventions`) on what the model is
  # about to write, one line at the end of the note, only when it has any:
  # a hint in the result the model acts on is followed far more often than
  # one in the guide (research §22), and a first try that conforms needs
  # no refusal. A stored pipeline keeps its name, so only the ids of new
  # steps and the names of new tests are named for it.
  @rule_kinds %{
    new: [:pipeline_name, :pipeline_description, :pipeline_label, :step_id, :test_name],
    stored: [:step_id, :test_name]
  }

  defp with_rules(result, tenant_id, which) do
    # tests_template names the test-name rule above its test.
    kinds =
      if Map.get(result, :tests_template),
        do: @rule_kinds[which] -- [:test_name],
        else: @rule_kinds[which]

    # Unless the tenant turned its conventions line off (Assistant.ContextSwitch).
    case ContextOverrides.enabled?(tenant_id, "conventions") &&
           Conventions.hint(tenant_id, kinds) do
      hint when is_binary(hint) -> Map.update!(result, :note, &(&1 <> " " <> hint))
      _none -> result
    end
  end

  # The specs the pipeline serves (`Assistant.SpecContext`, capped there),
  # as `specs`, read as the caller: what the pipeline must keep doing is in
  # the answer the model reads before it changes the pipeline. Nothing for
  # a pipeline that serves none, or one not saved yet.
  defp with_specs(result, nil, _context), do: result

  defp with_specs(result, pipeline_id, context) do
    case SpecContext.for_pipeline(context.tenant, Map.get(context, :actor), pipeline_id) do
      nil ->
        result

      %{full: specs} ->
        result
        |> Map.put(:specs, specs)
        |> Map.update!(
          :note,
          &(&1 <> " specs is what this pipeline must keep doing: read it first.")
        )
    end
  end

  # A pipeline with no tests gets one to fill in, shaped from it, so that a
  # model copies the shape instead of reading a guide for it.
  defp with_tests(tests, pipeline, context) when tests in [nil, ""] do
    %{
      tests: nil,
      tests_template: PipelineTestsText.template(pipeline),
      note:
        "The pipeline has no tests. tests_template is one to fill in: name it for what it " <>
          "proves, make its request one the pipeline takes and its expectations what the user " <>
          "asked for, then pass it as tests (beside text) to check_pipeline_text and " <>
          "save_pipeline_text. " <>
          recipes_hint(step_words(pipeline), context)
    }
  end

  defp with_tests(tests, pipeline, context),
    do: %{
      tests: tests,
      note:
        "To change a test, write it under its name in tests (fields left out stay as " <>
          "stored) and pass tests to check_pipeline_text and save_pipeline_text. " <>
          recipes_hint(step_words(pipeline), context)
    }

  # The recipes `get_pipeline_guide` has for the caller.
  defp recipes_hint(words, context) do
    tenant_id = context |> Map.get(:actor) |> Folders.context_tenant(context.tenant)

    case RecipeIndex.match(words, tenant_id) do
      [] ->
        @recipes_hint

      found ->
        "Recipes like this: " <>
          Enum.map_join(found, ", ", &"recipe:#{&1.slug} (#{&1.title})") <>
          "; read one with get_pipeline_guide topic recipe:<slug>, or name the change in " <>
          "get_pipeline_guide's query for others."
    end
  end

  # What a pipeline's steps do, in the words of the recipes' labels: each
  # step's plugin, its side, and what it writes (a rewrite's headers on the
  # request or the response, its host or path; a transform's body; a set's
  # places).
  @sides [
    before: "before",
    implementation: "implementation",
    after: "after",
    on_error: "on_error"
  ]

  defp step_words(pipeline) do
    for {field, side} <- @sides,
        step <- steps(Map.get(pipeline, field) || []),
        word <- [Node.step_kind(step), side | parts(step, side)],
        is_binary(word),
        uniq: true,
        do: word
  end

  # Every step at any depth: inside choices, trys and their catches,
  # around containers and inline For each loops.
  defp steps(nodes) when is_list(nodes), do: Node.steps_in(nodes)
  defp steps(_nodes), do: []

  defp parts(%{"plugin" => "rewrite", "settings" => %{"rewrites" => rewrites}}, side)
       when is_list(rewrites) do
    Enum.map(rewrites, fn
      %{"type" => "headers"} ->
        if side == "after", do: "response_headers", else: "request_headers"

      %{"type" => "rewrite_host"} ->
        "host"

      %{"type" => type} ->
        type

      _other ->
        nil
    end)
  end

  defp parts(%{"plugin" => "transform"}, side),
    do: [if(side == "after", do: "response_body", else: "request_body")]

  defp parts(%{"plugin" => "set", "settings" => %{"values" => values}}, _side)
       when is_list(values),
       do: for(%{"to" => %{"in" => place}} <- values, do: place)

  defp parts(_step, _side), do: []

  # A new pipeline from an exchange: what its answer was. A JSON body
  # names the body recipes; an error status the one that answers alone.
  defp exchange_words(exchange) do
    json =
      if String.contains?(response_content_type(exchange), "json"),
        do: ["response_body", "json"],
        else: []

    error = if (exchange.status_code || 0) >= 500, do: ["respond", "answering"], else: []
    json ++ error
  end

  defp response_content_type(%{response_content_type: type}) when is_binary(type), do: type

  defp response_content_type(%{response_headers: %{} = headers}) do
    Enum.find_value(headers, "", fn {name, value} ->
      if String.downcase(to_string(name)) == "content-type", do: to_string(value)
    end)
  end

  defp response_content_type(_exchange), do: ""

  defp pipeline_id(arguments) do
    case arguments[:pipeline_id] do
      id when id in [nil, ""] ->
        {:error,
         "Give pipeline_id (or pipeline, its name) to read a pipeline, or exchange_id to start a new pipeline and a " <>
           "test of it from a recorded exchange (such as the one the user selected)."}

      id ->
        {:ok, id}
    end
  end

  @doc "`pipeline` (a stored one, or a draft laid over it) as its text."
  @spec render(map(), map()) :: String.t()
  def render(pipeline, context) do
    ids_to_names = context |> pipelines() |> Map.new(&{to_string(&1.id), &1.name})
    pipeline |> Map.from_struct() |> PipelineText.render(ids_to_names)
  end

  defp exchange(id, context) do
    case Ash.get(HttpExchange, id, actor: Map.get(context, :actor), tenant: context.tenant) do
      {:ok, exchange} ->
        {:ok, exchange}

      {:error, error} ->
        ErrorLog.log("read exchange #{id} for a pipeline text", error)
        {:error, "Exchange #{id} not found"}
    end
  end

  defp from_exchange(arguments, exchange, context) do
    case arguments[:pipeline_id] do
      nil -> PipelineFromExchange.seed(exchange, context.tenant)
      id -> source(id, arguments, context)
    end
  end

  defp exchange_test(exchange_id, context) do
    case PipelineTestApi.exchange_test(exchange_id, context) do
      {:ok, drawn} ->
        {:ok, drawn}

      {:error, %{__exception__: true} = error} ->
        {:error, "No test can be drawn from exchange #{exchange_id}: #{Exception.message(error)}"}

      {:error, error} ->
        ErrorLog.log("draw a test from exchange #{exchange_id}", error)
        {:error, "No test can be drawn from exchange #{exchange_id}"}
    end
  end

  # The test drawn from the exchange as an item of the tests text: its
  # name, its exchange, and the recorded status as the one expectation to
  # start from.
  defp exchange_item(draft, exchange_id, exchange) do
    status =
      Enum.find_value(draft["stubs"], exchange.status_code, fn stub ->
        if stub["kind"] == "upstream", do: stub["status_code"]
      end)

    """
    - name: #{draft["name"]}
      exchange: #{exchange_id}
      expectations:
        assertions:
          - {type: status_code, operator: equals, value: #{status}}
    """
  end

  defp stored_tests_text(%{id: pipeline_id}, arguments, context) do
    case tests_of(pipeline_id, arguments, context) do
      {:ok, tests} ->
        PipelineTestsText.render(tests, context)

      {:error, error} ->
        ErrorLog.log("read the tests of pipeline #{pipeline_id} for its text", error)
        nil
    end
  end

  # The request's own tests on a request draft, else the pipeline's.
  defp tests_of(_id, %{request_draft: target}, context), do: RequestDrafts.tests(target, context)

  defp tests_of(id, _arguments, context),
    do: PipelineTestApi.pipeline_tests(to_string(id), context)

  @doc """
  `check_pipeline_text`: the text read and checked as a save over
  `pipeline_id` (or of a new pipeline) would check it; nothing is saved.
  """
  @spec check(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def check(arguments, context) do
    with {:ok, fields, warnings} <- read_and_check(arguments, context),
         :ok <- not_a_copy(fields, arguments, context, :check),
         {:ok, tested} <- tested(fields, arguments, context, "run"),
         {:ok, removes} <- removes(fields, arguments, context),
         {:ok, own} <- own_tested(fields, arguments, context),
         {:ok, callers} <- callers_tested(fields, arguments, context) do
      warnings =
        warnings ++ name_warnings(tested) ++ removal_warning(removes) ++ caller_warning(callers)

      {:ok,
       %{valid: true, warnings: warnings}
       |> Map.merge(verdict(tested))
       |> Map.merge(own)
       |> Map.merge(caller_verdict(callers))
       |> then(&if(removes == [], do: &1, else: Map.put(&1, :removes, removes)))}
    end
  end

  # What saving the text over the stored pipeline would remove
  # (`PipelineText.removals/2`): a list the text leaves out is saved empty.
  defp removes(fields, arguments, context) do
    case arguments[:pipeline_id] do
      blank when blank in [nil, ""] ->
        {:ok, []}

      id ->
        with {:ok, stored} <- source(id, arguments, context),
             do: {:ok, PipelineText.removals(stored, fields)}
    end
  end

  # On a request draft, the pipeline's own tests beside the request's: they
  # refuse nothing there, since the request may be there to change what
  # they say.
  defp own_tested(fields, %{request_draft: target} = arguments, context) do
    with {:ok, owner, pipeline} <- run_owner(fields, arguments, context),
         {:ok, tests} <- PipelineTestApi.pipeline_tests(to_string(pipeline.id), context),
         {:ok, run} <-
           PipelineTestsText.run(
             [],
             owner,
             tests,
             context,
             RequestDrafts.pipelines(target, context)
           ) do
      if tests == [],
        do: {:ok, %{}},
        else: {:ok, %{pipeline_tests_passed: run.passed, pipeline_tests: run.results}}
    else
      {:error, %Ash.Error.Forbidden{} = error} ->
        Logger.info("check_pipeline_text: the caller may not run tests: #{inspect(error)}")
        {:ok, %{}}

      {:error, error} ->
        ErrorLog.log("run the pipeline's tests on a request draft", error)
        {:error, "The pipeline's tests could not run: #{error_message(error)}"}
    end
  end

  defp own_tested(_fields, _arguments, _context), do: {:ok, %{}}

  defp removal_warning([]), do: []

  defp removal_warning(removes) do
    [
      "Saving this text removes what the stored pipeline has (see removes): " <>
        Enum.join(removes, "; ") <>
        ". A list the text leaves out is saved empty: write it in the text to keep it."
    ]
  end

  # The tests of the pipelines that call the stored pipeline, run on the
  # text (`PipelineTestsText.run_callers/2`). A reader who may check a text
  # but not run tests gets the check without them.
  defp callers_tested(fields, arguments, context) do
    if arguments[:pipeline_id] in [nil, ""] do
      {:ok, nil}
    else
      with {:ok, owner, _stored} <- run_owner(fields, arguments, context) do
        case PipelineTestsText.run_callers(owner, context, base(arguments, context)) do
          {:ok, run} ->
            {:ok, run}

          {:error, %Ash.Error.Forbidden{} = error} ->
            Logger.info("check_pipeline_text: the caller may not run tests: #{inspect(error)}")
            {:ok, nil}

          {:error, message} when is_binary(message) ->
            {:error, message <> "; nothing was run."}

          {:error, error} ->
            ErrorLog.log("run the callers' tests of a pipeline text", error)
            {:error, "The callers' tests could not run: #{error_message(error)}"}
        end
      end
    end
  end

  defp caller_verdict(nil), do: %{}

  defp caller_verdict(%{passed: passed, callers: callers, results: results}),
    do: %{callers: callers, caller_tests_passed: passed, caller_tests: results}

  defp caller_warning(%{passed: false, results: results}) do
    failing = for %{outcome: outcome} = result <- results, outcome != :passed, do: result

    [
      "A test of a pipeline that calls this one fails on this text: " <>
        Enum.map_join(failing, "; ", &"#{&1.name} (#{&1.pipeline}): #{&1.outcome}") <>
        ". Saving it breaks that caller, unless its test is changed too."
    ]
  end

  defp caller_warning(_callers), do: []

  # The pipelines the text runs among: the tenant's, with a request's drafts
  # in place on a request draft; nil for the tenant's as they are saved.
  defp base(%{request_draft: target}, context), do: RequestDrafts.pipelines(target, context)
  defp base(_arguments, _context), do: nil

  @doc """
  `save_pipeline_text`: the text read, checked and saved, as a new
  pipeline, over `pipeline_id`, or in a request's draft of it.
  """
  @spec save(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def save(%{request_draft: _target} = arguments, context),
    do: RequestDrafts.save(arguments, context)

  def save(%{text: blank}, _context) when blank in [nil, ""],
    do: {:error, "text is required: only a save to a request draft (request) goes without it."}

  def save(arguments, context) when not is_map_key(arguments, :text),
    do: save(Map.put(arguments, :text, nil), context)

  def save(arguments, context) do
    with {:ok, saved} <- save_itself(arguments, context) do
      {:ok,
       if(arguments[:pipeline_id],
         do:
           RequestDrafts.put_elsewhere(
             saved,
             saved.pipeline_id,
             context,
             "This saved the pipeline itself. request_drafts lists the open requests that hold " <>
               "a draft of it, which is now behind: a change for one of them goes in its " <>
               "request draft (save with its id as request)."
           ),
         else: saved
       )}
    end
  end

  defp save_itself(%{tests: tests} = arguments, context) when is_binary(tests) do
    with {:ok, fields, _warnings} <- read_and_check(arguments, context),
         :ok <- not_a_copy(fields, arguments, context),
         {:ok, tested} <- tested(fields, arguments, context, "saved"),
         :ok <- all_passed(tested),
         {:ok, saved} <- write(fields, arguments, context, tests_follow: true) do
      tests = PipelineTestsText.save(tested.drafts, saved.pipeline_id, tested.run_id, context)

      {:ok,
       saved
       |> Map.merge(%{tests: tests, tests_run: tested.results})
       |> Map.update(:warnings, name_warnings(tested), &(&1 ++ name_warnings(tested)))}
    end
  end

  defp save_itself(arguments, context) do
    with {:ok, fields, _warnings} <- read_and_check(arguments, context),
         :ok <- not_a_copy(fields, arguments, context),
         needs_test = untested_new(fields, arguments, context),
         :ok <- refused(needs_test),
         {:ok, saved} <- write(fields, arguments, context, tests_follow: true) do
      {:ok, Map.update(saved, :warnings, warning(needs_test), &(&1 ++ warning(needs_test)))}
    end
  end

  # A private pipeline takes no request of its own: its tests are call
  # tests (`TestRun.call?/1`), which the rule does not ask of it; lint's
  # `untested` names one that is called and has none.
  defp untested_new(fields, arguments, context) do
    if arguments[:pipeline_id] in [nil, ""] and not Private.private?(fields),
      do: needs_test(context.tenant, :save_pipeline_text)
  end

  defp refused({:refuse, message}), do: {:error, message}
  defp refused(_needs_test), do: :ok

  @doc """
  The tenant's rule that a new pipeline comes with the tests that prove it
  (`Pipelines.Conventions.needs_test/1`), for a save of a new pipeline
  with no tests through `tool`: `{severity, text}` saying what to do
  instead, or nil when the tenant has no such rule. The rule replaced a
  refusal the compact tool profile made alone: a local model checked its
  tests until they passed, then saved the text without them, and the
  pipeline landed untested (assistant eval, research §18). As a
  convention every client gets it, an external MCP client too.
  """
  @spec needs_test(String.t() | nil, atom()) :: {:refuse | :warn, String.t()} | nil
  def needs_test(tenant_id, tool) do
    case Conventions.needs_test(tenant_id) do
      nil -> nil
      {:refuse, message} -> {:refuse, "Nothing was saved: #{message}. " <> way_on(tool)}
      {:warn, message} -> {:warn, "#{message}. " <> way_on(tool)}
    end
  end

  defp way_on(:save_pipeline_text),
    do:
      "Call save_pipeline_text again with the same text and, as tests, the tests that passed " <>
        "in check_pipeline_text."

  defp way_on(:create_pipeline_from_exchange),
    do:
      "Start from get_pipeline_text with exchange_id: it gives a test of the exchange to save " <>
        "with the pipeline through save_pipeline_text."

  defp way_on(_tool),
    do:
      "Save the pipeline with the tests that prove it: save_pipeline_text with text and tests " <>
        "(check them with check_pipeline_text first)."

  @doc "A `needs_test/2` warning as a list of warnings; `[]` for anything else."
  @spec warning(term()) :: [String.t()]
  def warning({:warn, message}), do: [message]
  def warning(_needs_test), do: []

  # A save without pipeline_id of a text named as a stored pipeline is,
  # almost always, a change to that pipeline that lost its id: a model
  # checked with pipeline_id and saved without it, so the save made a
  # second pipeline whose test the first one shadowed ("orders api ran
  # first"), and it tried again eleven times. A copy is still made by
  # giving it another name. A check is refused the same way: checked as
  # a new pipeline, every test of the change was taken by the stored one,
  # and a model spent thirty calls blaming the tests.
  defp not_a_copy(fields, arguments, context, action \\ :save) do
    name = Map.get(fields, :name) || Map.get(fields, "name")

    with true <- arguments[:pipeline_id] in [nil, ""] and is_binary(name),
         %{id: id} <- Enum.find(pipelines(context), &(&1.name == name)) do
      {:error, copy_refusal(action, name, id) <> for_request(id, context)}
    else
      _new -> :ok
    end
  end

  # In a conversation on a request the change goes to its draft, so that
  # the call above is not refused in its turn.
  defp for_request(id, context) do
    case RequestWork.current(Map.get(context, :actor)) do
      {:ok, %{open?: true, id: request_id}} ->
        " To change it for the request, call again with request #{request_id} and " <>
          "pipeline_id #{id}: that is its request draft."

      _none ->
        ""
    end
  end

  defp copy_refusal(:save, name, id),
    do:
      "Nothing was saved: a pipeline named #{inspect(name)} exists (#{id}). To change it, " <>
        "save again with pipeline_id #{id}. To make a second pipeline, give it another name."

  defp copy_refusal(:check, name, id),
    do:
      "Nothing was checked: a pipeline named #{inspect(name)} exists (#{id}), and checked as " <>
        "a new pipeline it would take every request first. To check a change of it, call " <>
        "again with pipeline_id #{id}. To check a second pipeline, give it another name."

  # The pipeline's tests run on `fields`: the stored ones, and those
  # `arguments[:tests]` writes. `{:ok, nil}` when there are none.
  defp tested(fields, arguments, context, done) do
    given = arguments[:tests]

    with {:ok, owner, stored_pipeline} <- run_owner(fields, arguments, context),
         {:ok, stored} <- stored_tests(stored_pipeline, arguments, context),
         {:ok, written} <- written_tests(given),
         {:ok, also} <- also_shown(arguments, context),
         {:ok, written} <- PipelineTestsText.resolve(written, given, stored, context, also) do
      if written == [] and stored == [] do
        {:ok, nil}
      else
        drafts = PipelineTestsText.drafts(written, owner, stored)

        case PipelineTestsText.run(drafts, owner, stored, context, base(arguments, context)) do
          {:ok, run} ->
            {:ok,
             Map.merge(run, %{
               drafts: drafts,
               run_id: if(stored_pipeline, do: nil, else: to_string(owner.id)),
               name_warnings: PipelineTestsText.name_warnings(written, stored, context.tenant)
             })}

          # A reader who may check a text but not run tests: the stored
          # tests are left out of a check that asked for none.
          {:error, %Ash.Error.Forbidden{}} when written == [] ->
            {:ok, nil}

          {:error, message} when is_binary(message) ->
            {:error, message <> "; nothing was #{done}."}

          {:error, error} ->
            ErrorLog.log("run the tests of a pipeline text", error)
            {:error, "The tests could not run: #{error_message(error)}; nothing was #{done}."}
        end
      end
    end
  end

  # On a request draft the pipeline's own tests are shown too, so a masked
  # value copied from one of them has its token there.
  defp also_shown(%{request_draft: target}, context) do
    case PipelineTestApi.pipeline_tests(to_string(target.live.id), context) do
      {:ok, tests} ->
        {:ok, tests}

      {:error, error} ->
        ErrorLog.log("read the tests of pipeline #{target.live.id}", error)
        {:error, "The pipeline's tests could not be read: #{error_message(error)}"}
    end
  end

  defp also_shown(_arguments, _context), do: {:ok, []}

  @doc """
  The tests `arguments` write, over the stored ones, run on `pipeline`, a
  request draft with a text laid over it (`laid_over/2`), as `tested/4`
  runs a text's.
  """
  @spec tested(map(), map(), map()) :: {:ok, map() | nil} | {:error, String.t()}
  def tested(pipeline, arguments, context),
    do: tested(%{}, put_in(arguments.request_draft.pipeline, pipeline), context, "saved")

  @doc "The tests `arguments` write as drafts to save on a request draft, not run."
  @spec written(map(), map(), map()) :: {:ok, map()} | {:error, String.t()}
  def written(pipeline, arguments, context) do
    given = arguments[:tests]

    with {:ok, stored} <- stored_tests(pipeline, arguments, context),
         {:ok, written} <- written_tests(given),
         {:ok, also} <- also_shown(arguments, context),
         {:ok, written} <- PipelineTestsText.resolve(written, given, stored, context, also) do
      {:ok,
       %{
         drafts: PipelineTestsText.drafts(written, unsaved(pipeline, %{}), stored),
         name_warnings: PipelineTestsText.name_warnings(written, stored, context.tenant)
       }}
    end
  end

  defp written_tests(nil), do: {:ok, []}
  defp written_tests(text), do: PipelineTestsText.read(text)

  # The pipeline the tests run on: the stored one with the text's fields
  # over it, or a new one. Its new steps are stamped as the save stamps
  # them (`StepDefaults.stamp_new/2` in `create_pipeline` and
  # `update_pipeline`: the step defaults, else the plugin's own On error),
  # so the tests run the pipeline that would be stored: a Set step typed
  # without `on_error` continues here too.
  defp run_owner(fields, arguments, context) do
    case arguments[:pipeline_id] do
      nil ->
        given =
          for {key, value} <- StepDefaults.stamp_new(fields, nil),
              not is_nil(value),
              into: %{},
              do: {String.to_existing_atom(key), value}

        {:ok, PipelineTestsText.new_pipeline(given, context.tenant), nil}

      id ->
        with {:ok, pipeline} <- source(id, arguments, context),
             do: {:ok, unsaved(pipeline, StepDefaults.stamp_new(fields, pipeline)), pipeline}
    end
  end

  defp stored_tests(nil, _arguments, _context), do: {:ok, []}

  defp stored_tests(pipeline, arguments, context) do
    case tests_of(pipeline.id, arguments, context) do
      {:ok, tests} ->
        {:ok, tests}

      {:error, error} ->
        ErrorLog.log("read the tests of pipeline #{pipeline.id}", error)
        {:error, "The pipeline's tests could not be read: #{error_message(error)}"}
    end
  end

  @doc "The tenant's warning rules on the names of the tests written (`tested/3`)."
  @spec name_warnings(map() | nil) :: [String.t()]
  def name_warnings(%{name_warnings: warnings}), do: warnings
  def name_warnings(_tested), do: []

  defp verdict(nil), do: %{}

  defp verdict(%{passed: passed, results: results}),
    do: %{tests_passed: passed, tests: results}

  @doc "`:ok` when every test of a run (`tested/3`) passed, else which did not, and why."
  @spec all_passed(map() | nil) :: :ok | {:error, String.t()}
  def all_passed(nil), do: :ok
  def all_passed(%{passed: true}), do: :ok

  def all_passed(%{results: results}) do
    failing =
      results
      |> Enum.reject(&(&1.outcome == :passed))
      |> Enum.map_join("\n", &failing_line/1)

    {:error,
     "Not every test passes on this text; nothing was saved. Change the pipeline, or a " <>
       "test whose expectation the change makes wrong (by its name in tests), and save " <>
       "again.\n" <> failing}
  end

  defp failing_line(%{name: name, test: which} = result) do
    reasons =
      case result do
        %{reason: reason} -> [reason]
        %{failures: failures} -> Enum.map(failures, &failure_line/1)
      end

    "- #{name} (#{which}): #{result.outcome}. " <> Enum.join(reasons, " ")
  end

  # The reason quotes what was seen; without one, the two values.
  defp failure_line(%{type: type, reason: reason}) when is_binary(reason),
    do: "#{type}: #{reason}."

  defp failure_line(%{type: type} = failure),
    do: "#{type}: expected #{inspect(failure[:expected])}, got #{inspect(failure[:actual])}."

  @doc """
  `preview_pipeline`'s arguments with `text` read into the fields it
  holds, keyed as the action's own arguments; a field given beside the
  text gives way to it. Without `text`, the arguments as they came.
  """
  @spec preview_arguments(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def preview_arguments(%{text: text} = arguments, context) when is_binary(text) do
    names = context |> pipelines() |> Map.new(&{&1.name, to_string(&1.id)})

    with {:ok, fields} <- read(text, names, "previewed") do
      given =
        for {key, value} <- fields,
            not is_nil(value),
            into: %{},
            do: {String.to_existing_atom(key), value}

      {:ok, arguments |> Map.delete(:text) |> Map.merge(given)}
    end
  end

  def preview_arguments(arguments, _context), do: {:ok, arguments}

  @doc """
  A draft's `document` (`Editing.Document`) as text, its Call targets by
  name.
  """
  @spec render_document(map(), map()) :: String.t()
  def render_document(document, context) do
    ids_to_names = context |> pipelines() |> Map.new(&{to_string(&1.id), &1.name})

    document
    |> Document.to_stored()
    |> Map.put(:tenant_id, context.tenant)
    |> PipelineText.render(ids_to_names)
  end

  @doc """
  `text` read and checked as a save over the stored pipeline `pipeline_id`
  would check it (`Mcp.PipelineChangeSet`): `{:ok, fields, warnings}`, or
  the reason, each problem on its line, saying nothing was saved.
  """
  @spec read_checked(String.t(), String.t(), map(), map()) ::
          {:ok, map(), [String.t()]} | {:error, String.t()}
  def read_checked(text, pipeline_id, context, pending \\ %{}),
    do:
      read_and_check(
        %{text: text, pipeline_id: pipeline_id, pending_pipelines: pending},
        context,
        "saved"
      )

  @doc """
  `stored` (a pipeline) in the form the tests run it
  (`PipelineTests.stored_form/1`) with the fields a text gives over it.
  """
  @spec unsaved(map(), map()) :: map()
  def unsaved(stored, fields) do
    stored |> PipelineTests.stored_form() |> Map.merge(given(fields))
  end

  @doc "`pipeline` with the fields a text gives over it, a field left out kept."
  @spec laid_over(Pipeline.t(), map()) :: Pipeline.t()
  def laid_over(%Pipeline{} = pipeline, fields), do: struct(pipeline, given(fields))

  defp given(fields) do
    for {key, value} <- fields,
        not is_nil(value),
        into: %{},
        do: {String.to_existing_atom(key), value}
  end

  @doc """
  `text` read and checked as a save over `pipeline_id` (nil: a new
  pipeline) would check it, for `apply_editing_text`: `{:ok, fields,
  warnings}`, or the reason, each problem on its line, saying nothing was
  changed.
  """
  @spec read_for_draft(String.t(), String.t() | nil, map()) ::
          {:ok, map(), [String.t()]} | {:error, String.t()}
  def read_for_draft(text, pipeline_id, context),
    do: read_and_check(%{text: text, pipeline_id: pipeline_id}, context, "changed")

  defp read_and_check(arguments, context, done \\ "saved") do
    text = arguments[:text] || ""

    # A change set's pipelines as they will be: a Call may name one by the
    # name it is created or renamed with in the same set.
    names =
      context
      |> pipelines()
      |> Map.new(&{&1.name, to_string(&1.id)})
      |> Map.merge(
        Map.new(arguments[:pending_pipelines] || %{}, fn {id, pending} -> {pending.name, id} end)
      )

    with {:ok, stored} <- stored_or_new(arguments[:pipeline_id], context),
         {:ok, fields} <- read(text, names, done),
         {:ok, warnings} <-
           save_check(text, fields, stored, context, done, arguments[:pending_pipelines]),
         do: {:ok, fields, warnings}
  end

  defp read(text, names, done) do
    case PipelineText.parse(text, names) do
      {:ok, fields} ->
        {:ok, fields}

      {:error, diagnostics} ->
        {:error,
         "The text does not read as a pipeline; nothing was #{done}.\n" <>
           lines(diagnostics) <> tests_hint(diagnostics)}
    end
  end

  # A model that read the pipeline's text and its tests together writes the
  # tests into the text; say where they go instead.
  defp tests_hint(diagnostics) do
    if Enum.any?(diagnostics, &String.starts_with?(&1.message, ~s(Unknown field "tests"))),
      do: "\nThe tests are not part of the text: pass them as the tests argument, beside text.",
      else: ""
  end

  defp save_check(text, fields, stored, context, done, pending) do
    result =
      fields
      |> Map.reject(fn {_key, value} -> is_nil(value) end)
      |> Validation.validate(
        tenant_id: context.tenant,
        pipeline: stored,
        actor: Map.get(context, :actor),
        context: pending_context(pending)
      )

    diagnostics = PipelineText.diagnostics(text, result)
    warnings = for %{severity: "warning", message: message} <- diagnostics, do: message

    if result.valid do
      {:ok, warnings}
    else
      errors = Enum.filter(diagnostics, &(&1.severity == "error"))

      {:error,
       "The pipeline does not pass the save check; nothing was #{done}.\n" <> lines(errors)}
    end
  end

  defp pending_context(pending) when pending in [nil, %{}], do: %{}
  defp pending_context(pending), do: %{ValidateSections.pending_key() => pending}

  # `tests_follow`: the save checked the tenant's needs-test rule itself
  # (`needs_test/2`), so create_pipeline does not check it again.
  defp write(fields, arguments, context, opts) do
    {action, input} =
      case arguments[:pipeline_id] do
        nil ->
          {:create_pipeline, fields}

        id ->
          {:update_pipeline,
           fields
           |> Map.put("pipeline_id", id)
           |> Map.put("expected_updated_at", arguments[:expected_updated_at])
           |> Map.put("force", arguments[:force])
           # `save_pipeline_text` has asked where the change goes.
           |> Map.put("pipeline_itself", true)}
      end

    PipelinesTools
    |> Ash.ActionInput.for_action(
      action,
      Map.reject(input, fn {_key, value} -> is_nil(value) end),
      actor: Map.get(context, :actor),
      tenant: context.tenant,
      context: %{tests_follow: Keyword.get(opts, :tests_follow, false)}
    )
    |> Ash.run_action()
    |> case do
      {:ok, pipeline} ->
        {:ok,
         %{
           saved: true,
           pipeline_id: pipeline.id,
           name: pipeline.name,
           updated_at: pipeline.updated_at,
           warnings: pipeline.warnings
         }}

      {:error, error} ->
        Logger.warning("save_pipeline_text: #{action} refused the text: #{inspect(error)}")
        {:error, error_message(error)}
    end
  end

  defp error_message(%{errors: [%{error: message} | _]}) when is_binary(message), do: message
  defp error_message(error) when is_exception(error), do: Exception.message(error)
  defp error_message(error), do: inspect(error)

  defp lines(diagnostics),
    do: Enum.map_join(diagnostics, "\n", &"line #{&1.line}: #{&1.message}")

  defp stored_or_new(nil, _context), do: {:ok, nil}
  defp stored_or_new(id, context), do: stored(id, context)

  @doc "The pipeline `id`, read as the caller."
  @spec stored(String.t() | nil, map()) :: {:ok, Pipeline.t()} | {:error, String.t()}
  def stored(nil, _context), do: {:error, "pipeline_id is required"}

  def stored(id, context) do
    case Ash.get(Pipeline, id, actor: Map.get(context, :actor), tenant: context.tenant) do
      {:ok, pipeline} ->
        {:ok, pipeline}

      {:error, error} ->
        ErrorLog.log("read pipeline #{id} for its text", error)
        {:error, "Pipeline #{id} not found"}
    end
  end

  # The tenant's pipelines, for the names a Call step writes and reads.
  defp pipelines(context) do
    Pipeline
    |> Ash.Query.select([:id, :name])
    |> Ash.read(actor: Map.get(context, :actor), tenant: context.tenant)
    |> case do
      {:ok, pipelines} ->
        pipelines

      {:error, error} ->
        ErrorLog.log("list pipelines for a pipeline's text", error)
        []
    end
  end
end
