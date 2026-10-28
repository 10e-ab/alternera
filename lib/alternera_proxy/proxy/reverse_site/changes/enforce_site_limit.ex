defmodule AlterneraProxy.Proxy.ReverseSite.Changes.EnforceSiteLimit do
  @moduledoc """
  On create, refuses to exceed the tenant's `max_reverse_sites` (FR-020),
  adding a `ReverseSite.Errors.SiteLimitReached` (422, limit included)
  otherwise.

  Reads `AlterneraProxy.Accounts.Tenant.max_reverse_sites` defensively via
  `Map.get/3` with a default of `10` — that field is being added to
  `Tenant` concurrently by another task in this feature; `Map.get/3` never
  raises regardless of whether the key is present on the struct.

  Registered as a `before_action` hook so the tenant is resolved (see
  `EnforceCertificateReference` moduledoc for why plain synchronous changes
  can't rely on `changeset.tenant`).
  """
  use Ash.Resource.Change

  alias AlterneraProxy.Proxy.ReverseSite.Errors.SiteLimitReached
  alias AlterneraProxy.Proxy.ReverseSite.MutationLock

  require Ash.Query
  require Logger

  @default_limit 10

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, &check/1)
  end

  defp check(changeset) do
    tenant_id = changeset.tenant || Ash.Changeset.get_attribute(changeset, :tenant_id)

    if is_nil(tenant_id) do
      changeset
    else
      # Serialize concurrent reverse-site mutations so this count-then-insert is
      # atomic (there is no DB constraint backing the cap). Global lock, held
      # for the rest of this create transaction. See MutationLock.
      MutationLock.acquire_xact!()

      limit = max_reverse_sites(tenant_id)

      count =
        AlterneraProxy.Proxy.ReverseSite
        |> Ash.Query.filter(tenant_id == ^tenant_id)
        |> Ash.count!(authorize?: false, tenant: tenant_id)

      if count >= limit do
        Ash.Changeset.add_error(changeset, SiteLimitReached.exception(limit: limit))
      else
        changeset
      end
    end
  end

  defp max_reverse_sites(tenant_id) do
    case Ash.get(AlterneraProxy.Accounts.Tenant, tenant_id, authorize?: false) do
      {:ok, tenant} ->
        Map.get(tenant, :max_reverse_sites, @default_limit) || @default_limit

      {:error, reason} ->
        Logger.warning(
          "[EnforceSiteLimit] could not load tenant #{inspect(tenant_id)} to read " <>
            "max_reverse_sites; falling back to default #{@default_limit}: #{inspect(reason)}"
        )

        @default_limit
    end
  end
end
