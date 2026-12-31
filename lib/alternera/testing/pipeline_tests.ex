defmodule Alternera.Testing.PipelineTests do
  @moduledoc """
  Saving and running pipeline tests (spec 067): the glue between the
  records (`Testing.PipelineTest`, `PipelineTestStub`), what they are made
  from (`Testing.PipelineTestFromExchange`) and the runner
  (`Pipelines.TestRun`).

    * `save_from_exchange/5` builds a test from a recorded exchange, runs
      it once on the saved pipelines and keeps that run's result as the
      expectations (FR-014): never the live recording's, so a value the
      recording redacted cannot fail the test the moment it is saved.
      An input value stored as `[REDACTED]` that changes what the run
      does is flagged (`redaction_flags`, FR-015).
    * `run/3` runs a stored test against the tenant's saved pipelines, or
      against `:pipelines` given (the editor's, its draft in place).
    * `accept_result/3` makes a run's result the test's expectations.
  """

  @failing [:failed, :stopped_matching, :answered_by_another, :error]
  @after_save_max 50

  require Logger
  require Ash.Query

  alias Alternera.Changes.Transaction
  alias Alternera.DataMasker
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Preview
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.Pipelines.TestRun
  alias Alternera.Pipelines.TestRun.Compare
  alias Alternera.SystemActor
  alias Alternera.Testing.Assertions.IgnoreFields
  alias Alternera.Testing.AssertionSchemas
  alias Alternera.Testing.IgnoreRuleMatcher
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTestFingerprint
  alias Alternera.Testing.PipelineTestFromExchange
  alias Alternera.Testing.PipelineTestResult
  alias Alternera.Testing.PipelineTestRun
  alias Alternera.Testing.PipelineTestStub
  alias Alternera.Testing.ResponseDiffer
  alias Alternera.Testing.StubDiff
  alias Alternera.Testing.StubStaleness
  alias Alternera.Testing.TestExecutor

  @redacted "[REDACTED]"
  @probe "[REDACTED:probe]"

  @doc """
  Saves a test owned by `owner_id` from the exchange `exchange_id`:
  `{:ok, test}` (stubs loaded) or `{:error, message}`. Refused, saying
  why, when the exchange cannot make a test (`PipelineTestFromExchange`)
  or its run on the saved pipelines does not complete with the owner
  taking part.

  A test of a pipeline a step called on the exchange is a call test
  (`PipelineTestFromExchange`). Its inputs are those the call was given,
  unless `opts[:call]` (`%{inputs, context}`, the values a preview ran
  the call with) says otherwise; the other options are `save/5`'s.
  """
  @spec save_from_exchange(String.t(), String.t(), term(), String.t(), keyword()) ::
          {:ok, PipelineTest.t()} | {:error, String.t()}
  def save_from_exchange(exchange_id, owner_id, actor, tenant_id, opts \\ []) do
    with {:ok, exchange} <- load_exchange(exchange_id, actor, tenant_id),
         {:ok, params} <- PipelineTestFromExchange.build(exchange, owner_id, actor, tenant_id) do
      params
      |> with_call_values(Keyword.get(opts, :call))
      |> save(owner_id, actor, tenant_id, opts)
    end
  end

  defp with_call_values(%{input: %{"kind" => "call"} = input} = params, %{} = call) do
    input =
      Enum.reduce([inputs: "inputs", context: "context"], input, fn {key, name}, input ->
        case Map.get(call, key) do
          %{} = values -> Map.put(input, name, values)
          _recorded -> input
        end
      end)

    %{params | input: input, input_digest: PipelineTestFromExchange.digest(input)}
  end

  defp with_call_values(params, _call), do: params

  @doc """
  Saves a test from built `params` (`PipelineTestFromExchange.build/4`'s):
  the snapshot run, the ignore rules for what changes on every run
  (a second run, `unstable_rules/5`), the redaction flags, the record. Capture saves through
  it too, without the second run: capture saves from live traffic, where a
  second run per exchange would double its cost. Options: `:name`, `:labels`,
  `:capture_test_id`, `:request_draft`: the request's draft
  (`Pipelines.RequestDraft`) the test is written for, which it then belongs to and
  runs on, in place of the saved pipeline.
  """
  @spec save(map(), String.t(), term(), String.t(), keyword()) ::
          {:ok, PipelineTest.t()} | {:error, String.t()}
  def save(params, owner_id, actor, tenant_id, opts \\ []) do
    draft = Keyword.get(opts, :request_draft)
    pipelines = tenant_pipelines(tenant_id, draft)
    test = run_input(params, owner_id)

    ran? = Map.get(params, :ran_on_exchange, true)

    with {:ok, observed} <- snapshot_run(test, pipelines, tenant_id, ran?) do
      expectations = Compare.snapshot(observed)

      attrs = %{
        pipeline_id: owner_id,
        request_draft_id: draft && draft.id,
        name: Keyword.get(opts, :name) || params.name,
        labels: Keyword.get(opts, :labels) || %{},
        capture_test_id: Keyword.get(opts, :capture_test_id),
        input: params.input,
        input_body_is_truncated: Map.get(params, :input_body_is_truncated, false),
        input_body_size: Map.get(params, :input_body_size),
        input_digest: params.input_digest,
        source_exchange_id: params.source_exchange_id,
        expectations: expectations,
        ignored_diff_patterns:
          if(Keyword.get(opts, :capture_test_id),
            do: nil,
            else: unstable_rules(test, expectations, owner_id, pipelines, tenant_id)
          ),
        redaction_flags: redaction_flags(test, observed, pipelines, tenant_id),
        stubs: Enum.map(params.stubs, &plain_stub/1)
      }

      case PipelineTest.create(attrs, actor: actor, tenant: tenant_id, load: [:stubs]) do
        {:ok, created} ->
          {:ok, created}

        {:error, error} ->
          Logger.error(
            "Pipeline test: could not save a test of pipeline #{owner_id} in tenant " <>
              "#{tenant_id}: #{inspect(error)}"
          )

          {:error,
           "The test could not be saved: #{Exception.message(Ash.Error.to_error_class(error))}"}
      end
    end
  end

  @unstable "Changes on every run (found when the test was saved)"

  # The values the pipelines make anew on every run (a generated request
  # id, a timestamp, a random token), as the test's ignore rules: the test
  # runs a second time against the expectations its first run gave, and
  # each header or JSON body path that differs is what Ignore in the review
  # would offer for that failure (`ignorable/2`). A test saved without them
  # failed on its first run. Any other difference (a status, the URL) is
  # left to fail: the pipeline does not answer alike twice. Nil when
  # nothing differs.
  #
  # A header rule names the side that differed (`"type"`, request_header or
  # response_header; `ignored_header?/2`), so a request header made anew
  # on every run leaves a stable response header of the same name checked.
  # A header that differed on both sides gets one rule for both.
  defp unstable_rules(test, expectations, owner_id, pipelines, tenant_id) do
    ignore_fields = TestExecutor.tenant_assertion_ignore_patterns(tenant_id)

    again =
      test
      |> Map.merge(%{expectations: expectations, ignore_fields: ignore_fields})
      |> TestRun.run(pipelines, tenant_id: tenant_id)

    case again do
      %{outcome: :failed, detail: %{failed: [_ | _] = failures}} ->
        draft = %PipelineTest{
          pipeline_id: owner_id,
          tenant_id: tenant_id,
          expectations: expectations,
          ignored_diff_patterns: nil
        }

        {headers, bodies} =
          failures
          |> Enum.flat_map(&ignorable(draft, &1))
          |> Enum.uniq()
          |> Enum.split_with(&match?({:header, _type, _name}, &1))

        headers
        |> Enum.group_by(fn {:header, _type, name} -> String.downcase(name) end)
        |> Enum.map(fn {_key, [{:header, type, name} | _] = sides} ->
          {:header, if(length(sides) == 1, do: type), name}
        end)
        |> Enum.concat(bodies)
        |> Enum.reduce(nil, &add_unstable_rule/2)

      _alike ->
        nil
    end
  end

  # A typed header rule goes in by hand: `IgnoreRuleMatcher.add_ignore_rule/3`
  # keeps only a rule's name, change types and reason.
  defp add_unstable_rule({:header, type, name}, rules) do
    rules = rules || %{}
    headers = Map.get(rules, "headers", %{})

    rule =
      %{"name" => name, "change_types" => ["added", "removed", "changed"], "reason" => @unstable}
      |> then(&if(type, do: Map.put(&1, "type", type), else: &1))

    Map.put(rules, "headers", Map.update(headers, "ignored", [rule], &(&1 ++ [rule])))
  end

  defp add_unstable_rule({:body, _type, path}, rules),
    do:
      IgnoreRuleMatcher.add_ignore_rule(%{ignored_diff_patterns: rules}, "body", %{
        "path" => path,
        "reason" => @unstable
      })

  @doc """
  Refreshes `test` from built `params` (capture's UPDATE, spec 067 FR-052):
  its input and stubs become the params', and a snapshot run on the saved
  pipelines becomes its expectations, at once, as UPDATE does for a mock.
  """
  @spec refresh(PipelineTest.t(), map(), term(), String.t()) ::
          {:ok, PipelineTest.t()} | {:error, term()}
  def refresh(%PipelineTest{} = test, params, actor, tenant_id) do
    opts = [actor: actor, tenant: tenant_id]

    with {:ok, pipelines} <- pipelines_for(test, tenant_id),
         {:ok, observed} <-
           snapshot_run(
             run_input(params, test.pipeline_id),
             pipelines,
             tenant_id,
             Map.get(params, :ran_on_exchange, true)
           ),
         {:ok, updated} <-
           write_refresh(test, params, Compare.retake(test.expectations, observed), opts) do
      {:ok, updated}
    else
      {:error, error} = failed ->
        Logger.error("Pipeline test #{test.id}: could not be refreshed: #{inspect(error)}")
        failed
    end
  end

  defp input_attrs(params) do
    %{
      input: params.input,
      input_body_is_truncated: Map.get(params, :input_body_is_truncated, false),
      input_body_size: Map.get(params, :input_body_size)
    }
  end

  # The stubs, the input and the expectations change together or not at all.
  defp write_refresh(test, params, expectations, opts) do
    Transaction.run([PipelineTest, PipelineTestStub], fn ->
      with {:ok, test} <- Ash.load(test, :stubs, opts),
           :ok <- replace_stubs(test, params.stubs, opts),
           {:ok, updated} <- PipelineTest.update(test, input_attrs(params), opts),
           {:ok, updated} <- PipelineTest.accept_result(updated, expectations, opts),
           do: updated
    end)
  end

  defp replace_stubs(test, stubs, opts) do
    with :ok <- each_ok(test.stubs, &Ash.destroy(&1, opts)) do
      each_ok(stubs, fn stub ->
        attrs = stub |> plain_stub() |> Map.put(:pipeline_test_id, test.id)
        Ash.create(PipelineTestStub, attrs, opts)
      end)
    end
  end

  # `fun` over `items`, stopping at the first error.
  defp each_ok(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        {:error, _} = error -> {:halt, error}
        _ok -> {:cont, :ok}
      end
    end)
  end

  @doc """
  Runs a stored test (its stubs loaded). Options: `:pipelines` (stored
  form; default the tenant's saved ones, with the request's drafts in place
  for a test that belongs to one), and `TestRun.run/3`'s. A run on
  the saved pipelines records the owner's latest version on the result
  (`:pipeline_version_id`, read before the pipelines, so a save in between
  leaves it older than what ran, never newer); `accept_pipeline_result/3`
  of `Testing.Review` refuses a result whose version is no longer the
  latest.
  """
  @spec run(PipelineTest.t(), String.t(), keyword()) :: TestRun.result()
  def run(%PipelineTest{} = test, tenant_id, opts \\ []) do
    opts =
      if Keyword.has_key?(opts, :pipelines) or test.request_draft_id != nil,
        do: opts,
        else:
          Keyword.put_new_lazy(opts, :pipeline_version_id, fn ->
            latest_version_id(to_string(test.pipeline_id), tenant_id)
          end)

    {pipelines, opts} =
      Keyword.pop_lazy(opts, :pipelines, fn ->
        case pipelines_for(test, tenant_id) do
          {:ok, pipelines} -> pipelines
          {:error, _logged} -> []
        end
      end)

    test
    |> test_input(tenant_id)
    |> TestRun.run(pipelines, Keyword.put(opts, :tenant_id, tenant_id))
  end

  @doc "Accept new result: `result`'s snapshot becomes `test`'s expectations."
  @spec accept_result(PipelineTest.t(), TestRun.result(), keyword()) ::
          {:ok, PipelineTest.t()} | {:error, term()}
  def accept_result(%PipelineTest{} = test, %{observed: %{} = observed}, opts) do
    case PipelineTest.accept_result(test, Compare.retake(test.expectations, observed), opts) do
      {:ok, updated} ->
        {:ok, updated}

      {:error, error} ->
        Logger.error(
          "Pipeline test #{test.id}: could not accept the new result: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  def accept_result(%PipelineTest{id: id}, _result, _opts) do
    Logger.warning("Pipeline test #{id}: a result with nothing observed cannot be accepted")
    {:error, :nothing_observed}
  end

  @doc """
  The tenant's pipelines in stored form, disabled ones included, as a
  test run takes them.
  """
  @spec tenant_pipelines(String.t()) :: [map()]
  def tenant_pipelines(tenant_id), do: tenant_pipelines(tenant_id, nil)

  @doc """
  `tenant_pipelines/1` with the drafts of `draft`'s request in place of the
  pipelines they are drafts of, each as it is stored now, so a request that
  changes two pipelines that call each other is tested as it will be built.
  `draft` only names the request: one read a while ago does for it. None, and
  logged, when it was discarded since. With nil, the saved pipelines alone.
  """
  @spec tenant_pipelines(String.t(), RequestDraft.t() | nil) :: [map()]
  def tenant_pipelines(tenant_id, draft) do
    case read_pipelines(tenant_id, draft) do
      {:ok, pipelines} -> pipelines
      {:error, _logged} -> []
    end
  end

  # The pipelines `test` runs on: a request's test on that request's drafts.
  defp pipelines_for(test, tenant_id) do
    with {:ok, draft} <- request_draft(test, tenant_id), do: read_pipelines(tenant_id, draft)
  end

  defp request_draft(%{request_draft_id: nil}, _tenant_id), do: {:ok, nil}

  defp request_draft(%{request_draft_id: id}, tenant_id) do
    case Ash.get(RequestDraft, id, tenant: tenant_id, authorize?: false) do
      {:ok, draft} ->
        {:ok, draft}

      {:error, error} = failed ->
        Logger.error("Pipeline tests: could not read request draft #{id}: #{inspect(error)}")
        failed
    end
  end

  defp read_pipelines(tenant_id, nil), do: read_pipelines(tenant_id)

  defp read_pipelines(tenant_id, %RequestDraft{} = draft) do
    drafts =
      RequestDraft
      |> Ash.Query.filter(intake_id == ^draft.intake_id)
      |> Ash.read(tenant: tenant_id, authorize?: false)

    with {:ok, drafts} <- drafts,
         :ok <- if(Enum.any?(drafts, &(&1.id == draft.id)), do: :ok, else: {:error, :discarded}),
         {:ok, pipelines} <- read_pipelines(tenant_id) do
      drafts = Map.new(drafts, &{to_string(&1.pipeline_id), &1})

      {:ok,
       Enum.map(pipelines, fn pipeline ->
         case Map.get(drafts, to_string(pipeline.id)) do
           nil -> pipeline
           draft -> Map.merge(pipeline, RequestDraft.attrs(draft.definition))
         end
       end)}
    else
      {:error, error} = failed ->
        Logger.error(
          "Pipeline tests: could not read the drafts of request #{draft.intake_id}: #{inspect(error)}"
        )

        failed
    end
  end

  defp read_pipelines(tenant_id) do
    case Ash.read(Pipeline, tenant: tenant_id, authorize?: false) do
      {:ok, pipelines} ->
        {:ok, Enum.map(pipelines, &stored_form/1)}

      {:error, error} = failed ->
        Logger.error(
          "Pipeline tests: could not read the pipelines of #{tenant_id}: #{inspect(error)}"
        )

        failed
    end
  end

  @doc "A pipeline record as a test run takes it."
  @spec stored_form(Pipeline.t() | map()) :: map()
  def stored_form(%Pipeline{} = pipeline),
    do:
      pipeline
      |> Map.from_struct()
      |> Map.drop([:__meta__, :__metadata__, :__lateral_join_source__])

  def stored_form(%{} = pipeline), do: pipeline

  @doc """
  A stored test as `TestRun.run/3` takes it, its `json_schema`
  expectations' registry schemas embedded (`AssertionSchemas.resolve/3`).
  """
  @spec test_input(PipelineTest.t(), String.t()) :: map()
  def test_input(%PipelineTest{} = test, tenant_id) do
    stubs = List.wrap(test.stubs)

    %{
      owner_id: to_string(test.pipeline_id),
      input: atom_input(test.input),
      upstream: Enum.find(stubs, &(&1.kind == :upstream)),
      calls:
        stubs
        |> Enum.filter(&(&1.kind == :call))
        |> Enum.map(&Map.update!(Map.from_struct(&1), :pipeline_id, fn id -> to_string(id) end)),
      seed: Enum.map(test.store_seed || [], &seed_entry/1),
      # A json_schema assertion's registry schemas read as the newest,
      # as a pipeline test reads them (`AssertionSchemas`).
      expectations:
        test.expectations
        |> drop_ignored_headers(ignored_headers(test))
        |> AssertionSchemas.resolve(tenant_id, :newest),
      ignore_fields: ignore_fields(test, tenant_id)
    }
  end

  # -- saving --------------------------------------------------------------

  defp load_exchange(exchange_id, actor, tenant_id) do
    case Preview.load_exchange(exchange_id, actor, tenant_id) do
      {:ok, exchange} -> {:ok, exchange}
      :gone -> {:error, "The exchange is no longer stored"}
      :error -> {:error, "The exchange could not be read"}
    end
  end

  defp run_input(params, owner_id) do
    stubs = params.stubs

    %{
      owner_id: to_string(owner_id),
      input: atom_input(params.input),
      upstream: Enum.find(stubs, &(&1.kind == :upstream)),
      calls: Enum.filter(stubs, &(&1.kind == :call)),
      seed: []
    }
  end

  # The run on the saved pipelines: its observations, or why it cannot be
  # a snapshot. `ran?` is false for a pipeline that did not run on the
  # exchange (`PipelineTestFromExchange.build/4`): one that does not match
  # never applied, and a call its steps make was never recorded.
  defp snapshot_run(test, pipelines, tenant_id, ran?) do
    result = TestRun.run(test, pipelines, tenant_id: tenant_id)

    case result do
      %{outcome: :passed, observed: %{} = observed} ->
        {:ok, observed}

      %{outcome: :stopped_matching} when not ran? ->
        {:error, "The pipeline does not apply to this request, so there is nothing to test"}

      %{outcome: :stopped_matching} ->
        {:error, "The pipeline no longer applies to this request, so there is nothing to test"}

      %{outcome: :error, detail: %{reason: :no_stub_for_call} = detail} when not ran? ->
        {:error,
         "The test could not run on the saved pipelines: #{describe(detail)}. The pipeline " <>
           "did not run on this exchange, so the calls its steps make were not recorded"}

      %{outcome: :answered_by_another, detail: detail} ->
        {:error,
         "Pipeline #{detail.pipeline_name || detail.pipeline_id} now answers this request " <>
           "before the test's pipeline"}

      %{outcome: :disabled} ->
        {:error, "The pipeline is disabled"}

      %{outcome: :error, detail: detail} ->
        {:error, "The test could not run on the saved pipelines: #{describe(detail)}"}
    end
  end

  defp describe(%{reason: :no_stub_for_call, step_id: step}),
    do: "step #{step} made a call the recording has no answer for"

  defp describe(%{reason: :no_stub_for_upstream}),
    do: "the request reaches the upstream, and the recording has no answer from it"

  defp describe(%{message: message}), do: message
  defp describe(detail), do: inspect(detail)

  # A header stored as `[REDACTED]` is read by a step when another value in
  # its place changes what the run does (other than that header going
  # upstream as it came): those are flagged, for the author to replace with
  # a test value or a `{{secret.NAME}}` reference (FR-015). Headers only: a
  # value redacted inside the URL's query or the body is not probed, as
  # recordings redact credentials mostly in headers.
  defp redaction_flags(test, observed, pipelines, tenant_id) do
    for {name, @redacted} <- test.input.headers,
        probed = put_in(test, [:input, :headers, name], @probe),
        %{observed: %{} = other} <- [TestRun.run(probed, pipelines, tenant_id: tenant_id)],
        comparable(other, name) != comparable(observed, name) do
      %{"location" => "header", "name" => name, "resolved" => false}
    end
  end

  defp comparable(observed, name) do
    observed
    |> Map.take([:upstream_request, :response, :answered_by, :call, :store_writes])
    |> update_in([Access.key(:upstream_request)], fn
      %{headers: headers} = sent -> %{sent | headers: Map.delete(headers, name)}
      none -> none
    end)
    # A call test's given request holds the probed header itself.
    |> update_in([Access.key(:call)], fn
      %{} = call -> Map.delete(call, :given)
      none -> none
    end)
  end

  defp plain_stub(stub), do: Map.new(stub, fn {key, value} -> {key, value} end)

  # -- running ---------------------------------------------------------------

  defp atom_input(input) do
    %{
      kind: input_field(input, :kind) || "request",
      method: input_field(input, :method),
      url: input_field(input, :url),
      headers: input_field(input, :headers) || %{},
      body: input_field(input, :body),
      # A call test's (`PipelineTest.call?/1`): what the call is passed and
      # the context it sees.
      inputs: input_field(input, :inputs) || %{},
      context: input_field(input, :context) || %{}
    }
  end

  # The input's value under the text key, else under the atom key.
  defp input_field(input, key), do: input[Atom.to_string(key)] || input[key]

  defp seed_entry(entry) do
    %{
      store: entry["store"],
      key: entry["key"],
      value: entry["value"],
      age_ms: entry["age_ms"] || 0,
      ttl_ms: entry["ttl_ms"]
    }
  end

  # The headers the test's ignore rules leave out (Ignore this field on
  # a header, spec 067 S5), as `{type, name}` with the name lower-cased: a
  # rule's `"type"` (request_header or response_header, an "every run" rule
  # from `unstable_rules/5`) limits it to that side, nil is both sides.
  # A rule without a text name (hand-edited or imported) names no header.
  defp ignored_headers(test) do
    for %{"name" => name} = rule when is_binary(name) <-
          get_in(test.ignored_diff_patterns || %{}, ["headers", "ignored"]) || [],
        into: MapSet.new(),
        do: {header_rule_type(rule["type"]), String.downcase(name)}
  end

  defp header_rule_type(type) when type in ["request_header", "response_header"], do: type
  defp header_rule_type(_both), do: nil

  # The expectations without the header assertions on an ignored header,
  # in every group.
  defp drop_ignored_headers(expectations, ignored) do
    if Enum.empty?(ignored) or not is_map(expectations),
      do: expectations,
      else: drop_headers_in(expectations, ignored)
  end

  defp drop_headers_in(group, ignored) do
    group
    |> Map.update("assertions", [], fn assertions ->
      Enum.reject(assertions || [], &ignored_header?(&1, ignored))
    end)
    |> Map.update("groups", [], fn groups ->
      Enum.map(groups || [], &drop_headers_in(&1, ignored))
    end)
  end

  defp ignored_header?(%{"type" => type, "header_name" => name}, ignored)
       when type in ["request_header", "response_header"] and is_binary(name),
       do:
         MapSet.member?(ignored, {nil, String.downcase(name)}) or
           MapSet.member?(ignored, {type, String.downcase(name)})

  defp ignored_header?(_assertion, _ignored), do: false

  # The body paths the test's ignore rules and the tenant's leave out of
  # every body comparison.
  defp ignore_fields(test, tenant_id) do
    own =
      for %{"path" => path} <-
            get_in(test.ignored_diff_patterns || %{}, ["body", "ignored_field_patterns"]) || [],
          do: path

    own ++ TestExecutor.tenant_assertion_ignore_patterns(tenant_id)
  end

  # -- export and import (format 7) ------------------------------------------

  @exported_stub_fields ~w(kind pipeline_id step_id ordinal method url request_headers
                           query_params request_text_body request_content_type
                           request_body_size request_storage_type status_code
                           response_headers response_text_body response_content_type
                           response_content_encoding response_body_size
                           response_storage_type response_time_us)a

  @doc """
  The tests of pipeline `pipeline_id` as an export document holds them:
  input, stubs, expectations, ignore rules, seed. A binary body goes as
  base64 (`*_binary_body_base64`). Stored results and the capture id are
  not exported.

  The recorded values (the input's URL, headers and body, each stub's
  request and response, the values the expectations check, the seed's
  text values) are redacted and masked under `scope` as the viewer would
  see them (`DataMasker.shown_*`); a masked test says so (`"masked" =>
  true`). A binary body is not text a mask applies to and passes as
  stored, as a mock's export treats it (`Exporter`). Importing a masked
  export brings the mask token in as the value:
  such a test checks for `**********`, and its owner replaces those values
  or re-saves it.
  """
  @spec export_tests(String.t(), String.t(), DataMasker.scope()) :: [map()]
  def export_tests(pipeline_id, tenant_id, scope \\ :unmasked) do
    case read_export_tests(pipeline_id, tenant_id, scope) do
      {:ok, tests} -> tests
      :error -> []
    end
  end

  @doc """
  `export_tests/3` that tells a pipeline without tests (`{:ok, []}`) from
  one whose tests could not be read (`:error`, logged): an export writes
  an empty `tests` list for the first, which an Overwrite all import reads
  as "this pipeline has no tests", and must not write it for the second.
  """
  @spec read_export_tests(String.t(), String.t(), DataMasker.scope()) :: {:ok, [map()]} | :error
  def read_export_tests(pipeline_id, tenant_id, scope \\ :unmasked) do
    case PipelineTest.list_for_pipeline(pipeline_id, tenant: tenant_id, authorize?: false) do
      {:ok, tests} ->
        {:ok, Enum.map(tests, &shown_test(&1, tenant_id, scope))}

      {:error, error} ->
        Logger.error(
          "Export: could not read the tests of pipeline #{pipeline_id}: #{inspect(error)}"
        )

        :error
    end
  end

  @doc """
  The tests of `pipeline_ids` as a release freezes them: `{:ok, %{pipeline id
  => documents}}`, each document as an unmasked export holds it, or `{:error,
  error}` (logged). What a pipeline test holds has no whole history
  (`:changes_only` versions, stubs none), so the release keeps its own copy
  and `shown_frozen/3` masks it when it leaves.
  """
  @spec freeze([String.t()], String.t()) :: {:ok, %{String.t() => [map()]}} | {:error, term()}
  def freeze(pipeline_ids, tenant_id) do
    PipelineTest
    |> Ash.Query.filter(pipeline_id in ^pipeline_ids)
    |> Ash.Query.sort(inserted_at: :asc, id: :asc)
    |> Ash.Query.load(:stubs)
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, tests} ->
        {:ok,
         tests
         |> Enum.group_by(&to_string(&1.pipeline_id))
         |> Map.new(fn {id, own} ->
           {id, Enum.map(own, &shown_test(&1, tenant_id, :unmasked))}
         end)}

      {:error, error} ->
        Logger.error("Failed to freeze the tests of tenant #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Documents `freeze/2` kept, as an export under `scope` shows them: the same
  values masked as `shown_test/3` masks a stored test's.
  """
  @spec shown_frozen([map()], String.t(), DataMasker.scope()) :: [map()]
  def shown_frozen(tests, _tenant_id, :unmasked), do: tests

  def shown_frozen(tests, tenant_id, scope) do
    Enum.map(tests, fn test ->
      Map.merge(test, %{
        "input" => shown_input(test["input"], tenant_id, scope),
        "expectations" => shown_expectations(test["expectations"], tenant_id, scope),
        "store_seed" => Enum.map(test["store_seed"] || [], &shown_seed(&1, tenant_id, scope)),
        "stubs" => Enum.map(test["stubs"] || [], &shown_frozen_stub(&1, tenant_id, scope)),
        "masked" => true
      })
    end)
  end

  defp shown_frozen_stub(stub, tenant_id, scope) do
    Map.merge(stub, %{
      "url" => DataMasker.shown_url(stub["url"], tenant_id, scope),
      "request_headers" => DataMasker.shown_headers(stub["request_headers"], tenant_id, scope),
      "query_params" => DataMasker.shown_query_params(stub["query_params"], tenant_id, scope),
      "request_text_body" => DataMasker.shown_body(stub["request_text_body"], tenant_id, scope),
      "response_headers" => DataMasker.shown_headers(stub["response_headers"], tenant_id, scope),
      "response_text_body" => DataMasker.shown_body(stub["response_text_body"], tenant_id, scope)
    })
  end

  @doc """
  `test` (its stubs loaded) as an export or the API shows it: the input,
  the stubs, the values the expectations check and the seed redacted and
  masked under `scope` (`MaskingAccess.scope/2`); `"masked" => true` when
  anything may be masked.
  """
  @spec shown_test(PipelineTest.t(), String.t(), DataMasker.scope()) :: map()
  def shown_test(test, tenant_id, scope) do
    %{
      "name" => test.name,
      "labels" => test.labels,
      "enabled" => test.enabled,
      "input" => shown_input(test.input, tenant_id, scope),
      "expectations" => shown_expectations(test.expectations, tenant_id, scope),
      "ignored_diff_patterns" => test.ignored_diff_patterns,
      "staleness" => exported_staleness(test.staleness, test.pipeline_id),
      "store_seed" => Enum.map(test.store_seed || [], &shown_seed(&1, tenant_id, scope)),
      "stubs" => Enum.map(test.stubs, &exported_stub(&1, test.pipeline_id, tenant_id, scope))
    }
    |> then(&if(scope == :unmasked, do: &1, else: Map.put(&1, "masked", true)))
  end

  @doc """
  The values of `test` (its stubs loaded, or a draft's stubs as maps) that
  `scope` hides, each as stored: the values a token in `shown_test/3` under
  `DataMasker.tokenized/2` stands for. `MaskToken.dictionary/2` turns them
  into what resolves a token a test's text holds and what hides one in a
  failure. None under `:unmasked`.
  """
  @spec hidden_values(map(), DataMasker.scope()) :: [String.t()]
  def hidden_values(_test, :unmasked), do: []

  def hidden_values(test, scope) do
    input = Map.get(test, :input) || %{}
    stubs = Map.get(test, :stubs)
    stubs = if is_list(stubs), do: stubs, else: []

    [
      {:url, input["url"]},
      {:headers, input["headers"]},
      {:body, input["body"]}
    ]
    |> Kernel.++(Enum.flat_map(stubs, &stub_parts/1))
    |> Kernel.++(Enum.flat_map(List.wrap(Map.get(test, :store_seed)), &seed_parts/1))
    |> Kernel.++(expectation_parts(Map.get(test, :expectations)))
    |> Enum.flat_map(&DataMasker.hidden_values(&1, scope))
    |> Enum.uniq()
  end

  defp stub_parts(stub) do
    get = fn key -> Map.get(stub, key) || Map.get(stub, to_string(key)) end

    [
      {:url, get.(:url)},
      {:headers, get.(:request_headers)},
      {:query_params, get.(:query_params)},
      {:body, get.(:request_text_body)},
      {:headers, get.(:response_headers)},
      {:body, get.(:response_text_body)}
    ]
  end

  defp seed_parts(%{"value" => value}) when is_binary(value), do: [{:body, value}]
  defp seed_parts(_entry), do: []

  defp expectation_parts(%{} = group) do
    Enum.flat_map(List.wrap(group["assertions"]), &assertion_parts/1) ++
      Enum.flat_map(List.wrap(group["groups"]), &expectation_parts/1)
  end

  defp expectation_parts(_other), do: []

  defp assertion_parts(%{"header_name" => name, "value" => value}) when is_binary(value),
    do: [{:headers, %{name => value}}]

  defp assertion_parts(%{"type" => "request_url", "value" => value}), do: [{:url, value}]

  defp assertion_parts(%{"type" => "store_writes", "value" => writes}) when is_list(writes),
    do: Enum.flat_map(writes, &seed_parts/1)

  defp assertion_parts(%{"value" => value}) when is_binary(value), do: [{:body, value}]
  defp assertion_parts(_assertion), do: []

  # The expectations hold the recorded values a run saw (`Compare.snapshot/1`
  # writes them as `equals` assertions): each is shown as the value it
  # checks would be.
  defp shown_expectations(%{} = group, tenant_id, scope) do
    group
    |> Map.update("assertions", [], fn assertions ->
      Enum.map(assertions, &shown_assertion(&1, tenant_id, scope))
    end)
    |> Map.update("groups", [], fn groups ->
      Enum.map(groups, &shown_expectations(&1, tenant_id, scope))
    end)
  end

  defp shown_expectations(other, _tenant_id, _scope), do: other

  defp shown_assertion(
         %{"type" => type, "part" => "header", "header_name" => name, "value" => value} =
           assertion,
         tenant_id,
         scope
       )
       when type in ["step_input", "step_output"] and is_binary(value) do
    shown = DataMasker.shown_headers(%{name => value}, tenant_id, scope)
    Map.put(assertion, "value", Map.get(shown, name, value))
  end

  defp shown_assertion(
         %{"type" => type, "header_name" => name, "value" => value} = assertion,
         tenant_id,
         scope
       )
       when type in ["request_header", "response_header"] and is_binary(value) do
    shown = DataMasker.shown_headers(%{name => value}, tenant_id, scope)
    Map.put(assertion, "value", Map.get(shown, name, value))
  end

  defp shown_assertion(%{"type" => type, "value" => value} = assertion, tenant_id, scope)
       when type in ["request_body", "response_body", "step_summary", "step_input", "step_output"] and
              is_binary(value),
       do: Map.put(assertion, "value", DataMasker.shown_body(value, tenant_id, scope))

  defp shown_assertion(
         %{"type" => "request_url", "value" => value} = assertion,
         tenant_id,
         scope
       ),
       do: Map.put(assertion, "value", DataMasker.shown_url(value, tenant_id, scope))

  defp shown_assertion(
         %{"type" => "store_writes", "value" => writes} = assertion,
         tenant_id,
         scope
       )
       when is_list(writes),
       do: Map.put(assertion, "value", Enum.map(writes, &shown_seed(&1, tenant_id, scope)))

  defp shown_assertion(assertion, _tenant_id, _scope), do: assertion

  # A store value written by text: shown as a body would be.
  defp shown_seed(%{"value" => value} = entry, tenant_id, scope) when is_binary(value),
    do: Map.put(entry, "value", DataMasker.shown_body(value, tenant_id, scope))

  defp shown_seed(entry, _tenant_id, _scope), do: entry

  defp shown_input(input, tenant_id, scope) do
    input
    |> Map.update("url", nil, &DataMasker.shown_url(&1, tenant_id, scope))
    |> Map.update("headers", %{}, &DataMasker.shown_headers(&1, tenant_id, scope))
    |> Map.update("body", nil, &DataMasker.shown_body(&1, tenant_id, scope))
  end

  defp exported_stub(stub, owner_id, tenant_id, scope) do
    stub
    |> Map.merge(%{
      url: DataMasker.shown_url(stub.url, tenant_id, scope),
      request_headers: DataMasker.shown_headers(stub.request_headers, tenant_id, scope),
      query_params: DataMasker.shown_query_params(stub.query_params, tenant_id, scope),
      request_text_body: DataMasker.shown_body(stub.request_text_body, tenant_id, scope),
      response_headers: DataMasker.shown_headers(stub.response_headers, tenant_id, scope),
      response_text_body: DataMasker.shown_body(stub.response_text_body, tenant_id, scope)
    })
    |> Map.take(@exported_stub_fields)
    |> Map.new(fn
      {:pipeline_id, id} when id == owner_id ->
        {"pipeline_id", "owner"}

      {key, value} when is_atom(value) and not is_nil(value) and not is_boolean(value) ->
        {to_string(key), to_string(value)}

      {key, value} ->
        {to_string(key), value}
    end)
    |> put_base64("request_binary_body_base64", stub.request_binary_body)
    |> put_base64("response_binary_body_base64", stub.response_binary_body)
  end

  # The answer keys name the owner `owner`, as its stubs do: the
  # document lands under another id.
  defp exported_staleness(setting, owner_id) do
    owner_id = to_string(owner_id)

    StubStaleness.map_pipeline_ids(setting || %{}, fn
      ^owner_id -> "owner"
      id -> id
    end)
  end

  defp put_base64(map, _key, nil), do: map
  defp put_base64(map, key, body), do: Map.put(map, key, Base.encode64(body))

  @doc """
  Replaces `pipeline`'s tests with `tests` from an import document. A stub
  of the owner's own calls is re-pointed at the imported pipeline, and a
  callee's at the id that callee landed as in the same import
  (`callee_ids`, exported id => landed id), else it keeps its id. A stub
  body that is not valid base64 fails its test. All or nothing: when a test cannot be imported
  (logged), none are, and the pipeline keeps the tests it had. The
  document's list replaces the pipeline's: an empty `tests` list removes
  them (a document without the key leaves them alone, `Importer`). With
  `keep_unlisted: true` (an import under Update existing, and a release's)
  a test of the pipeline that the document does not list, by name, is
  kept: only the tests the document names are replaced, and an empty list
  changes nothing.

  `:ok`, or `{:error, reasons}` (logged) when none were imported: an entry
  that is not a document (a file edited by hand), a test without a `name`
  under `keep_unlisted` (it would match nothing and add a copy on every
  import), a test that could not be created, or tests that could not be
  read.
  """
  @spec import_tests(map(), [map()], term(), String.t(), %{String.t() => String.t()}, keyword()) ::
          :ok | {:error, [String.t()]}
  def import_tests(pipeline, tests, actor, tenant_id, callee_ids \\ %{}, import_opts \\ []) do
    keep_unlisted? = Keyword.get(import_opts, :keep_unlisted, false)

    case refused_entries(tests, keep_unlisted?) do
      [] ->
        replace_tests(pipeline, tests, actor, tenant_id, callee_ids, keep_unlisted?)

      reasons ->
        Logger.error(
          "Import: the tests of pipeline #{pipeline.id} were not imported: " <>
            Enum.join(reasons, "; ")
        )

        {:error, reasons}
    end
  end

  # What stops a document's `tests` before anything is written.
  defp refused_entries(tests, keep_unlisted?) do
    tests
    |> Enum.with_index(1)
    |> Enum.flat_map(fn
      {%{"name" => name}, _index} when is_binary(name) and name != "" ->
        []

      {%{}, index} when keep_unlisted? ->
        ["test #{index} has no name, and an update matches a test by its name"]

      {%{}, _index} ->
        []

      {_other, index} ->
        ["test #{index} is not a document"]
    end)
  end

  defp replace_tests(pipeline, tests, actor, tenant_id, callee_ids, keep_unlisted?) do
    listed = for %{"name" => name} <- tests, into: MapSet.new(), do: name

    replaced? =
      if keep_unlisted?,
        do: &MapSet.member?(listed, &1.name),
        else: fn _test -> true end

    # The import's context: a test name that breaks one of the tenant's
    # conventions does not stop the import (`Pipelines.Validations.Convention`).
    opts = [actor: actor, tenant: tenant_id, context: %{pipeline_import: true}]

    # The document's tests first: the ones the pipeline had are removed
    # only once all of those are in, so a document that cannot be read
    # loses nothing and adds nothing.
    case PipelineTest.list_for_pipeline(pipeline.id, opts) do
      {:ok, existing} ->
        results = Enum.map(tests, &import_test(&1, pipeline, callee_ids, opts))
        imported = for {:ok, test} <- results, do: test

        # All or nothing: with any test left out, the ones that went in are
        # removed again and the pipeline keeps exactly what it had, so a
        # re-import never piles up copies.
        if length(imported) == length(tests) do
          existing |> Enum.filter(replaced?) |> Enum.each(&destroy_test(&1, opts))
        else
          Enum.each(imported, &destroy_test(&1, opts))
          left_out = length(tests) - length(imported)

          Logger.error(
            "Import: #{left_out} of #{length(tests)} tests of pipeline " <>
              "#{pipeline.id} could not be imported, so none were; its " <>
              "#{length(existing)} earlier tests are kept"
          )

          {:error, ["#{left_out} of #{length(tests)} tests could not be imported, so none were"]}
        end

      {:error, error} ->
        Logger.error("Import: could not read the tests of #{pipeline.id}: #{inspect(error)}")
        {:error, ["the tests the pipeline has could not be read"]}
    end
  end

  defp destroy_test(test, opts) do
    case PipelineTest.destroy(test, opts) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error("Import: could not remove test #{test.id}: #{inspect(error)}")
    end
  end

  defp import_test(data, pipeline, callee_ids, opts) do
    data
    |> import_attrs(pipeline, callee_ids)
    |> PipelineTest.create(opts)
    |> case do
      {:ok, test} ->
        {:ok, test}

      {:error, error} ->
        Logger.error(
          "Import: test #{inspect(data["name"])} of pipeline #{pipeline.id} was not imported: " <>
            inspect(error)
        )

        :error
    end
  rescue
    error ->
      name = if is_map(data), do: Map.get(data, "name")

      Logger.error(
        "Import: test #{inspect(name)} of pipeline #{pipeline.id} is malformed: " <>
          Exception.message(error)
      )

      :error
  end

  defp import_attrs(data, pipeline, callee_ids) do
    %{
      pipeline_id: pipeline.id,
      name: data["name"] || "Imported test",
      labels: data["labels"] || %{},
      enabled: data["enabled"] != false,
      input: data["input"] || %{},
      expectations: data["expectations"],
      ignored_diff_patterns: data["ignored_diff_patterns"],
      store_seed: data["store_seed"] || [],
      # A document from before the setting has none: the default.
      staleness: imported_staleness(data["staleness"], callee_ids),
      input_digest: data["input"] && PipelineTestFromExchange.digest(data["input"]),
      stubs: Enum.map(data["stubs"] || [], &imported_stub(&1, pipeline.id, callee_ids))
    }
  end

  defp imported_stub(data, owner_id, callee_ids) do
    fields = Map.new(@exported_stub_fields, &{to_string(&1), &1})

    data
    |> Enum.flat_map(fn {key, value} ->
      case Map.fetch(fields, key) do
        {:ok, :pipeline_id} ->
          [{:pipeline_id, stub_pipeline_id(value, owner_id, callee_ids)}]

        {:ok, field} when field in [:kind, :request_storage_type, :response_storage_type] ->
          [{field, known_atom(value)}]

        {:ok, field} ->
          [{field, value}]

        :error ->
          []
      end
    end)
    |> Map.new()
    |> put_decoded(:request_binary_body, data["request_binary_body_base64"])
    |> put_decoded(:response_binary_body, data["response_binary_body_base64"])
  end

  # The values these fields take, named: a document's other strings stay
  # strings, which the resource then refuses.
  @known_atoms Map.new(
                 ~w(upstream call inline_text inline_binary file none)a,
                 &{to_string(&1), &1}
               )

  defp known_atom(value) when is_atom(value), do: value
  defp known_atom(value), do: Map.get(@known_atoms, value, value)

  # A callee's id is moved as its stubs are; `owner` becomes the new
  # pipeline's id when the test is saved (`StubStaleness.stored/2`).
  defp imported_staleness(nil, _callee_ids), do: %{}

  defp imported_staleness(setting, callee_ids),
    do: StubStaleness.map_pipeline_ids(setting, &Map.get(callee_ids, &1, &1))

  defp stub_pipeline_id("owner", owner_id, _callee_ids), do: owner_id
  defp stub_pipeline_id(id, _owner_id, callee_ids), do: Map.get(callee_ids, id, id)

  defp put_decoded(map, _key, nil), do: map

  # A body that cannot be read fails the test (`import_test/4`'s rescue
  # logs it), as any other malformed entry does: a stub without its body
  # would make the test pass or fail for the wrong reason.
  defp put_decoded(map, key, encoded) do
    case Base.decode64(encoded) do
      {:ok, body} -> Map.put(map, key, body)
      :error -> raise ArgumentError, "a stub's #{key} is not valid base64"
    end
  end

  # -- stored runs (S4) -------------------------------------------------------

  @doc """
  Runs the saved pipelines' tests of `scope` and stores the run and each
  result (FR-038): `{:test, test}` (one `PipelineTest`), `{:pipeline, id}`, `{:labels, [{key, value}]}` (a node
  of the Pipelines tree: every pipeline carrying all those labels, P6;
  `{:label, key, value}` for one; `host` and `name` are the host pattern
  and the name, as the tree groups by them, and a nil value is a group's
  "(no key)"), `{:request_draft, draft}` (the tests the request's draft
  holds and its pipeline's own, on that request's drafts) or `:all`. A test
  that belongs to a draft runs on it under `{:test, test}` too. What ran on a
  draft is stored as such (`request_draft_id`). Disabled tests are left
  out; a pipeline under several groups runs once. Options: `:trigger`
  (`:manual`, `:schedule`, `:api`; default `:manual`), `:actor` (a user,
  recorded as who started it), `:api_key_name`, `:schedule_id`, and
  `:max_tests`: a scope of more enabled tests than that runs nothing and
  answers `{:error, {:too_many_tests, count, max}}` (logged).

  When done it broadcasts `{:pipeline_test_run, run_id, counts}` on
  `"pipeline_tests:<tenant_id>"`. Returns `{:ok, run, results}`, the
  results in the order the tests ran (oldest test first).
  """
  @spec run_scope(term(), String.t(), keyword()) :: {:ok, map(), [map()]} | {:error, term()}
  def run_scope(scope, tenant_id, opts \\ []) do
    # A failed read is no run: on no pipelines every test would be stored
    # as a failure.
    with {:ok, draft} <- scope_draft(scope, tenant_id),
         {:ok, pipelines} <- read_pipelines(tenant_id, draft),
         do: run_scope(scope, draft, pipelines, tenant_id, opts)
  end

  defp scope_draft({:request_draft, %RequestDraft{} = draft}, _tenant_id), do: {:ok, draft}
  defp scope_draft({:test, test}, tenant_id), do: request_draft(test, tenant_id)
  defp scope_draft(_scope, _tenant_id), do: {:ok, nil}

  defp run_scope(scope, draft, pipelines, tenant_id, opts) do
    owners = scope_pipeline_ids(scope, pipelines)

    # As for the pipelines: a failed read of the tests is no run, not an
    # empty one.
    with {:ok, tests} <- scope_tests(owners, tenant_id, draft) do
      tests = Enum.filter(tests, &(&1.enabled and in_scope?(&1, scope)))

      with :ok <- within_max(scope, length(tests), opts[:max_tests], tenant_id),
           do: run_tests(scope, tests, {owners, draft}, pipelines, tenant_id, opts)
    end
  end

  defp within_max(_scope, _count, nil, _tenant_id), do: :ok
  defp within_max(_scope, count, max, _tenant_id) when count <= max, do: :ok

  defp within_max(scope, count, max, tenant_id) do
    Logger.warning(
      "Pipeline tests: a run of #{inspect(scope)} in #{tenant_id} has #{count} tests, " <>
        "above the cap of #{max}; nothing ran"
    )

    {:error, {:too_many_tests, count, max}}
  end

  defp run_tests(scope, tests, {owners, draft}, pipelines, tenant_id, opts) do
    # What ran on a draft ran on no version of the pipeline.
    versions = if draft, do: %{}, else: Map.new(owners, &{&1, latest_version_id(&1, tenant_id)})
    started_at = DateTime.utc_now()

    results =
      Enum.map(tests, fn test ->
        result = run(test, tenant_id, pipelines: pipelines)
        {test, result}
      end)

    counts =
      Enum.frequencies_by(results, fn {_test, result} -> Atom.to_string(result.outcome) end)

    # The run and its results go in together: a run row whose results
    # could not be stored would read as a run of no tests.
    stored =
      Alternera.Repo.transaction(fn ->
        with {:ok, run} <- create_run(scope, counts, started_at, tenant_id, opts),
             {:ok, stored} <-
               store_results(run, results, {versions, draft && draft.id}, tenant_id) do
          {run, stored}
        else
          {:error, error} -> Alternera.Repo.rollback(error)
        end
      end)

    with {:ok, {run, stored}} <- stored do
      Phoenix.PubSub.broadcast(
        Alternera.PubSub,
        "pipeline_tests:#{tenant_id}",
        {:pipeline_test_run, run.id, counts}
      )

      {:ok, run, stored}
    end
  end

  @doc """
  Runs and stores the tests of a pipeline just saved: what fails shows on
  **Tests** and on **Review failures**. A pipeline of more than
  #{@after_save_max} enabled tests runs none.
  """
  @spec run_after_save(String.t(), String.t(), keyword()) ::
          {:ok, map(), [map()]} | {:error, term()}
  def run_after_save(pipeline_id, tenant_id, opts \\ []) do
    pipeline_id = to_string(pipeline_id)

    case run_scope({:pipeline, pipeline_id}, tenant_id,
           trigger: :manual,
           actor: opts[:actor],
           max_tests: @after_save_max
         ) do
      {:ok, _run, _results} = ran ->
        ran

      {:error, error} = failed ->
        Logger.error("Pipeline tests: the run after saving #{pipeline_id}: #{inspect(error)}")
        failed
    end
  end

  @doc """
  Takes the pipeline tests along when steps of `pipeline_id` are renamed
  (`renames`, `%{old id => new id}`, from a saved draft): every stub of a
  call such a step made, and every check in a test's expectations that
  names it (`{"pipeline_id", "step_id"}`), in any test of the tenant, a
  caller's included. The renames apply at once, so a swap of two ids
  swaps their references. Done as the system: it keeps the tests about
  the steps they were written for, whoever saved the pipeline. A test
  that cannot be changed is logged and left as it was.

  Only the tests that run on the renamed step move, each of a request's on
  all of its drafts (`tenant_pipelines/2`): for steps renamed in a draft
  (`request_draft_id`), the tests of every draft of the same request; for
  steps renamed in the pipeline, the pipelines' own tests and those of the
  requests that hold no draft of it.
  """
  @spec rename_steps(String.t(), String.t(), %{String.t() => String.t()}, String.t() | nil) ::
          :ok
  def rename_steps(tenant_id, pipeline_id, renames, request_draft_id \\ nil)

  def rename_steps(tenant_id, pipeline_id, renames, request_draft_id)
      when map_size(renames) > 0 do
    pipeline_id = to_string(pipeline_id)

    case draft_requests(tenant_id, pipeline_id, request_draft_id) do
      {:ok, requests} ->
        before = named(tenant_id, pipeline_id, renames, requests)
        rename_stubs(tenant_id, pipeline_id, renames, requests)
        rename_expectations(tenant_id, pipeline_id, renames, requests)
        keep_fingerprints(tenant_id, before)

      {:error, error} ->
        Logger.error(
          "Pipeline tests: the drafts of #{pipeline_id} were not read, so no test followed " <>
            "its renamed steps: #{inspect(error)}"
        )
    end

    :ok
  end

  def rename_steps(_tenant_id, _pipeline_id, _renames, _request_draft_id), do: :ok

  @doc """
  Makes the tests of a request's draft the pipeline's own, as `actor`, and
  says how many: the draft was put into the pipeline and is about to go,
  which would delete them. Their results stay the draft's
  (`latest_results/3`), so each counts as not run until it runs on the
  pipeline. The first one refused is returned (logged).
  """
  @spec take_over(RequestDraft.t(), term()) :: {:ok, non_neg_integer()} | {:error, term()}
  def take_over(%RequestDraft{id: id, tenant_id: tenant_id}, actor) do
    PipelineTest
    |> Ash.Query.for_read(:any)
    |> Ash.Query.filter(request_draft_id == ^id)
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, tests} ->
        Enum.reduce_while(tests, {:ok, 0}, fn test, {:ok, count} ->
          case Ash.update(test, %{}, action: :take_over, actor: actor, tenant: tenant_id) do
            {:ok, _test} -> {:cont, {:ok, count + 1}}
            {:error, error} -> {:halt, {:error, error}}
          end
        end)

      {:error, error} ->
        {:error, error}
    end
    |> tap(fn
      {:ok, _count} ->
        :ok

      {:error, error} ->
        Logger.error("Pipeline tests: draft #{id}'s tests were not taken over: #{inspect(error)}")
    end)
  end

  # The tests that name a renamed step, by id, before the rename: the
  # fingerprints each has, and the one it gets when all of it is moved.
  defp named(tenant_id, pipeline_id, renames, requests) do
    olds = Map.keys(renames)

    PipelineTest
    |> running_on(:tests, requests)
    |> Ash.Query.filter(
      exists(stubs, pipeline_id == ^pipeline_id and step_id in ^olds) or
        fragment("(?)::text LIKE ?", expectations, ^"%#{pipeline_id}%")
    )
    |> Ash.Query.load(:stubs)
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, tests} ->
        Map.new(tests, fn test ->
          {test.id,
           {PipelineTestFingerprint.all(test),
            PipelineTestFingerprint.of(moved(test, pipeline_id, renames))}}
        end)

      {:error, error} ->
        Logger.error(
          "Pipeline tests: the tests on renamed steps of #{pipeline_id} were not read, so a " <>
            "person is asked about them again: #{inspect(error)}"
        )

        %{}
    end
  end

  defp moved(test, pipeline_id, renames) do
    stubs =
      for stub <- test.stubs do
        if to_string(stub.pipeline_id) == pipeline_id,
          do: %{stub | step_id: Map.get(renames, stub.step_id, stub.step_id)},
          else: stub
      end

    %{test | stubs: stubs, expectations: rename_checks(test.expectations, pipeline_id, renames)}
  end

  # A rename changes no test's meaning, so each keeps the fingerprints it had
  # (`PipelineTestFingerprint`). One that was moved in part (a stub in the
  # way, a refused write) does something else now, and is asked about again.
  defp keep_fingerprints(_tenant_id, before) when map_size(before) == 0, do: :ok

  defp keep_fingerprints(tenant_id, before) do
    PipelineTest
    |> Ash.Query.for_read(:any)
    |> Ash.Query.filter(id in ^Map.keys(before))
    |> Ash.Query.load(:stubs)
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, tests} ->
        for test <- tests,
            {[first | _] = held, whole} <- [Map.fetch!(before, test.id)],
            now = PipelineTestFingerprint.of(test),
            now == whole and now != first do
          test
          |> Ash.Changeset.for_update(
            :keep_fingerprints,
            %{renamed: PipelineTestFingerprint.renamed(test, held)},
            tenant: tenant_id,
            authorize?: false
          )
          |> update_or_leave()
          |> case do
            {:ok, _test} ->
              :ok

            {:error, error} ->
              Logger.error(
                "Pipeline tests: test #{test.id} did not keep its fingerprint over a rename: " <>
                  inspect(error)
              )
          end
        end

        :ok

      {:error, error} ->
        Logger.error("Pipeline tests: the renamed tests were not read: #{inspect(error)}")
    end
  end

  # Whose tests run on the renamed step: `{:only, requests}`, or all but
  # those of the requests with a draft of the pipeline of their own.
  defp draft_requests(tenant_id, pipeline_id, nil) do
    with {:ok, drafts} <-
           RequestDraft
           |> Ash.Query.filter(pipeline_id == ^pipeline_id)
           |> Ash.Query.select([:id, :intake_id])
           |> Ash.read(tenant: tenant_id, authorize?: false),
         do: {:ok, {:except, Enum.map(drafts, & &1.intake_id)}}
  end

  defp draft_requests(tenant_id, _pipeline_id, id) do
    with {:ok, draft} <- Ash.get(RequestDraft, id, tenant: tenant_id, authorize?: false),
         do: {:ok, {:only, [draft.intake_id]}}
  end

  defp running_on(query, :stubs, {:only, requests}),
    do: Ash.Query.filter(query, pipeline_test.request_draft.intake_id in ^requests)

  defp running_on(query, :stubs, {:except, requests}) do
    Ash.Query.filter(
      query,
      is_nil(pipeline_test.request_draft_id) or
        pipeline_test.request_draft.intake_id not in ^requests
    )
  end

  defp running_on(query, :tests, {:only, requests}) do
    query
    |> Ash.Query.for_read(:any)
    |> Ash.Query.filter(request_draft.intake_id in ^requests)
  end

  defp running_on(query, :tests, {:except, requests}) do
    query
    |> Ash.Query.for_read(:any)
    |> Ash.Query.filter(is_nil(request_draft_id) or request_draft.intake_id not in ^requests)
  end

  # The stubs' unique call (test, kind, pipeline, step, ordinal) would
  # refuse a swap row by row: when one new id is another's old one, every
  # stub goes to a name no step can have first (`~` is not allowed in an
  # id), then to its new id.
  defp rename_stubs(tenant_id, pipeline_id, renames, requests) do
    olds = Map.keys(renames)

    PipelineTestStub
    |> running_on(:stubs, requests)
    |> Ash.Query.filter(pipeline_id == ^pipeline_id and step_id in ^olds)
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, []} ->
        :ok

      {:ok, stubs} ->
        moves =
          stubs
          |> Enum.map(&{&1, renames[&1.step_id]})
          |> free_moves(tenant_id, pipeline_id, renames)

        if Enum.any?(Map.values(renames), &Map.has_key?(renames, &1)) do
          moves
          |> Enum.flat_map(fn {stub, new} ->
            stub |> set_stub_step("~" <> new, tenant_id) |> List.wrap() |> Enum.map(&{&1, new})
          end)
          |> Enum.each(fn {stub, new} -> set_stub_step(stub, new, tenant_id) end)
        else
          Enum.each(moves, fn {stub, new} -> set_stub_step(stub, new, tenant_id) end)
        end

      {:error, error} ->
        Logger.error(
          "Pipeline tests: the stubs of renamed steps of #{pipeline_id} were not read: #{inspect(error)}"
        )
    end
  end

  # The moves whose call has no stub yet. One left over from a step that is
  # gone would refuse the move in the database, and with it everything else
  # written in the caller's transaction.
  defp free_moves(moves, tenant_id, pipeline_id, renames) do
    tests = moves |> Enum.map(fn {stub, _new} -> stub.pipeline_test_id end) |> Enum.uniq()
    staying = Map.values(renames) -- Map.keys(renames)

    PipelineTestStub
    |> Ash.Query.filter(
      pipeline_test_id in ^tests and pipeline_id == ^pipeline_id and step_id in ^staying
    )
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, there} ->
        taken = MapSet.new(there, &{&1.pipeline_test_id, &1.kind, &1.step_id, &1.ordinal})

        Enum.reject(moves, fn {stub, new} ->
          taken? =
            MapSet.member?(taken, {stub.pipeline_test_id, stub.kind, new, stub.ordinal})

          if taken?,
            do:
              Logger.warning(
                "Pipeline tests: stub #{stub.id} was not moved to step #{new}: its test has " <>
                  "a stub of that call already"
              )

          taken?
        end)

      {:error, error} ->
        Logger.error(
          "Pipeline tests: the stubs under the new step ids of #{pipeline_id} were not read, so " <>
            "none was moved: #{inspect(error)}"
        )

        []
    end
  end

  # In a caller's transaction too: a test refused is left, not a reason to
  # roll back what the caller wrote.
  defp update_or_leave(changeset), do: Ash.update(changeset, rollback_on_error?: false)

  defp set_stub_step(stub, step_id, tenant_id) do
    stub
    |> Ash.Changeset.for_update(:edit, %{step_id: step_id}, tenant: tenant_id, authorize?: false)
    |> update_or_leave()
    |> case do
      {:ok, stub} ->
        stub

      {:error, error} ->
        Logger.error(
          "Pipeline tests: stub #{stub.id} was not moved to step #{step_id}: #{inspect(error)}"
        )

        nil
    end
  end

  defp rename_expectations(tenant_id, pipeline_id, renames, requests) do
    PipelineTest
    |> running_on(:tests, requests)
    |> Ash.Query.filter(fragment("(?)::text LIKE ?", expectations, ^"%#{pipeline_id}%"))
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, tests} ->
        for test <- tests,
            renamed = rename_checks(test.expectations, pipeline_id, renames),
            renamed != test.expectations do
          test
          |> Ash.Changeset.for_update(:update, %{expectations: renamed},
            tenant: tenant_id,
            authorize?: false
          )
          |> update_or_leave()
          |> case do
            {:ok, _test} ->
              :ok

            {:error, error} ->
              Logger.error(
                "Pipeline tests: test #{test.id}'s checks on renamed steps were not changed: #{inspect(error)}"
              )
          end
        end

        :ok

      {:error, error} ->
        Logger.error(
          "Pipeline tests: the tests checking renamed steps of #{pipeline_id} were not read: #{inspect(error)}"
        )
    end
  end

  defp rename_checks(
         %{"pipeline_id" => pipeline_id, "step_id" => old} = check,
         pipeline_id,
         renames
       )
       when is_map_key(renames, old),
       do: check |> Map.put("step_id", renames[old]) |> rename_check_values(pipeline_id, renames)

  defp rename_checks(%_{} = struct, _pipeline_id, _renames), do: struct

  defp rename_checks(%{} = map, pipeline_id, renames),
    do: rename_check_values(map, pipeline_id, renames)

  defp rename_checks(list, pipeline_id, renames) when is_list(list),
    do: Enum.map(list, &rename_checks(&1, pipeline_id, renames))

  defp rename_checks(other, _pipeline_id, _renames), do: other

  defp rename_check_values(map, pipeline_id, renames) do
    Map.new(map, fn
      {"step_id", value} -> {"step_id", value}
      {key, value} -> {key, rename_checks(value, pipeline_id, renames)}
    end)
  end

  @doc "`run_after_save/3` off the caller's process, for a save that does not wait on it."
  @spec after_save(String.t(), String.t(), keyword()) :: :ok
  def after_save(pipeline_id, tenant_id, opts \\ []) do
    if Application.get_env(:alternera, :pipeline_tests_after_save, true) do
      Task.Supervisor.start_child(Alternera.TaskSupervisor, fn ->
        run_after_save(pipeline_id, tenant_id, opts)
      end)
    end

    :ok
  end

  defp in_scope?(test, {:test, only}), do: test.id == only.id
  defp in_scope?(_test, _scope), do: true

  defp scope_pipeline_ids({:test, test}, _pipelines), do: [to_string(test.pipeline_id)]
  defp scope_pipeline_ids({:pipeline, id}, _pipelines), do: [to_string(id)]
  defp scope_pipeline_ids({:request_draft, draft}, _pipelines), do: [to_string(draft.pipeline_id)]
  defp scope_pipeline_ids({:tests, id, _test_ids}, _pipelines), do: [to_string(id)]

  defp scope_pipeline_ids({:label, key, value}, pipelines),
    do: scope_pipeline_ids({:labels, [{key, value}]}, pipelines)

  defp scope_pipeline_ids({:labels, pairs}, pipelines) do
    for pipeline <- pipelines,
        Enum.all?(pairs, fn {key, value} -> group_value(pipeline, key) == value end),
        do: to_string(pipeline.id)
  end

  defp scope_pipeline_ids(:all, pipelines), do: Enum.map(pipelines, &to_string(&1.id))

  # A key's value as the Pipelines tree groups by it: `host` and `name` are
  # the pipeline's host pattern and name, any other key a label. A pipeline
  # without the key has nil, so `{key, nil}` is the tree's "(no key)" group.
  defp group_value(pipeline, "host"), do: blank_nil(Map.get(pipeline, :host_pattern))
  defp group_value(pipeline, "name"), do: blank_nil(Map.get(pipeline, :name))
  defp group_value(pipeline, key), do: Map.get(Map.get(pipeline, :labels) || %{}, key)

  defp blank_nil(""), do: nil
  defp blank_nil(value), do: value

  # The owners' own tests, with those `draft` holds when there is one.
  defp scope_tests(owner_ids, tenant_id, draft \\ nil)
  defp scope_tests([], _tenant_id, _draft), do: {:ok, []}

  defp scope_tests(owner_ids, tenant_id, draft) do
    PipelineTest
    |> held_by(draft)
    |> Ash.Query.filter(pipeline_id in ^owner_ids)
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.Query.load(:stubs)
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, tests} ->
        {:ok, tests}

      {:error, error} ->
        Logger.error(
          "Pipeline tests: could not read the tests of #{tenant_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp held_by(query, nil), do: Ash.Query.for_read(query, :read)

  defp held_by(query, %RequestDraft{id: id}) do
    query
    |> Ash.Query.for_read(:any)
    |> Ash.Query.filter(is_nil(request_draft_id) or request_draft_id == ^id)
  end

  @doc "The id of `pipeline_id`'s latest saved version, nil when it has none."
  @spec latest_version_id(String.t(), String.t()) :: String.t() | nil
  def latest_version_id(pipeline_id, tenant_id) do
    Pipeline.Version
    |> Ash.Query.filter(version_source_id == ^pipeline_id)
    |> Ash.Query.sort(version_inserted_at: :desc, id: :desc)
    |> Ash.Query.select([:id])
    |> Ash.Query.limit(1)
    |> Ash.read_one(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, nil} ->
        nil

      {:ok, version} ->
        version.id

      {:error, error} ->
        Logger.error(
          "Pipeline tests: could not read the versions of #{pipeline_id}: #{inspect(error)}"
        )

        nil
    end
  end

  defp create_run(scope, counts, started_at, tenant_id, opts) do
    actor = Keyword.get(opts, :actor)

    attrs = %{
      trigger: Keyword.get(opts, :trigger, :manual),
      actor_user_id: actor && Map.get(actor, :id),
      api_key_name: Keyword.get(opts, :api_key_name),
      schedule_id: Keyword.get(opts, :schedule_id),
      scope: stored_scope(scope),
      counts: counts,
      started_at: started_at,
      finished_at: DateTime.utc_now()
    }

    PipelineTestRun
    |> Ash.Changeset.for_create(:create, attrs, tenant: tenant_id)
    |> Ash.create(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, run} ->
        {:ok, run}

      {:error, error} ->
        Logger.error("Pipeline tests: could not store a run in #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp stored_scope({:test, test}),
    do: %{"kind" => "test", "pipeline_test_id" => to_string(test.id)}

  defp stored_scope({:pipeline, id}), do: %{"kind" => "pipeline", "pipeline_id" => to_string(id)}
  defp stored_scope({:label, key, value}), do: stored_scope({:labels, [{key, value}]})

  defp stored_scope({:labels, pairs}),
    do: %{
      "kind" => "label_group",
      "labels" => Enum.map(pairs, fn {key, value} -> [key, value] end)
    }

  defp stored_scope({:request_draft, draft}),
    do: %{
      "kind" => "request_draft",
      "request_draft_id" => to_string(draft.id),
      "pipeline_id" => to_string(draft.pipeline_id)
    }

  defp stored_scope(:all), do: %{"kind" => "all"}

  defp store_results(run, results, {versions, request_draft_id}, tenant_id) do
    rows =
      Enum.map(results, fn {test, result} ->
        %{
          run_id: run.id,
          pipeline_test_id: test.id,
          pipeline_id: test.pipeline_id,
          pipeline_version_id: Map.get(versions, to_string(test.pipeline_id)),
          request_draft_id: request_draft_id,
          outcome: result.outcome,
          detail: plain(result.detail),
          assertion_results: plain(result.assertion_results),
          observed:
            plain(result.observed && Map.drop(result.observed, [:steps, :pipeline_steps])),
          duration_us: result.duration_us,
          timings: plain(Map.get(result, :timings)),
          fingerprint: PipelineTestFingerprint.of(test)
        }
      end)

    case Ash.bulk_create(rows, PipelineTestResult, :create,
           actor: SystemActor.new(),
           tenant: tenant_id,
           return_records?: true,
           return_errors?: true,
           sorted?: true
         ) do
      %Ash.BulkResult{status: :success, records: records} ->
        {:ok, records || []}

      %Ash.BulkResult{errors: errors} ->
        Logger.error(
          "Pipeline tests: could not store results of run #{run.id}: #{inspect(errors)}"
        )

        {:error, errors}
    end
  end

  # What a result holds, as JSON stores it: atoms as text, tuples as lists.
  # A value JSON cannot hold is kept as its inspected text and logged, so
  # one odd value never loses the whole run.
  @doc false
  def plain(nil), do: nil

  def plain(term) do
    case term |> jsonable() |> Jason.encode() do
      {:ok, json} ->
        Jason.decode!(json)

      {:error, error} ->
        Logger.warning("Pipeline tests: a result could not be stored as JSON: #{inspect(error)}")
        %{"unstorable" => inspect(term, limit: 50, printable_limit: 4096)}
    end
  end

  defp jsonable(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> jsonable()
  defp jsonable(list) when is_list(list), do: Enum.map(list, &jsonable/1)
  # A struct JSON has an encoder for (a DateTime) stays; any other would
  # make `Jason.encode/1` raise rather than return an error, so it is kept
  # as its inspected text and logged.
  defp jsonable(%module{} = struct) do
    if Jason.Encoder.impl_for(struct) == Jason.Encoder.Any do
      Logger.warning("Pipeline tests: a #{inspect(module)} in a result is stored as its text")
      inspect(struct, limit: 50, printable_limit: 4096)
    else
      struct
    end
  end

  defp jsonable(%{} = map),
    do: Map.new(map, fn {key, value} -> {jsonable_key(key), jsonable(value)} end)

  defp jsonable(other), do: other

  defp jsonable_key(key) when is_binary(key) or is_atom(key), do: key
  defp jsonable_key(key), do: inspect(key)

  # A stored outcome by its text: an unknown one reads as an error rather
  # than becoming an atom.
  @outcomes Map.new(
              ~w(passed failed stopped_matching answered_by_another disabled error)a,
              &{Atom.to_string(&1), &1}
            )

  @doc """
  The latest stored result of each test of `pipeline_ids`, by test id:
  what a pipeline's badge shows (FR-040), with how long it took
  (`duration_us`, `timings` under string keys) and, of one that could not
  run, its `error_detail` (`Testing.CouldNotRun`). Runs against a request's
  draft say nothing of the pipeline and are left out; with the id of a
  draft (`Pipelines.RequestDraft`) the results are that draft's alone.
  """
  @spec latest_results([String.t()], String.t(), String.t() | nil) :: %{String.t() => map()}
  def latest_results(pipeline_ids, tenant_id, request_draft_id \\ nil)
  def latest_results([], _tenant_id, _request_draft_id), do: %{}

  def latest_results(pipeline_ids, tenant_id, request_draft_id) do
    sql = """
    SELECT DISTINCT ON (pipeline_test_id) pipeline_test_id, pipeline_id, outcome, id, inserted_at,
           pipeline_version_id, duration_us, timings, fingerprint,
           CASE WHEN outcome = 'error' THEN detail END
    FROM pipeline_test_results
    WHERE tenant_id = $1 AND pipeline_id = ANY($2)
      AND request_draft_id IS NOT DISTINCT FROM $3
    ORDER BY pipeline_test_id, id DESC
    """

    with {:ok, tenant} <- Ecto.UUID.dump(tenant_id),
         {:ok, ids} <- dump_all(pipeline_ids),
         {:ok, [draft]} <- dump_draft(request_draft_id),
         {:ok, %{rows: rows}} <- Alternera.Repo.query(sql, [tenant, ids, draft]) do
      Map.new(rows, fn [
                         test_id,
                         pipeline_id,
                         outcome,
                         id,
                         inserted_at,
                         version_id,
                         us,
                         timings,
                         fingerprint,
                         error_detail
                       ] ->
        {Ecto.UUID.cast!(test_id),
         %{
           pipeline_id: Ecto.UUID.cast!(pipeline_id),
           outcome: Map.get(@outcomes, outcome, :error),
           id: Ecto.UUID.cast!(id),
           inserted_at: inserted_at,
           pipeline_version_id: version_id && Ecto.UUID.cast!(version_id),
           duration_us: us,
           timings: timings,
           fingerprint: fingerprint,
           error_detail: error_detail
         }}
      end)
    else
      error ->
        Logger.error("Pipeline tests: could not read the latest results: #{inspect(error)}")
        %{}
    end
  end

  defp dump_draft(nil), do: {:ok, [nil]}
  defp dump_draft(id), do: dump_all([id])

  @doc """
  The enabled tests of `scope` (as `run_scope/3` takes it) whose latest
  stored result is a failure (failed, stopped matching, answered by
  another, error): the failure review's queue (FR-035), by owner and then
  as saved. Their stubs are loaded. The scope `{:tests, pipeline_id, ids}` is
  a pipeline's with those tests added: they failed in a run nothing stored.
  """
  @spec failing_tests(term(), String.t()) :: [PipelineTest.t()]
  def failing_tests(scope, tenant_id) do
    with {:ok, draft} <- scope_draft(scope, tenant_id),
         {:ok, pipelines} <- read_pipelines(tenant_id),
         owners = scope_pipeline_ids(scope, pipelines),
         {:ok, tests} <- scope_tests(owners, tenant_id, draft) do
      latest = latest_results(owners, tenant_id, draft && draft.id)

      tests
      |> Enum.filter(fn test ->
        test.enabled and
          (Map.get(latest, to_string(test.id), %{})[:outcome] in @failing or
             named?(scope, test))
      end)
      |> Enum.sort_by(
        &{to_string(&1.pipeline_id), DateTime.to_unix(&1.inserted_at, :microsecond)}
      )
    else
      {:error, _logged} -> []
    end
  end

  @doc """
  `failing_tests/2` after running and storing `scope`'s enabled tests, so
  that a review finds what fails now: a test edited, or a pipeline saved
  outside the flow, leaves a stored result that no longer says so. Above
  #{@after_save_max} enabled tests nothing runs and the stored results decide.
  """
  @spec failing_now(term(), String.t(), keyword()) :: [PipelineTest.t()]
  def failing_now(scope, tenant_id, opts \\ []) do
    run_scope(run_of(scope), tenant_id,
      trigger: :manual,
      actor: opts[:actor],
      max_tests: @after_save_max
    )

    failing_tests(scope, tenant_id)
  end

  # The named tests are the ones a flow saw fail: the pipeline's all run.
  defp run_of({:tests, pipeline_id, _ids}), do: {:pipeline, pipeline_id}
  defp run_of(scope), do: scope

  @doc """
  What Ignore this field may leave out of a test's failing expectation
  `failure` (a `TestRun` result's `detail.failed` entry): `{:header, type,
  name}` for a header, `{:body, type, path}` for each body path on which
  the expected and the actual JSON disagree (`IgnoreFields.suggest/2`),
  leaving out the paths the test or the tenant ignores already: the failure
  holds the bodies whole.
  Other failures (a status, the URL, who answered, the store writes) offer
  nothing: they are accepted, or the pipeline fixed.
  """
  @spec ignorable(PipelineTest.t(), map()) :: [tuple()]
  def ignorable(%PipelineTest{} = test, failure) do
    type = to_string(failure[:type])

    case type do
      header when header in ["request_header", "response_header"] ->
        case find_assertion(test.expectations, failure[:id]) do
          %{"header_name" => name} when is_binary(name) -> [{:header, header, name}]
          _ -> []
        end

      body when body in ["request_body", "response_body"] ->
        ignored = ignore_fields(test, test.tenant_id)

        failure[:expected]
        |> IgnoreFields.suggest(failure[:actual])
        |> Enum.reject(&(&1 in IgnoreFields.paths(ignored)))
        |> Enum.map(&{:body, body, &1})

      _ ->
        []
    end
  end

  defp named?({:tests, _pipeline_id, ids}, test), do: to_string(test.id) in ids
  defp named?(_scope, _test), do: false

  @doc """
  The pending staleness updates of `scope`'s tests (spec 067 S7, FR-045):
  each pending candidate owned by a stub of an enabled test, as
  `%{candidate, test, stub}`, by test and then oldest first. The review's
  **Review N updates** walks them.
  """
  @spec pending_updates(term(), String.t()) :: [map()]
  def pending_updates(scope, tenant_id) do
    with {:ok, pipelines} <- read_pipelines(tenant_id),
         {:ok, tests} <- scope |> scope_pipeline_ids(pipelines) |> scope_tests(tenant_id),
         tests when tests != [] <- Enum.filter(tests, & &1.enabled) do
      stubs =
        for test <- tests, stub <- List.wrap(test.stubs), into: %{}, do: {stub.id, {test, stub}}

      stubs
      |> Map.keys()
      |> pending_candidates(tenant_id)
      |> Enum.map(fn candidate ->
        {test, stub} = Map.fetch!(stubs, candidate.pipeline_test_stub_id)
        %{candidate: candidate, test: test, stub: stub}
      end)
      |> Enum.sort_by(&{to_string(&1.test.pipeline_id), &1.test.id, &1.candidate.detected_at})
    else
      _none -> []
    end
  end

  @doc """
  Says that pending staleness updates of the tenant's pipeline tests were
  settled (applied, dismissed, or swept by an ignore rule), from wherever:
  the update review, the API, an MCP tool. Pages showing the **Update**
  badges (the Pipelines page, its tree and flows) read their counts again on
  `{:pipeline_test_updates_changed}` on `"pipeline_tests:<tenant_id>"`.
  """
  @spec broadcast_updates_changed(String.t() | nil) :: :ok
  def broadcast_updates_changed(nil), do: :ok

  def broadcast_updates_changed(tenant_id) do
    case Phoenix.PubSub.broadcast(
           Alternera.PubSub,
           "pipeline_tests:#{tenant_id}",
           {:pipeline_test_updates_changed}
         ) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.warning("Pipeline tests: could not announce settled updates: #{inspect(error)}")
        :ok
    end
  end

  @doc """
  How many pending staleness updates each of `test_ids` has on its stubs:
  the **Update** badge. Tests without one are left out.
  """
  @spec update_counts([String.t()], String.t()) :: %{String.t() => pos_integer()}
  def update_counts([], _tenant_id), do: %{}

  def update_counts(test_ids, tenant_id) do
    import Ecto.Query

    Alternera.Repo.all(
      from(c in Alternera.Testing.TestUpdateCandidate,
        join: s in PipelineTestStub,
        on: s.id == c.pipeline_test_stub_id,
        where:
          c.tenant_id == type(^tenant_id, :binary_id) and
            s.pipeline_test_id in type(^test_ids, {:array, :binary_id}) and
            is_nil(c.applied_at) and is_nil(c.dismissed_at),
        group_by: s.pipeline_test_id,
        select: {s.pipeline_test_id, count(c.id)}
      )
    )
    |> Map.new()
  rescue
    error ->
      Logger.error("Pipeline tests: could not count the updates: #{Exception.message(error)}")
      %{}
  end

  defp pending_candidates([], _tenant_id), do: []

  defp pending_candidates(stub_ids, tenant_id) do
    Alternera.Testing.TestUpdateCandidate
    |> Ash.Query.filter(
      pipeline_test_stub_id in ^stub_ids and is_nil(applied_at) and is_nil(dismissed_at)
    )
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, candidates} ->
        candidates

      {:error, error} ->
        Logger.error("Pipeline tests: could not read the updates: #{inspect(error)}")
        []
    end
  end

  @doc """
  What Ignore this field offers for a stub's staleness update: each header
  the candidate's header diff names, and each JSON body path on which the
  stub's answer and `exchange`'s disagree (`IgnoreFields.suggest/2`),
  minus what the test or the tenant ignores already. A structure-only
  update (`StubDiff`) offers the key paths it found added or removed, the
  only body change it shows.
  """
  @spec update_ignorable(PipelineTest.t(), map(), map(), map()) :: [tuple()]
  def update_ignorable(%PipelineTest{} = test, candidate, stub, exchange) do
    headers =
      for name <- Map.keys(candidate.headers_diff || %{}),
          do: {:header, "response_header", String.downcase(to_string(name))}

    ignored = IgnoreFields.paths(ignore_fields(test, test.tenant_id))

    bodies =
      for path <- changed_paths(candidate, stub, exchange),
          path not in ignored,
          do: {:body, "response_body", path}

    headers ++ bodies
  end

  defp changed_paths(candidate, stub, exchange) do
    summary = candidate.diff_summary || %{}

    if StubDiff.structure?(summary),
      do: Enum.uniq((summary["paths_added"] || []) ++ (summary["paths_removed"] || [])),
      else: IgnoreFields.suggest(stub_body(stub), exchange_body(exchange))
  end

  defp stub_body(stub), do: stub.response_text_body || stub.response_binary_body

  defp exchange_body(nil), do: nil
  defp exchange_body(exchange), do: ResponseDiffer.response_body(exchange)

  defp find_assertion(nil, _id), do: nil
  defp find_assertion(_group, nil), do: nil

  defp find_assertion(group, id) do
    Enum.find(group["assertions"] || [], &(&1["id"] == id)) ||
      Enum.find_value(group["groups"] || [], &find_assertion(&1, id))
  end

  defp dump_all(ids) do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, acc} ->
      case Ecto.UUID.dump(to_string(id)) do
        {:ok, dumped} -> {:cont, {:ok, [dumped | acc]}}
        :error -> {:halt, :error}
      end
    end)
  end

  @doc """
  A test's stored results, newest first (at most `limit`), each with the
  ordinal of the owner's version it ran against ("version 13", P8) and
  when that version was saved: a test's history (FR-041). Runs against a
  request's draft are in the history of that draft's own tests only.
  """
  @spec history(PipelineTest.t(), String.t(), pos_integer()) :: [map()]
  def history(%PipelineTest{} = test, tenant_id, limit \\ 20) do
    PipelineTestResult
    |> Ash.Query.filter(pipeline_test_id == ^test.id)
    |> then(fn query ->
      if test.request_draft_id,
        do: query,
        else: Ash.Query.filter(query, is_nil(request_draft_id))
    end)
    |> Ash.Query.sort(id: :desc)
    |> Ash.Query.limit(limit)
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, results} ->
        versions = version_ordinals(test.pipeline_id, tenant_id)

        Enum.map(results, fn result ->
          {ordinal, saved_at} = Map.get(versions, result.pipeline_version_id, {nil, nil})

          %{
            id: result.id,
            outcome: result.outcome,
            run_at: result.inserted_at,
            duration_us: result.duration_us,
            pipeline_version_id: result.pipeline_version_id,
            version: ordinal,
            version_saved_at: saved_at
          }
        end)

      {:error, error} ->
        Logger.error(
          "Pipeline tests: could not read the history of #{test.id}: #{inspect(error)}"
        )

        []
    end
  end

  defp version_ordinals(pipeline_id, tenant_id) do
    Pipeline.Version
    |> Ash.Query.filter(version_source_id == ^pipeline_id)
    |> Ash.Query.sort(version_inserted_at: :asc, id: :asc)
    |> Ash.Query.select([:id, :version_inserted_at])
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, versions} ->
        versions
        |> Enum.with_index(1)
        |> Map.new(fn {version, n} -> {version.id, {n, version.version_inserted_at}} end)

      {:error, error} ->
        Logger.error(
          "Pipeline tests: could not read the versions of #{pipeline_id}: #{inspect(error)}"
        )

        %{}
    end
  end
end
