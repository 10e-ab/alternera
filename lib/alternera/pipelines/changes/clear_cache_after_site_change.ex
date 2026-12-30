defmodule Alternera.Pipelines.Changes.ClearCacheAfterSiteChange do
  @moduledoc """
  Clears the tenant's pipelines cache on every node after a write to a
  reverse site (`Proxy.ReverseSite` create, update and destroy).

  The API access table kept there
  (`Pipelines.ApiDefinitions.AccessTable`) holds, for an API definition
  that names a site, the site's hostnames as they were when the table
  was built, and the table has no lifetime of its own. The door serves a
  hostname from the moment its site is saved with it
  (`Proxy.SiteCache.RefreshChange`), so without this clear a request at
  a hostname added to the site was checked by no API until a pipeline, a
  definition or a release was written.

  It is a `Pipelines` change named by the site's actions, as
  `Pipelines.Validations.SiteInMigration` is, because `Proxy` may not
  call `Pipelines`. It runs in an `after_transaction` hook, after the
  commit (`ClearCacheAfterChange.announce/2` says why), and is listed
  before `RefreshChange`: an added hostname is in the table before the door
  serves it, and a refresh that times out, which exits the caller, cannot
  leave the table as it was.
  """

  use Ash.Resource.Change

  alias Alternera.Pipelines.Changes.ClearCacheAfterChange

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn
      _changeset, {:ok, %{tenant_id: tenant_id}} = result when is_binary(tenant_id) ->
        ClearCacheAfterChange.announce(tenant_id, :reverse_site_changed)
        result

      _changeset, result ->
        result
    end)
  end
end
