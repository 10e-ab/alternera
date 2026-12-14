defmodule Alternera.Landscape.Validations.Callers do
  @moduledoc """
  Checks a system's `callers`: each one `client:<client id>` or
  `site:<reverse site id>`, a UUID after the prefix, none twice, and none
  another system of the tenant has: one client or site is one system.
  `Landscape.Systems.set_callers/3` checks the last first, to name the
  other system; this check holds for every write, an import's included.
  """
  use Ash.Resource.Validation

  require Logger

  @impl true
  def validate(changeset, _opts, _context) do
    case Ash.Changeset.fetch_change(changeset, :callers) do
      {:ok, callers} when is_list(callers) ->
        cond do
          not Enum.all?(callers, &caller?/1) ->
            Logger.warning(
              "Refused system callers #{inspect(callers)}: not client:<id> or site:<id>"
            )

            {:error, field: :callers, message: "each one is client:<id> or site:<id>"}

          length(Enum.uniq(callers)) != length(callers) ->
            {:error, field: :callers, message: "names one caller twice"}

          name = taken_by(changeset, callers) ->
            Logger.warning("Refused system callers #{inspect(callers)}: #{name} has one of them")
            {:error, field: :callers, message: "has a client or site that #{name} has"}

          true ->
            :ok
        end

      _unchanged ->
        :ok
    end
  end

  # The name of another system of the tenant that has one of `callers`.
  defp taken_by(_changeset, []), do: nil

  defp taken_by(changeset, callers) do
    tenant_id = changeset.tenant || Ash.Changeset.get_attribute(changeset, :tenant_id)
    id = changeset.data.id

    case Ash.read(Alternera.Landscape.ExternalSystem, tenant: tenant_id, authorize?: false) do
      {:ok, systems} ->
        Enum.find_value(systems, fn system ->
          (system.id != id and Enum.any?(system.callers || [], &(&1 in callers))) && system.name
        end)

      {:error, error} ->
        Logger.error(
          "Could not read the systems of #{tenant_id} to check callers: #{inspect(error)}"
        )

        "another system (the systems could not be read)"
    end
  end

  @doc "Whether `text` is a caller as a system keeps it."
  def caller?("client:" <> id), do: match?({:ok, _}, Ecto.UUID.cast(id))
  def caller?("site:" <> id), do: match?({:ok, _}, Ecto.UUID.cast(id))
  def caller?(_text), do: false
end
