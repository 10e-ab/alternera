defmodule Alternera.Intakes.Changes.RequestOpen do
  @moduledoc """
  Refuses to take or save a draft (`Pipelines.RequestDraft`) of a request
  that is built or declined, or to make a draft token for one
  (`Pipelines.DraftToken`, `cannot: "called"`). The request is read in the write's own
  transaction and locked (`lock/2`), as `RefuseBuiltWithDraft` locks it
  before it looks for drafts: of a draft taken and its request marked as
  built at the same moment, the second to come sees the first.
  """

  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias Alternera.Intakes.Flow
  alias Alternera.Intakes.Intake

  @impl true
  def change(changeset, opts, _context) do
    cannot = Keyword.get(opts, :cannot, "changed")
    Ash.Changeset.before_action(changeset, &check(&1, cannot), prepend?: true)
  end

  defp check(changeset, cannot) do
    id = Ash.Changeset.get_attribute(changeset, :intake_id)

    case lock(id, changeset.tenant) do
      {:ok, status} ->
        if status in Flow.open() do
          changeset
        else
          Logger.warning("A draft of request #{id} cannot be #{cannot}: the request is #{status}")

          Ash.Changeset.add_error(changeset,
            field: :intake_id,
            message: "the request is #{Flow.label(status)}, so its drafts cannot be #{cannot}"
          )
        end

      {:error, _logged} ->
        Ash.Changeset.add_error(changeset,
          field: :intake_id,
          message: "the request could not be read; try again"
        )
    end
  end

  @doc "The request's status, its row locked until the transaction ends; a failure is logged."
  @spec lock(String.t(), String.t()) :: {:ok, atom()} | {:error, term()}
  def lock(id, tenant_id) do
    Intake
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.select([:id, :status])
    |> Ash.Query.lock(:for_update)
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, [%{status: status}]} ->
        {:ok, status}

      {:ok, []} ->
        Logger.error("Request #{id} is gone: it could not be locked")
        {:error, :not_found}

      {:error, error} ->
        Logger.error("Request #{id} could not be locked: #{inspect(error)}")
        {:error, error}
    end
  end
end
