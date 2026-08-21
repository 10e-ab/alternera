defmodule ReactiveProxy.BodyStorageTruncationTest do
  @moduledoc """
  `store_body/11` decides inline-vs-file from the size of the bytes it is
  handed. A body the caller ALREADY truncated is exactly
  `inline_threshold/0` bytes, so it lands in the "small payload, store
  inline" branch and looks complete — the caller has to say otherwise.
  """

  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.BodyStorage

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

  test "the same bytes without the flag are reported complete", %{tenant: tenant} do
    prefix = String.duplicate("x", BodyStorage.inline_threshold())

    assert {:ok, result} = store(tenant, prefix, 802_145, false)
    assert result.is_truncated == false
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
end
