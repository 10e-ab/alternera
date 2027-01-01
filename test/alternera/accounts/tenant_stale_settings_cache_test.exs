defmodule Alternera.Accounts.TenantStaleSettingsCacheTest do
  @moduledoc """
  A tenant saved from a stale struct, as an open tenant page does, leaves the
  settings someone else changed since as they are in `SettingsCache`, which
  the proxy reads per request (`Accounts.Changes.RefreshSettingsCache`).
  """
  use Alternera.DataCase, async: true

  alias Alternera.Accounts.Tenant
  alias Alternera.SettingsCache

  test "saving one setting does not put back another in the cache" do
    page =
      Tenant
      |> Ash.Changeset.for_create(:create, %{
        name: "Stale Settings #{System.unique_integer([:positive])}",
        body_transformations_enabled: false
      })
      |> Ash.create!(authorize?: false)

    Tenant
    |> Ash.get!(page.id, authorize?: false)
    |> Ash.update!(%{body_transformations_enabled: true}, action: :update, authorize?: false)

    assert SettingsCache.get_setting(page.id, :body_transformations_enabled, nil) == true

    # The page still holds the struct it loaded with.
    Ash.update!(page, %{read_timeout_ms: 12_345}, action: :update, authorize?: false)

    assert SettingsCache.get_setting(page.id, :read_timeout_ms, nil) == 12_345
    assert SettingsCache.get_setting(page.id, :body_transformations_enabled, nil) == true
  end
end
