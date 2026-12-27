defmodule Alternera.Accounts.Changes.SwitchFeature do
  @moduledoc """
  Turns the feature named by the `feature` argument on or off (`on?`) in
  `Tenant.features_off`, for `Tenant`'s `:switch_feature`
  (`Alternera.TenantFeatures.put/4`).

  The list is read again under a row lock (`FOR UPDATE`) in the update's
  own transaction, so of two admins who switch different features at the
  same moment the second adds to what the first wrote.

  Turning Releases off is refused while it is in use
  (`TenantFeatures.releases_in_use/1`), asked under the same lock. What puts
  it to use holds the row too (`Changes.GuardReleaseControl`,
  `TenantFeatures.hold_releases_on/1`), so neither can pass the other.

  Turning Pipelines on also sets `Tenant.pipelines_on_at`: a schedule's
  times passed while they were off, and `Alerts.Watcher` counts from there.
  """

  use Ash.Resource.Change

  alias Alternera.TenantFeatures
  alias Ash.Error.Changes.InvalidArgument

  require Ash.Query
  require Logger

  @impl true
  def change(changeset, _opts, _context),
    do: Ash.Changeset.before_action(changeset, &switch/1)

  defp switch(changeset) do
    id = changeset.data.id
    feature = Ash.Changeset.get_argument(changeset, :feature)
    on? = Ash.Changeset.get_argument(changeset, :on?)

    changeset.resource
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.select([:id, :features_off])
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, %{features_off: off}} ->
        others = List.delete(off, feature)
        now_off = if on?, do: others, else: Enum.sort([feature | others])

        changeset
        |> Ash.Changeset.force_change_attribute(:features_off, now_off)
        |> pipelines_on(on? and feature == "pipelines" and feature in off)
        |> refuse_in_use(feature == "releases" and not on?)

      {:ok, nil} ->
        Logger.error("Feature #{feature} not switched: tenant #{id} is gone")
        Ash.Changeset.add_error(changeset, field: :feature, message: "the tenant is gone")

      {:error, error} ->
        Logger.error("Feature #{feature} not switched: locking tenant #{id}: #{inspect(error)}")
        Ash.Changeset.add_error(changeset, error)
    end
  end

  defp refuse_in_use(changeset, false), do: changeset

  defp refuse_in_use(changeset, true) do
    case TenantFeatures.releases_in_use(changeset.data.id) do
      {:ok, nil} ->
        changeset

      {:ok, _use} ->
        Ash.Changeset.add_error(
          changeset,
          InvalidArgument.exception(
            field: :feature,
            value: :releases_in_use,
            message: "Releases is in use"
          )
        )

      {:error, error} ->
        Ash.Changeset.add_error(changeset, error)
    end
  end

  defp pipelines_on(changeset, false), do: changeset

  defp pipelines_on(changeset, true),
    do: Ash.Changeset.force_change_attribute(changeset, :pipelines_on_at, DateTime.utc_now())
end
