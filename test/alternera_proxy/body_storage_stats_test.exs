defmodule AlterneraProxy.BodyStorageStatsTest do
  @moduledoc """
  Storage Usage counted only the date tree under tenants/<id>, while Clean Up
  Storage also removes the older per-period http/ and websocket/ trees; the
  figures now cover every root the button deletes.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.BodyStorage

  defp storage_dir do
    Application.get_env(:alternera_proxy, :storage_paths, [])[:body_storage_dir] ||
      "priv/body_storage"
  end

  test "counts the date tree and both per-period trees" do
    tenant_id = Ecto.UUID.generate()

    roots = [
      Path.join([storage_dir(), "tenants", tenant_id, "2026-09-12"]),
      Path.join([storage_dir(), tenant_id, "http", "2026w37"]),
      Path.join([storage_dir(), tenant_id, "websocket", "2026w37"])
    ]

    on_exit(fn ->
      File.rm_rf!(Path.join([storage_dir(), "tenants", tenant_id]))
      File.rm_rf!(Path.join([storage_dir(), tenant_id]))
    end)

    for {root, size} <- Enum.zip(roots, [10, 20, 30]) do
      File.mkdir_p!(root)
      File.write!(Path.join(root, "body.bin"), String.duplicate("x", size))
    end

    assert {:ok, %{file_count: 3, total_size_bytes: 60, total_size_mb: mb}} =
             BodyStorage.get_tenant_storage_stats(tenant_id)

    assert mb == 0.0
  end

  test "a tenant with no files reports zeros" do
    assert {:ok, %{file_count: 0, total_size_bytes: 0, total_size_mb: mb}} =
             BodyStorage.get_tenant_storage_stats(Ecto.UUID.generate())

    assert mb == 0.0
  end
end
