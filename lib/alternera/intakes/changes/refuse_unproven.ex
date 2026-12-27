defmodule Alternera.Intakes.Changes.RefuseUnproven do
  @moduledoc """
  Refuses to mark a request as built while a scenario it adds or rewords is
  not proven as `Intakes.TestAgreements` has it, whoever asks: the page, an
  API key or a tool. The request is locked and read again first, so what is
  judged is what is stored.

  It also starts the rule: a request moved to approved gets it, and one
  that is built gets it for its next build. So a request that was past
  approval when the rule came is built once more as it was planned.
  """

  use Ash.Resource.Change

  require Logger

  alias Alternera.Intakes.Changes.RequestOpen
  alias Alternera.Intakes.Intake
  alias Alternera.Intakes.ScenarioChanges
  alias Alternera.Intakes.TestAgreements

  @impl true
  def change(changeset, _opts, _context) do
    case Ash.Changeset.get_argument(changeset, :to) do
      :approved ->
        Ash.Changeset.force_change_attribute(changeset, :tests_first, true)

      :built ->
        changeset
        |> Ash.Changeset.force_change_attribute(:tests_first, true)
        |> Ash.Changeset.before_action(&refuse/1)

      _other ->
        changeset
    end
  end

  defp refuse(changeset) do
    %{id: id, tenant_id: tenant_id} = changeset.data

    with {:ok, _status} <- RequestOpen.lock(id, tenant_id),
         {:ok, request} <- Ash.get(Intake, id, tenant: tenant_id, authorize?: false),
         {:ok, unproven} <- unproven(request) do
      case unproven do
        [] ->
          changeset

        entries ->
          Logger.warning("Intakes: #{id} was not built: #{length(entries)} scenarios not proven")
          Ash.Changeset.add_error(changeset, field: :to, message: words(entries))
      end
    else
      {:error, error} ->
        Logger.error("Intakes: the proof of #{id} was not read: #{inspect(error)}")

        Ash.Changeset.add_error(changeset,
          field: :to,
          message: "what proves the request's scenarios could not be read, so it was not built"
        )
    end
  end

  defp unproven(request) do
    if TestAgreements.applies?(request) do
      with {:ok, entries, _tests} <- ScenarioChanges.judged(request),
           do: {:ok, Enum.reject(entries, &TestAgreements.proven?(&1.standing))}
    else
      {:ok, []}
    end
  end

  defp words([entry]), do: "the scenario \"#{entry.text}\" is not proven yet"

  defp words([entry | rest]),
    do: "#{length(rest) + 1} scenarios are not proven yet, the first \"#{entry.text}\""
end
