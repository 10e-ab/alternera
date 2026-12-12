defmodule Alternera.Mcp.ReviewTools do
  @moduledoc """
  MCP tools for the tenant's shared test review (spec 060): list what needs
  review, join the review as a lease participant, claim an item, read it, propose
  a verdict for a person to take, or carry a verdict out.

  The review has two kinds of item, named by an `item` string:

    * `candidate:<id>` - a pending `TestUpdateCandidate`: a newer exchange
      suggests the mock's recorded response is out of date.
    * `failure:<test_id>` - an enabled test whose latest execution since its
      last save failed.

  ## Sessions and the token

  `join_review_session` returns a `token`: url-safe Base64 (no padding) of
  `tenant_id|review|participant_id`, with the same rules as
  `Mcp.EditingTools`: it carries no secret, every call checks the tenant,
  that the participant is a lease participant (`mcp:...`) and that the session still
  holds it, joined by the caller (same user, same API key). A token whose
  session or participant is gone is `review_session_gone`; the agent joins again.
  `list_review_items` and `get_review_item` need no session.

  ## Verdicts

  `apply_review_verdict` writes at once (there is no draft): it calls the
  guarded verdict functions of `Alternera.Testing.Review`, so a settled
  candidate or a test that moved since it was read is refused with a code
  (`already_settled`, `stale`, ...). `propose_review_verdict` only leaves a
  suggestion in the session for a person to take with one click.

  ## What a masked caller sees

  `get_review_item` returns traffic: response bodies, header values and
  assertion actuals. For a caller `MaskingAccess` does not let read the
  tenant's recorded values unmasked, headers and the body diff are masked as
  the review modal masks them (`TestDisplayMasking`), assertion results as
  the executions tab masks them, and the candidate's `diff_summary` is cut
  down to the keys that hold no value (paths, counts, labels). The result
  says `masked: true`. Accepting an assertion or a candidate copies the
  stored values whatever the caller may read, as in the UI.
  """

  use Ash.Resource, domain: Alternera.Mcp, authorizers: [Ash.Policy.Authorizer]

  require Ash.Query

  alias Alternera.Licensing
  alias Alternera.MaskingAccess
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Proxy.TrafficQuery
  alias Alternera.Review.Session
  alias Alternera.Review.Sessions
  alias Alternera.Testing.DismissedChanges
  alias Alternera.Testing.Review
  alias Alternera.Testing.Review.Assertions
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestDisplayMasking
  alias Alternera.Testing.TestExecution
  alias Alternera.Testing.TestUpdateCandidate

  @list_cap 200
  @diff_cut 64 * 1024

  @candidate_verdicts ~w(accept_all accept_body accept_headers accept_status dismiss mark_applied ignore_body_path ignore_header)
  @failure_verdicts ~w(accept_assertions)

  # The keys of a candidate's diff_summary that hold paths, counts and
  # labels but no recorded value; all a masked caller gets of it.
  @summary_keys ~w(comparison match volatile_paths representative_reason observed examined window_hours recorded_status)

  actions do
    action :list_review_items, :map do
      description "Test-review items: pending update candidates and failing tests."

      argument :kind, :string, description: ~s|"updates" or "failures"; omit for both|

      argument :test_ids, {:array, :string}, description: "Only items of these tests"

      argument :label, :string, description: ~s|Only items of tests with this label, "key=value"|

      run fn input, context ->
        with {:ok, tenant_id} <- tenant(context),
             {:ok, kinds} <- list_kinds(input.arguments[:kind]),
             {:ok, scope_ids} <- scope_ids(input.arguments, context.actor, tenant_id) do
          list_items(kinds, scope_ids, context.actor, tenant_id)
        end
      end
    end

    action :join_review_session, :map do
      description "Join the tenant's shared test review."

      run fn _input, context ->
        with {:ok, tenant_id} <- tenant(context),
             {:ok, participant_id, snapshot} <- open_and_join(tenant_id, context.actor) do
          result =
            snapshot
            |> Map.drop([:tenant_id])
            |> Map.update!(:proposals, &Map.values/1)
            |> Map.merge(%{
              token: encode_token(tenant_id, participant_id),
              participant_id: participant_id
            })

          {:ok, jsonify(result)}
        end
      end
    end

    action :get_review_changes, :map do
      description "Decisions, proposals and who is where in the review since `since_seq`."

      argument :token, :string, allow_nil?: false, description: "From join_review_session"
      argument :since_seq, :integer, allow_nil?: false, description: "The seq you have"

      run fn input, context ->
        with_session(context, input.arguments.token, "get review changes", fn pid,
                                                                              participant_id ->
          case Session.changes_since(pid, participant_id, input.arguments.since_seq) do
            {:ok, changes} -> {:ok, jsonify(changes)}
            {:error, reason} -> session_error("get review changes", reason)
          end
        end)
      end
    end

    action :focus_review_item, :map do
      description "Say which review item you are on, with a note, so others skip it."

      argument :token, :string, allow_nil?: false, description: "From join_review_session"

      argument :item, :string,
        description: ~s|"candidate:<id>" or "failure:<test_id>"; omit to step off|

      argument :note, :string,
        description: "What you are doing there, a few words (at most 200 characters)"

      run fn input, context ->
        with_session(context, input.arguments.token, "focus review item", fn pid,
                                                                             participant_id ->
          args = input.arguments

          case Session.focus(pid, participant_id, args[:item], args[:note]) do
            :ok -> {:ok, %{"ok" => true}}
            {:error, reason} -> session_error("focus review item", reason)
          end
        end)
      end
    end

    action :get_review_item, :map do
      description "One review item with what a reviewer needs to decide."

      argument :item, :string,
        allow_nil?: false,
        description: ~s|"candidate:<id>" or "failure:<test_id>" from list_review_items|

      run fn input, context ->
        with {:ok, tenant_id} <- tenant(context),
             {:ok, parsed} <- parse_item(input.arguments.item) do
          read_item(parsed, context.actor, tenant_id)
        end
      end
    end

    action :propose_review_verdict, :map do
      description "Suggest a verdict on an item for a person to take with one click."

      argument :token, :string, allow_nil?: false, description: "From join_review_session"
      argument :item, :string, allow_nil?: false, description: "From list_review_items"

      argument :verdict, :string,
        allow_nil?: false,
        description: "A verdict apply_review_verdict takes for this kind of item"

      argument :reason, :string,
        allow_nil?: false,
        description: "Why, in a sentence; shown with the suggestion"

      argument :args, :map, description: "The verdict's arguments, as apply_review_verdict takes"

      run fn input, context ->
        args = input.arguments

        with {:ok, parsed} <- parse_item(args.item),
             :ok <- check_verdict(parsed, args.verdict, args[:args] || %{}) do
          with_session(context, args.token, "propose review verdict", fn pid, participant_id ->
            case Session.propose(
                   pid,
                   participant_id,
                   args.item,
                   args.verdict,
                   args.reason,
                   args[:args] || %{}
                 ) do
              {:ok, proposal} -> {:ok, jsonify(%{proposed: true, proposal: proposal})}
              {:error, reason} -> session_error("propose review verdict", reason)
            end
          end)
        end
      end
    end

    action :apply_review_verdict, :map do
      description "Carry out a verdict on a review item now."

      argument :token, :string, allow_nil?: false, description: "From join_review_session"
      argument :item, :string, allow_nil?: false, description: "From list_review_items"

      argument :verdict, :string,
        allow_nil?: false,
        description:
          "Candidate: accept_all, accept_body, accept_headers, accept_status, dismiss, " <>
            "mark_applied, ignore_body_path, ignore_header. Failure: accept_assertions"

      argument :args, :map,
        description:
          "accept_headers: skip_headers (names to leave alone). dismiss: reason. " <>
            "ignore_body_path: path. ignore_header: name. accept_assertions: " <>
            "assertion_ids (default: every acceptable one)"

      run fn input, context ->
        args = input.arguments
        verdict_args = args[:args] || %{}

        with {:ok, parsed} <- parse_item(args.item),
             :ok <- check_verdict(parsed, args.verdict, verdict_args) do
          with_session(context, args.token, "apply review verdict", fn pid, participant_id ->
            apply_verdict(pid, participant_id, parsed, args, verdict_args, context)
          end)
        end
      end
    end

    action :list_dismissed_changes, :map do
      description "A mock's dismissed changes that the staleness check now keeps hidden."

      argument :test_id, :string, allow_nil?: false, description: "The mock test's id"

      run fn input, context ->
        with {:ok, tenant_id} <- tenant(context) do
          opts = [actor: context.actor, tenant: tenant_id]

          case Review.dismissed_candidates(input.arguments.test_id, opts) do
            {:ok, candidates} ->
              views = Enum.map(candidates, &dismissed_item/1)

              # As list_review_items says so: a full page may have been cut at
              # the limit the check itself consults.
              truncated = length(views) >= DismissedChanges.load_limit()

              {:ok, jsonify(%{dismissed: views, count: length(views), truncated: truncated})}

            {:error, reason} ->
              review_error("list dismissed changes", reason, nil)
          end
        end
      end
    end

    action :restore_dismissed_change, :map do
      description "Take a dismissal back so the change is pending again."

      argument :item, :string,
        allow_nil?: false,
        description: ~s|"candidate:<id>" from list_dismissed_changes|

      run fn input, context ->
        with {:ok, tenant_id} <- tenant(context),
             {:ok, {:candidate, id}} <- parse_dismissed_item(input.arguments.item) do
          opts = [actor: context.actor, tenant: tenant_id]

          case Review.restore_candidate(id, opts) do
            {:ok, restored} ->
              {:ok, jsonify(Map.put(dismissed_item(restored), :state, "pending"))}

            {:error, reason} ->
              review_error("restore dismissed change", reason, nil)
          end
        end
      end
    end

    action :leave_review_session, :map do
      description "Leave the review."

      argument :token, :string, allow_nil?: false, description: "From join_review_session"

      run fn input, context ->
        with_session(context, input.arguments.token, "leave review session", fn pid,
                                                                                participant_id ->
          :ok = Session.leave(pid, participant_id)
          {:ok, %{"ok" => true}}
        end)
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Reading and watching are for any member; a verdict needs the role the
    # session grants (`:denied` at join for a key below test_admin).
    policy action([
             :list_review_items,
             :join_review_session,
             :get_review_changes,
             :focus_review_item,
             :get_review_item,
             :propose_review_verdict,
             :apply_review_verdict,
             :leave_review_session,
             :list_dismissed_changes
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :test_admin, :log_viewer]}
    end

    # Restoring is a write with no session in front of it, so the role is
    # checked here rather than at join.
    policy action(:restore_dismissed_change) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :test_admin]}
    end
  end

  # ── list ────────────────────────────────────────────────────────────────

  defp list_items(kinds, scope_ids, actor, tenant_id) do
    claims = Sessions.claims(tenant_id)

    with {:ok, {updates, updates_cut?, updates_note}} <-
           if(:updates in kinds,
             do: list_updates(scope_ids, actor, tenant_id, claims),
             else: {:ok, {[], false, nil}}
           ),
         {:ok, {failures, failures_cut?}} <-
           if(:failures in kinds,
             do: list_failures(scope_ids, actor, tenant_id, claims),
             else: {:ok, {[], false}}
           ) do
      result =
        %{
          updates: updates,
          failures: failures,
          count: length(updates) + length(failures),
          truncated: updates_cut? or failures_cut?,
          participants: tenant_id |> Sessions.participants() |> Enum.map(&participant/1)
        }
        |> then(&if updates_note, do: Map.put(&1, :updates_note, updates_note), else: &1)

      {:ok, jsonify(result)}
    end
  end

  defp participant(participant),
    do: Map.take(participant, [:name, :participant_kind, :mode, :focus])

  defp list_updates(scope_ids, actor, tenant_id, claims) do
    if Licensing.feature_enabled?(:test_staleness) do
      TestUpdateCandidate
      |> Ash.Query.filter(is_nil(applied_at) and is_nil(dismissed_at))
      |> restrict(scope_ids, :test_id)
      |> Ash.Query.sort(detected_at: :asc)
      |> Ash.Query.select([:id, :test_id, :diff_summary, :similarity_score, :detected_at])
      |> Ash.Query.load(test: Ash.Query.select(Test, [:id, :name]))
      |> Ash.Query.limit(@list_cap + 1)
      |> Ash.read(actor: actor, tenant: tenant_id)
      |> case do
        {:ok, rows} ->
          items =
            rows
            |> Enum.take(@list_cap)
            |> Enum.map(&update_item(&1, claims))

          {:ok, {items, length(rows) > @list_cap, nil}}

        {:error, error} ->
          ErrorLog.log("list review updates", error)
          {:error, "Failed to list the pending updates: #{inspect(error)}"}
      end
    else
      {:ok, {[], false, "test staleness is not available, so there are no update candidates"}}
    end
  end

  defp update_item(candidate, claims) do
    item = "candidate:#{candidate.id}"

    %{
      item: item,
      candidate_id: candidate.id,
      test_id: candidate.test_id,
      test_name: test_name(candidate.test),
      comparison: comparison(candidate.diff_summary),
      detected_at: candidate.detected_at,
      similarity_score: candidate.similarity_score,
      claimed_by: Map.get(claims, item, [])
    }
  end

  defp test_name(%{name: name}), do: name
  defp test_name(_test), do: nil

  defp comparison(%{"comparison" => "status_only"}), do: "status_only"
  defp comparison(%{"comparison" => "body_drift"}), do: "body_drift"
  defp comparison(_summary), do: "update"

  defp list_failures(scope_ids, actor, tenant_id, claims) do
    Test
    |> Ash.Query.filter(enabled == true and last_execution_result in [:error, :failure])
    |> restrict(scope_ids, :id)
    |> Ash.Query.sort(name: :asc)
    |> Ash.Query.select([:id, :name])
    |> Ash.Query.load(:last_execution_result)
    |> Ash.Query.limit(@list_cap + 1)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, rows} ->
        items =
          rows
          |> Enum.take(@list_cap)
          |> Enum.map(fn test ->
            item = "failure:#{test.id}"

            %{
              item: item,
              test_id: test.id,
              test_name: test.name,
              result: test.last_execution_result,
              claimed_by: Map.get(claims, item, [])
            }
          end)

        {:ok, {items, length(rows) > @list_cap}}

      {:error, error} ->
        ErrorLog.log("list review failures", error)
        {:error, "Failed to list the failing tests: #{inspect(error)}"}
    end
  end

  defp restrict(query, nil, _field), do: query
  defp restrict(query, ids, :id), do: Ash.Query.filter(query, id in ^ids)
  defp restrict(query, ids, :test_id), do: Ash.Query.filter(query, test_id in ^ids)

  # The test ids a `test_ids` and a `label` argument limit the list to, or
  # nil for no limit.
  defp scope_ids(arguments, actor, tenant_id) do
    with {:ok, ids} <- cast_ids(arguments[:test_ids]),
         {:ok, labelled} <- labelled_ids(arguments[:label], actor, tenant_id) do
      {:ok,
       case {ids, labelled} do
         {nil, nil} -> nil
         {ids, nil} -> ids
         {nil, labelled} -> labelled
         {ids, labelled} -> Enum.filter(ids, &(&1 in labelled))
       end}
    end
  end

  defp cast_ids(nil), do: {:ok, nil}

  defp cast_ids(ids) when is_list(ids) do
    case Enum.split_with(ids, &match?({:ok, _}, Ecto.UUID.cast(&1))) do
      {valid, []} -> {:ok, Enum.map(valid, &Ecto.UUID.cast!/1)}
      {_valid, bad} -> {:error, "invalid: not test ids: #{inspect(bad)}"}
    end
  end

  defp labelled_ids(label, _actor, _tenant_id) when label in [nil, ""], do: {:ok, nil}

  defp labelled_ids(label, actor, tenant_id) do
    case String.split(label, "=", parts: 2) do
      [key, value] when key != "" ->
        Test
        |> Ash.Query.select([:id, :labels])
        |> Ash.read(actor: actor, tenant: tenant_id)
        |> case do
          {:ok, tests} ->
            {:ok,
             for(
               test <- tests,
               is_map(test.labels),
               to_string(Map.get(test.labels, key)) == value,
               do: test.id
             )}

          {:error, error} ->
            ErrorLog.log("list tests by label", error)
            {:error, "Failed to read the tests' labels: #{inspect(error)}"}
        end

      _ ->
        {:error, ~s|invalid: label must be "key=value"|}
    end
  end

  defp list_kinds(nil), do: {:ok, [:updates, :failures]}
  defp list_kinds("updates"), do: {:ok, [:updates]}
  defp list_kinds("failures"), do: {:ok, [:failures]}

  defp list_kinds(kind),
    do: {:error, ~s|invalid: kind #{inspect(kind)}; "updates" or "failures"|}

  # ── get_review_item ─────────────────────────────────────────────────────

  defp read_item({:candidate, id}, actor, tenant_id) do
    scope = MaskingAccess.scope(actor, tenant_id)

    with {:ok, candidate} <- fetch_candidate(id, actor, tenant_id),
         {:ok, test} <- fetch_test(candidate.test_id, actor, tenant_id) do
      {:ok, jsonify(candidate_view(candidate, test, scope))}
    end
  end

  defp read_item({:failure, test_id}, actor, tenant_id) do
    scope = MaskingAccess.scope(actor, tenant_id)

    with {:ok, test} <- fetch_test(test_id, actor, tenant_id),
         {:ok, execution} <- latest_failure(test_id, actor, tenant_id) do
      {:ok, jsonify(failure_view(test, execution, scope))}
    end
  end

  defp candidate_view(candidate, test, scope) do
    {diff, diff_cut} = cut_diff(TestDisplayMasking.body_diff(candidate.response_diff, scope))

    %{
      item: "candidate:#{candidate.id}",
      kind: "update",
      masked: scope != :unmasked,
      status: candidate_status(candidate),
      test: %{
        id: test.id,
        name: test.name,
        type: test.type,
        enabled: test.enabled,
        status_code: test.status_code,
        response_content_type: test.response_content_type
      },
      candidate_id: candidate.id,
      exchange_id: candidate.exchange_id,
      comparison: comparison(candidate.diff_summary),
      detected_at: candidate.detected_at,
      similarity_score: candidate.similarity_score,
      status_code_changed: candidate.status_code_changed,
      headers_diff: TestDisplayMasking.headers_diff(candidate.headers_diff || %{}, scope),
      response_diff: diff,
      response_diff_truncated: diff_cut,
      diff_summary: summary_for(candidate.diff_summary || %{}, scope)
    }
  end

  defp candidate_status(%{applied_at: at}) when not is_nil(at), do: %{state: "applied", at: at}

  defp candidate_status(%{dismissed_at: at} = candidate) when not is_nil(at),
    do: %{state: "dismissed", at: at, reason: candidate.dismissed_reason}

  defp candidate_status(_candidate), do: %{state: "pending"}

  defp summary_for(summary, :unmasked), do: summary
  defp summary_for(summary, _scope), do: Map.take(summary, @summary_keys)

  defp cut_diff(diff) when is_binary(diff) and byte_size(diff) > @diff_cut,
    do: {String.slice(diff, 0, @diff_cut), true}

  defp cut_diff(diff), do: {diff, false}

  defp failure_view(test, execution, scope) do
    acceptable = execution |> Assertions.acceptable() |> Enum.map(&elem(&1, 0))

    results =
      execution
      |> Map.put(:test, test)
      |> TestDisplayMasking.assertion_results(scope)
      |> Assertions.result_list()
      |> Enum.map(&assertion_view(&1, acceptable))

    %{
      item: "failure:#{test.id}",
      kind: "failure",
      masked: scope != :unmasked,
      test: %{id: test.id, name: test.name, type: test.type, enabled: test.enabled},
      execution_id: execution.id,
      result: execution.execution_result,
      executed_at: execution.inserted_at,
      failure_reason: TestDisplayMasking.failure_reason(Map.put(execution, :test, test), scope),
      assertions: results,
      acceptable: acceptable
    }
  end

  defp assertion_view(item, acceptable) do
    id = item["assertion_id"] || item[:assertion_id]

    %{
      id: id,
      type: item["assertion_type"] || item[:assertion_type],
      operator: item["operator"] || item[:operator],
      expected: item["expected"] || item[:expected],
      actual: item["actual"] || item[:actual],
      passed: (item["passed"] || item[:passed]) == true,
      reason: item["reason"] || item[:reason],
      acceptable: id in acceptable
    }
  end

  defp fetch_candidate(id, actor, tenant_id) do
    case Ash.get(TestUpdateCandidate, id,
           actor: actor,
           tenant: tenant_id,
           not_found_error?: false
         ) do
      {:ok, %{} = candidate} ->
        {:ok, candidate}

      {:ok, nil} ->
        {:error, "not_found: no candidate #{id} in this tenant"}

      {:error, error} ->
        ErrorLog.log("read review candidate", error)
        {:error, "Failed to read the candidate: #{inspect(error)}"}
    end
  end

  defp fetch_test(id, actor, tenant_id) do
    case Ash.get(Test, id, actor: actor, tenant: tenant_id, not_found_error?: false) do
      {:ok, %{} = test} ->
        {:ok, test}

      {:ok, nil} ->
        {:error, "not_found: no test #{id} in this tenant"}

      {:error, error} ->
        ErrorLog.log("read review test", error)
        {:error, "Failed to read the test: #{inspect(error)}"}
    end
  end

  # The latest failed execution of the test, however old (as the failure
  # review opens it).
  defp latest_failure(test_id, actor, tenant_id) do
    TestExecution
    |> TrafficQuery.all_history("latest FAILED execution of one test, for the review")
    |> Ash.Query.filter(test_id == ^test_id and execution_result in [:error, :failure])
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, %{} = execution} ->
        {:ok, execution}

      {:ok, nil} ->
        {:error, "not_found: test #{test_id} has no failed execution to review"}

      {:error, error} ->
        ErrorLog.log("read the latest failure", error)
        {:error, "Failed to read the latest failure: #{inspect(error)}"}
    end
  end

  # ── verdicts ────────────────────────────────────────────────────────────

  defp check_verdict({:candidate, _id}, verdict, args) when verdict in @candidate_verdicts,
    do: check_args(verdict, args)

  defp check_verdict({:failure, _id}, verdict, args) when verdict in @failure_verdicts,
    do: check_args(verdict, args)

  defp check_verdict({type, _id}, verdict, _args) do
    allowed = if type == :candidate, do: @candidate_verdicts, else: @failure_verdicts

    {:error,
     "invalid: #{inspect(verdict)} is not a verdict for a #{type} item; one of " <>
       Enum.join(allowed, ", ")}
  end

  defp check_args("ignore_body_path", args) do
    if present?(arg(args, "path")),
      do: :ok,
      else: {:error, "invalid: ignore_body_path needs args.path"}
  end

  defp check_args("ignore_header", args) do
    if present?(arg(args, "name")),
      do: :ok,
      else: {:error, "invalid: ignore_header needs args.name"}
  end

  defp check_args(_verdict, _args), do: :ok

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  # Arguments arrive with string keys over MCP, atom keys from Elixir.
  defp arg(args, key) when is_map(args),
    do: Enum.find_value(args, fn {k, v} -> if to_string(k) == key, do: v end)

  defp apply_verdict(pid, participant_id, {type, id}, arguments, verdict_args, context) do
    opts = [actor: context.actor, tenant: context.tenant]

    with :ok <- focus_first(pid, participant_id, arguments.item),
         {:ok, result} <- run_verdict(type, id, arguments.verdict, verdict_args, opts) do
      {:ok,
       jsonify(
         Map.merge(%{applied: true, item: arguments.item, verdict: arguments.verdict}, result)
       )}
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> review_error("apply review verdict", reason, pid)
    end
  end

  defp focus_first(pid, participant_id, item) do
    case Session.focus(pid, participant_id, item, nil) do
      :ok ->
        :ok

      {:error, reason} ->
        session_error("focus review item", reason)
    end
  end

  defp run_verdict(:candidate, id, verdict, args, opts)
       when verdict in ~w(accept_all accept_body accept_headers accept_status) do
    part = verdict |> String.replace_prefix("accept_", "") |> String.to_existing_atom()

    opts =
      if part == :headers,
        do: Keyword.put(opts, :skip_headers, skip_headers(arg(args, "skip_headers"))),
        else: opts

    with {:ok, %{test: test, candidate: candidate}} <- Review.accept_candidate(id, part, opts) do
      {:ok,
       %{
         test_id: test.id,
         test_updated_at: test.updated_at,
         candidate: candidate_status(candidate)
       }}
    end
  end

  defp run_verdict(:candidate, id, "dismiss", args, opts) do
    reason =
      case arg(args, "reason") do
        reason when is_binary(reason) and reason != "" -> reason
        _ -> "Dismissed by #{Review.actor_name(opts[:actor])}"
      end

    with {:ok, candidate} <- Review.dismiss_candidate(id, reason, opts),
         do: {:ok, %{test_id: candidate.test_id, candidate: candidate_status(candidate)}}
  end

  defp run_verdict(:candidate, id, "mark_applied", _args, opts) do
    with {:ok, candidate} <- Review.mark_applied(id, opts),
         do: {:ok, %{test_id: candidate.test_id, candidate: candidate_status(candidate)}}
  end

  defp run_verdict(:candidate, id, verdict, args, opts)
       when verdict in ~w(ignore_body_path ignore_header) do
    with {:ok, candidate} <- pending_candidate(id, opts) do
      opts = Keyword.put(opts, :candidate_id, id)

      result =
        case verdict do
          "ignore_body_path" ->
            Review.ignore_body_path(candidate.test_id, arg(args, "path"), opts)

          "ignore_header" ->
            Review.ignore_header(candidate.test_id, arg(args, "name"), opts)
        end

      with {:ok, test} <- result, do: {:ok, %{test_id: test.id, test_updated_at: test.updated_at}}
    end
  end

  defp run_verdict(:failure, test_id, "accept_assertions", args, opts) do
    ids =
      case arg(args, "assertion_ids") do
        ids when is_list(ids) and ids != [] -> Enum.map(ids, &to_string/1)
        _ -> :all
      end

    with {:ok, execution} <- latest_failure(test_id, opts[:actor], opts[:tenant]),
         {:ok, %{test: test, accepted: accepted}} <-
           Review.accept_assertions(test_id, execution.id, ids, opts) do
      {:ok, %{test_id: test.id, test_updated_at: test.updated_at, accepted: accepted}}
    end
  end

  defp pending_candidate(id, opts) do
    with {:ok, candidate} <- fetch_candidate(id, opts[:actor], opts[:tenant]) do
      if Review.pending?(candidate),
        do: {:ok, candidate},
        else: {:error, {:already_settled, candidate}}
    end
  end

  # A dismissed candidate as the review names it, `item` included so the
  # restore tool takes what the list gave. No recorded value
  # (`Review.dismissed_view/1`), so nothing to mask.
  defp dismissed_item(candidate) do
    candidate
    |> Review.dismissed_view()
    |> Map.put(:item, "candidate:#{candidate.id}")
  end

  defp parse_dismissed_item(item) do
    case parse_item(item) do
      {:ok, {:candidate, _id}} = ok -> ok
      {:ok, _other} -> {:error, "invalid: a dismissed change is a \"candidate:<id>\" item"}
      error -> error
    end
  end

  defp skip_headers(names) when is_list(names), do: Enum.map(names, &to_string/1)
  defp skip_headers(_names), do: []

  defp review_error(operation, reason, pid) do
    ErrorLog.log(operation, reason)
    {:error, error_text(operation, reason, pid)}
  end

  defp error_text(_operation, :not_licensed, _pid),
    do: "not_licensed: test staleness is not available"

  defp error_text(_operation, {:already_settled, candidate}, pid),
    do: "already_settled: " <> settled_text(candidate, pid)

  defp error_text(_operation, {:not_allowed, message}, _pid), do: "not_allowed: #{message}"

  defp error_text(_operation, {:stale, _fresh, by}, _pid),
    do:
      "stale: #{by || "someone"} changed this test after you read it; read the item again " <>
        "with get_review_item and decide on what is there now"

  defp error_text(_operation, :busy, _pid),
    do: "busy: the test kept changing under the edit; try again"

  defp error_text(_operation, :not_found, _pid), do: "not_found: the item is gone"

  defp error_text(_operation, :covered_by_rules, _pid),
    do:
      "covered_by_rules: ignore rules (or a pipeline test's structure-only comparison) " <>
        "dismissed this candidate and would again; change the rule or the comparison instead"

  defp error_text(_operation, :not_dismissed, _pid),
    do:
      "not_dismissed: the candidate is not dismissed (it never was, it was applied, or " <>
        "it was restored already)"

  defp error_text(_operation, :exchange_not_found, _pid),
    do: "not_found: the exchange behind this candidate has been removed"

  defp error_text(_operation, {:invalid_rule, message}, _pid), do: "invalid_rule: #{message}"

  defp error_text(_operation, :nothing_to_accept, _pid),
    do: "nothing_to_accept: none of those assertions can be accepted (see acceptable)"

  defp error_text(_operation, :assertion_not_found, _pid),
    do: "not_found: the assertion is no longer on the test"

  defp error_text(operation, %{__exception__: true} = error, _pid),
    do: "#{operation} failed: #{Exception.message(error)}"

  defp error_text(operation, other, _pid), do: "#{operation} failed: #{inspect(other)}"

  defp settled_text(candidate, pid) do
    {state, at} =
      if candidate.dismissed_at,
        do: {"dismissed", candidate.dismissed_at},
        else: {"applied", candidate.applied_at}

    by =
      try do
        pid
        |> Session.snapshot()
        |> Map.get(:activity, [])
        |> Enum.find(&(&1[:item] == "candidate:#{candidate.id}" and &1[:type] == "decided"))
        |> case do
          %{by: by} when is_binary(by) -> " by #{by}"
          _ -> ""
        end
      catch
        :exit, _ -> ""
      end

    "#{state}#{by} at #{DateTime.to_iso8601(at)}"
  end

  # ── join / token / session ──────────────────────────────────────────────

  defp parse_item(item) when is_binary(item) do
    with true <- Session.item?(item),
         [type, id] <- String.split(item, ":", parts: 2) do
      {:ok, {String.to_existing_atom(type), String.downcase(id)}}
    else
      _ ->
        {:error,
         ~s|invalid: item must be "candidate:<id>" or "failure:<test_id>" (from list_review_items)|}
    end
  end

  # Opened and joined in one (`Review.Sessions.open_and_join/4`): a session
  # that idles out between the two is opened again.
  defp open_and_join(tenant_id, actor) do
    case Sessions.open_and_join(tenant_id, actor, lease: true) do
      {:ok, _pid, participant_id, snapshot} ->
        {:ok, participant_id, snapshot}

      {:error, :denied} ->
        ErrorLog.log("join review session", :denied)

        {:error,
         "denied: this API key may not review tests (it needs the tenant_admin, test_admin or " <>
           "log_viewer role)"}

      {:error, :crash_loop} ->
        ErrorLog.log("join review session", :crash_loop)

        {:error,
         "crash_loop: this review session crashed several times in the last minute and is not " <>
           "started again for now. Try again in a minute"}

      {:error, reason} ->
        ErrorLog.log("open and join review session", reason)
        {:error, "Could not open or join the review session: #{inspect(reason)}"}
    end
  end

  defp encode_token(tenant_id, participant_id),
    do: Base.url_encode64("#{tenant_id}|review|#{participant_id}", padding: false)

  defp decode_token(token) do
    with {:ok, raw} <- Base.url_decode64(token, padding: false),
         [tenant_id, "review", "mcp:" <> _ = participant_id] <- String.split(raw, "|", parts: 3) do
      {:ok, tenant_id, participant_id}
    else
      _ -> :error
    end
  end

  defp with_session(context, token, operation, fun) do
    with {:ok, tenant_id} <- tenant(context),
         {:ok, pid, participant_id} <- resolve(token, tenant_id, context.actor, operation) do
      try do
        fun.(pid, participant_id)
      catch
        :exit, {:timeout, _call} = reason ->
          ErrorLog.log(operation, {:session_timeout, reason})

          {:error,
           "review_session_busy: the session did not answer in time and may still finish the " <>
             "call. Call get_review_changes with your token to see whether it landed before " <>
             "you retry"}

        :exit, reason ->
          ErrorLog.log(operation, {:session_exit, reason})
          gone()
      end
    end
  end

  defp resolve(token, tenant_id, actor, operation) do
    with {:ok, ^tenant_id, participant_id} <- decode_token(token),
         pid when is_pid(pid) <- Sessions.lookup(tenant_id),
         true <- held_by?(pid, participant_id, actor) do
      {:ok, pid, participant_id}
    else
      _ ->
        ErrorLog.log(operation, :review_session_gone)
        gone()
    end
  end

  defp held_by?(pid, participant_id, actor) do
    Session.held_by?(pid, participant_id, actor)
  catch
    :exit, _ -> false
  end

  defp gone do
    {:error,
     "review_session_gone: the session or your place in it is gone (left, idle too long, or " <>
       "closed). Call join_review_session again"}
  end

  defp session_error(operation, reason) do
    ErrorLog.log(operation, reason)

    case reason do
      :rate_limited -> {:error, "rate_limited: more than 20 calls a second; slow down"}
      :unknown_item -> {:error, "invalid: not a review item"}
      reason when reason in [:not_joined, :unknown] -> gone()
      other -> {:error, "#{operation} failed: #{inspect(other)}"}
    end
  end

  defp tenant(%{tenant: tenant_id}) when is_binary(tenant_id), do: {:ok, tenant_id}
  defp tenant(_context), do: {:error, "No tenant selected; use switch_tenant first"}

  # ── JSON-safe results ───────────────────────────────────────────────────

  defp jsonify(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp jsonify(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  defp jsonify(%Date{} = value), do: Date.to_iso8601(value)
  defp jsonify(%Decimal{} = value), do: Decimal.to_string(value)
  defp jsonify(%{__struct__: _} = value), do: value |> Map.from_struct() |> jsonify()
  defp jsonify(%{} = map), do: Map.new(map, fn {k, v} -> {to_string(k), jsonify(v)} end)
  defp jsonify(list) when is_list(list), do: Enum.map(list, &jsonify/1)
  defp jsonify(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> jsonify()
  defp jsonify(value) when is_nil(value) or is_boolean(value), do: value
  defp jsonify(value) when is_atom(value), do: Atom.to_string(value)
  defp jsonify(value) when is_pid(value) or is_reference(value), do: inspect(value)
  defp jsonify(value), do: value
end
