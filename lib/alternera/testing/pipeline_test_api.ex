defmodule Alternera.Testing.PipelineTestApi do
  @moduledoc """
  Pipeline tests over the JSON:API and MCP (spec 067 S11, FR-065 to
  FR-071, `contracts/json-api.md`). `Testing.PipelineTest`'s and
  `Testing.PipelineTestRun`'s generic actions and `Mcp.PipelinesTools`
  call this module, so the
  routes and the tools answer the same.

  Every function takes the action's arguments and its context (`:actor`,
  `:tenant`) and answers `{:ok, map}` or `{:error, exception}`, an
  exception the JSON:API renders (a 403, 404, 409 or 422).

    * **Roles.** Reads need membership of the tenant, as reading tests
      does (`PipelineTest`'s read policy, through the actor). Writes, runs
      and the review's actions need what saving a test needs: a tenant
      admin or a developer, and an API key whose role allows it
      (`PipelineTest`'s create policy, asked with `Ash.can?/3`).
    * **Masking (FR-071).** Recorded values (a test's input, stubs and
      expectations, a failure's expected and actual values, an update's
      diff) are shown under the caller's `MaskingAccess.scope/2`, as the
      export shows them. Redacted values stay `[REDACTED]` and secrets stay
      references, since the stored test holds nothing else.
    * **Runs.** A run on the saved pipelines is stored, with `trigger:
      :api` and the caller (FR-066); a run of a draft is not (FR-037). A
      run answers when it is done, so it takes at most #{100} tests.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.MemberName
  alias Alternera.Accounts.User
  alias Alternera.DataMasker
  alias Alternera.Licensing
  alias Alternera.MaskingAccess
  alias Alternera.MaskToken
  alias Alternera.Partition.UUIDv7
  alias Alternera.Pipelines.ApiActions
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Settings
  alias Alternera.Testing.Assertions.Evaluator
  alias Alternera.Testing.Errors.Settled
  alias Alternera.Testing.Errors.StaleTest
  alias Alternera.Testing.Hooks
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTestDraft
  alias Alternera.Testing.PipelineTestFromExchange
  alias Alternera.Testing.PipelineTestResult
  alias Alternera.Testing.PipelineTestRun
  alias Alternera.Testing.PipelineTests
  alias Alternera.Testing.PipelineTestSchedule
  alias Alternera.Testing.Review
  alias Alternera.Testing.TestUpdateCandidate
  alias Ash.Error.Changes.InvalidArgument
  alias Ash.Error.Forbidden
  alias Ash.Error.Query.NotFound
  alias Ash.Error.Unknown

  @type result :: {:ok, map()} | {:error, Exception.t()}

  # -- the tests -----------------------------------------------------------

  @doc "The tenant's tests, by `pipeline_id` and `label` (`\"key:value\"`)."
  @spec list(map(), map()) :: result()
  def list(args, context) do
    with {:ok, tenant_id} <- tenant(context),
         {:ok, tests} <- read_tests(args, context, tenant_id) do
      owners = tests |> Enum.map(&to_string(&1.pipeline_id)) |> Enum.uniq()
      latest = PipelineTests.latest_results(owners, tenant_id)
      updates = PipelineTests.update_counts(Enum.map(tests, & &1.id), tenant_id)

      {:ok,
       %{
         pipeline_tests: Enum.map(tests, &summary(&1, latest, updates)),
         count: length(tests)
       }}
    end
  end

  @doc """
  `list/2` for the tests request draft `draft` holds
  (`Pipelines.RequestDraft`), each with its latest outcome on that draft.
  """
  @spec list_request_draft(map(), map()) :: result()
  def list_request_draft(draft, context) do
    with {:ok, tests} <- request_draft_tests(draft, context) do
      latest =
        PipelineTests.latest_results([to_string(draft.pipeline_id)], context.tenant, draft.id)

      {:ok, %{pipeline_tests: Enum.map(tests, &summary(&1, latest, %{})), count: length(tests)}}
    end
  end

  @doc "The tests request draft `draft` holds, their stubs loaded, in the order they were made."
  @spec request_draft_tests(map(), map()) :: {:ok, [PipelineTest.t()]} | {:error, term()}
  def request_draft_tests(%{id: id}, context) do
    with {:ok, tenant_id} <- tenant(context) do
      PipelineTest
      |> Ash.Query.for_read(:any)
      |> Ash.Query.filter(request_draft_id == ^id)
      |> Ash.Query.sort(inserted_at: :asc)
      |> Ash.read(actor: context.actor, tenant: tenant_id)
      |> case do
        {:ok, tests} -> {:ok, Enum.map(tests, &load_stubs(&1, tenant_id))}
        {:error, error} -> failed("list the tests of request draft #{id}", error)
      end
    end
  end

  defp read_tests(args, context, tenant_id) do
    PipelineTest
    |> filter_pipeline(Map.get(args, :pipeline_id))
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.read(actor: context.actor, tenant: tenant_id)
    |> case do
      {:ok, tests} -> {:ok, filter_label(tests, Map.get(args, :label))}
      {:error, error} -> failed("list pipeline tests", error)
    end
  end

  defp filter_pipeline(query, nil), do: query
  defp filter_pipeline(query, id), do: Ash.Query.filter(query, pipeline_id == ^id)

  defp filter_label(tests, label) when is_binary(label) and label != "" do
    case String.split(label, ":", parts: 2) do
      [key, value] -> Enum.filter(tests, &(Map.get(&1.labels || %{}, key) == value))
      [key] -> Enum.filter(tests, &Map.has_key?(&1.labels || %{}, key))
    end
  end

  defp filter_label(tests, _none), do: tests

  defp summary(test, latest, updates) do
    stored = Map.get(latest, to_string(test.id))

    %{
      id: test.id,
      name: test.name,
      labels: test.labels,
      enabled: test.enabled,
      pipeline_id: test.pipeline_id,
      capture_test_id: test.capture_test_id,
      latest_outcome: stored && stored.outcome,
      latest_run_at: stored && stored.inserted_at,
      updates: Map.get(updates, test.id, 0),
      updated_at: test.updated_at
    }
  end

  @doc "One test, with its input, stubs and expectations, masked."
  @spec get(map(), map()) :: result()
  def get(%{id: id}, context) do
    with {:ok, tenant_id} <- tenant(context),
         {:ok, test} <- fetch(id, context, tenant_id) do
      {:ok, view(test, context, tenant_id)}
    end
  end

  defp view(test, context, tenant_id) do
    test
    |> PipelineTests.shown_test(
      tenant_id,
      DataMasker.tokenized(scope(context, tenant_id), tenant_id)
    )
    |> Map.merge(%{
      "id" => test.id,
      "pipeline_id" => test.pipeline_id,
      "capture_test_id" => test.capture_test_id,
      "redaction_flags" => test.redaction_flags,
      "updated_at" => test.updated_at
    })
    |> with_cut_warning(PipelineTestFromExchange.cut_note(test))
  end

  # A body that is only the start of the recorded one is said, so whoever
  # reads the test knows it runs on a part.
  defp with_cut_warning(view, note, key \\ "warning")
  defp with_cut_warning(view, nil, _key), do: view
  defp with_cut_warning(view, note, key), do: Map.put(view, key, note)

  @doc """
  Saves a test from `exchange_id`, owned by `pipeline_id` or, without it,
  by the innermost pipeline that applied (as capture picks).
  """
  @spec create_from_exchange(map(), map()) :: result()
  def create_from_exchange(%{exchange_id: exchange_id} = args, context) do
    with {:ok, tenant_id} <- tenant(context),
         :ok <- writer(context, tenant_id, "create a pipeline test"),
         {:ok, owner} <- owner(args, exchange_id, context, tenant_id) do
      case PipelineTests.save_from_exchange(exchange_id, owner, context.actor, tenant_id) do
        {:ok, test} -> {:ok, view(test, context, tenant_id)}
        {:error, message} -> refused(:exchange_id, message)
      end
    end
  end

  @body_shown 4_000

  @doc """
  A test drawn from exchange `exchange_id` for any pipeline, saved or not,
  the one written from the exchange included: nothing is saved. The
  result holds

    * `draft`, the new test's draft (`PipelineTestDraft.from_exchange_parts/1`):
      the request as the client sent it and the recorded answers, with
      the values as stored;
    * `hidden`, the values of those the caller sees masked, each of which
      a token stands for (`MaskToken`);
    * `shown`, the request and the answers as the caller may see them, a
      masked value as its token, each body cut at #{@body_shown} bytes;
    * `warning`, only when the recording kept a body only in part: the
      draft holds that part (and its cut mark), and the test would run on
      it.

  Reading the exchange needs the right to read traffic, as reading it
  anywhere else does.
  """
  @spec exchange_test(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def exchange_test(exchange_id, context) do
    with {:ok, tenant_id} <- tenant(context),
         {:ok, exchange} <- read_exchange(exchange_id, context, tenant_id) do
      case PipelineTestFromExchange.parts(exchange, context.actor, tenant_id) do
        {:ok, parts} ->
          scope = DataMasker.tokenized(scope(context, tenant_id), tenant_id)

          {:ok,
           %{
             # Named by the path alone: the query may hold a masked value.
             draft:
               parts
               |> PipelineTestDraft.from_exchange_parts()
               |> Map.put(
                 "name",
                 "#{parts.input["method"]} #{URI.parse(parts.input["url"] || "").path || "/"}"
               ),
             hidden: PipelineTests.hidden_values(parts, scope),
             shown: shown_parts(parts, tenant_id, scope)
           }
           |> with_cut_warning(PipelineTestFromExchange.cut_note(parts), :warning)}

        {:error, message} ->
          refused(:exchange_id, message)
      end
    end
  end

  defp read_exchange(exchange_id, context, tenant_id) do
    case Ash.get(HttpExchange, exchange_id, actor: context.actor, tenant: tenant_id) do
      {:ok, exchange} -> {:ok, exchange}
      {:error, %Ash.Error.Invalid{}} -> not_found(HttpExchange, exchange_id)
      {:error, error} -> failed("read exchange #{exchange_id}", error)
    end
  end

  defp shown_parts(%{input: input, stubs: stubs}, tenant_id, scope) do
    %{
      request: %{
        method: input["method"],
        url: DataMasker.shown_url(input["url"], tenant_id, scope),
        headers: DataMasker.shown_headers(input["headers"] || %{}, tenant_id, scope),
        body: shown_body_text(input["body"], tenant_id, scope)
      },
      answers:
        Enum.map(stubs, fn stub ->
          %{
            kind: to_string(stub.kind),
            step_id: Map.get(stub, :step_id),
            ordinal: Map.get(stub, :ordinal),
            status_code: stub.status_code,
            headers: DataMasker.shown_headers(stub.response_headers || %{}, tenant_id, scope),
            body: shown_body_text(Map.get(stub, :response_text_body), tenant_id, scope)
          }
          |> Map.reject(fn {_key, value} -> is_nil(value) end)
        end)
    }
  end

  defp shown_body_text(nil, _tenant_id, _scope), do: nil
  defp shown_body_text("", _tenant_id, _scope), do: nil

  defp shown_body_text(body, tenant_id, scope) do
    if String.valid?(body),
      do: cut_body(DataMasker.shown_body(body, tenant_id, scope)),
      else: "(binary, #{byte_size(body)} bytes)"
  end

  defp cut_body(shown) do
    if byte_size(shown) > @body_shown,
      do:
        String.slice(shown, 0, @body_shown) <>
          "\n… (#{byte_size(shown)} bytes in all; the test keeps the whole body)",
      else: shown
  end

  defp owner(%{pipeline_id: id}, _exchange_id, _context, _tenant_id) when is_binary(id),
    do: {:ok, id}

  defp owner(_args, exchange_id, context, tenant_id) do
    case Ash.get(HttpExchange, exchange_id, actor: context.actor, tenant: tenant_id) do
      {:ok, exchange} ->
        case PipelineTestFromExchange.owner_choices(exchange) do
          [innermost | _outer] -> {:ok, innermost}
          [] -> refused(:exchange_id, "no pipeline applied to the exchange")
        end

      {:error, error} ->
        failed("read exchange #{exchange_id}", error)
    end
  end

  @editable [
    :name,
    :labels,
    :enabled,
    :input,
    :expectations,
    :ignored_diff_patterns,
    :store_seed,
    :staleness
  ]

  @doc "Changes a test's editable fields, guarded by `expected_updated_at`."
  @spec update(map(), map()) :: result()
  def update(%{id: id} = args, context) do
    attrs =
      args
      |> Map.take([:expected_updated_at | @editable])
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    with {:ok, tenant_id} <- tenant(context),
         {:ok, test} <- fetch(id, context, tenant_id) do
      case PipelineTest.update(test, attrs, actor: context.actor, tenant: tenant_id) do
        {:ok, updated} -> {:ok, view(load_stubs(updated, tenant_id), context, tenant_id)}
        {:error, error} -> failed("update pipeline test #{id}", error)
      end
    end
  end

  @doc "Deletes a test, with its stubs and its candidates."
  @spec delete(map(), map()) :: result()
  def delete(%{id: id}, context) do
    with {:ok, tenant_id} <- tenant(context),
         {:ok, test} <- fetch(id, context, tenant_id) do
      case PipelineTest.destroy(test, actor: context.actor, tenant: tenant_id) do
        :ok -> {:ok, %{id: id, deleted: true}}
        {:error, error} -> failed("delete pipeline test #{id}", error)
      end
    end
  end

  @doc """
  A test's last 20 stored results (FR-041): when, the outcome, the owner's
  version (ordinal, saved at). Who saved it and the version's id only
  where `version_history` is licensed, as in the panel.
  """
  @spec history(map(), map()) :: result()
  def history(%{id: id}, context) do
    with {:ok, tenant_id} <- tenant(context),
         {:ok, test} <- fetch(id, context, tenant_id) do
      rows = PipelineTests.history(test, tenant_id)
      licensed? = Licensing.feature_enabled?(:version_history)
      authors = if licensed?, do: version_authors(rows, tenant_id), else: %{}

      {:ok,
       %{
         test_id: test.id,
         history:
           Enum.map(rows, fn row ->
             base = Map.take(row, [:id, :outcome, :run_at, :version, :version_saved_at])

             if licensed?,
               do:
                 Map.merge(base, %{
                   version_id: row.pipeline_version_id,
                   saved_by: Map.get(authors, row.pipeline_version_id)
                 }),
               else: base
           end)
       }}
    end
  end

  defp version_authors(rows, tenant_id) do
    ids = for %{pipeline_version_id: id} <- rows, id != nil, uniq: true, do: id

    with true <- ids != [],
         {:ok, versions} <-
           Pipeline.Version
           |> Ash.Query.filter(id in ^ids)
           |> Ash.Query.select([:id, :user_id])
           |> Ash.read(tenant: tenant_id, authorize?: false),
         user_ids = versions |> Enum.map(& &1.user_id) |> Enum.reject(&is_nil/1),
         {:ok, users} <-
           User
           |> Ash.Query.filter(id in ^user_ids)
           |> Ash.read(authorize?: false) do
      names = Map.new(users, &{&1.id, MemberName.shown(&1)})
      Map.new(versions, &{&1.id, names[&1.user_id]})
    else
      false ->
        %{}

      {:error, error} ->
        Logger.error("PipelineTestApi: could not read who saved versions: #{inspect(error)}")
        %{}
    end
  end

  # -- running (FR-066) ----------------------------------------------------

  # The answer waits for the run, each test up to `TestRun`'s timeout:
  # a larger scope would outlast an HTTP or MCP client's patience.
  @max_run_tests 100

  @doc """
  Runs `scope` on the saved pipelines and stores the run: one of
  `%{"test_id" => id}`, `%{"pipeline_id" => id}`, `%{"labels" => [[k, v]]}`
  or `%{"all" => true}`. The run is synchronous, the answer waits for it, so
  a scope of more than #{@max_run_tests} enabled tests is refused before
  anything runs (`:scope`, naming the count); run a pipeline or a label at
  a time instead.
  The results come in the order the tests ran.
  """
  @spec run(map(), map()) :: result()
  def run(%{scope: scope}, context) do
    with {:ok, tenant_id} <- tenant(context),
         {:ok, scope} <- run_scope(scope, context, tenant_id),
         do: run_stored(scope, context, tenant_id)
  end

  defp run_stored(scope, context, tenant_id) do
    with :ok <- writer(context, tenant_id, "run pipeline tests") do
      case PipelineTests.run_scope(scope, tenant_id,
             trigger: :api,
             actor: user_of(context.actor),
             api_key_name: key_name(context.actor),
             max_tests: @max_run_tests
           ) do
        {:ok, run, stored} ->
          {:ok,
           %{
             run_id: run.id,
             counts: run.counts,
             results: Enum.map(stored, &stored_view(&1, context, tenant_id))
           }}

        {:error, {:too_many_tests, count, max}} ->
          # Logged by `PipelineTests.run_scope/3` with the scope.
          refused(
            :scope,
            "the scope has #{count} enabled tests, above the #{max} one synchronous run takes; " <>
              "run a pipeline or a label at a time"
          )

        {:error, error} ->
          failed("run pipeline tests", error)
      end
    end
  end

  @doc """
  Runs the tests request draft `draft` holds and its pipeline's own on that
  request's drafts and stores the run, as the request page's button does.
  `{:ok, nil}` when there is none to run; else the run's id and counts and
  each result with the test's name and whose it is (`test`).
  """
  @spec run_request_draft(map(), map()) :: {:ok, map() | nil} | {:error, term()}
  def run_request_draft(draft, context) do
    with {:ok, tenant_id} <- tenant(context),
         {:ok, held} <- request_draft_tests(draft, context),
         {:ok, own} <- read_tests(%{pipeline_id: draft.pipeline_id}, context, tenant_id) do
      if Enum.any?(held ++ own, & &1.enabled) do
        names =
          Map.new(held, &{&1.id, {&1.name, "request draft"}})
          |> Map.merge(Map.new(own, &{&1.id, {&1.name, "pipeline's own"}}))

        with {:ok, run} <- run_stored({:request_draft, draft}, context, tenant_id),
             do: {:ok, %{run | results: Enum.map(run.results, &named_result(&1, names))}}
      else
        {:ok, nil}
      end
    end
  end

  defp named_result(result, names) do
    {name, whose} = Map.get(names, result.test_id, {nil, nil})

    %{test_id: result.test_id, name: name, test: whose, outcome: result.outcome}
    |> then(&if(result.outcome == :passed, do: &1, else: Map.put(&1, :failures, result.failures)))
  end

  defp run_scope(%{"test_id" => id}, context, tenant_id) do
    with {:ok, test} <- fetch(id, context, tenant_id), do: {:ok, {:test, test}}
  end

  defp run_scope(%{"pipeline_id" => id}, _context, tenant_id) when is_binary(id) do
    with :ok <- existing_pipeline(id, tenant_id), do: {:ok, {:pipeline, id}}
  end

  defp run_scope(%{"labels" => pairs}, _context, _tenant_id) when is_list(pairs) do
    if Enum.all?(pairs, &match?([key, _value] when is_binary(key), &1)),
      do: {:ok, {:labels, Enum.map(pairs, fn [key, value] -> {key, value} end)}},
      else: refused(:scope, "labels is a list of [key, value] pairs")
  end

  defp run_scope(%{"all" => true}, _context, _tenant_id), do: {:ok, :all}

  defp run_scope(_scope, _context, _tenant_id),
    do: refused(:scope, ~s(scope is {"test_id"}, {"pipeline_id"}, {"labels"} or {"all": true}))

  # A pipeline the tenant does not have is not found, rather than run as a
  # scope of no tests (and, for a stored run, kept as an empty one).
  defp existing_pipeline(id, tenant_id) do
    case Ash.get(Pipeline, id, tenant: tenant_id, authorize?: false) do
      {:ok, _pipeline} -> :ok
      # Unknown or malformed: the caller's id, not a failure of ours.
      {:error, %Ash.Error.Invalid{}} -> not_found(Pipeline, id)
      {:error, error} -> failed("read pipeline #{id}", error)
    end
  end

  # A stored result: JSON already, its failures masked.
  defp stored_view(row, context, tenant_id) do
    hiding = if scope(context, tenant_id) == :unmasked, do: :unmasked, else: :stars
    detail = row.detail || %{}

    %{
      test_id: row.pipeline_test_id,
      pipeline_id: row.pipeline_id,
      outcome: row.outcome,
      duration_us: row.duration_us,
      timings: row.timings,
      failures: Enum.map(List.wrap(detail["failed"]), &shown_failure(&1, hiding)),
      detail: Map.drop(detail, ["failed"])
    }
  end

  @doc """
  Runs `pipeline_id`'s enabled tests against a draft: the pipeline's
  fields given in `args` (as `POST /pipelines/preview` takes them)
  replacing the stored ones. Not stored (FR-037).
  """
  @spec run_draft(map(), map()) :: result()
  def run_draft(%{pipeline_id: pipeline_id} = args, context) do
    with {:ok, tenant_id} <- tenant(context),
         :ok <- writer(context, tenant_id, "run pipeline tests"),
         :ok <- existing_pipeline(to_string(pipeline_id), tenant_id),
         {:ok, tests} <- read_tests(%{pipeline_id: pipeline_id}, context, tenant_id) do
      draft = ApiActions.given_fields(args)
      results = run_on_draft(tests, pipeline_id, draft, context, tenant_id)
      {:ok, %{pipeline_id: pipeline_id, stored: false, results: results}}
    end
  end

  @draft_tests_max 50

  @doc """
  What `pipeline_id`'s enabled tests say of a shared draft of it, for an
  agent editing that draft (`Mcp.EditingTools`): `draft` is the draft in
  stored form (`Editing.Document.to_stored/1`), laid over the stored
  pipeline among the tenant's as the flow's Tests tab lays it
  (`TestsPanel.draft_pipelines/2`). Run in-process from the tests' stubs,
  nothing sent or stored. Answers `%{total, passed, failing}`, `failing`
  each failing test's id, name, outcome and failures as `run_draft/2`
  shows them (masked for the caller);
  `%{total: 0}` without enabled tests; `%{skipped: reason}` with more than
  #{@draft_tests_max} enabled tests or when the caller may not run tests.
  """
  @spec draft_summary(String.t(), map(), map()) :: result()
  def draft_summary(pipeline_id, draft, context) do
    with {:ok, tenant_id} <- tenant(context),
         {:ok, tests} <- read_tests(%{pipeline_id: pipeline_id}, context, tenant_id) do
      enabled = Enum.filter(tests, & &1.enabled)

      cond do
        enabled == [] ->
          {:ok, %{total: 0, passed: 0, failing: []}}

        length(enabled) > @draft_tests_max ->
          {:ok,
           %{
             skipped:
               "#{length(enabled)} enabled tests, more than #{@draft_tests_max}: " <>
                 "run them from the editor's Tests"
           }}

        writer(context, tenant_id, "run pipeline tests") != :ok ->
          {:ok, %{skipped: "this API key may not run pipeline tests"}}

        true ->
          results = run_on_draft(enabled, pipeline_id, draft, context, tenant_id)
          values? = not config_only_assistant?(context, tenant_id)

          failing =
            for result <- results, result.outcome not in [:passed, :disabled] do
              result
              |> Map.take([:test_id, :name, :outcome, :failures])
              |> then(&if(values?, do: &1, else: without_values(&1)))
            end

          summary = %{
            total: length(results),
            passed: length(results) - length(failing),
            failing: failing
          }

          {:ok,
           if(values?,
             do: summary,
             else: Map.put(summary, :values, "left out: this assistant may not read traffic")
           )}
      end
    end
  end

  # The assistant's conversation key at the tenant's `:config_only` data
  # access gets no tool that reads traffic (`Assistant.ToolScope`), and a
  # failure's expected and actual values come from recorded traffic: the
  # summary an edit returns it keeps only which assertion failed.
  defp config_only_assistant?(context, tenant_id) do
    # A conversation key is one with a `conversation_id`
    # (`Assistant.ToolScope.conversation_key?/1`, out of this boundary).
    match?(%{conversation_id: id} when is_binary(id), ApiKey.from_actor(context.actor)) and
      Settings.get_assistant_data_access(tenant_id) == :config_only
  end

  defp without_values(result) do
    Map.update(result, :failures, [], fn failures ->
      Enum.map(failures, &Map.take(&1, [:type]))
    end)
  end

  # `tests`' enabled ones run with `draft` laid over `pipeline_id` among
  # the tenant's pipelines, each shown as `run_view/4` shows it.
  defp run_on_draft(tests, pipeline_id, draft, context, tenant_id) do
    pipelines =
      tenant_id
      |> PipelineTests.tenant_pipelines()
      |> Enum.map(fn pipeline ->
        if to_string(pipeline.id) == to_string(pipeline_id),
          do: Map.merge(pipeline, draft),
          else: pipeline
      end)

    for test <- tests, test.enabled do
      test
      |> load_stubs(tenant_id)
      |> PipelineTests.run(tenant_id, pipelines: pipelines)
      |> then(&run_view(test, &1, context, tenant_id))
    end
  end

  @doc "The assertion types a pipeline test's expectations may have."
  @spec assertion_types() :: [String.t()]
  def assertion_types, do: Evaluator.types()

  @doc "The operators an assertion of `type` takes (`Evaluator.operators/1`)."
  @spec assertion_operators(String.t()) :: [String.t()] | nil
  def assertion_operators(type), do: Evaluator.operators(type)

  @doc """
  The tests of `pipeline_id`, their stubs loaded, in the order they were
  made: what `run_unsaved/3` runs beside the tests a caller writes.
  """
  @spec pipeline_tests(String.t(), map()) :: {:ok, [PipelineTest.t()]} | {:error, term()}
  def pipeline_tests(pipeline_id, context) do
    with {:ok, tenant_id} <- tenant(context),
         {:ok, tests} <- read_tests(%{pipeline_id: pipeline_id}, context, tenant_id),
         do: {:ok, Enum.map(tests, &load_stubs(&1, tenant_id))}
  end

  @doc """
  Runs `tests`, `PipelineTest`s saved or not with their stubs in place,
  on `pipelines` (stored form, the caller's unsaved pipeline among them):
  the check `save_pipeline_text` and `check_pipeline_text` run
  (`Mcp.PipelineTestsText`). Nothing is stored. Each result is the test's
  name, its outcome, its failing expectations (masked as `run_draft/2`
  masks them) and, for an outcome that compared nothing, why: a verdict
  in a few lines, not the run's whole record.
  """
  @spec run_unsaved([PipelineTest.t()], [map()], map()) :: {:ok, [map()]} | {:error, term()}
  def run_unsaved(tests, pipelines, context) do
    with {:ok, tenant_id} <- tenant(context),
         :ok <- writer(context, tenant_id, "run pipeline tests") do
      {:ok,
       Enum.map(tests, fn test ->
         result = PipelineTests.run(test, tenant_id, pipelines: pipelines)
         hiding = hiding(test, context, tenant_id)
         detail = result.detail || %{}

         %{
           name: test.name,
           outcome: result.outcome,
           # A field the assertion reports no value for is left out: a
           # model reads "actual: nil" as the value seen.
           failures:
             Enum.map(
               List.wrap(detail[:failed]),
               &(&1 |> shown_failure(hiding) |> Map.reject(fn {_key, value} -> is_nil(value) end))
             )
         }
         |> Map.merge(why(result.outcome, detail))
       end)}
    end
  end

  defp why(:stopped_matching, detail) do
    %{
      reason:
        case {detail[:condition], detail[:ran_first]} do
          {nil, [_ | _] = ran_first} ->
            "The pipeline's host and conditions hold, but #{Enum.join(ran_first, ", ")} " <>
              "ran first and forwarded the request, so this pipeline never ran: give it a " <>
              "lower priority number than those, or narrow theirs."

          {%{kind: "host", host_pattern: pattern}, _ran_first} ->
            "The pipeline does not take the test's request: its host pattern " <>
              "#{inspect(pattern)} does not match the request's host."

          {%{kind: "private"}, _ran_first} ->
            "The pipeline is private: it takes no request of its own."

          {%{} = condition, _ran_first} when map_size(condition) > 1 ->
            "The pipeline does not take the test's request: the condition " <>
              "#{inspect(plain(condition))} does not hold."

          _other ->
            "The pipeline does not take the test's request."
        end
    }
  end

  defp why(:answered_by_another, detail),
    do: %{
      reason:
        "Pipeline #{detail[:pipeline_name] || detail[:pipeline_id]} answered the request " <>
          "before this one ran."
    }

  defp why(:disabled, _detail),
    do: %{reason: "The pipeline is disabled, so its tests do not run it."}

  defp why(:error, %{reason: :no_stub_for_call} = detail),
    do: %{
      reason:
        "Step #{detail[:step_id]} made a call the test has no answer for: add one under " <>
          "answers (kind: call, step_id: #{detail[:step_id]})."
    }

  defp why(:error, %{reason: :timeout, limit_ms: ms}),
    do: %{reason: "The run took longer than #{ms} ms."}

  defp why(:error, detail),
    do: %{reason: detail[:message] || "The run failed: #{inspect(plain(detail))}"}

  defp why(_outcome, _detail), do: %{}

  # A run's result as it came: its failures masked.
  defp run_view(test, result, context, tenant_id) do
    hiding = hiding(test, context, tenant_id)
    detail = result.detail || %{}

    %{
      test_id: test.id,
      name: test.name,
      outcome: result.outcome,
      duration_us: Map.get(result, :duration_us),
      timings: Map.get(result, :timings),
      failures: Enum.map(List.wrap(detail[:failed]), &shown_failure(&1, hiding)),
      detail: detail |> Map.drop([:failed]) |> plain()
    }
  end

  # How a failure of `test` is shown to the caller: as it is, or with each
  # value the caller sees masked in the test replaced by its token
  # (`MaskToken`), whose dictionary is built once per test.
  defp hiding(test, context, tenant_id) do
    case scope(context, tenant_id) do
      :unmasked ->
        :unmasked

      scope ->
        failure_hiding(test, scope, tenant_id)
    end
  end

  @doc """
  How the failures of `test` are hidden under `scope` (the tenant id when
  omitted: the tenant's lists, for a viewer who may see unmasked values
  too): the dictionary of the values the test holds that the lists hide,
  each to its token (`MaskToken`), built once per test, for
  `hide_failure/2`.
  """
  @spec failure_hiding(map(), String.t() | {:tokens, String.t()}, String.t()) :: term()
  def failure_hiding(test, scope \\ nil, tenant_id) do
    tokens = DataMasker.tokenized(scope || tenant_id, tenant_id)
    test = with_stubs(test, tenant_id)

    {:tokens, tenant_id,
     MaskToken.dictionary(tenant_id, PipelineTests.hidden_values(test, tokens)),
     test.expectations}
  end

  @doc """
  A failure as `failure_hiding/3` hides it: `type`, `reason`, `expected`,
  `actual` (and `paths`), each value the test holds masked as its token,
  and both sides of an assertion on a header the tenant masks.
  """
  @spec hide_failure(map(), term()) :: map()
  def hide_failure(failure, hiding), do: shown_failure(failure, hiding)

  defp with_stubs(%PipelineTest{stubs: stubs} = test, _tenant_id) when is_list(stubs), do: test
  defp with_stubs(%PipelineTest{} = test, tenant_id), do: load_stubs(test, tenant_id)
  defp with_stubs(test, _tenant_id), do: test

  # A reason quotes both values ("expected '36', got '50'"). Shown with
  # tokens, each value the viewer sees masked in the test is its token,
  # and so is either side of a header assertion on a header the tenant
  # masks, whatever the pipeline wrote there; the rest reads as it is, as
  # the preview shows a request after the pipeline. Where the test is not
  # at hand (a stored result), a masked viewer gets the note the Tests
  # panel shows in its place, and no body paths either.
  defp shown_failure(failure, {:tokens, tenant_id, dictionary, expectations}) do
    shown = shown_failure(failure, :unmasked)

    dictionary =
      if masked_header?(assertion_of(expectations, failure_get(failure, :id)), tenant_id),
        do:
          Map.merge(
            dictionary,
            MaskToken.dictionary(tenant_id, [shown.expected, shown.actual])
          ),
        else: dictionary

    shown
    |> Map.update!(:reason, &MaskToken.hide(&1, dictionary))
    |> Map.update!(:expected, &MaskToken.hide(&1, dictionary))
    |> Map.update!(:actual, &MaskToken.hide(&1, dictionary))
  end

  defp shown_failure(failure, :stars) do
    %{
      type: to_string(Map.get(failure, :type) || Map.get(failure, "type")),
      reason: "The values are recorded traffic, masked for you.",
      expected: DataMasker.mask_value(),
      actual: DataMasker.mask_value()
    }
  end

  defp shown_failure(failure, :unmasked) do
    get = fn key -> Map.get(failure, key) || Map.get(failure, to_string(key)) end

    %{
      type: to_string(get.(:type)),
      reason: get.(:reason),
      expected: plain(get.(:expected)),
      actual: plain(get.(:actual))
    }
    |> then(&if(paths = get.(:paths), do: Map.put(&1, :paths, paths), else: &1))
  end

  defp failure_get(failure, key), do: Map.get(failure, key) || Map.get(failure, to_string(key))

  defp assertion_of(%{} = group, id) when is_binary(id) do
    Enum.find(List.wrap(group["assertions"]), &(&1["id"] == id)) ||
      Enum.find_value(List.wrap(group["groups"]), &assertion_of(&1, id))
  end

  defp assertion_of(_group, _id), do: nil

  defp masked_header?(%{"header_name" => name}, tenant_id) when is_binary(name),
    do: DataMasker.hidden_values({:headers, %{name => "x"}}, tenant_id) != []

  defp masked_header?(_assertion, _tenant_id), do: false

  # -- the review (FR-068) -------------------------------------------------

  @doc """
  Accept new result: the test runs on the saved pipelines and that run
  becomes its expectations, guarded by `expected_updated_at` when given.
  """
  @spec accept(map(), map()) :: result()
  def accept(%{id: id} = args, context) do
    with {:ok, tenant_id} <- tenant(context),
         :ok <- writer(context, tenant_id, "accept a pipeline test's result"),
         {:ok, test} <- fetch(id, context, tenant_id),
         :ok <- current(test, args) do
      result = PipelineTests.run(test, tenant_id)

      case Review.accept_pipeline_result(test, result, review_opts(context, tenant_id)) do
        {:ok, accepted} -> {:ok, view(load_stubs(accepted, tenant_id), context, tenant_id)}
        {:error, error} -> verdict_failed(id, error)
      end
    end
  end

  @doc """
  The fields each failing expectation of a run on the saved pipelines may
  ignore (`PipelineTests.ignorable/2`), as `ignore` takes them.
  """
  @spec ignorable(map(), map()) :: result()
  def ignorable(%{id: id}, context) do
    with {:ok, tenant_id} <- tenant(context),
         {:ok, test} <- fetch(id, context, tenant_id) do
      result = PipelineTests.run(test, tenant_id)
      hiding = hiding(test, context, tenant_id)

      {:ok,
       %{
         test_id: test.id,
         outcome: result.outcome,
         failures:
           for failure <- List.wrap((result.detail || %{})[:failed]) do
             failure
             |> shown_failure(hiding)
             |> Map.put(
               :ignorable,
               Enum.map(PipelineTests.ignorable(test, failure), &field_view/1)
             )
           end
       }}
    end
  end

  @doc """
  Ignore this field: `field` is `%{"header" => name}` or
  `%{"body_path" => "$.x"}`, `scope` `"test"` or `"tenant"` (a body path,
  a tenant admin's).
  """
  @spec ignore(map(), map()) :: result()
  def ignore(%{id: id} = args, context) do
    with {:ok, tenant_id} <- tenant(context),
         :ok <- writer(context, tenant_id, "ignore a field of a pipeline test"),
         {:ok, test} <- fetch(id, context, tenant_id),
         :ok <- current(test, args),
         {:ok, field} <- field(Map.get(args, :field)),
         {:ok, scope} <- ignore_scope(Map.get(args, :scope)) do
      case Review.ignore_pipeline_field(test, field, scope, review_opts(context, tenant_id)) do
        {:ok, updated} -> {:ok, view(load_stubs(updated, tenant_id), context, tenant_id)}
        {:error, error} -> verdict_failed(id, error)
      end
    end
  end

  @doc "A test's pending staleness updates (FR-045), masked."
  @spec updates(map(), map()) :: result()
  def updates(%{id: id}, context) do
    with {:ok, tenant_id} <- tenant(context),
         {:ok, test} <- fetch(id, context, tenant_id) do
      masked? = scope(context, tenant_id) != :unmasked

      updates =
        {:pipeline, test.pipeline_id}
        |> PipelineTests.pending_updates(tenant_id)
        |> Enum.filter(&(&1.test.id == test.id))
        |> Enum.map(&update_view(&1, masked?, context, tenant_id))

      {:ok, %{test_id: test.id, updates: updates}}
    end
  end

  defp update_view(%{candidate: candidate, test: test, stub: stub}, masked?, context, tenant_id) do
    exchange =
      case Ash.get(HttpExchange, candidate.exchange_id, actor: context.actor, tenant: tenant_id) do
        {:ok, exchange} ->
          exchange

        {:error, error} ->
          Logger.info(
            "PipelineTestApi: exchange #{candidate.exchange_id} of update #{candidate.id} " <>
              "not read: #{inspect(error)}"
          )

          nil
      end

    %{
      id: candidate.id,
      stub: %{
        kind: stub.kind,
        pipeline_id: stub.pipeline_id,
        step_id: stub.step_id,
        ordinal: stub.ordinal
      },
      detected_at: candidate.detected_at,
      comparison: (candidate.diff_summary || %{})["comparison"],
      status_changed: candidate.status_code_changed,
      status: %{saved: stub.status_code, now: exchange && exchange.status_code},
      headers: shown_headers_diff(candidate.headers_diff || %{}, masked?),
      body_diff: if(masked?, do: DataMasker.mask_value(), else: candidate.response_diff),
      ignorable:
        if(exchange,
          do:
            test
            |> PipelineTests.update_ignorable(candidate, stub, exchange)
            |> Enum.map(&field_view/1),
          else: []
        )
    }
  end

  defp shown_headers_diff(diff, false), do: plain(diff)

  defp shown_headers_diff(diff, true) do
    Map.new(diff, fn {name, change} ->
      change = plain(change)

      {name,
       Map.new(change, fn
         {key, _value} when key in ["value", "old", "new"] -> {key, DataMasker.mask_value()}
         entry -> entry
       end)}
    end)
  end

  @doc "Update the saved answer from a staleness update (`Review.update_stub_answer/2`)."
  @spec update_answer(map(), map()) :: result()
  def update_answer(%{candidate_id: candidate_id}, context) do
    with {:ok, tenant_id} <- tenant(context),
         :ok <- writer(context, tenant_id, "update a pipeline test's saved answer") do
      case Review.update_stub_answer(candidate_id, review_opts(context, tenant_id)) do
        {:ok, %{stub: stub, candidate: candidate}} ->
          {:ok, %{update_id: candidate.id, applied_at: candidate.applied_at, stub_id: stub.id}}

        {:error, error} ->
          candidate_failed(candidate_id, error)
      end
    end
  end

  @doc "Ignore this field on a staleness update (`Review.ignore_stub_change/4`)."
  @spec ignore_update(map(), map()) :: result()
  def ignore_update(%{candidate_id: candidate_id} = args, context) do
    with {:ok, tenant_id} <- tenant(context),
         :ok <- writer(context, tenant_id, "ignore a field of a pipeline test"),
         {:ok, field} <- field(Map.get(args, :field)),
         {:ok, scope} <- ignore_scope(Map.get(args, :scope)) do
      case Review.ignore_stub_change(candidate_id, field, scope, review_opts(context, tenant_id)) do
        {:ok, test} ->
          {:ok, %{update_id: candidate_id, test_id: test.id, ignored: field_view(field)}}

        {:error, error} ->
          candidate_failed(candidate_id, error)
      end
    end
  end

  @doc "Dismisses a staleness update."
  @spec dismiss_update(map(), map()) :: result()
  def dismiss_update(%{candidate_id: candidate_id}, context) do
    with {:ok, tenant_id} <- tenant(context),
         :ok <- writer(context, tenant_id, "dismiss a pipeline test's update"),
         {:ok, _candidate} <- stub_candidate(candidate_id, context, tenant_id) do
      case Review.dismiss_candidate(
             candidate_id,
             "Dismissed through the API",
             review_opts(context, tenant_id)
           ) do
        {:ok, candidate} ->
          {:ok, %{update_id: candidate.id, dismissed_at: candidate.dismissed_at}}

        {:error, error} ->
          candidate_failed(candidate_id, error)
      end
    end
  end

  @doc "Checks a test's stubs for staleness now (free, needs `test_staleness`)."
  @spec check_staleness(map(), map()) :: result()
  def check_staleness(%{id: id}, context) do
    with {:ok, tenant_id} <- tenant(context),
         :ok <- writer(context, tenant_id, "check a pipeline test for staleness"),
         :ok <- licensed(:test_staleness, "Staleness checks need the test_staleness licence"),
         :ok <- pipeline_test_staleness_on(tenant_id),
         {:ok, test} <- fetch(id, context, tenant_id) do
      result = Hooks.check_pipeline_test(test.id, tenant_id)
      updates = PipelineTests.update_counts([test.id], tenant_id)

      {:ok,
       %{
         test_id: test.id,
         stubs_checked: Map.get(result, :stubs_checked, 0),
         updates_created: Map.get(result, :candidates_created, 0),
         pending_updates: Map.get(updates, test.id, 0)
       }}
    end
  end

  # -- the stored runs (FR-067) --------------------------------------------

  @max_run_hours 24 * 90
  @max_runs 1000

  @doc """
  The tenant's stored runs, newest first, of the last `hours` (default 24,
  1 to #{@max_run_hours}), at most `limit` (default 100, 1 to #{@max_runs}):
  the run tables are partitioned by time, so a range is required.
  """
  @spec list_runs(map(), map()) :: result()
  def list_runs(args, context) do
    with {:ok, tenant_id} <- tenant(context) do
      # Bounded, so no key asks for the whole partitioned table.
      hours = (Map.get(args, :hours) || 24) |> max(1) |> min(@max_run_hours)
      from = DateTime.add(DateTime.utc_now(), -hours * 3600, :second)

      PipelineTestRun
      |> Ash.Query.filter(id >= ^UUIDv7.from_datetime(from))
      |> filter_trigger(Map.get(args, :trigger))
      |> filter_schedule(Map.get(args, :schedule_id))
      |> Ash.Query.sort(id: :desc)
      |> Ash.Query.limit((Map.get(args, :limit) || 100) |> max(1) |> min(@max_runs))
      |> Ash.read(actor: context.actor, tenant: tenant_id)
      |> case do
        {:ok, runs} -> {:ok, %{runs: Enum.map(runs, &run_summary/1), count: length(runs)}}
        {:error, error} -> failed("list pipeline test runs", error)
      end
    end
  end

  defp filter_trigger(query, nil), do: query

  defp filter_trigger(query, trigger) do
    case Enum.find([:manual, :schedule, :api], &(to_string(&1) == to_string(trigger))) do
      nil -> query
      known -> Ash.Query.filter(query, trigger == ^known)
    end
  end

  defp filter_schedule(query, nil), do: query
  defp filter_schedule(query, id), do: Ash.Query.filter(query, schedule_id == ^id)

  defp run_summary(run) do
    Map.take(run, [
      :id,
      :trigger,
      :actor_user_id,
      :api_key_name,
      :schedule_id,
      :scope,
      :counts,
      :started_at,
      :finished_at
    ])
  end

  @doc "One stored run with its results, masked."
  @spec get_run(map(), map()) :: result()
  def get_run(%{id: id}, context) do
    with {:ok, tenant_id} <- tenant(context),
         {:ok, run} <- fetch_run(id, context, tenant_id) do
      PipelineTestResult
      |> Ash.Query.filter(run_id == ^run.id and id >= ^run.id)
      |> Ash.read(actor: context.actor, tenant: tenant_id)
      |> case do
        {:ok, rows} ->
          {:ok,
           run
           |> run_summary()
           |> Map.put(:results, Enum.map(rows, &stored_view(&1, context, tenant_id)))}

        {:error, error} ->
          failed("read the results of run #{id}", error)
      end
    end
  end

  defp fetch_run(id, context, tenant_id) do
    with {:ok, floor} <- run_floor(id) do
      PipelineTestRun
      |> Ash.Query.filter(id == ^id and id >= ^floor)
      |> Ash.read_one(actor: context.actor, tenant: tenant_id)
      |> case do
        {:ok, %PipelineTestRun{} = run} -> {:ok, run}
        {:ok, nil} -> not_found(PipelineTestRun, id)
        {:error, error} -> failed("read run #{id}", error)
      end
    end
  end

  # The run's own id bounds its partition, so the read names it twice.
  defp run_floor(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> not_found(PipelineTestRun, id)
    end
  end

  # -- schedules (FR-069) --------------------------------------------------

  @doc "The tenant's test schedules."
  @spec list_schedules(map(), map()) :: result()
  def list_schedules(_args, context) do
    with {:ok, tenant_id} <- tenant(context) do
      case Ash.read(PipelineTestSchedule, actor: context.actor, tenant: tenant_id) do
        {:ok, schedules} -> {:ok, %{schedules: Enum.map(schedules, &schedule_view/1)}}
        {:error, error} -> failed("list test schedules", error)
      end
    end
  end

  @doc """
  Sets a schedule on `pipeline_id` or on a tree node's `labels`
  (`[[key, value], …]`).
  """
  @spec set_schedule(map(), map()) :: result()
  def set_schedule(args, context) do
    attrs = Map.take(args, [:pipeline_id, :labels, :cron_schedule, :enabled])

    with {:ok, tenant_id} <- tenant(context) do
      case PipelineTestSchedule.create(attrs, actor: context.actor, tenant: tenant_id) do
        {:ok, schedule} -> {:ok, schedule_view(schedule)}
        {:error, error} -> failed("set a test schedule", error)
      end
    end
  end

  @doc "Changes a schedule's cron expression or enabled flag."
  @spec update_schedule(map(), map()) :: result()
  def update_schedule(%{id: id} = args, context) do
    attrs =
      args |> Map.take([:cron_schedule, :enabled]) |> Map.reject(fn {_k, v} -> is_nil(v) end)

    with {:ok, tenant_id} <- tenant(context),
         {:ok, schedule} <- fetch_schedule(id, context, tenant_id) do
      case PipelineTestSchedule.update(schedule, attrs, actor: context.actor, tenant: tenant_id) do
        {:ok, updated} -> {:ok, schedule_view(updated)}
        {:error, error} -> failed("update test schedule #{id}", error)
      end
    end
  end

  @doc "Removes a schedule."
  @spec delete_schedule(map(), map()) :: result()
  def delete_schedule(%{id: id}, context) do
    with {:ok, tenant_id} <- tenant(context),
         {:ok, schedule} <- fetch_schedule(id, context, tenant_id) do
      case PipelineTestSchedule.destroy(schedule, actor: context.actor, tenant: tenant_id) do
        :ok -> {:ok, %{id: id, deleted: true}}
        {:error, error} -> failed("delete test schedule #{id}", error)
      end
    end
  end

  defp fetch_schedule(id, context, tenant_id) do
    case Ash.get(PipelineTestSchedule, id, actor: context.actor, tenant: tenant_id) do
      {:ok, schedule} -> {:ok, schedule}
      {:error, error} -> failed("read test schedule #{id}", error)
    end
  end

  defp schedule_view(schedule) do
    Map.take(schedule, [
      :id,
      :pipeline_id,
      :labels,
      :cron_schedule,
      :enabled,
      :last_run_at
    ])
  end

  # -- helpers -------------------------------------------------------------

  defp tenant(%{tenant: tenant_id}) when is_binary(tenant_id), do: {:ok, tenant_id}
  defp tenant(_context), do: refused(:tenant_id, "a tenant is required")

  defp scope(context, tenant_id), do: MaskingAccess.scope(context.actor, tenant_id)

  defp review_opts(context, tenant_id), do: [actor: context.actor, tenant: tenant_id]

  # Saving a test's roles: what every write, run and verdict needs.
  defp writer(context, tenant_id, what) do
    # The create policy reads the tenant from the changeset's attribute,
    # which the action itself sets only when it runs.
    changeset =
      PipelineTest
      |> Ash.Changeset.for_create(:create, %{}, tenant: tenant_id, actor: context.actor)
      |> Ash.Changeset.force_change_attribute(:tenant_id, tenant_id)

    if Ash.can?(changeset, context.actor) do
      :ok
    else
      Logger.warning(
        "PipelineTestApi: #{Review.actor_name(context.actor)} may not #{what} in #{tenant_id}"
      )

      {:error, Forbidden.exception([])}
    end
  end

  defp pipeline_test_staleness_on(tenant_id) do
    if Alternera.Settings.staleness_enabled?(tenant_id, :pipeline_tests) do
      :ok
    else
      Logger.warning("PipelineTestApi: pipeline test staleness checks are off for #{tenant_id}")

      {:error,
       Forbidden.exception(
         errors: [
           %{
             message:
               "Staleness checks for pipeline tests are off in this tenant's settings " <>
                 "(pipeline_test_staleness_enabled)"
           }
         ]
       )}
    end
  end

  defp licensed(feature, message) do
    if Licensing.feature_enabled?(feature) do
      :ok
    else
      Logger.warning("PipelineTestApi: #{feature} is not licensed")
      {:error, Forbidden.exception(errors: [%{message: message}])}
    end
  end

  defp fetch(id, context, tenant_id) do
    case Ash.get(PipelineTest, id,
           action: :any,
           actor: context.actor,
           tenant: tenant_id,
           load: :stubs
         ) do
      {:ok, test} -> {:ok, test}
      {:error, error} -> failed("read pipeline test #{id}", error)
    end
  end

  defp load_stubs(test, tenant_id) do
    case Ash.load(test, :stubs, tenant: tenant_id, authorize?: false) do
      {:ok, loaded} ->
        loaded

      {:error, error} ->
        Logger.error("PipelineTestApi: could not load the stubs of #{test.id}: #{inspect(error)}")
        test
    end
  end

  defp stub_candidate(candidate_id, context, tenant_id) do
    case Ash.get(TestUpdateCandidate, candidate_id, actor: context.actor, tenant: tenant_id) do
      {:ok, %{pipeline_test_stub_id: stub_id} = candidate} when is_binary(stub_id) ->
        {:ok, candidate}

      {:ok, _mock_candidate} ->
        refused(:candidate_id, "the update belongs to a mock, not to a pipeline test")

      {:error, error} ->
        failed("read update #{candidate_id}", error)
    end
  end

  # The test as the caller last read it: a moved test is a 409 before any run.
  defp current(test, %{expected_updated_at: %DateTime{} = expected}) do
    if DateTime.compare(expected, test.updated_at) == :eq do
      :ok
    else
      {:error,
       StaleTest.exception(updated_at: DateTime.to_iso8601(test.updated_at), by: "someone")}
    end
  end

  defp current(_test, _args), do: :ok

  defp field(%{"header" => name}) when is_binary(name) and name != "",
    do: {:ok, {:header, "response_header", String.downcase(name)}}

  defp field(%{"body_path" => "$" <> _ = path}), do: {:ok, {:body, "response_body", path}}

  defp field(_field),
    do: refused(:field, ~s(field is {"header": name} or {"body_path": "$.path"}))

  defp ignore_scope(scope) when scope in [nil, "test"], do: {:ok, :test}
  defp ignore_scope("tenant"), do: {:ok, :tenant}
  defp ignore_scope(_scope), do: refused(:scope, ~s(scope is "test" or "tenant"))

  defp field_view({:header, _type, name}), do: %{"header" => name}
  defp field_view({:body, _type, path}), do: %{"body_path" => path}

  defp verdict_failed(id, {:stale, by}),
    do:
      {:error, StaleTest.exception(updated_at: nil, by: by)}
      |> logged("pipeline test #{id} is stale")

  defp verdict_failed(id, :pipeline_changed),
    do:
      refused(:id, "the pipeline was saved during the run; accept again to use the saved one")
      |> logged("accept on #{id} refused, the pipeline changed during the run")

  defp verdict_failed(id, :tenant_admin_only),
    do: {:error, Forbidden.exception([])} |> logged("tenant-wide ignore on #{id} refused")

  defp verdict_failed(id, :not_ignorable),
    do:
      refused(:field, "a header is ignored in this test only")
      |> logged("ignore on #{id} refused")

  defp verdict_failed(id, :settings_not_refreshed),
    do:
      refused(
        :scope,
        "the field is ignored, but the settings did not reload; run the tests again"
      )
      |> logged("settings not refreshed after an ignore on #{id}")

  defp verdict_failed(id, error), do: failed("verdict on pipeline test #{id}", error)

  defp candidate_failed(id, {:already_settled, _candidate}),
    do: {:error, Settled.exception(candidate_id: id)} |> logged("update #{id} already settled")

  defp candidate_failed(_id, :not_licensed),
    do: licensed(:test_staleness, "Staleness updates need the test_staleness licence")

  defp candidate_failed(id, :not_a_stub),
    do:
      refused(:candidate_id, "the update belongs to a mock") |> logged("update #{id} is a mock's")

  defp candidate_failed(id, {:not_allowed, message}),
    do: refused(:candidate_id, message) |> logged("update #{id}: #{message}")

  defp candidate_failed(id, error), do: verdict_failed(id, error)

  defp logged(result, message) do
    Logger.info("PipelineTestApi: #{message}")
    result
  end

  defp refused(field, message),
    do: {:error, InvalidArgument.exception(field: field, message: message)}

  defp not_found(resource, id),
    do: {:error, NotFound.exception(resource: resource, primary_key: id)}

  defp failed(what, %{__exception__: true} = error) do
    Logger.warning("PipelineTestApi: could not #{what}: #{inspect(error)}")
    {:error, error}
  end

  defp failed(what, error) do
    Logger.error("PipelineTestApi: could not #{what}: #{inspect(error)}")
    {:error, Unknown.exception(errors: [inspect(error)])}
  end

  # The user behind an actor (an API key's actor is its user).
  defp user_of(%User{} = user), do: user
  defp user_of(_actor), do: nil

  defp key_name(actor) do
    case ApiKey.from_actor(actor) do
      %{name: name} when is_binary(name) -> name
      _no_key -> nil
    end
  end

  # JSON-ready: tuples as lists, structs as maps.
  defp plain(%DateTime{} = value), do: value
  defp plain(%_{} = struct), do: struct |> Map.from_struct() |> plain()
  defp plain(%{} = map), do: Map.new(map, fn {key, value} -> {key, plain(value)} end)
  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)
  defp plain(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> plain()
  defp plain(other), do: other
end
