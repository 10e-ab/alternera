defmodule Alternera.Policies.EnvironmentAllowed do
  @moduledoc """
  Ash policy check for setting the environment a proxy user's or reverse
  site's requests run in (`environment_id`): true with the `environments`
  licence, and without it for the tenant's built-in Saved environment
  (`Testing.Environment`'s `builtin`), the one that follows saves and every
  tenant may run requests in. Clearing it (nil) is a policy's
  `ChangingAnyAttribute` condition's business: it does not count as a
  change.

  Usage:

      policy [action_type([:create, :update]),
              {Alternera.Policies.ChangingAnyAttribute, attributes: [:environment_id]}] do
        forbid_unless Alternera.Policies.EnvironmentAllowed
        authorize_if always()
      end

  The changeset's actions are not atomic (`require_atomic? false`), so the
  new value is the changeset's attribute. A failed read is logged and
  refuses.
  """
  use Ash.Policy.SimpleCheck

  require Logger

  @impl Ash.Policy.Check
  def describe(_opts),
    do: "licensing feature :environments is enabled, or the environment is the built-in Saved one"

  @impl Ash.Policy.SimpleCheck
  def match?(_actor, context, _opts) do
    Alternera.Licensing.feature_enabled?(:environments) or saved?(context)
  end

  defp saved?(%{changeset: %Ash.Changeset{} = changeset}) do
    case Ash.Changeset.get_attribute(changeset, :environment_id) do
      nil -> true
      id -> builtin?(id)
    end
  end

  defp saved?(_context), do: false

  defp builtin?(id) do
    with {:ok, raw} <- Ecto.UUID.dump(id),
         {:ok, %{rows: rows}} <-
           Alternera.Repo.query("SELECT builtin FROM environments WHERE id = $1", [raw]) do
      rows == [[true]]
    else
      :error ->
        false

      {:error, error} ->
        Logger.error("Failed to read whether environment #{id} is Saved: #{inspect(error)}")
        false
    end
  end
end
