defmodule AlterneraProxy.Testing.CandidateSweeper do
  @moduledoc """
  Retires update candidates that no longer need a human decision.

  `AlterneraProxy.Workers.TestStalenessChecker` already refuses to create a
  candidate whose whole diff is covered by the test's and the tenant's ignore
  rules — but rules are mostly written *during* review: the diff modal's
  "Ignore" / "Ignore for all tests" buttons are the main way they are added.
  Every candidate detected before such a rule existed stays pending: it keeps
  `update_available` lit, keeps the test in the review queue and inflates the
  updates count, only to resolve itself the instant it is opened. Work that
  needs no action should never be offered as work.

  This module applies the *current* rules to the candidates already on record
  and dismisses the ones that are fully covered, so the badge, the count and
  the queue only ever hold candidates a human still has to decide on. It also
  retires candidates whose exchange is no longer a valid source at all - a
  response in a different status class (see
  `AlterneraProxy.Testing.ResponseComparability`), which is how candidates
  detected before that gate existed get cleaned up.

  A pipeline test's stub is judged with the diff the checker makes
  (`Testing.StubDiff`): under its test's structure-only comparison, a
  candidate whose exchange shows no change of structure (a value-only
  change, found before that was the default or while the test compared in
  full) is dismissed with `structure_reason/0`. When the exchange is gone,
  the stored diff is judged as it was made.

  It runs whenever a test's or a tenant's `ignored_diff_patterns` change (via
  `AlterneraProxy.Workers.CandidateSweepWorker`) and at the start of every
  staleness check.

  The diff is regenerated from the exchange rather than read off the candidate,
  exactly as the review modal does, so a candidate that a later edit of the
  test has already answered is swept too. When the exchange has aged out of
  retention the stored diff is used instead.
  """

  require Logger
  require Ash.Query

  import Ecto.Query, only: [from: 2]

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Repo
  alias AlterneraProxy.SystemActor

  alias AlterneraProxy.Testing.ResponseComparability, as: Comparability

  alias AlterneraProxy.Testing.{
    IgnoreRuleMatcher,
    PipelineTests,
    PipelineTestStub,
    ResponseDiffer,
    Review,
    StalenessOwner,
    StubDiff,
    StubView,
    Test,
    TestUpdateCandidate
  }

  @dismissed_reason "Covered by ignore rules"
  @cross_class_reason "Response status class differs - not an update to this mock"
  @not_completed_reason "Source exchange did not complete - not an update to this mock"
  @structure_reason "Covered by structure-only comparison"

  @doc "Reason stamped on candidates the rules already cover."
  def dismissed_reason, do: @dismissed_reason

  @doc "Reason stamped on candidates whose exchange is not a valid source."
  def cross_class_reason, do: @cross_class_reason

  @doc "Retirement reason for a finding whose source exchange did not complete (feature 038)."
  def not_completed_reason, do: @not_completed_reason

  @doc """
  Reason stamped on a pipeline test stub's candidate whose change is no
  change of structure, when its test compares structure only
  (`Testing.StubDiff`): a value that changed, from before that was the
  default or while the test compared in full.
  """
  def structure_reason, do: @structure_reason

  @doc """
  The reasons this module dismisses with because the test's own settings
  cover the change (its ignore rules, its structure-only comparison):
  neither is an operator's decision, so neither hides a later change
  (`DismissedChanges.load/3`), is listed to take back
  (`Review.dismissed_candidates/2`) or may be restored
  (`Review.restore_candidate/2`): the setting is what to change.
  """
  @spec covered_reasons() :: [String.t()]
  def covered_reasons, do: [@dismissed_reason, @structure_reason]

  @doc """
  Sweeps every pending candidate of one test.

  Accepts a loaded test or a test id. `tenant` is the tenant record used for
  tenant-wide ignore rules; it is loaded when not supplied. Returns the number
  of candidates dismissed.
  """
  @spec sweep_test(Test.t() | binary(), binary(), Tenant.t() | nil) :: {:ok, non_neg_integer()}
  def sweep_test(test_or_id, tenant_id, tenant \\ nil)

  def sweep_test(test_id, tenant_id, tenant) when is_binary(test_id) do
    case Ash.get(Test, test_id, tenant: tenant_id, actor: SystemActor.new()) do
      {:ok, test} ->
        sweep_test(test, tenant_id, tenant)

      {:error, error} ->
        Logger.error("[CandidateSweeper] Failed to load test #{test_id}: #{inspect(error)}")
        {:ok, 0}
    end
  end

  def sweep_test(test, tenant_id, tenant) do
    if AlterneraProxy.Licensing.feature_enabled?(:test_staleness) do
      do_sweep_test(test, tenant_id, tenant || load_tenant(tenant_id))
    else
      {:ok, 0}
    end
  end

  @doc """
  Sweeps every test in the tenant that currently advertises an update.

  Used after a tenant-wide ignore pipeline changes, which can cover candidates of
  any test at once.
  """
  @spec sweep_tenant(binary()) :: {:ok, non_neg_integer()}
  def sweep_tenant(tenant_id) do
    if AlterneraProxy.Licensing.feature_enabled?(:test_staleness) do
      tenant = load_tenant(tenant_id)

      dismissed =
        (tests_with_updates(tenant_id) ++ stubs_with_updates(tenant_id))
        |> Enum.reduce(0, fn test, acc ->
          {:ok, count} = do_sweep_test(test, tenant_id, tenant)
          acc + count
        end)

      if dismissed > 0 do
        Logger.info(
          "[CandidateSweeper] Dismissed #{dismissed} update candidate(s) covered by ignore rules " <>
            "in tenant #{tenant_id}"
        )
      end

      {:ok, dismissed}
    else
      {:ok, 0}
    end
  end

  defp do_sweep_test(test, tenant_id, tenant) do
    test = StubDiff.prepare(test)
    rules = IgnoreRuleMatcher.merge_ignore_rules(test, tenant)

    dismissed =
      test
      |> pending_candidates(tenant_id)
      |> Enum.count(&maybe_retire(&1, test, tenant, rules, tenant_id))

    if dismissed > 0 do
      refresh_update_available(test, tenant_id)
      broadcast_swept(tenant_id, test.id, dismissed)
      if match?(%StubView{}, test), do: PipelineTests.broadcast_updates_changed(tenant_id)
    end

    {:ok, dismissed}
  end

  defp maybe_retire(candidate, test, tenant, rules, tenant_id) do
    case retirement_reason(candidate, test, tenant, rules, tenant_id) do
      nil -> false
      reason -> dismiss(candidate, tenant_id, reason)
    end
  end

  # Same source of truth as the review modal (`TestsListTab.build_diff_view/5`):
  # the test as it stands now against the exchange the candidate came from.
  #
  # Body-drift findings (feature 032) are judged on their own terms first:
  # they are evidence about reported paths, not a diff against one exchange —
  # regenerating the representative exchange's diff would answer the wrong
  # question.
  defp retirement_reason(
         %{diff_summary: %{"comparison" => "body_drift"}} = candidate,
         _test,
         _tenant,
         rules,
         _tenant_id
       ) do
    reported =
      Map.keys(candidate.diff_summary["paths_added"] || %{}) ++
        Map.keys(candidate.diff_summary["paths_removed"] || %{})

    if reported != [] and Enum.all?(reported, &IgnoreRuleMatcher.body_path_ignored?(&1, rules)) do
      @dismissed_reason
    end
  end

  defp retirement_reason(candidate, test, tenant, rules, tenant_id) do
    case Ash.get(HttpExchange, candidate.exchange_id,
           tenant: tenant_id,
           actor: SystemActor.new()
         ) do
      {:ok, exchange} ->
        cond do
          # Predates the termination gate (feature 038): the client or the
          # upstream ended this exchange, so its body is not the endpoint's.
          not Comparability.completed?(exchange.termination) ->
            @not_completed_reason

          Comparability.sourceable?(test.status_code, exchange.status_code) ->
            covered_reason(test, tenant, StubDiff.generate(test, exchange, rules))

          true ->
            # Predates the status-class gate, or the mock's own status has since
            # moved. Either way this exchange is a different interaction.
            @cross_class_reason
        end

      {:error, reason} ->
        log_exchange_load_failure(candidate, reason)
        covered_reason(test, tenant, stored_diff(candidate, test))
    end
  end

  # The expected case is retention: the exchange aged out and the stored diff is
  # all that is left, which is normal and only worth a debug line. Anything else
  # (a DB blip, a policy error) is a real failure that silently downgrades the
  # judgement to stale stored data — notably skipping the status-class check
  # above — so it must be visible.
  defp log_exchange_load_failure(candidate, %Ash.Error.Invalid{errors: errors} = reason) do
    if Enum.any?(errors, &match?(%Ash.Error.Query.NotFound{}, &1)) do
      Logger.debug(
        "[CandidateSweeper] Exchange #{candidate.exchange_id} for candidate #{candidate.id} " <>
          "is gone (aged out of retention) - judging on the stored diff"
      )
    else
      warn_exchange_load_failure(candidate, reason)
    end
  end

  defp log_exchange_load_failure(candidate, reason),
    do: warn_exchange_load_failure(candidate, reason)

  defp warn_exchange_load_failure(candidate, reason) do
    Logger.warning(
      "[CandidateSweeper] Failed to load exchange #{candidate.exchange_id} for candidate " <>
        "#{candidate.id}: #{inspect(reason)} - falling back to the stored diff"
    )
  end

  # A structure diff without a change: whatever the candidate showed was
  # values only, which the test's comparison does not look at.
  defp covered_reason(test, tenant, diff) do
    cond do
      StubDiff.structure?(diff) and not ResponseDiffer.has_changes?(diff) -> @structure_reason
      not ResponseDiffer.has_changes?(diff) -> @dismissed_reason
      IgnoreRuleMatcher.should_ignore_candidate?(test, diff, tenant) -> @dismissed_reason
      true -> nil
    end
  end

  defp stored_diff(candidate, test) do
    %{
      status_code_changed: candidate.status_code_changed,
      status_code_old: test.status_code,
      status_code_new: nil,
      response_diff: candidate.response_diff,
      headers_diff: candidate.headers_diff || %{},
      diff_summary: candidate.diff_summary || %{},
      skipped_comparison: nil
    }
  end

  # `authorize?: false` for the same reason `TestStalenessChecker` creates
  # candidates actor-less: this resource has no system-actor bypass on purpose,
  # and the internal staleness path is gated by the `:test_staleness` license
  # check above rather than by an actor.
  defp dismiss(candidate, tenant_id, reason) do
    case TestUpdateCandidate.dismiss_update(
           candidate,
           %{dismissed_reason: reason},
           tenant: tenant_id,
           authorize?: false
         ) do
      {:ok, _} ->
        Logger.debug("[CandidateSweeper] Dismissed candidate #{candidate.id} - #{reason}")

        true

      {:error, error} ->
        # A reviewer settling the candidate between our read and this write
        # is not a failure: it is settled, which is what we wanted.
        if Review.stale_record?(error) do
          Logger.info(
            "[CandidateSweeper] Candidate #{candidate.id} was already settled, left as is"
          )
        else
          Logger.error(
            "[CandidateSweeper] Failed to dismiss candidate #{candidate.id}: #{inspect(error)}"
          )
        end

        false
    end
  end

  defp pending_candidates(owner, tenant_id) do
    field = StalenessOwner.field(owner)

    Repo.all(
      from(c in TestUpdateCandidate,
        where:
          field(c, ^field) == ^owner.id and c.tenant_id == ^tenant_id and
            is_nil(c.applied_at) and is_nil(c.dismissed_at),
        order_by: [asc: c.detected_at]
      )
    )
  end

  defp tests_with_updates(tenant_id) do
    query =
      Test
      |> Ash.Query.filter(tenant_id == ^tenant_id)
      |> Ash.Query.filter(update_available == true)

    case Ash.read(query, tenant: tenant_id, actor: SystemActor.new()) do
      {:ok, tests} ->
        tests

      {:error, error} ->
        Logger.error(
          "[CandidateSweeper] Failed to list tests with updates for tenant #{tenant_id}: " <>
            "#{inspect(error)}"
        )

        []
    end
  end

  # A pipeline test's stubs with a pending update (spec 067 S7), as the
  # mock the sweep reads.
  defp stubs_with_updates(tenant_id) do
    query =
      PipelineTestStub
      |> Ash.Query.filter(update_available == true)
      |> Ash.Query.load(:pipeline_test)

    case Ash.read(query, tenant: tenant_id, actor: SystemActor.new()) do
      {:ok, stubs} ->
        Enum.map(stubs, &StubView.new(&1, &1.pipeline_test))

      {:error, error} ->
        Logger.error(
          "[CandidateSweeper] Failed to list stubs with updates for tenant #{tenant_id}: " <>
            "#{inspect(error)}"
        )

        []
    end
  end

  @doc """
  Recomputes a test's `update_available` badge from the pending candidates in
  the database and writes it against a freshly read row.

  Both steps matter. Ash omits an attribute whose new value already equals the
  one on the struct it was handed, so a caller holding a record from earlier in
  its run - the staleness checker holds one for the length of a test's check,
  and this module writes the same flag from under it - would have its write
  dropped precisely when the two disagree.
  """
  def refresh_update_available(test, tenant_id) do
    field = StalenessOwner.field(test)

    has_pending =
      Repo.exists?(
        from(c in TestUpdateCandidate,
          where:
            field(c, ^field) == ^test.id and c.tenant_id == ^tenant_id and
              is_nil(c.applied_at) and is_nil(c.dismissed_at)
        )
      )

    # Re-read before writing: the caller's struct can predate the candidates
    # (the staleness checker holds one from the top of its run), and Ash skips
    # an attribute whose new value already matches the struct — which would
    # leave a stale `true` standing in the database.
    case StalenessOwner.reload(test, tenant_id) do
      {:ok, fresh} ->
        write_update_available(fresh, tenant_id, has_pending)

      {:error, error} ->
        Logger.error(
          "[CandidateSweeper] Failed to reload test #{test.id} for the update flag: " <>
            "#{inspect(error)}"
        )

        :error
    end
  end

  defp write_update_available(test, tenant_id, has_pending) do
    case StalenessOwner.record_state(test, %{update_available: has_pending}, tenant_id) do
      {:ok, _} ->
        :ok

      {:error, error} ->
        Logger.error(
          "[CandidateSweeper] Failed to refresh update_available for test #{test.id}: " <>
            "#{inspect(error)}"
        )

        :error
    end
  end

  defp load_tenant(tenant_id) do
    case Ash.get(Tenant, tenant_id, actor: SystemActor.new()) do
      {:ok, tenant} ->
        tenant

      {:error, error} ->
        Logger.warning("[CandidateSweeper] Failed to load tenant #{tenant_id}: #{inspect(error)}")
        nil
    end
  end

  defp broadcast_swept(tenant_id, test_id, count) do
    Phoenix.PubSub.broadcast(
      AlterneraProxy.PubSub,
      "tenant:#{tenant_id}:tests",
      {:candidates_swept, to_string(test_id), count}
    )
  end
end
