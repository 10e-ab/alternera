defmodule AlterneraProxy.Testing.Review do
  @moduledoc """
  The guarded writes of the test review: the update review (pending
  `TestUpdateCandidate` rows against a mock) and the failure review (a failing
  test's assertions). The Tests page and the MCP review tools both call this
  module, so the guards exist once and nothing here needs a socket.

  Every function takes `opts` with `actor:` and `tenant:` (the tenant id), and
  optionally `context:` for the writes (a page's `:change_origin`) and
  `origin:`, a term naming the view that decided (the review session's client
  id), copied into the `{:review_decided, event}` it broadcasts.

  ## The guards

    * A candidate settles once. `settle_candidate/3` is the only way the
      review stamps one; the UPDATE itself only matches a still-pending row
      (`Testing.Changes.SettleOnce`), so the loser of a race gets
      `{:error, {:already_settled, fresh_candidate}}`.
    * `write_test/3` copies values taken from an exchange into a test and
      carries `expected_updated_at` of the test the caller looked at; if the
      test moved since, the caller gets `{:error, {:stale, fresh_test, by}}`
      and nothing is written.
    * `edit_test/3` is for edits that merge (assertions, ignore rules): it
      reads the fresh test, builds the edit from it and writes with that read's
      `updated_at`, retrying from a new read when somebody wrote in between.

  Every successful write calls `notify/2`.

  ## Pipeline tests (spec 067)

  `accept_pipeline_result/3` and `ignore_pipeline_field/4` are the failure
  review's verdicts on a `PipelineTest`. There is no execution to accept
  from: the reviewer is shown a run on the saved pipelines, and its result
  is what is accepted. Both write with the `expected_updated_at` of the test
  the reviewer looked at (accept also refuses a run of a pipeline version
  that is no longer the latest, `{:error, :pipeline_changed}`), broadcast `"pipeline_failure:<id>"`, and then run
  and store the owner's tests, so the Pipelines page's badges follow.
  """

  require Logger
  require Ash.Query

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Changes.Meta
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.TestRun.Compare
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Proxy.TrafficQuery
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.Testing.AssertionHelpers
  alias AlterneraProxy.Testing.Assertions.IgnoreFields
  alias AlterneraProxy.Testing.CandidateSweeper
  alias AlterneraProxy.Testing.DismissedChanges
  alias AlterneraProxy.Testing.Errors.StaleTest
  alias AlterneraProxy.Testing.IgnoreRuleMatcher
  alias AlterneraProxy.Testing.PipelineTest
  alias AlterneraProxy.Testing.PipelineTestFromExchange
  alias AlterneraProxy.Testing.PipelineTests
  alias AlterneraProxy.Testing.PipelineTestStub
  alias AlterneraProxy.Testing.Review.Assertions
  alias AlterneraProxy.Testing.StalenessOwner
  alias AlterneraProxy.Testing.StubView
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestExecution
  alias AlterneraProxy.Testing.TestUpdateCandidate
  alias Ash.Resource.Info, as: ResourceInfo

  @max_attempts 3
  @reviewed "Ignored from pipeline test review"
  @drift_comparisons ["body_drift", "status_only"]

  @type opts :: keyword()

  # ---------------------------------------------------------------------------
  # Who / notify
  # ---------------------------------------------------------------------------

  @doc """
  The name a review decision is shown under. An agent is named after its API
  key, the assistant's conversation key reads "Assistant for <person>", a
  person is shown by name, else email, else "someone". The rule is
  `Changes.Meta.actor_name/1`'s, so the review log and the lists' change
  marks name an actor the same way.
  """
  @spec actor_name(term()) :: String.t()
  def actor_name(actor), do: Meta.actor_name(actor) || "someone"

  @doc """
  Tells everybody on the tenant's tests topic that a verdict was made:
  `{:review_decided, event}` on `"tenant:<tenant_id>:tests"`. `event` is
  `%{test_id, item, verdict, by, origin, at}`; `item` is `"candidate:<id>"`,
  `"failure:<test_id>"` for a mock's failure or `"pipeline_failure:<id>"`
  for a pipeline test's. `origin` is the caller's `origin:` option, `nil`
  without one: a view tells its own verdicts from those of the same person in
  another tab by it, since `by` is only a name.
  """
  @spec notify(String.t() | nil, map()) :: :ok
  def notify(nil, event) do
    Logger.warning("[Testing.Review] Not notifying, no tenant: #{inspect(event)}")
    :ok
  end

  def notify(tenant_id, event) when is_map(event) do
    event = Map.put_new(event, :at, DateTime.utc_now())

    case Phoenix.PubSub.broadcast(
           AlterneraProxy.PubSub,
           "tenant:#{tenant_id}:tests",
           {:review_decided, event}
         ) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.warning(
          "[Testing.Review] Failed to broadcast #{inspect(event)}: #{inspect(error)}"
        )

        :ok
    end
  end

  defp decided(test_id, item, verdict, opts) do
    if Keyword.get(opts, :notify, true) do
      notify(tenant(opts), %{
        test_id: to_string(test_id),
        item: item,
        verdict: verdict,
        by: actor_name(opts[:actor]),
        origin: opts[:origin],
        at: DateTime.utc_now()
      })
    end

    :ok
  end

  defp tenant(opts), do: Keyword.get(opts, :tenant)

  defp item_for(test_id, opts) do
    case opts[:candidate_id] do
      nil -> "failure:#{test_id}"
      candidate_id -> "candidate:#{candidate_id}"
    end
  end

  # `context` carries a caller's `:change_origin` to the write, so the Tests
  # list a review was made from does not mark its own change (`Changes.Meta`).
  defp ash_opts(opts), do: Keyword.take(opts, [:actor, :tenant, :context])

  # ---------------------------------------------------------------------------
  # Errors
  # ---------------------------------------------------------------------------

  @doc "True when `error` is Ash's answer to an UPDATE that matched no row."
  @spec stale_record?(term()) :: boolean()
  def stale_record?(%Ash.Error.Changes.StaleRecord{}), do: true

  def stale_record?(%{errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &match?(%Ash.Error.Changes.StaleRecord{}, &1))

  def stale_record?(_error), do: false

  defp stale_test_error(%StaleTest{} = error), do: error

  defp stale_test_error(%{errors: errors}) when is_list(errors),
    do: Enum.find(errors, &match?(%StaleTest{}, &1))

  defp stale_test_error(_error), do: nil

  # ---------------------------------------------------------------------------
  # Candidates settle once
  # ---------------------------------------------------------------------------

  @doc """
  Settles a pending candidate as `:applied` or `{:dismissed, reason}`, once.

  A candidate somebody else settled first answers
  `{:error, {:already_settled, fresh_candidate}}` (re-read, so the caller can
  show when). On success the test's `update_available` flag is refreshed and
  `notify/2` called.
  """
  @spec settle_candidate(struct(), :applied | {:dismissed, String.t()}, opts()) ::
          {:ok, struct()} | {:error, {:already_settled, struct()}} | {:error, term()}
  def settle_candidate(candidate, verdict, opts) do
    result =
      case verdict do
        :applied ->
          TestUpdateCandidate.apply_update(candidate, ash_opts(opts))

        {:dismissed, reason} ->
          TestUpdateCandidate.dismiss_update(
            candidate,
            %{dismissed_reason: reason},
            ash_opts(opts)
          )
      end

    case result do
      {:ok, settled} ->
        refresh_owner_flag(settled, opts)
        announce_stub_settled(settled, opts)

        decided(
          candidate_test_id(settled, opts),
          "candidate:#{settled.id}",
          if(verdict == :applied, do: :applied, else: :dismissed),
          opts
        )

        {:ok, settled}

      {:error, error} ->
        settle_failed(candidate, error, opts)
    end
  end

  defp settle_failed(candidate, error, opts) do
    if stale_record?(error) do
      case Ash.get(TestUpdateCandidate, candidate.id, ash_opts(opts)) do
        {:ok, %{} = fresh} ->
          if pending?(fresh) do
            Logger.error(
              "[Testing.Review] Settling candidate #{candidate.id} matched no row " <>
                "but it is still pending: #{inspect(error)}"
            )

            {:error, error}
          else
            Logger.warning(
              "[Testing.Review] Candidate #{candidate.id} was already settled by someone else"
            )

            {:error, {:already_settled, fresh}}
          end

        other ->
          Logger.error(
            "[Testing.Review] Candidate #{candidate.id} could not be re-read after a lost " <>
              "settle: #{inspect(other)}"
          )

          {:error, :not_found}
      end
    else
      Logger.error(
        "[Testing.Review] Failed to settle candidate #{candidate.id}: #{inspect(error)}"
      )

      {:error, error}
    end
  end

  @doc "True while neither `applied_at` nor `dismissed_at` is set."
  @spec pending?(struct() | nil) :: boolean()
  def pending?(nil), do: false
  def pending?(candidate), do: is_nil(candidate.applied_at) and is_nil(candidate.dismissed_at)

  # A candidate's owner is a mock or, for a pipeline test (spec 067 S7), a
  # stub: its flag is the stub's.
  defp refresh_owner_flag(%{test_id: test_id}, opts) when is_binary(test_id),
    do: refresh_update_available(test_id, opts)

  defp refresh_owner_flag(%{pipeline_test_stub_id: stub_id}, opts) when is_binary(stub_id) do
    with {:ok, view} <- stub_view(stub_id, opts),
         do: CandidateSweeper.refresh_update_available(view, tenant(opts))
  end

  # A pipeline test's update settled: the Pipelines page's badges (followed
  # on `"pipeline_tests:<tenant>"`, not on the mocks' topic `decided/4`
  # uses) are read again, wherever the verdict came from.
  defp announce_stub_settled(%{pipeline_test_stub_id: stub_id}, opts) when is_binary(stub_id),
    do: PipelineTests.broadcast_updates_changed(tenant(opts))

  defp announce_stub_settled(_mock_candidate, _opts), do: :ok

  # The test a decision on `candidate` is about: the mock, or the pipeline
  # test that owns the stub.
  defp candidate_test_id(%{test_id: test_id}, _opts) when is_binary(test_id), do: test_id

  defp candidate_test_id(%{pipeline_test_stub_id: stub_id}, opts) do
    case stub_view(stub_id, opts) do
      {:ok, view} -> view.pipeline_test_id
      {:error, _logged} -> nil
    end
  end

  defp stub_view(stub_id, opts) do
    StalenessOwner.reload(%StubView{id: stub_id}, tenant(opts))
  end

  @doc """
  Sets the test's `update_available` flag from whether it still has a pending
  candidate. Returns what `Test.record_staleness_state/3` returns.
  """
  def refresh_update_available(test_id, opts) do
    import Ecto.Query

    tenant_id = tenant(opts)

    has_pending =
      AlterneraProxy.Repo.exists?(
        from(c in TestUpdateCandidate,
          where:
            c.test_id == ^test_id and
              c.tenant_id == ^tenant_id and
              is_nil(c.applied_at) and
              is_nil(c.dismissed_at)
        )
      )

    case Ash.get(Test, test_id, ash_opts(opts)) do
      {:ok, test} ->
        Test.record_staleness_state(test, %{update_available: has_pending}, ash_opts(opts))

      {:error, error} ->
        Logger.error("Failed to get test #{test_id} for flag update: #{inspect(error)}")
        {:error, error}
    end
  end

  # ---------------------------------------------------------------------------
  # Guarded test writes
  # ---------------------------------------------------------------------------

  @doc """
  Writes `attrs` to `base_test` (the test the caller looked at) with
  `expected_updated_at: base_test.updated_at`.

  A test that moved since answers `{:error, {:stale, fresh_test, by}}`.
  Options: `verdict:` (default `:test_updated`) and `candidate_id:` shape the
  notification; `notify: false` suppresses it.
  """
  @spec write_test(struct(), map(), opts()) ::
          {:ok, struct()} | {:error, {:stale, struct(), String.t()}} | {:error, term()}
  def write_test(base_test, attrs, opts), do: write_test(base_test, attrs, opts, false)

  defp write_test(base_test, attrs, opts, bookkeeping_retried?) do
    case Test.update(
           base_test,
           Map.put(attrs, :expected_updated_at, base_test.updated_at),
           ash_opts(opts)
         ) do
      {:ok, updated} ->
        decided(
          updated.id,
          item_for(updated.id, opts),
          Keyword.get(opts, :verdict, :test_updated),
          opts
        )

        {:ok, updated}

      {:error, error} ->
        case stale_test_error(error) do
          %StaleTest{by: by} ->
            stale_write(base_test, attrs, opts, by, bookkeeping_retried?)

          nil ->
            Logger.error(
              "[Testing.Review] Failed to write test #{base_test.id}: #{inspect(error)}"
            )

            {:error, error}
        end
    end
  end

  # `updated_at` also moves for bookkeeping nobody reviews: the staleness
  # flag refreshed after a settle or a sweep, a staleness check. A test whose
  # content is what the caller looked at is not a conflict, so the write is
  # made once more against it.
  defp stale_write(base_test, attrs, opts, by, bookkeeping_retried?) do
    with {:ok, fresh} <- get_test(base_test.id, opts) do
      if not bookkeeping_retried? and same_content?(base_test, fresh) do
        Logger.info(
          "[Testing.Review] Test #{base_test.id} only had bookkeeping written since it was " <>
            "read, writing against the current row"
        )

        write_test(fresh, attrs, opts, true)
      else
        Logger.warning(
          "[Testing.Review] Test #{base_test.id} changed (by #{by}) after it was read, " <>
            "write refused"
        )

        {:error, {:stale, fresh, by}}
      end
    end
  end

  @bookkeeping [
    :updated_at,
    :inserted_at,
    :update_available,
    :last_staleness_check_at,
    :last_executed_at,
    :last_execution_status
  ]

  defp same_content?(a, b) do
    fields =
      Test
      |> ResourceInfo.attributes()
      |> Enum.map(& &1.name)
      |> Kernel.--(@bookkeeping)

    Map.take(a, fields) == Map.take(b, fields)
  end

  @doc """
  Read-modify-write of a mergeable edit. `fun` gets the FRESH test and returns
  `{:ok, attrs}`, `:unchanged` (nothing written, `{:ok, fresh_test}`) or
  `{:error, reason}`. A write that finds the test moved is retried from a new
  read, three attempts in all, then `{:error, :busy}`.
  """
  @spec edit_test(String.t(), (struct() -> {:ok, map()} | :unchanged | {:error, term()}), opts()) ::
          {:ok, struct()} | {:error, term()}
  def edit_test(test_id, fun, opts), do: edit_test(test_id, fun, opts, 1)

  defp edit_test(test_id, fun, opts, attempt) do
    with {:ok, test} <- get_test(test_id, opts) do
      case fun.(test) do
        :unchanged ->
          {:ok, test}

        {:error, reason} ->
          Logger.warning("[Testing.Review] Edit of test #{test_id} refused: #{inspect(reason)}")
          {:error, reason}

        {:ok, attrs} ->
          case write_test(test, attrs, opts) do
            {:ok, _} = ok ->
              ok

            {:error, {:stale, _fresh, by}} when attempt < @max_attempts ->
              Logger.info(
                "[Testing.Review] Test #{test_id} changed by #{by} during an edit, " <>
                  "retrying (attempt #{attempt + 1})"
              )

              edit_test(test_id, fun, opts, attempt + 1)

            {:error, {:stale, _fresh, by}} ->
              Logger.error(
                "[Testing.Review] Test #{test_id} kept changing (last by #{by}), giving up " <>
                  "after #{@max_attempts} attempts"
              )

              {:error, :busy}

            {:error, _} = error ->
              error
          end
      end
    end
  end

  defp get_test(test_id, opts) do
    case Ash.get(Test, test_id, ash_opts(opts)) do
      {:ok, %Test{} = test} ->
        {:ok, test}

      {:ok, nil} ->
        Logger.error("[Testing.Review] Test #{test_id} not found")
        {:error, :not_found}

      {:error, error} ->
        Logger.error("[Testing.Review] Failed to load test #{test_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  # ---------------------------------------------------------------------------
  # Attribute sets copied from an exchange
  # ---------------------------------------------------------------------------

  @doc """
  The attributes a verdict copies onto the test.

    * `:all` - status, headers and body of `exchange`
    * `:body` - body, content type and size
    * `:headers` - the headers (`skip_headers` names stay as they are, the
      rest of the candidate's header diff is applied); needs the candidate
    * `:status` - the status code (`exchange.status_code`)
  """
  @spec attrs_for(:all | :body | :headers | :status, struct(), term(), term(), term()) :: map()
  def attrs_for(part, exchange, test \\ nil, candidate \\ nil, skip_headers \\ [])

  def attrs_for(:all, exchange, _test, _candidate, _skip) do
    %{
      status_code: exchange.status_code,
      response_headers: exchange.response_headers,
      response_text_body: exchange.response_text_body,
      response_binary_body: exchange.response_binary_body,
      response_content_type: exchange.response_content_type,
      response_body_size: exchange.response_body_size,
      last_updated_from_exchange_id: exchange.id
    }
  end

  def attrs_for(:body, exchange, _test, _candidate, _skip) do
    %{
      response_text_body: exchange.response_text_body,
      response_binary_body: exchange.response_binary_body,
      response_content_type: exchange.response_content_type,
      response_body_size: exchange.response_body_size,
      last_updated_from_exchange_id: exchange.id
    }
  end

  def attrs_for(:headers, exchange, test, candidate, skip_headers) do
    %{
      response_headers: build_new_headers(test, exchange, candidate, skip_headers),
      last_updated_from_exchange_id: exchange.id
    }
  end

  def attrs_for(:status, exchange, _test, _candidate, _skip),
    do: status_attrs(exchange.status_code)

  @doc "The attributes of a status-only verdict."
  def status_attrs(status_code), do: %{status_code: status_code}

  @doc """
  The attributes of a drift sample: body, status and content type only. Response
  headers are left alone, a drift sample answers a different request.
  `Testing.Test` re-spills an over-threshold body to its own file, so the
  nil-ing here only takes effect for a body that stays inline.
  """
  def drift_sample_attrs(exchange, body) when is_binary(body) do
    %{
      status_code: exchange.status_code,
      response_text_body: body,
      response_binary_body: nil,
      response_body_file_path: nil,
      response_body_size: byte_size(body),
      response_content_type: exchange.response_content_type,
      last_updated_from_exchange_id: exchange.id
    }
  end

  @doc "The headers the test gets from the exchange, leaving `skip_headers` alone."
  def build_new_headers(test, exchange, candidate, skip_headers) do
    skipped = MapSet.new(skip_headers || [])

    if MapSet.size(skipped) == 0 do
      exchange.response_headers
    else
      Enum.reduce(
        candidate.headers_diff || %{},
        test.response_headers || %{},
        fn {header_name, change}, acc ->
          if MapSet.member?(skipped, header_name),
            do: acc,
            else: apply_header_change(acc, header_name, change)
        end
      )
    end
  end

  defp apply_header_change(headers, header_name, change) do
    case Map.get(change, "change") || Map.get(change, :change) do
      "added" ->
        Map.put(headers, header_name, Map.get(change, "value") || Map.get(change, :value))

      "changed" ->
        Map.put(headers, header_name, Map.get(change, "new") || Map.get(change, :new))

      "removed" ->
        Map.delete(headers, header_name)

      _ ->
        headers
    end
  end

  # ---------------------------------------------------------------------------
  # Verdicts (no socket)
  # ---------------------------------------------------------------------------

  @doc """
  Takes `part` (`:all | :body | :headers | :status`) of the candidate's exchange
  into the mock.

  Options: `base:` the test the caller looked at (default: a fresh read),
  `skip_headers:` header names to leave alone (`:headers`). `:all` also settles
  the candidate as applied; the partial parts leave it pending. Refused with
  `{:error, :not_licensed}` without the staleness feature, with
  `{:error, {:already_settled, candidate}}` for a settled candidate, and for
  `:all` on a drift finding or a status-only comparison with
  `{:error, {:not_allowed, message}}`.

  Returns `{:ok, %{test: test, candidate: candidate}}`.
  """
  @spec accept_candidate(String.t(), :all | :body | :headers | :status, opts()) ::
          {:ok, %{test: struct(), candidate: struct()}} | {:error, term()}
  def accept_candidate(candidate_id, part, opts) when part in [:all, :body, :headers, :status] do
    with :ok <- licensed(opts, "accept_candidate #{part} #{candidate_id}"),
         {:ok, candidate} <- pending_candidate(candidate_id, opts),
         :ok <- allowed_part(part, candidate),
         {:ok, exchange} <- get_exchange(candidate, opts),
         {:ok, base} <- base_test(candidate, opts) do
      attrs =
        attrs_for(part, exchange, base, candidate, Keyword.get(opts, :skip_headers, []))

      write_opts =
        opts
        |> Keyword.put(:candidate_id, candidate.id)
        |> Keyword.put(:verdict, accepted_verdict(part))
        |> Keyword.put(:notify, part != :all)

      with {:ok, updated} <- write_test(base, attrs, write_opts) do
        finish_accept(part, candidate, updated, opts)
      end
    end
  end

  defp finish_accept(:all, candidate, updated, opts) do
    case settle_candidate(candidate, :applied, opts) do
      {:ok, settled} -> {:ok, %{test: updated, candidate: settled}}
      {:error, _} = error -> error
    end
  end

  defp finish_accept(_part, candidate, updated, _opts),
    do: {:ok, %{test: updated, candidate: candidate}}

  defp accepted_verdict(:all), do: :applied
  defp accepted_verdict(:body), do: :accepted_body
  defp accepted_verdict(:headers), do: :accepted_headers
  defp accepted_verdict(:status), do: :accepted_status

  defp allowed_part(:all, candidate) do
    if drift_finding?(candidate) do
      message =
        "Update mock with all changes is not available for a drift finding or a " <>
          "status-only comparison: accept the body, headers or status separately, or " <>
          "take the drift sample"

      Logger.warning("[Testing.Review] Refused :all for candidate #{candidate.id}: #{message}")
      {:error, {:not_allowed, message}}
    else
      :ok
    end
  end

  defp allowed_part(_part, _candidate), do: :ok

  @doc "True for a drift finding or a status-only comparison."
  def drift_finding?(candidate),
    do: Map.get(candidate.diff_summary || %{}, "comparison") in @drift_comparisons

  @doc "Dismisses a pending candidate. Returns `{:ok, candidate}`."
  @spec dismiss_candidate(String.t(), String.t(), opts()) :: {:ok, struct()} | {:error, term()}
  def dismiss_candidate(candidate_id, reason \\ "User dismissed", opts) do
    with :ok <- licensed(opts, "dismiss_candidate #{candidate_id}"),
         {:ok, candidate} <- pending_candidate(candidate_id, opts) do
      settle_candidate(candidate, {:dismissed, reason}, opts)
    end
  end

  @doc """
  The test's dismissals that can be taken back: dismissed by a person (not by
  the ignore-rule sweeper) against the mock as it is now — a dismissal made
  before the mock was edited hides nothing. A candidate from before
  fingerprints has no mock to compare, so it hides nothing either, but it is
  listed all the same: this is the only way back to it. Newest first.
  """
  @spec dismissed_candidates(String.t(), opts()) :: {:ok, [struct()]} | {:error, term()}
  def dismissed_candidates(test_id, opts) do
    swept = CandidateSweeper.covered_reasons()

    tenant_id = tenant(opts)

    # Everything is filtered in the query, before the limit, so dismissals
    # against earlier versions of the mock cannot push a current one out. The
    # tenant is filtered here too, as `DismissedChanges.load/3` does, rather
    # than only through Ash's multitenancy.
    with {:ok, test} <- Ash.get(Test, test_id, ash_opts(opts)),
         digest = DismissedChanges.mock_digest(test),
         {:ok, candidates} <-
           TestUpdateCandidate
           |> Ash.Query.filter(
             tenant_id == ^tenant_id and test_id == ^test_id and not is_nil(dismissed_at) and
               is_nil(applied_at) and
               (is_nil(dismissed_reason) or dismissed_reason not in ^swept) and
               fragment(
                 "(? -> 'fingerprint' ->> 'mock') = ? OR ? -> 'fingerprint' IS NULL",
                 diff_summary,
                 ^digest,
                 diff_summary
               )
           )
           |> Ash.Query.sort(dismissed_at: :desc)
           |> Ash.Query.limit(DismissedChanges.load_limit())
           |> Ash.read(ash_opts(opts)) do
      {:ok, candidates}
    else
      {:error, error} ->
        Logger.error(
          "[Testing.Review] Failed to list dismissed candidates of test #{test_id}: " <>
            inspect(error)
        )

        {:error, error}
    end
  end

  @doc """
  What an API caller is told about a dismissed candidate: what kind of change
  it is and which parts of the response it touches, when and why it was
  dismissed. No recorded value, so it needs no masking (the MCP tools and the
  JSON:API share it).
  """
  @spec dismissed_view(struct()) :: map()
  def dismissed_view(candidate) do
    summary = candidate.diff_summary || %{}

    %{
      id: candidate.id,
      test_id: candidate.test_id,
      comparison:
        case summary["comparison"] do
          comparison when comparison in @drift_comparisons -> comparison
          _ -> "update"
        end,
      changes:
        [
          if(present?(candidate.response_diff), do: "body"),
          if(candidate.headers_diff not in [nil, %{}], do: "headers"),
          if(candidate.status_code_changed, do: "status")
        ]
        |> Enum.reject(&is_nil/1),
      detected_at: candidate.detected_at,
      dismissed_at: candidate.dismissed_at,
      dismissed_reason: candidate.dismissed_reason
    }
  end

  defp present?(text), do: is_binary(text) and String.trim(text) != ""

  @doc """
  Takes a dismissal back: the candidate is pending again and the change it
  shows is offered by later checks. A candidate that is not dismissed (never
  was, or somebody restored it first) answers `{:error, :not_dismissed}`; one
  that ignore rules dismissed, or a pipeline test's structure-only
  comparison (`CandidateSweeper.covered_reasons/0`), answers `{:error,
  :covered_by_rules}`, since the sweeper would dismiss it again on the
  next check.
  """
  @spec restore_candidate(String.t(), opts()) :: {:ok, struct()} | {:error, term()}
  def restore_candidate(candidate_id, opts) do
    with :ok <- licensed(opts, "restore_candidate #{candidate_id}"),
         {:ok, candidate} <- fetch_candidate(candidate_id, opts),
         :ok <- not_covered_by_rules(candidate),
         {:ok, restored} <- restore_dismissed(candidate, opts) do
      refresh_owner_flag(restored, opts)
      decided(candidate_test_id(restored, opts), "candidate:#{restored.id}", :restored, opts)
      {:ok, restored}
    end
  end

  # The sweeper dismissed it because ignore rules cover its whole change, or
  # because the stub's test compares structure only and it holds no change
  # of structure, and would dismiss it again on the next check: a restore
  # that silently undoes itself. `dismissed_candidates/2` never lists these;
  # the rule, or the test's comparison, is what to change. Both answer
  # `:covered_by_rules`.
  defp not_covered_by_rules(candidate) do
    if candidate.dismissed_reason in CandidateSweeper.covered_reasons() do
      # The reason names which covered it: ignore rules or the test's
      # structure-only comparison.
      Logger.warning(
        "[Testing.Review] Candidate #{candidate.id} was dismissed as " <>
          "#{inspect(candidate.dismissed_reason)}, which would dismiss it again; " <>
          "not restoring it"
      )

      {:error, :covered_by_rules}
    else
      :ok
    end
  end

  defp fetch_candidate(candidate_id, opts) do
    case Ash.get(TestUpdateCandidate, candidate_id, ash_opts(opts)) do
      {:ok, %{} = candidate} ->
        {:ok, candidate}

      {:error, error} ->
        Logger.error(
          "[Testing.Review] Failed to load candidate #{candidate_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp restore_dismissed(candidate, opts) do
    case TestUpdateCandidate.restore_dismissed(candidate, ash_opts(opts)) do
      {:ok, restored} ->
        {:ok, restored}

      {:error, error} ->
        if stale_record?(error) do
          Logger.warning(
            "[Testing.Review] Candidate #{candidate.id} is not dismissed; nothing to restore"
          )

          {:error, :not_dismissed}
        else
          Logger.error(
            "[Testing.Review] Failed to restore candidate #{candidate.id}: #{inspect(error)}"
          )

          {:error, error}
        end
    end
  end

  @doc "Settles a pending candidate as applied, after partial accepts."
  @spec mark_applied(String.t(), opts()) :: {:ok, struct()} | {:error, term()}
  def mark_applied(candidate_id, opts) do
    with :ok <- licensed(opts, "mark_applied #{candidate_id}"),
         {:ok, candidate} <- pending_candidate(candidate_id, opts) do
      settle_candidate(candidate, :applied, opts)
    end
  end

  defp licensed(opts, context) do
    if Licensing.feature_enabled?(:test_staleness) do
      :ok
    else
      Logger.warning(
        "[Testing.Review] #{context} blocked: :test_staleness feature not licensed " <>
          "(tenant #{tenant(opts)})"
      )

      {:error, :not_licensed}
    end
  end

  defp pending_candidate(candidate_id, opts) do
    case Ash.get(TestUpdateCandidate, candidate_id, ash_opts(opts)) do
      {:ok, %{} = candidate} ->
        if pending?(candidate) do
          {:ok, candidate}
        else
          Logger.warning("[Testing.Review] Candidate #{candidate_id} is already settled")
          {:error, {:already_settled, candidate}}
        end

      {:ok, nil} ->
        Logger.error("[Testing.Review] Candidate #{candidate_id} not found")
        {:error, :not_found}

      {:error, error} ->
        Logger.error(
          "[Testing.Review] Failed to load candidate #{candidate_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp get_exchange(candidate, opts) do
    case Ash.get(HttpExchange, candidate.exchange_id, ash_opts(opts)) do
      {:ok, %{} = exchange} ->
        {:ok, exchange}

      {:ok, nil} ->
        Logger.error("[Testing.Review] Exchange #{candidate.exchange_id} not found")
        {:error, :exchange_not_found}

      {:error, error} ->
        Logger.error(
          "[Testing.Review] Failed to load exchange #{candidate.exchange_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp base_test(candidate, opts) do
    case Keyword.get(opts, :base) do
      %Test{id: id} = base when id == candidate.test_id -> {:ok, base}
      _ -> get_test(candidate.test_id, opts)
    end
  end

  # ---------------------------------------------------------------------------
  # Assertions (failure review)
  # ---------------------------------------------------------------------------

  @doc """
  Accepts the actual values of a failed execution into the test's assertions
  (the value, or the opposite operator for an emptiness check). `assertion_ids`
  is a list or `:all`. The edit is applied to the fresh test, so another
  writer's assertion edits survive.

  Returns `{:ok, %{test: test, accepted: [assertion_id]}}`.
  """
  @spec accept_assertions(String.t(), String.t(), [String.t()] | :all, opts()) ::
          {:ok, %{test: struct(), accepted: [String.t()]}} | {:error, term()}
  def accept_assertions(test_id, execution_id, assertion_ids, opts) do
    with {:ok, execution} <- get_execution(test_id, execution_id, opts) do
      pairs =
        case assertion_ids do
          :all ->
            Assertions.acceptable(execution)

          ids when is_list(ids) ->
            Enum.filter(Assertions.acceptable(execution), fn {id, _} -> id in ids end)
        end

      accept_assertion_pairs(test_id, pairs, opts)
    end
  end

  @doc """
  Applies `pairs` (as `Review.Assertions.acceptable/1` returns them) to the
  fresh test in one write.
  """
  def accept_assertion_pairs(test_id, [], _opts) do
    Logger.info("[Testing.Review] Nothing to accept on test #{test_id}")
    {:error, :nothing_to_accept}
  end

  def accept_assertion_pairs(test_id, pairs, opts) do
    ids = Enum.map(pairs, fn {id, _edit} -> id end)

    result =
      edit_assertions(
        test_id,
        fn assertions ->
          Enum.reduce(pairs, assertions, fn {id, edit}, acc ->
            Assertions.apply_edit(acc, id, edit)
          end)
        end,
        Keyword.put(opts, :verdict, :accepted_assertions)
      )

    with {:ok, test} <- result, do: {:ok, %{test: test, accepted: ids}}
  end

  @doc """
  Rebuilds the fresh test's assertions with `fun` (assertions in, assertions
  out) and writes them. `fun` returning the list unchanged answers
  `{:error, :assertion_not_found}`. Options as for `edit_test/3`; `verdict:`
  defaults to `:accepted_assertions`.
  """
  @spec edit_assertions(String.t(), ([map()] -> [map()]), opts()) ::
          {:ok, struct()} | {:error, term()}
  def edit_assertions(test_id, fun, opts) do
    opts = Keyword.put_new(opts, :verdict, :accepted_assertions)

    edit_test(
      test_id,
      fn test ->
        current = test.assertions || %{}
        updated = fun.(current)

        if updated == current,
          do: {:error, :assertion_not_found},
          else: {:ok, %{assertions: updated}}
      end,
      opts
    )
  end

  defp get_execution(test_id, execution_id, opts) do
    query =
      TestExecution
      |> TrafficQuery.all_history("one execution of a test, for accepting its assertions")
      |> Ash.Query.filter(id == ^execution_id and test_id == ^test_id)
      |> Ash.Query.load([:test_name, :test_type])

    case Ash.read_one(query, ash_opts(opts)) do
      {:ok, %{} = execution} ->
        {:ok, execution}

      {:ok, nil} ->
        Logger.error("[Testing.Review] Execution #{execution_id} of test #{test_id} not found")
        {:error, :not_found}

      {:error, error} ->
        Logger.error(
          "[Testing.Review] Failed to load execution #{execution_id} of test #{test_id}: " <>
            "#{inspect(error)}"
        )

        {:error, error}
    end
  end

  # ---------------------------------------------------------------------------
  # Test-scoped ignore rules
  # ---------------------------------------------------------------------------

  @doc """
  Adds `rule` to the fresh test's ignore rules of `section` (`"body"`,
  `"headers"` or `"status_code"`). Returns `{:ok, test}`.
  """
  def add_ignore_rule(test_id, section, rule, opts) do
    edit_rules(test_id, opts, &IgnoreRuleMatcher.add_ignore_rule(&1, section, rule))
  end

  @doc "Removes the rule `identifier` of `section` from the fresh test."
  def remove_ignore_rule(test_id, section, identifier, opts) do
    edit_rules(test_id, opts, &IgnoreRuleMatcher.remove_ignore_rule(&1, section, identifier))
  end

  @doc "Ignores one header by name on the test."
  def ignore_header(test_id, header_name, opts),
    do: add_ignore_rule(test_id, "headers", %{"name" => header_name}, opts)

  @doc """
  Ignores header differences on the test: `"all"` (default) or
  `"value_changes"`.
  """
  def ignore_header_diff(test_id, ignore_type, opts) do
    rule =
      case ignore_type do
        "value_changes" -> %{"ignore_value_changes" => true}
        _ -> %{"ignore_all" => true}
      end

    add_ignore_rule(test_id, "headers", rule, opts)
  end

  @doc "Ignores status code changes on the test."
  def ignore_status_code_diff(test_id, opts),
    do: add_ignore_rule(test_id, "status_code", %{"ignore_changes" => true}, opts)

  @doc "Makes `codes` the status codes the test treats as the same outcome."
  def allow_status_codes(test_id, codes, opts) when is_list(codes),
    do: add_ignore_rule(test_id, "status_code", %{"set_allowed_status_codes" => codes}, opts)

  @doc "Adds `codes` to the status codes the (fresh) test already allows."
  def add_allowed_status_codes(test_id, codes, opts) when is_list(codes) do
    edit_rules(test_id, opts, fn test ->
      allowed =
        (test.ignored_diff_patterns || %{})
        |> Map.get("status_code", %{})
        |> Map.get("allowed_status_codes", [])

      IgnoreRuleMatcher.add_ignore_rule(test, "status_code", %{
        "set_allowed_status_codes" => Enum.uniq(allowed ++ codes)
      })
    end)
  end

  @doc """
  Toggles a body ignore rule on the fresh test: `rule_key` is one of
  `"ignore_all"`, `"ignore_value_changes"`, `"ignore_structural_changes"`,
  `"ignore_array_length_changes"`, `"ignore_whitespace"`.
  """
  def toggle_body_ignore(test_id, rule_key, opts) do
    edit_rules(test_id, opts, fn test ->
      body_rules = get_in(test.ignored_diff_patterns || %{}, ["body"]) || %{}

      if body_rules[rule_key] == true,
        do: IgnoreRuleMatcher.remove_ignore_rule(test, "body", rule_key),
        else: IgnoreRuleMatcher.add_ignore_rule(test, "body", %{rule_key => true})
    end)
  end

  @doc """
  Ignores a body path on the test. The rule shape follows the fresh test's
  response content type (JSON path, XML element path, `line:N` or a text
  regex, see `build_body_rule/2`). An invalid regex answers
  `{:error, {:invalid_rule, message}}`.
  """
  def ignore_body_path(test_id, path, opts) do
    path = String.trim(path)

    if path == "" do
      {:error, {:invalid_rule, "Path cannot be empty"}}
    else
      edit_test(
        test_id,
        fn test ->
          rule = build_body_rule(test.response_content_type, path)

          case validate_body_rule(rule) do
            :ok ->
              {:ok,
               %{ignored_diff_patterns: IgnoreRuleMatcher.add_ignore_rule(test, "body", rule)}}

            {:error, message} ->
              {:error, {:invalid_rule, message}}
          end
        end,
        Keyword.put_new(opts, :verdict, :ignore_rule)
      )
    end
  end

  @doc ~s|Removes a body ignore path. `kind` is `"xml"`, `"text_line"`, `"text_regex"` or nil.|
  def remove_body_ignore_path(test_id, path, kind, opts) do
    identifier =
      case kind do
        "xml" -> "xml:" <> path
        "text_line" -> "text_line:" <> path
        "text_regex" -> "text_regex:" <> path
        _ -> path
      end

    remove_ignore_rule(test_id, "body", identifier, opts)
  end

  defp edit_rules(test_id, opts, rules_fun) do
    edit_test(
      test_id,
      fn test -> {:ok, %{ignored_diff_patterns: rules_fun.(test)}} end,
      Keyword.put_new(opts, :verdict, :ignore_rule)
    )
  end

  @doc """
  The body ignore rule for `input` on a response of `content_type`: an XML
  element path, a text line or regex, or a JSON path.
  """
  def build_body_rule(content_type, input) do
    cond do
      xml_content_type?(content_type) ->
        %{"xml_path" => input, "reason" => "User ignored"}

      text_content_type?(content_type) ->
        case input do
          "line:" <> rest ->
            case Integer.parse(String.trim(rest)) do
              {n, ""} -> %{"text_line" => n, "reason" => "User ignored"}
              _ -> %{"text_regex" => input, "reason" => "User ignored"}
            end

          _ ->
            %{"text_regex" => input, "reason" => "User ignored"}
        end

      true ->
        %{"path" => input, "reason" => "User ignored"}
    end
  end

  @doc "`:ok`, or `{:error, message}` for a rule that cannot be stored (a bad regex)."
  def validate_body_rule(%{"text_regex" => regex}) when is_binary(regex) do
    case Regex.compile(regex) do
      {:ok, _} ->
        :ok

      {:error, {message, position}} ->
        {:error, "Invalid regex at position #{position}: #{message}"}

      {:error, reason} ->
        {:error, "Invalid regex: #{inspect(reason)}"}
    end
  end

  def validate_body_rule(_rule), do: :ok

  defp xml_content_type?(content_type) when is_binary(content_type),
    do: String.contains?(String.downcase(content_type), "xml")

  defp xml_content_type?(_), do: false

  defp text_content_type?(content_type) when is_binary(content_type) do
    lower = String.downcase(content_type)
    String.contains?(lower, "text/") or String.contains?(lower, "javascript")
  end

  defp text_content_type?(_), do: false

  # ---------------------------------------------------------------------------
  # Pipeline tests (spec 067)
  # ---------------------------------------------------------------------------

  @doc """
  Accept new result: `result`'s snapshot (a `TestRun` result of `base`, the
  test as the reviewer read it) becomes the test's expectations. A test
  that moved since answers `{:error, {:stale, by}}`. A result of a run on
  the saved pipelines carries the owner's version it ran against
  (`:pipeline_version_id`, `PipelineTests.run/3`); when the owner was saved
  since, the result is not what the pipeline does now and the answer is
  `{:error, :pipeline_changed}`, nothing written. A result without a
  version (a run on given pipelines, a draft's) is not checked. Returns
  `{:ok, test}`.
  """
  @spec accept_pipeline_result(PipelineTest.t(), map(), opts()) ::
          {:ok, PipelineTest.t()} | {:error, term()}
  def accept_pipeline_result(%PipelineTest{} = base, %{observed: %{} = observed} = result, opts) do
    with :ok <- same_pipeline_version(base, result, opts) do
      base
      |> PipelineTest.accept_result(
        Compare.retake(base.expectations, observed),
        %{expected_updated_at: base.updated_at},
        ash_opts(opts)
      )
      |> pipeline_written(base, :accepted_result, opts)
    end
  end

  def accept_pipeline_result(%PipelineTest{} = base, _result, _opts) do
    Logger.warning("[Testing.Review] Pipeline test #{base.id}: the result observed nothing")
    {:error, :nothing_observed}
  end

  @doc """
  Accept some failures of a review: only the assertions `ids` take what
  `result` observed (`Compare.retake_row/3`), the test's other rows stay as
  they are.
  """
  @spec accept_pipeline_failures(PipelineTest.t(), [String.t()], map(), opts()) ::
          {:ok, PipelineTest.t()} | {:error, term()}
  def accept_pipeline_failures(
        %PipelineTest{} = base,
        ids,
        %{observed: %{} = observed} = result,
        opts
      ) do
    with :ok <- same_pipeline_version(base, result, opts),
         %{} = expectations <- retaken_rows(base.expectations, ids, observed) do
      base
      |> PipelineTest.accept_result(
        expectations,
        %{expected_updated_at: base.updated_at},
        ash_opts(opts)
      )
      |> pipeline_written(base, :accepted_result, opts)
    else
      nil ->
        Logger.warning(
          "[Testing.Review] Pipeline test #{base.id}: nothing to take for #{inspect(ids)}"
        )

        {:error, :nothing_observed}

      {:error, _why} = refused ->
        refused
    end
  end

  def accept_pipeline_failures(%PipelineTest{} = base, _ids, _result, _opts) do
    Logger.warning("[Testing.Review] Pipeline test #{base.id}: the result observed nothing")
    {:error, :nothing_observed}
  end

  defp retaken_rows(expectations, ids, observed) do
    Enum.reduce_while(ids, expectations, fn id, tree ->
      case Compare.retake_row(tree, id, observed) do
        nil -> {:halt, nil}
        retaken -> {:cont, retaken}
      end
    end)
  end

  defp same_pipeline_version(base, %{pipeline_version_id: ran}, opts) when is_binary(ran) do
    case PipelineTests.latest_version_id(to_string(base.pipeline_id), tenant(opts)) do
      ^ran ->
        :ok

      latest ->
        Logger.warning(
          "[Testing.Review] Pipeline test #{base.id}: pipeline #{base.pipeline_id} was saved " <>
            "after the reviewed run (ran #{ran}, latest #{inspect(latest)}), accept refused"
        )

        {:error, :pipeline_changed}
    end
  end

  defp same_pipeline_version(_base, _result, _opts), do: :ok

  @doc """
  Ignore this field on a pipeline test. `field` is what
  `PipelineTests.ignorable/2` offers: `{:header, type, name}` or
  `{:body, type, path}`. `scope` is `:test` (the test's ignore rules) or
  `:tenant` (a body path in the tenant's assertion ignore list, left out of
  every test's body comparison, mocks' too; a tenant admin's, else
  `{:error, :tenant_admin_only}`). Returns `{:ok, test}`. When the rule is
  written but the settings cache could not be refreshed, the answer is
  `{:error, :settings_not_refreshed}` and the tests are not run again: they
  would run on the old list.
  """
  @spec ignore_pipeline_field(PipelineTest.t(), tuple(), :test | :tenant, opts()) ::
          {:ok, PipelineTest.t()} | {:error, term()}
  def ignore_pipeline_field(%PipelineTest{} = base, {:header, _type, name}, :test, opts) do
    rules =
      IgnoreRuleMatcher.add_ignore_rule(base, "headers", %{"name" => name, "reason" => @reviewed})

    write_pipeline_rules(base, rules, opts)
  end

  def ignore_pipeline_field(%PipelineTest{} = base, {:body, _type, path}, :test, opts) do
    rules =
      IgnoreRuleMatcher.add_ignore_rule(base, "body", %{"path" => path, "reason" => @reviewed})

    write_pipeline_rules(base, rules, opts)
  end

  def ignore_pipeline_field(%PipelineTest{} = base, {:body, _type, path}, :tenant, opts) do
    with :ok <- tenant_wide_allowed(opts),
         :ok <- add_tenant_ignore_path(path, base, opts) do
      pipeline_written({:ok, base}, base, :ignored_field, opts)
    end
  end

  # A spy's whole body keeps its own list, as a test's body assertion does.
  def ignore_pipeline_field(%PipelineTest{} = base, {:spy_body, id, path}, :test, opts) do
    expectations =
      base.expectations
      |> AssertionHelpers.add_ignore_fields_to_assertion(id, [path])
      |> AssertionHelpers.enable_normalize_json_on_assertion(id)

    base
    |> PipelineTest.update(
      %{expectations: expectations, expected_updated_at: base.updated_at},
      ash_opts(opts)
    )
    |> pipeline_written(base, :ignored_field, opts)
  end

  def ignore_pipeline_field(%PipelineTest{} = base, field, scope, _opts) do
    Logger.warning(
      "[Testing.Review] Pipeline test #{base.id}: cannot ignore #{inspect(field)} for #{scope}"
    )

    {:error, :not_ignorable}
  end

  @doc """
  Whether `actor` may ignore a body path tenant-wide: write the tenant's
  testing settings (`Tenant` `:update_testing`, a tenant admin's).
  """
  @spec may_ignore_tenant_wide?(term(), String.t()) :: boolean()
  def may_ignore_tenant_wide?(actor, tenant_id) do
    case Ash.get(Tenant, tenant_id, actor: actor, tenant: tenant_id) do
      {:ok, tenant} ->
        Ash.can?({tenant, :update_testing}, actor)

      {:error, error} ->
        Logger.warning(
          "[Testing.Review] Could not read tenant #{tenant_id} for a tenant-wide ignore: " <>
            inspect(error)
        )

        false
    end
  end

  defp tenant_wide_allowed(opts) do
    if may_ignore_tenant_wide?(opts[:actor], tenant(opts)) do
      :ok
    else
      Logger.warning(
        "[Testing.Review] #{actor_name(opts[:actor])} may not ignore a field tenant-wide in " <>
          "#{tenant(opts)}"
      )

      {:error, :tenant_admin_only}
    end
  end

  defp write_pipeline_rules(base, rules, opts) do
    base
    |> PipelineTest.update(
      %{ignored_diff_patterns: rules, expected_updated_at: base.updated_at},
      ash_opts(opts)
    )
    |> pipeline_written(base, :ignored_field, opts)
  end

  # The reason names the test whose review added it: the tenant's list is
  # read in the settings, away from any test.
  defp add_tenant_ignore_path(path, base, opts) do
    reason = "Ignored from the review of pipeline test #{base.name}"
    # A read-modify-write without a guard: a settings edit made between the
    # read and the write is lost. The window is one request long, and the
    # settings page writes the list the same way.
    with {:ok, tenant} <- Ash.get(Tenant, tenant(opts), ash_opts(opts)),
         existing = tenant.assertion_ignored_field_patterns || [],
         merged =
           if(path in IgnoreFields.paths(existing),
             do: existing,
             else: existing ++ [%{"path" => path, "reason" => reason}]
           ),
         {:ok, updated} <-
           tenant
           |> Ash.Changeset.for_update(:update_testing, %{
             assertion_ignored_field_patterns: merged
           })
           |> Ash.update(ash_opts(opts)) do
      # The runs read the tenant's paths from the settings cache; the rerun
      # that follows must see this one, so without a refresh there is none.
      # The update's own `RefreshSettingsCache` change writes the entry too,
      # but only logs a failure; this one answers. One tenant, not
      # `refresh_sync/0`: that reloads every tenant, which this write does
      # not need and which keeps every other caller of the cache waiting.
      case refresh_tenant_settings(updated) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.error(
            "[Testing.Review] Ignored #{path} tenant-wide, but the settings cache did not " <>
              "refresh: #{inspect(reason)}"
          )

          {:error, :settings_not_refreshed}
      end
    else
      {:error, error} = failed ->
        Logger.error(
          "[Testing.Review] Could not add tenant ignore path #{path}: #{inspect(error)}"
        )

        failed
    end
  end

  defp refresh_tenant_settings(tenant) do
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
  catch
    :exit, reason -> {:error, reason}
  end

  defp pipeline_written({:ok, test}, base, verdict, opts) do
    notify(tenant(opts), %{
      test_id: to_string(base.id),
      item: "pipeline_failure:#{base.id}",
      verdict: verdict,
      by: actor_name(opts[:actor]),
      origin: opts[:origin],
      at: DateTime.utc_now()
    })

    rerun_owner(base, opts)
    {:ok, test}
  end

  defp pipeline_written({:error, error}, base, _verdict, _opts) do
    case stale_test_error(error) do
      %StaleTest{by: by} ->
        Logger.warning(
          "[Testing.Review] Pipeline test #{base.id} changed (by #{by}) after it was read, " <>
            "write refused"
        )

        {:error, {:stale, by}}

      nil ->
        Logger.error(
          "[Testing.Review] Failed to write pipeline test #{base.id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  # A stored run of the owner's tests, so the badges show the verdict.
  defp rerun_owner(base, opts) do
    case PipelineTests.run_scope({:pipeline, base.pipeline_id}, tenant(opts),
           trigger: :manual,
           actor: opts[:actor]
         ) do
      {:ok, _run, _results} ->
        :ok

      {:error, error} ->
        Logger.error(
          "[Testing.Review] Could not rerun the tests of #{base.pipeline_id}: #{inspect(error)}"
        )
    end
  end

  @doc """
  Update the saved answer (spec 067 S7, FR-045): the stub a pending
  candidate belongs to takes the answer of the candidate's exchange, as the
  upstream gave it (`PipelineTestFromExchange.answer/1`); the candidate is
  settled as applied, and the owner's tests run again and are stored, so a
  test whose result changed shows in **Review failures**. Refused like
  `accept_candidate/3`, and with `{:error, :not_a_stub}` for a mock's
  candidate. Returns `{:ok, %{stub: stub, candidate: candidate}}`.
  """
  @spec update_stub_answer(String.t(), opts()) ::
          {:ok, %{stub: struct(), candidate: struct()}} | {:error, term()}
  def update_stub_answer(candidate_id, opts) do
    with :ok <- licensed(opts, "update_stub_answer #{candidate_id}"),
         {:ok, candidate} <- pending_candidate(candidate_id, opts),
         {:ok, view} <- candidate_stub(candidate, opts),
         {:ok, exchange} <- get_exchange(candidate, opts),
         {:ok, answer} <- stub_answer(exchange),
         {:ok, {stub, settled}} <- answer_and_settle(view, answer, candidate, opts) do
      rerun_owner(%{pipeline_id: view.pipeline_id}, opts)
      {:ok, %{stub: stub, candidate: settled}}
    end
  end

  # The stub takes the answer and the candidate is settled together, or
  # neither: a stub with the new answer under a pending candidate would be
  # offered the same update again.
  defp answer_and_settle(view, answer, candidate, opts) do
    AlterneraProxy.Repo.transaction(fn ->
      with {:ok, stub} <- write_stub_answer(view, answer, opts),
           {:ok, settled} <- settle_candidate(candidate, :applied, opts) do
        {stub, settled}
      else
        {:error, error} -> AlterneraProxy.Repo.rollback(error)
      end
    end)
  end

  @doc """
  Ignore this field on a stub's candidate: the pipeline test that owns the
  stub takes the rule (`ignore_pipeline_field/4`, its `field` and `scope`),
  and the stub's pending candidates the rule now covers are dismissed
  (`CandidateSweeper`). Refused with `{:error, :not_licensed}` without the
  staleness feature, as every verdict on a candidate is. Returns
  `{:ok, test}`.
  """
  @spec ignore_stub_change(String.t(), tuple(), :test | :tenant, opts()) ::
          {:ok, PipelineTest.t()} | {:error, term()}
  def ignore_stub_change(candidate_id, field, scope, opts) do
    with :ok <- licensed(opts, "ignore_stub_change #{candidate_id}"),
         {:ok, candidate} <- pending_candidate(candidate_id, opts),
         {:ok, view} <- candidate_stub(candidate, opts),
         {:ok, test} <- get_pipeline_test(view.pipeline_test_id, opts),
         {:ok, updated} <- ignore_pipeline_field(test, field, scope, opts) do
      # The rule is saved; a sweep that cannot run now runs at the next check.
      case StalenessOwner.reload(view, tenant(opts)) do
        {:ok, fresh} -> CandidateSweeper.sweep_test(fresh, tenant(opts))
        {:error, _logged} -> :ok
      end

      {:ok, updated}
    end
  end

  defp candidate_stub(%{pipeline_test_stub_id: stub_id}, opts) when is_binary(stub_id),
    do: stub_view(stub_id, opts)

  defp candidate_stub(candidate, _opts) do
    Logger.warning("[Testing.Review] Candidate #{candidate.id} belongs to a mock, not a stub")
    {:error, :not_a_stub}
  end

  defp stub_answer(exchange) do
    case PipelineTestFromExchange.answer(exchange) do
      {:ok, answer} ->
        {:ok, answer}

      {:error, message} ->
        Logger.warning(
          "[Testing.Review] Exchange #{exchange.id} cannot be a stub's answer: #{message}"
        )

        {:error, {:not_allowed, message}}
    end
  end

  defp write_stub_answer(view, answer, opts) do
    with {:ok, stub} <- Ash.get(PipelineTestStub, view.id, ash_opts(opts)) do
      case PipelineTestStub.update_answer(stub, answer, ash_opts(opts)) do
        {:ok, updated} ->
          {:ok, updated}

        {:error, error} = failed ->
          Logger.error("[Testing.Review] Could not update stub #{view.id}: #{inspect(error)}")
          failed
      end
    end
  end

  defp get_pipeline_test(id, opts) do
    case Ash.get(PipelineTest, id, ash_opts(opts)) do
      {:ok, test} ->
        {:ok, test}

      {:error, error} = failed ->
        Logger.error("[Testing.Review] Could not read pipeline test #{id}: #{inspect(error)}")
        failed
    end
  end
end
