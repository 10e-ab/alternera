defmodule AlterneraProxy.Testing.MockBodyFileReclaimTest do
  @moduledoc """
  A mock's on-disk body lives in `priv/body_storage/<tenant>/`, a directory
  that neither the partition cleanup nor `cleanup_orphaned_files/1` sweeps.
  Every replacement used to leak the previous file for good; the resource now
  reclaims superseded and destroyed files itself — but only its own, and only
  when no other test row still points at them.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.Testing.Test

  setup do
    {:ok, tenant: create_tenant(%{name: "Tenant #{System.unique_integer([:positive])}"})}
  end

  defp create_mock(tenant, attrs) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Mock #{System.unique_integer([:positive])}",
          type: :mock,
          enabled: true,
          status_code: 200,
          conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp update!(mock, tenant, attrs) do
    mock
    |> Ash.Changeset.for_update(:update, attrs, authorize?: false)
    |> Ash.update!(authorize?: false, tenant: tenant.id)
  end

  defp big_text_body(tag) do
    Enum.map_join(1..8_000, ",", fn i -> ~s({"#{tag}":#{i}}) end)
  end

  test "a large binary body spills to disk like a large text body", %{tenant: tenant} do
    body = :binary.copy(<<0, 255, 42, 159, 7>>, 20_000)
    assert byte_size(body) > BodyStorage.inline_threshold()

    mock = create_mock(tenant, %{response_binary_body: body})

    assert mock.response_storage_type == :file
    assert is_nil(mock.response_binary_body)
    assert mock.response_body_size == byte_size(body)
    assert File.read!(mock.response_body_file_path) == body
  end

  test "a typed replacement that re-spills reclaims the old file", %{tenant: tenant} do
    mock = create_mock(tenant, %{response_text_body: big_text_body("a")})
    old_path = mock.response_body_file_path
    assert File.exists?(old_path)

    updated = update!(mock, tenant, %{response_text_body: big_text_body("b")})

    assert updated.response_body_file_path != old_path
    assert File.exists?(updated.response_body_file_path)
    refute File.exists?(old_path)
  end

  test "shrinking back to an inline body reclaims the file", %{tenant: tenant} do
    mock = create_mock(tenant, %{response_text_body: big_text_body("a")})
    old_path = mock.response_body_file_path

    updated = update!(mock, tenant, %{response_text_body: ~s({"small":true})})

    assert updated.response_storage_type == :inline_text
    refute File.exists?(old_path)
  end

  test "destroying a mock reclaims its file", %{tenant: tenant} do
    mock = create_mock(tenant, %{response_text_body: big_text_body("a")})
    path = mock.response_body_file_path

    :ok = Ash.destroy!(mock, authorize?: false, tenant: tenant.id)

    refute File.exists?(path)
  end

  test "a file still referenced by another test is left alone", %{tenant: tenant} do
    first = create_mock(tenant, %{response_text_body: big_text_body("a")})
    path = first.response_body_file_path

    # An owned path supplied directly is not re-copied, so two rows share it.
    second = create_mock(tenant, %{response_body_file_path: path})
    assert second.response_body_file_path == path

    :ok = Ash.destroy!(second, authorize?: false, tenant: tenant.id)
    assert File.exists?(path)

    :ok = Ash.destroy!(first, authorize?: false, tenant: tenant.id)
    refute File.exists?(path)
  end

  test "an unrelated edit keeps the file", %{tenant: tenant} do
    mock = create_mock(tenant, %{response_text_body: big_text_body("a")})

    updated = update!(mock, tenant, %{name: "renamed"})

    assert updated.response_body_file_path == mock.response_body_file_path
    assert File.exists?(mock.response_body_file_path)
  end
end
