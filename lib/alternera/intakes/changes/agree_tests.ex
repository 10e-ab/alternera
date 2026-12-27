defmodule Alternera.Intakes.Changes.AgreeTests do
  @moduledoc """
  `:agree_tests` stores a person's word that the tests of the scenarios in
  `seen` are right (`Intakes.TestAgreements`). The request is locked and
  read again first, so that two people's words at once both stay, and what
  they agree on is what is stored then: a scenario, test or note that is no
  longer what the page showed is refused.
  """

  use Ash.Resource.Change

  require Logger

  alias Alternera.Intakes.Changes.RequestOpen
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.ScenarioChanges
  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.TestAgreements

  @impl true
  def change(changeset, _opts, context),
    do: Ash.Changeset.before_action(changeset, &agree(&1, context.actor))

  defp agree(changeset, actor) do
    %{id: id, tenant_id: tenant_id} = changeset.data
    seen = Ash.Changeset.get_argument(changeset, :seen)

    with {:ok, _status} <- RequestOpen.lock(id, tenant_id),
         {:ok, request} <- Ash.get(Intake, id, tenant: tenant_id, authorize?: false),
         {:ok, extra} <- allowed(request, actor, changeset),
         {:ok, entries, tests} <- ScenarioChanges.judged(request),
         {:ok, entries} <- looked_at(entries, seen) do
      words = Map.new(entries, &{&1.id, TestAgreements.word(&1, tests, actor, extra)})

      Ash.Changeset.force_change_attribute(
        changeset,
        :scenario_agreements,
        Map.merge(request.scenario_agreements || %{}, words)
      )
    else
      {:error, message} when is_binary(message) ->
        Logger.warning("Intakes: a word on the tests of #{id} refused: #{message}")
        Ash.Changeset.add_error(changeset, field: :seen, message: message)

      {:error, error} ->
        Logger.error("Intakes: a word on the tests of #{id} failed: #{inspect(error)}")

        Ash.Changeset.add_error(changeset,
          field: :seen,
          message: "the tests could not be read; try again"
        )
    end
  end

  defp allowed(request, actor, changeset) do
    case TestAgreements.may_agree(request, actor) do
      :ok ->
        {:ok, %{}}

      :in_place ->
        if Ash.Changeset.get_argument(changeset, :in_place),
          do: in_place_of(request),
          else: {:error, "confirm that you agree in place of the one who asked for it"}

      {:error, message} ->
        {:error, message}
    end
  end

  defp in_place_of(request) do
    with {:ok, %{requester: requester}} <-
           Ash.load(request, :requester, tenant: request.tenant_id, authorize?: false),
         do: {:ok, %{"in_place_of" => Submissions.user_name(requester)}}
  end

  defp looked_at(_entries, seen) when map_size(seen) == 0,
    do: {:error, "name the scenario whose test is right"}

  defp looked_at(entries, seen) do
    named = Enum.filter(entries, &is_map_key(seen, &1.id))

    cond do
      length(named) != map_size(seen) or Enum.any?(named, &(&1.seen != seen[&1.id])) ->
        {:error, "it was changed while you looked at it: look again, and then say it"}

      Enum.any?(named, &(&1.standing in [:no_test, :question])) ->
        {:error, "there is no test or note to agree on yet"}

      true ->
        {:ok, named}
    end
  end
end
