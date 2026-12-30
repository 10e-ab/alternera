defmodule Alternera.Repo.Migrations.MaskSetCookieByDefaultTest do
  @moduledoc """
  Tenants that still have the old default mask list get `set-cookie`; a list
  an admin has changed is left alone.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers, only: [create_tenant: 1]

  alias Alternera.Repo
  alias Alternera.Repo.Migrations.MaskSetCookieByDefault, as: Migration
  alias Alternera.Settings.Defaults

  # `mix test` migrates in this VM first, so a pending migration is already in
  # memory; requiring it again would redefine the module and warn.
  unless Code.ensure_loaded?(Migration) do
    Code.require_file("priv/repo/migrations/20261230100000_mask_set_cookie_by_default.exs")
  end

  defp stored(tenant) do
    %{rows: [[headers]]} =
      Repo.query!("SELECT mask_headers FROM tenants WHERE id = $1", [Ecto.UUID.dump!(tenant.id)])

    headers
  end

  test "the old default gains the name and gives it back; a changed list stays" do
    old = Defaults.mask_headers() -- ["set-cookie"]
    same = create_tenant(%{mask_headers: old})
    reordered = create_tenant(%{mask_headers: Enum.reverse(old)})
    fewer = create_tenant(%{mask_headers: old -- ["cookie"]})
    more = create_tenant(%{mask_headers: old ++ ["x-mine"]})
    none = create_tenant(%{mask_headers: []})

    Repo.query!(Migration.up_sql())

    assert stored(same) == old ++ ["set-cookie"]
    assert stored(reordered) == Enum.reverse(old) ++ ["set-cookie"]
    assert stored(fewer) == old -- ["cookie"]
    assert stored(more) == old ++ ["x-mine"]
    assert stored(none) == []

    Repo.query!(Migration.down_sql())
    assert stored(same) == old
    assert stored(more) == old ++ ["x-mine"]
  end
end
