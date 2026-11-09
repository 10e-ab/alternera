defmodule AlterneraProxy.BodyStorageTruncationTest do
  @moduledoc """
  `store_body/11` decides inline-vs-file from the size of the bytes it is
  handed. A body the caller ALREADY truncated is exactly
  `inline_threshold/0` bytes, so it lands in the "small payload, store
  inline" branch and looks complete — the caller has to say otherwise.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.BodyStorage

  setup do
    {:ok, tenant: create_tenant()}
  end

  defp store(tenant, body, original_size, already_truncated) do
    BodyStorage.store_body(
      body,
      "application/json",
      Ecto.UUID.generate(),
      tenant.id,
      %{"content-type" => "application/json"},
      "https://api.example.com/big",
      nil,
      false,
      original_size,
      already_truncated
    )
  end

  test "an already-truncated prefix is stored with the marker set", %{tenant: tenant} do
    prefix = String.duplicate("x", BodyStorage.inline_threshold())

    assert {:ok, result} = store(tenant, prefix, 802_145, true)

    assert result.is_truncated == true
    # `size` still reports what crossed the wire, not what we kept.
    assert result.size == 802_145
    assert byte_size(result.content) == BodyStorage.inline_threshold()
  end

  test "a whole binary body over 4 KB is not marked cut", %{tenant: tenant} do
    # The monitor's hex view shows only the start of a binary body; that is
    # not the recording cutting it, and a pipeline test reads the marker.
    bytes = :binary.copy(<<0, 1, 2, 255>>, 2_000)

    assert {:ok, result} =
             BodyStorage.store_body(
               bytes,
               "application/octet-stream",
               Ecto.UUID.generate(),
               tenant.id,
               %{"content-type" => "application/octet-stream"},
               "https://api.example.com/blob",
               nil,
               false,
               byte_size(bytes),
               false
             )

    assert result.storage_type == :inline_binary
    assert result.is_truncated == false
  end

  test "the same bytes without the flag are reported complete", %{tenant: tenant} do
    prefix = String.duplicate("x", BodyStorage.inline_threshold())

    assert {:ok, result} = store(tenant, prefix, 802_145, false)
    assert result.is_truncated == false
  end

  describe "the stored prefix does not keep the whole body alive" do
    # The row this result becomes parks in the `:exchange_buffer` ETS table
    # until a flush, and its content feeds the monitor's previews. Cutting the
    # prefix with a bare `binary_part/3` made those 64 KiB keep every byte of
    # the original body allocated for that whole window — `byte_size/1` looked
    # right while the node held megabytes per row.
    test "a body truncated by store_body owns its bytes", %{tenant: tenant} do
      threshold = BodyStorage.inline_threshold()
      big = String.duplicate("x", threshold * 8)

      assert {:ok, result} = store(tenant, big, byte_size(big), false)

      assert result.is_truncated == true
      assert byte_size(result.content) == threshold
      assert :binary.referenced_byte_size(result.content) == threshold
    end

    test "a caller's already-cut prefix is detached too", %{tenant: tenant} do
      threshold = BodyStorage.inline_threshold()
      # Exactly the shape the streaming `Recording` path hands us: a prefix
      # sliced out of a much larger captured binary, small enough to take the
      # "small payload" branch and never be re-cut here.
      big = String.duplicate("y", threshold * 8)
      prefix = binary_part(big, 0, threshold)
      assert :binary.referenced_byte_size(prefix) == byte_size(big)

      assert {:ok, result} = store(tenant, prefix, byte_size(big), true)

      assert result.content == prefix
      assert :binary.referenced_byte_size(result.content) == threshold
    end
  end

  test "the flag defaults to false for existing callers", %{tenant: tenant} do
    assert {:ok, result} =
             BodyStorage.store_body(
               ~s({"a":1}),
               "application/json",
               Ecto.UUID.generate(),
               tenant.id,
               %{},
               "https://api.example.com/small"
             )

    assert result.is_truncated == false
  end

  describe "the tenant's recording limit (body_max_size_bytes)" do
    defp limited(limit) do
      tenant =
        create_tenant(%{
          body_max_size_bytes: limit,
          save_large_payload_to_file_domains: ["api.example.com"]
        })

      AlterneraProxy.SettingsCache.update_tenant_settings_sync(
        tenant.id,
        Ash.get!(AlterneraProxy.Accounts.Tenant, tenant.id, authorize?: false)
      )

      tenant
    end

    defp store_for(tenant, body) do
      BodyStorage.store_body(
        body,
        "text/plain",
        Ecto.UUID.generate(),
        tenant.id,
        %{"content-type" => "text/plain"},
        "https://api.example.com/big",
        tenant,
        false,
        byte_size(body),
        false
      )
    end

    test "a body over it keeps its first limit bytes in a file, marked truncated" do
      limit = BodyStorage.inline_threshold() * 2
      tenant = limited(limit)
      body = :binary.copy("x", limit * 3)

      assert {:ok, result} = store_for(tenant, body)
      on_exit(fn -> File.rm(result.file_path) end)

      assert result.storage_type == :file
      assert result.is_truncated == true
      assert result.size == byte_size(body)
      assert File.stat!(result.file_path).size == limit
    end

    test "a limit below the inline threshold keeps that many bytes inline" do
      tenant = limited(1_000)

      assert {:ok, result} = store_for(tenant, :binary.copy("x", 5_000))

      assert result.is_truncated == true
      assert result.size == 5_000
      assert byte_size(result.content) == 1_000
    end

    test "a body within it is stored whole" do
      limit = BodyStorage.inline_threshold() * 2
      tenant = limited(limit)

      assert {:ok, result} = store_for(tenant, :binary.copy("x", limit))
      on_exit(fn -> File.rm(result.file_path) end)

      assert result.is_truncated == false
      assert File.stat!(result.file_path).size == limit
    end
  end
end
