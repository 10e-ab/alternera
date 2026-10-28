defmodule AlterneraProxyWeb.Live.Shared.CompiledVersions do
  @moduledoc """
  How many compiled versions a version `<select>` offers.

  Compiled pipeline/mock/spy versions are pruned to the tenant's
  `compiled_versions_to_keep`, so that setting is also what the dropdowns show:
  listing fewer would hide versions the tenant deliberately keeps, and there is
  nothing beyond it left to list. `0` disables pruning — every version is kept,
  so every version is offered.

  Before pruning existed each dropdown carried its own hard cap (100 on the pipelines
  page, 25 per proxy-user row, none on the tests page) to keep an unbounded
  version list from rendering thousands of `<option>`s. Retention is that bound
  now.

  Callers add the version they are pinned to back in when it falls outside the
  window, so a selection is never silently dropped from its own dropdown.
  """

  require Logger

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxy.SettingsCache

  @type limit :: pos_integer() | :all

  @doc """
  The dropdown limit for a tenant: a positive count, or `:all` when the tenant
  keeps every version.

  The id form reads the per-tenant `SettingsCache` (refreshed on every tenant
  save, so a lowered setting reaches the dropdowns without a DB round trip)
  and only falls back to the row when the cache has no entry for the tenant.
  """
  @spec limit(Tenant.t() | String.t() | nil) :: limit()
  def limit(%Tenant{compiled_versions_to_keep: keep}), do: to_limit(keep)

  def limit(tenant_id) when is_binary(tenant_id) do
    case SettingsCache.get_settings(tenant_id) do
      %{compiled_versions_to_keep: keep} when is_integer(keep) -> to_limit(keep)
      _ -> limit_from_row(tenant_id)
    end
  end

  def limit(nil), do: to_limit(Defaults.compiled_versions_to_keep())

  defp limit_from_row(tenant_id) do
    case Ash.get(Tenant, tenant_id, authorize?: false) do
      {:ok, tenant} ->
        limit(tenant)

      {:error, error} ->
        Logger.error(
          "[CompiledVersions] Failed to read compiled_versions_to_keep for tenant #{tenant_id}: #{inspect(error)}"
        )

        # Not `:all`: a tenant that has never been pruned can hold thousands of
        # versions, and rendering an <option> for each froze the browser. The
        # default is the bound the tenant would have had.
        to_limit(Defaults.compiled_versions_to_keep())
    end
  end

  @doc """
  The newest versions within `limit`, newest first, with `pinned` added back when
  it falls outside the window.
  """
  @spec recent([integer()] | nil, integer() | nil, limit()) :: [integer()]
  def recent(versions, pinned \\ nil, limit)

  def recent(versions, pinned, limit) when is_list(versions) do
    sorted = Enum.sort(versions, :desc)
    recent = if limit == :all, do: sorted, else: Enum.take(sorted, limit)

    if is_integer(pinned) and pinned in versions and pinned not in recent do
      Enum.sort([pinned | recent], :desc)
    else
      recent
    end
  end

  def recent(_versions, _pinned, _limit), do: []

  defp to_limit(keep) when is_integer(keep) and keep > 0, do: keep
  defp to_limit(keep) when is_integer(keep), do: :all
  defp to_limit(_keep), do: to_limit(Defaults.compiled_versions_to_keep())
end
