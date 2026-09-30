defmodule ReactiveProxy.Testing.VariableSecretConversionTest do
  @moduledoc """
  Unticking Secret on a variable whose ciphertext can no longer be decrypted
  failed even when a fresh value was typed, although the error told the user
  to do exactly that. A fresh value now replaces the ciphertext without
  decrypting it.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Repo
  alias ReactiveProxy.Testing.Variable

  setup do
    tenant = ReactiveProxy.TestHelpers.create_tenant()

    var =
      Variable
      |> Ash.Changeset.for_create(
        :create,
        %{key: "ROTATED_SECRET", value: "old", is_secret: true, is_global: true},
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id, authorize?: false)

    # Simulate a rotated CLOAK_KEY: the stored ciphertext no longer decrypts.
    {1, _} =
      Repo.update_all(
        from(v in "variables", where: v.id == type(^var.id, :binary_id)),
        set: [encrypted_value: "not-a-ciphertext"]
      )

    # The struct in hand still carries the good ciphertext; the resource
    # reads it from the record it is given, so reload.
    var = Ash.get!(Variable, var.id, tenant: tenant.id, authorize?: false)

    %{tenant: tenant, var: var}
  end

  test "a fresh value converts an undecryptable secret to plain", %{tenant: tenant, var: var} do
    assert {:ok, updated} =
             var
             |> Ash.Changeset.for_update(:update, %{is_secret: false, value: "fresh"},
               tenant: tenant.id,
               authorize?: false
             )
             |> Ash.update()

    assert updated.is_secret == false
    assert updated.value == "fresh"
    assert updated.encrypted_value == nil
  end

  test "without a fresh value the conversion is still refused", %{tenant: tenant, var: var} do
    assert {:error, error} =
             var
             |> Ash.Changeset.for_update(:update, %{is_secret: false},
               tenant: tenant.id,
               authorize?: false
             )
             |> Ash.update()

    assert Exception.message(error) =~ "stored value cannot be decrypted"
  end
end
