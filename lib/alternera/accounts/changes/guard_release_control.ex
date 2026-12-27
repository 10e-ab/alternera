defmodule Alternera.Accounts.Changes.GuardReleaseControl do
  @moduledoc """
  Refuses to turn release control on while the tenant has the Releases
  feature off, for `Tenant`'s `:set_release_control`.

  The feature is read from the row under a lock held until the update
  commits (`TenantFeatures.hold_releases_on/1`), as `Changes.SwitchFeature`
  reads `release_control` when it turns the feature off: of two admins who do
  both at the same moment, the second is refused.
  """

  use Ash.Resource.Change

  alias Alternera.TenantFeatures
  alias Ash.Error.Changes.InvalidAttribute

  @impl true
  def change(changeset, _opts, _context),
    do: Ash.Changeset.before_action(changeset, &guard/1)

  defp guard(changeset) do
    if Ash.Changeset.get_attribute(changeset, :release_control),
      do: hold(changeset),
      else: changeset
  end

  defp hold(changeset) do
    case TenantFeatures.hold_releases_on(changeset.data.id) do
      :ok ->
        changeset

      {:error, :releases_off} ->
        Ash.Changeset.add_error(
          changeset,
          InvalidAttribute.exception(
            field: :release_control,
            message: "Releases is turned off for this tenant, on its Features page"
          )
        )

      {:error, error} ->
        Ash.Changeset.add_error(changeset, error)
    end
  end
end
