defmodule Alternera.Intakes.TestAgreements do
  @moduledoc """
  A person's word that a scenario's tests are right, and what it takes for
  a scenario the request adds or rewords to count as proven when the
  request is built.

  ## The rule

  It holds for a request approved since the rule came (`tests_first`, set
  as the request is approved, and as it is built for the build after). A
  request that was further along then finishes its build without it. For
  each scenario the request adds or rewords that is not in the spec yet:

    * its tests are agreed on, are as they were then, and passed as they
      are now; or
    * it names no test, says in its note what else shows it or why no test
      can, and a person has said they have seen the note.

  `standing/3` is where a scenario is on that way, `standings/0` every
  such place. A move to built is refused until each is `:proven` or
  `:proven_by_note` (`Changes.RefuseUnproven`).

  The tests are written and agreed on before the draft is changed, so one
  that fails while its draft is still as it was taken is no fault: agreed on,
  its scenario is at `:before_change` rather than `:failing`. A word is about
  what a test says, never about how it came out.

  ## The word

  `agree/3` stores it in the request's `scenario_agreements`, by the
  scenario's row id: who, when, and the fingerprints of what was agreed on
  (`"what"`): of the scenario's words, and of each test
  (`Testing.PipelineTestFingerprint`) or of the note. It is never cleared:
  it counts for as long as those are the same, so a test that is changed
  back is agreed on again. No other action writes it.

  The page sends `seen/1` of what it showed along, and a word about
  something that changed since is refused.

  ## Whose word

  A signed-in person's, never an API key's or the assistant's
  (`who/1`, `may_agree/2`):

    * the requester's, when someone else builds; a tenant admin who does
      not build it may say it for them, and where there is none, the
      builder may, if a tenant admin (`AgreedInPlace`);
    * else the builder's: they asked for it themselves, or the requester
      has no login here that reads tests (a guest, or someone who left).
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.UserTenantMembership
  alias Alternera.Checks.ActorRoles
  alias Alternera.Intakes.AgreedInPlace
  alias Alternera.Intakes.Checks
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.IntakeEvent
  alias Alternera.Intakes.Submissions
  alias Alternera.Pipelines.RequestDraft
  alias Alternera.Specs.ScenarioRows
  alias Alternera.Testing.PipelineTest
  alias Alternera.Testing.PipelineTestFingerprint
  alias Alternera.Testing.PipelineTests
  alias Alternera.Testing.PipelineTestVerdict

  @standings [
    :proven,
    :proven_by_note,
    :question,
    :no_test,
    :note_waiting,
    :waiting,
    :changed,
    :before_change,
    :failing,
    :cannot_run,
    :not_run
  ]
  @proven [:proven, :proven_by_note]
  @to_agree [:waiting, :changed, :note_waiting]
  @statuses [:approved, :in_progress, :built]

  @type standing ::
          :proven
          | :proven_by_note
          | :question
          | :no_test
          | :note_waiting
          | :waiting
          | :changed
          | :before_change
          | :failing
          | :cannot_run
          | :not_run

  @doc "Where a scenario can be, in the order counts are listed."
  @spec standings() :: [standing()]
  def standings, do: @standings

  @doc "Whether a scenario that stands there is proven."
  @spec proven?(standing() | nil) :: boolean()
  def proven?(standing), do: standing in @proven

  @doc "Whether a person's word is what the scenario waits for."
  @spec to_agree?(standing() | nil) :: boolean()
  def to_agree?(standing), do: standing in @to_agree

  @doc "Whether the rule holds for the request."
  @spec applies?(Intake.t()) :: boolean()
  def applies?(%Intake{tests_first: tests_first, status: status}),
    do: tests_first == true and status in @statuses

  @doc """
  The tests with these ids as the rule reads them, by id: the test (with
  its stubs) and whether its latest result, on its draft or its pipeline,
  is of the test as it is now, and whether it is a draft's nobody has changed
  yet (`before_change?`).
  """
  @spec read_tests(String.t(), [String.t()]) ::
          {:ok,
           %{String.t() => %{test: PipelineTest.t(), ran?: boolean(), before_change?: boolean()}}}
          | {:error, term()}
  def read_tests(_tenant_id, []), do: {:ok, %{}}

  def read_tests(tenant_id, ids) do
    PipelineTest
    |> Ash.Query.for_read(:any)
    |> Ash.Query.filter(id in ^Enum.uniq(ids))
    |> Ash.Query.load(:stubs)
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, tests} ->
        latest =
          for {draft_id, tests} <- Enum.group_by(tests, & &1.request_draft_id), reduce: %{} do
            acc ->
              owners = tests |> Enum.map(&to_string(&1.pipeline_id)) |> Enum.uniq()
              ids = Enum.map(tests, &to_string(&1.id))

              owners
              |> PipelineTests.latest_results(tenant_id, draft_id)
              |> Map.take(ids)
              |> Map.merge(acc)
          end

        unchanged = unchanged_drafts(tests, tenant_id)

        {:ok,
         Map.new(tests, fn test ->
           id = to_string(test.id)
           ran = get_in(latest, [id, :fingerprint])

           {id,
            %{
              test: test,
              ran?: PipelineTestFingerprint.same?(test, ran),
              before_change?: test.request_draft_id in unchanged
            }}
         end)}

      {:error, error} ->
        Logger.error("Intakes: the tests #{inspect(ids)} were not read: #{inspect(error)}")
        {:error, error}
    end
  end

  # The drafts of these tests that are as they were taken. Unread, a failing
  # test is said to fail, as for a draft that was changed.
  defp unchanged_drafts(tests, tenant_id) do
    case for(%{request_draft_id: id} when id != nil <- tests, uniq: true, do: id) do
      [] ->
        []

      ids ->
        RequestDraft
        |> Ash.Query.filter(id in ^ids and save_number == 0)
        |> Ash.Query.select([:id])
        |> Ash.read(tenant: tenant_id, authorize?: false)
        |> case do
          {:ok, drafts} ->
            Enum.map(drafts, & &1.id)

          {:error, error} ->
            Logger.error("Intakes: the drafts #{inspect(ids)} were not read: #{inspect(error)}")
            []
        end
    end
  end

  @doc """
  An entry of `ScenarioChanges.view/2` by the rule: its `standing`, the
  `agreement` that counts or last counted (`%{"by", "name", "at", "what"}`,
  nil when there is none), the ids of the tests `changed` since, whether
  the scenario itself was (`reworded?`), `seen`, which the page sends
  back with a word about it, and on each test what it `does` (`method`,
  `url` and `expectations`, not masked; nil for one that is gone) and
  whether its latest result is of the test as it is now (`ran?`), and on the
  entry and each test whether it fails only because its draft is not changed
  yet (`before_change?`). `tests` is `read_tests/2`'s.
  """
  @spec judge(map(), Intake.t(), map()) :: map()
  def judge(entry, %Intake{} = request, tests) do
    held = for %{id: id} <- entry.tests, test = tests[id], do: {id, test}
    what = what(entry, held)
    agreement = Map.get(request.scenario_agreements || %{}, entry.id)
    agreed = agreement["what"]

    judged =
      for test <- entry.tests do
        read = tests[test.id]

        Map.merge(test, %{
          does: does(read),
          ran?: read != nil and read.ran?,
          before_change?: read != nil and read.before_change? and fails?(test)
        })
      end

    entry =
      Map.put(
        entry,
        :before_change?,
        entry.proof in [:failing, :cannot_run] and
          judged |> Enum.filter(&fails?/1) |> Enum.all?(& &1.before_change?)
      )

    Map.merge(entry, %{
      tests: judged,
      standing: standing(entry, held, what, agreed),
      agreement: agreement,
      changed: changed(held, agreed),
      reworded?: agreed != nil and agreed["said"] != what["said"],
      seen: PipelineTestFingerprint.digest(what)
    })
  end

  defp fails?(test), do: test.enabled and PipelineTestVerdict.failing?(test.outcome)

  # What a person reads before they say that the test is right.
  defp does(nil), do: nil

  defp does(%{test: test}),
    do: %{
      method: test.input["method"],
      url: test.input["url"],
      expectations: test.expectations || %{}
    }

  defp standing(%{question: question}, _held, _what, _agreed) when is_binary(question),
    do: :question

  defp standing(%{note: nil}, [], _what, _agreed), do: :no_test

  defp standing(_entry, [], what, agreed),
    do: if(what == agreed, do: :proven_by_note, else: :note_waiting)

  defp standing(entry, held, what, agreed) do
    cond do
      # A note agreed on says nothing of tests that came later.
      agreed == nil or agreed["tests"] == nil -> :waiting
      agreed["said"] != what["said"] or not same_tests?(held, agreed["tests"]) -> :changed
      entry.before_change? -> :before_change
      entry.proof in [:failing, :cannot_run] -> entry.proof
      entry.proof == :proven and Enum.all?(held, &ran?/1) -> :proven
      true -> :not_run
    end
  end

  # A test that is off never runs, and proves nothing either way
  # (`Specs.Proof`).
  defp ran?({_id, %{test: test, ran?: ran?}}), do: ran? or not test.enabled

  defp same_tests?(held, agreed),
    do: map_size(agreed) == length(held) and changed(held, %{"tests" => agreed}) == []

  # The tests that are not as agreed, one named since included.
  defp changed(held, %{"tests" => %{} = agreed}),
    do:
      for(
        {id, %{test: test}} <- held,
        not PipelineTestFingerprint.same?(test, agreed[id]),
        do: id
      )

  defp changed(_held, _agreed), do: []

  defp what(entry, held) do
    said = PipelineTestFingerprint.digest([entry.text, entry.given, entry.when, entry.then])

    case held do
      [] ->
        %{"said" => said, "note" => entry.note && PipelineTestFingerprint.digest(entry.note)}

      held ->
        %{
          "said" => said,
          "tests" => Map.new(held, fn {id, %{test: t}} -> {id, PipelineTestFingerprint.of(t)} end)
        }
    end
  end

  @doc """
  The agreement `Changes.AgreeTests` stores for a judged entry, by `actor`,
  now; `extra` is `%{"in_place_of" => name}` for one in the requester's place.
  """
  @spec word(map(), map(), term(), map()) :: map()
  def word(entry, tests, actor, extra) do
    held = for %{id: id} <- entry.tests, test = tests[id], do: {id, test}

    Map.merge(extra, %{
      "by" => user_id(actor),
      "name" => Submissions.user_name(actor),
      "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "what" => what(entry, held)
    })
  end

  @doc """
  `actor` says of each scenario in `seen` (row id to the `seen` of what
  they looked at) that its tests are right, or that they have seen its
  note. `in_place: true` when they confirmed that it is in the requester's
  place.
  """
  @spec agree(Intake.t(), term(), %{String.t() => String.t()}, keyword()) ::
          {:ok, Intake.t()} | {:error, term()}
  def agree(%Intake{} = request, actor, seen, opts \\ []),
    do:
      Ash.update(request, %{seen: seen, in_place: opts[:in_place] == true},
        action: :agree_tests,
        actor: actor,
        tenant: request.tenant_id
      )

  @doc """
  Whose word it is: `{:requester, id}`, or `{:builders, ids}` (no ids:
  anyone who builds here, as nobody is named yet), or `:unknown` when it
  could not be read, which is nobody's.
  """
  @spec who(Intake.t()) :: {:requester, String.t()} | {:builders, [String.t()]} | :unknown
  def who(%Intake{} = request) do
    case whose(request) do
      {:ok, who, _builders} -> who
      :error -> :unknown
    end
  end

  # With who builds it, read once for both.
  defp whose(%Intake{requester_id: requester} = request) do
    with {:ok, builders} <- builders(request),
         {:ok, theirs?} <- requesters?(request, builders) do
      {:ok, if(theirs?, do: {:requester, requester}, else: {:builders, builders}), builders}
    end
  end

  defp requesters?(%Intake{requester_id: requester} = request, builders) do
    if requester == nil or requester in builders,
      do: {:ok, false},
      else: reads_here(request)
  end

  @doc """
  Whether `actor` may say it: `:ok`; `:in_place` for a builder who may say
  it in the requester's place, once they confirm that (`AgreedInPlace`);
  or the sentence that refuses them.
  """
  @spec may_agree(Intake.t(), term()) :: :ok | :in_place | {:error, String.t()}
  def may_agree(%Intake{} = request, actor) do
    user_id = user_id(actor)

    if ActorRoles.api_key(actor) != nil or user_id == nil do
      {:error, "only a signed-in person can say that a test is right"}
    else
      case whose(request) do
        {:ok, {:requester, ^user_id}, _builders} -> :ok
        {:ok, {:requester, _id}, builders} -> for_requester(request, actor, user_id, builders)
        {:ok, {:builders, ids}, _builders} -> as_builder(request, actor, user_id, ids)
        :error -> {:error, "whose word it is could not be checked; try again"}
      end
    end
  end

  # Someone else than the requester, whose word it is.
  defp for_requester(request, actor, user_id, builders) do
    cond do
      user_id not in builders and ActorRoles.one_of?(actor, request.tenant_id, [:tenant_admin]) ->
        :ok

      AgreedInPlace.may?(request, user_id, builders) ->
        :in_place

      true ->
        {:error, "the one who asked for it says whether a test is right"}
    end
  end

  defp as_builder(request, actor, user_id, ids) do
    if (ids == [] or user_id in ids) and
         ActorRoles.one_of?(actor, request.tenant_id, [:tenant_admin, :developer]),
       do: :ok,
       else: {:error, "the one who builds the request says whether a test is right"}
  end

  # The builder; while none is named, those who moved the request on. A
  # failed read is told apart from nobody, which lets anyone who builds in.
  defp builders(%Intake{assignee_id: id}) when is_binary(id), do: {:ok, [id]}

  defp builders(%Intake{id: id, tenant_id: tenant_id}) do
    IntakeEvent
    |> Ash.Query.filter(
      intake_id == ^id and kind == :status and to_status in [:approved, :in_progress, :built] and
        not is_nil(actor_id)
    )
    |> Ash.Query.select([:actor_id, :details])
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, events} ->
        # Who sent it back moved it too, and builds nothing.
        {:ok,
         events |> Enum.reject(&Checks.sent_back?/1) |> Enum.map(& &1.actor_id) |> Enum.uniq()}

      {:error, error} ->
        Logger.error("Intakes: who builds #{id} was not read: #{inspect(error)}")
        :error
    end
  end

  defp reads_here(%Intake{requester_id: id, tenant_id: tenant_id}) do
    UserTenantMembership
    |> Ash.Query.filter(
      user_id == ^id and tenant_id == ^tenant_id and disabled == false and user.disabled == false and
        role in [:tenant_admin, :developer, :log_viewer]
    )
    |> Ash.exists(authorize?: false)
    |> case do
      {:ok, reads?} ->
        {:ok, reads?}

      {:error, error} ->
        Logger.error("Intakes: whether #{id} reads #{tenant_id} was not read: #{inspect(error)}")
        :error
    end
  end

  defp user_id(actor) do
    case ActorRoles.user_id(actor) do
      {:ok, id} -> id
      :error -> nil
    end
  end

  @doc "Whether the rule is about this row: added or reworded, and not in the spec yet."
  @spec row?(map()) :: boolean()
  def row?(row), do: row["kind"] in ["added", "reworded"] and not ScenarioRows.landed?(row)
end
