defmodule Alternera.Mcp.PipelineExploreTools do
  @moduledoc """
  Tools that let an agent find its way through all of a tenant's pipelines
  and tests at once, as `grep` and "find references" let a coding agent
  find its way through a repository, instead of reading the pipelines one
  at a time (research: `docs/PIPELINE_QUERY_RESEARCH.md`).

    * `grep_pipelines`: a regex over every pipeline's YAML text, and
      optionally its tests as text (`Pipelines.Explore.Grep`); each hit
      with its line, the top-level field and the step that holds it.
    * `find_pipeline_references`: who calls a pipeline (at any depth),
      which steps use a plugin, who reads or writes a store, context
      value, variable, parameter or step output, which steps use a secret,
      which tests mock a step (`Pipelines.Explore`); without a name, every
      name of the kind with its counts.

  Both read what `list_pipelines` and `get_pipeline_text` read, with the
  caller's actor, so they show nothing those do not: pipeline
  configuration holds `{{secret.NAME}}` references, never secret values,
  and a test's text is the one `get_pipeline_text` returns (name, request
  line, expectations, a masked value as its token; no recorded answer or
  body). `Assistant.ToolScope` offers them with the other pipeline reads.

  The tenant's pipelines are read whole on each call: a busy tenant's
  hundred pipelines are tens of kilobytes, read in milliseconds.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  alias Alternera.ExportImport.PipelineText
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Mcp.PipelineTestsText
  alias Alternera.Pipelines.Explore
  alias Alternera.Pipelines.Explore.Grep
  alias Alternera.Pipelines.Explore.Lint
  alias Alternera.Pipelines.Explore.LintTraffic
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PluginUsage
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTestStub

  @max_limit 1_000

  json_api do
    type "pipeline-exploration"

    routes do
      base "/tenants/:tenant_id"
      route :get, "/pipelines/grep", :grep_pipelines
      route :get, "/pipelines/references", :find_pipeline_references
      route :get, "/pipelines/lint", :lint_pipelines
    end
  end

  actions do
    action :grep_pipelines, :map do
      description """
      Search the YAML text of every pipeline (and, with in: tests or all,
      its tests as text) for a regex.
      """

      argument :pattern, :string do
        description "A regex, matched per line"
        allow_nil? false
      end

      argument :literal, :boolean do
        description "true: pattern is plain text"
        default false
      end

      argument :case_sensitive, :boolean do
        description "true: match case"
        default false
      end

      argument :in, :string do
        description "pipelines (default), tests or all"
        default "pipelines"
      end

      argument :pipeline, :string do
        description "Only this pipeline (name or id)"
      end

      argument :private, :boolean do
        description "Only private (true) or public (false) pipelines"
      end

      argument :enabled, :boolean do
        description "Only enabled (true) or disabled (false) pipelines"
      end

      argument :output, :string do
        description "matches (default), pipelines (hit count each) or count"
        default "matches"
      end

      argument :context, :integer do
        description "Lines around each hit, 0-5"
        default 0
        constraints min: 0, max: 5
      end

      argument :limit, :integer do
        description "Most hits returned (default 100)"
        default 100
        constraints min: 1, max: @max_limit
      end

      run fn input, context -> grep(input.arguments, context) end
    end

    action :find_pipeline_references, :map do
      description """
      Find where something is used across all pipelines and their tests.
      """

      argument :kind, :string do
        description "pipeline, plugin, store, context, input, inner, var, step, step_output or secret"
        allow_nil? false
      end

      argument :name, :string do
        description "The name (pipeline name or id, plugin id, …); omit for all"
      end

      argument :pipeline, :string do
        description "Only places inside this pipeline (name or id)"
      end

      argument :transitive, :boolean do
        description "kind pipeline: also indirect callers"
        default false
      end

      argument :role, :string do
        description "read, write or declare"
      end

      argument :limit, :integer do
        description "Most places returned (default 200)"
        default 200
        constraints min: 1, max: @max_limit
      end

      run fn input, context -> references(input.arguments, context) end
    end

    action :lint_pipelines, :map do
      description """
      What looks wrong or unused across all pipelines and their tests.
      """

      argument :checks, {:array, :string} do
        description "Only these checks (default all)"
      end

      argument :pipeline, :string do
        description "Only findings about this pipeline (name or id)"
      end

      argument :days, :integer do
        description "The window no_traffic and unreached_step read (default 30)"
        constraints min: 1, max: 365
      end

      run fn input, context -> lint(input.arguments, context) end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action([:grep_pipelines, :find_pipeline_references, :lint_pipelines]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end
  end

  # ── grep_pipelines ────────────────────────────────────────────────────

  @doc false
  def grep(arguments, context) do
    with {:ok, where} <- grep_in(arguments[:in]),
         {:ok, output} <- grep_output(arguments[:output]),
         {:ok, regex} <-
           Grep.compile(arguments.pattern,
             literal: arguments[:literal],
             case_sensitive: arguments[:case_sensitive]
           ),
         {:ok, pipelines} <- read_pipelines(context),
         {:ok, pipelines} <- filter_pipelines(pipelines, arguments),
         {:ok, documents} <- documents(pipelines, where, context) do
      found =
        Grep.search(documents, regex,
          context: arguments[:context] || 0,
          limit: arguments[:limit] || 100
        )

      {:ok, found |> shape(output, length(pipelines)) |> with_hint(found, arguments)}
    end
  end

  # A model that escapes a regex's dot and asks for literal matching as
  # well searches for the backslash, finds nothing and answers "none" (seen
  # in the assistant eval): a search with no hit says why it may have none.
  defp with_hint(result, %{count: 0}, %{literal: true, pattern: pattern}) do
    if pattern =~ ~r/\\[.\[\](){}*+?^$|\\]/ do
      Map.put(
        result,
        :hint,
        "No hits. With literal: true the pattern is matched as written, backslashes " <>
          "included: drop the backslashes, or drop literal to match it as a regex."
      )
    else
      result
    end
  end

  defp with_hint(result, _found, _arguments), do: result

  defp grep_in(nil), do: {:ok, [:pipeline]}
  defp grep_in("pipelines"), do: {:ok, [:pipeline]}
  defp grep_in("tests"), do: {:ok, [:tests]}
  defp grep_in("all"), do: {:ok, [:pipeline, :tests]}
  defp grep_in(other), do: {:error, "in must be pipelines, tests or all, not #{inspect(other)}"}

  defp grep_output(nil), do: {:ok, "matches"}
  defp grep_output(output) when output in ~w(matches pipelines count), do: {:ok, output}

  defp grep_output(other),
    do: {:error, "output must be matches, pipelines or count, not #{inspect(other)}"}

  defp shape(found, "matches", searched) do
    Map.merge(found, %{searched: searched})
  end

  defp shape(found, "pipelines", searched) do
    %{
      pipelines: found.pipelines,
      count: found.count,
      searched: searched,
      timed_out: found.timed_out
    }
  end

  defp shape(found, "count", searched) do
    %{
      count: found.count,
      pipelines: length(found.pipelines),
      searched: searched,
      timed_out: found.timed_out
    }
  end

  defp filter_pipelines(pipelines, arguments) do
    pipelines =
      pipelines
      |> keep_if(arguments[:private], &(&1.private == arguments[:private]))
      |> keep_if(arguments[:enabled], &(&1.enabled == arguments[:enabled]))

    case arguments[:pipeline] do
      blank when blank in [nil, ""] ->
        {:ok, pipelines}

      name ->
        with {:ok, pipeline} <- Explore.find_pipeline(pipelines, name), do: {:ok, [pipeline]}
    end
  end

  defp keep_if(pipelines, nil, _keep?), do: pipelines
  defp keep_if(pipelines, _value, keep?), do: Enum.filter(pipelines, keep?)

  defp documents(pipelines, where, context) do
    names = Map.new(pipelines, &{to_string(&1.id), &1.name})

    texts =
      if :pipeline in where do
        Enum.map(pipelines, fn pipeline ->
          document(
            pipeline,
            :pipeline,
            pipeline |> Map.from_struct() |> PipelineText.render(names)
          )
        end)
      else
        []
      end

    if :tests in where do
      # A test's text reads its stubs (`PipelineTests.shown_test/3`).
      with {:ok, tests} <- read_tests(context, stubs: :all) do
        by_pipeline = Enum.group_by(tests, &to_string(&1.pipeline_id))

        test_texts =
          for pipeline <- pipelines,
              tests = Map.get(by_pipeline, to_string(pipeline.id), []),
              tests != [],
              text = PipelineTestsText.render(tests, context),
              is_binary(text),
              do: document(pipeline, :tests, text)

        {:ok, texts ++ test_texts}
      end
    else
      {:ok, texts}
    end
  end

  defp document(pipeline, kind, text),
    do: %{pipeline: pipeline.name, pipeline_id: to_string(pipeline.id), kind: kind, text: text}

  # ── find_pipeline_references ──────────────────────────────────────────

  @doc false
  def references(arguments, context) do
    with {:ok, pipelines} <- read_pipelines(context),
         {:ok, tests} <- tests_for(arguments.kind, context),
         {:ok, result} <-
           Explore.references(pipelines, tests, arguments.kind, arguments[:name],
             pipeline: arguments[:pipeline],
             transitive: arguments[:transitive],
             role: arguments[:role],
             limit: arguments[:limit]
           ) do
      with_impact(result, arguments, context)
    end
  end

  # A plugin's places carry what turning it off (or removing its package)
  # would do: the check the Plugins page asks with
  # (`PluginUsage.unavailable_steps/2`), released revisions included.
  defp with_impact(result, %{kind: "plugin", name: name} = arguments, context)
       when is_binary(name) and name != "" do
    case PluginUsage.unavailable_steps([name], tenant_id: context.tenant) do
      {:ok, affected} ->
        affected = in_pipeline(affected, arguments[:pipeline])
        counts = PluginUsage.counts(affected)

        {:ok,
         Map.put(result, :if_turned_off, %{
           failing_steps: counts.failing,
           caught_steps: counts.caught,
           skipped_steps: counts.skipped,
           note:
             "A step whose plugin is off or not installed cannot be prepared: it fails the " <>
               "request under its error policy (caught: a try around it takes that), or is " <>
               "skipped when the policy is continue. Its callers fail with it.",
           pipelines:
             Enum.map(affected, fn pipeline ->
               %{
                 pipeline: pipeline.name,
                 pipeline_id: pipeline.id,
                 steps:
                   Enum.map(pipeline.steps, &%{step: &1.label, effect: to_string(&1.effect)}),
                 called_by: Enum.map(pipeline.callers, & &1.name)
               }
             end)
         })}

      {:error, _logged} ->
        {:ok, Map.put(result, :if_turned_off, :unknown)}
    end
  end

  defp with_impact(result, _arguments, _context), do: {:ok, result}

  # The `pipeline` argument (a name or an id) narrows the impact as it
  # narrows the places.
  defp in_pipeline(affected, scope) when is_binary(scope) and scope != "",
    do: Enum.filter(affected, &(&1.name == scope or to_string(&1.id) == scope))

  defp in_pipeline(affected, _none), do: affected

  # Only the kinds that answer with tests read them.
  defp tests_for(kind, context) when kind in ["pipeline", "step"] do
    with {:ok, tests} <- read_tests(context, stubs: [:id, :kind, :pipeline_id, :step_id]) do
      {:ok,
       Enum.map(tests, fn test ->
         %{
           id: test.id,
           name: test.name,
           pipeline_id: test.pipeline_id,
           enabled: test.enabled,
           stubs:
             Enum.map(List.wrap(test.stubs), &Map.take(&1, [:id, :kind, :pipeline_id, :step_id]))
         }
       end)}
    end
  end

  defp tests_for(_kind, _context), do: {:ok, []}

  # ── lint_pipelines ────────────────────────────────────────────────────

  @doc false
  def lint(arguments, context) do
    checks = arguments[:checks]

    with :ok <- known_checks(checks),
         {:ok, pipelines} <- read_pipelines(context),
         {:ok, scope} <- lint_scope(pipelines, arguments[:pipeline]),
         {:ok, tests} <- tests_for("pipeline", context),
         {:ok, traffic} <- lint_traffic(checks, arguments[:days] || 30, context) do
      findings = Lint.run(pipelines, tests, checks: checks, pipeline: scope, traffic: traffic)

      {:ok,
       %{
         findings: findings,
         count: length(findings),
         by_check: Enum.frequencies_by(findings, & &1.check),
         checks: checks || Lint.checks()
       }}
    end
  end

  # The traffic the traffic checks read, only when one of them runs.
  defp lint_traffic(checks, days, context) do
    if Enum.any?(checks || Lint.checks(), &(&1 in Lint.traffic_checks())),
      do: LintTraffic.load(to_string(context.tenant), Map.get(context, :actor), days),
      else: {:ok, nil}
  end

  defp known_checks(nil), do: :ok

  defp known_checks(checks) do
    case checks -- Lint.checks() do
      [] -> :ok
      unknown -> {:error, "Unknown checks #{inspect(unknown)}: #{Enum.join(Lint.checks(), ", ")}"}
    end
  end

  defp lint_scope(_pipelines, blank) when blank in [nil, ""], do: {:ok, nil}
  defp lint_scope(pipelines, name), do: Explore.find_pipeline(pipelines, name)

  # ── reading ───────────────────────────────────────────────────────────

  defp read_pipelines(context) do
    Pipeline
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: Map.get(context, :actor), tenant: context.tenant)
    |> case do
      {:ok, pipelines} ->
        {:ok, pipelines}

      {:error, error} ->
        ErrorLog.log("read the pipelines to explore", error)

        {:error,
         "Could not read the pipelines: #{Exception.message(Ash.Error.to_error_class(error))}"}
    end
  end

  defp read_tests(context, opts) do
    PipelineTest
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.read(actor: Map.get(context, :actor), tenant: context.tenant)
    |> case do
      {:ok, tests} ->
        load_stubs(tests, Keyword.fetch!(opts, :stubs), context)

      {:error, error} ->
        ErrorLog.log("read the pipeline tests to explore", error)

        {:error,
         "Could not read the pipeline tests: #{Exception.message(Ash.Error.to_error_class(error))}"}
    end
  end

  # The tests' stubs, `:all` of each or only the `fields` named (which call
  # a stub answers, not what it answers). The tests were read as the
  # caller, and a stub is part of its test (as
  # `PipelineTestApi.pipeline_tests/2` loads them).
  defp load_stubs(tests, fields, context) do
    stubs =
      if fields == :all, do: :stubs, else: [stubs: Ash.Query.select(PipelineTestStub, fields)]

    case Ash.load(tests, stubs, tenant: context.tenant, authorize?: false) do
      {:ok, loaded} ->
        {:ok, loaded}

      {:error, error} ->
        ErrorLog.log("load the pipeline tests' stubs to explore", error)

        {:error,
         "Could not read the tests' mocks: #{Exception.message(Ash.Error.to_error_class(error))}"}
    end
  end
end
