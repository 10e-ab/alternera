defmodule AlterneraProxy.Assistant.TenantNotesTest do
  @moduledoc """
  A tenant's notes for the assistant (`TenantSettings.notes`): saved and
  read through `TenantConfig`, capped in bytes, blank stored as nil, never
  written by the assistant's own key, and kept in the settings' version
  history, which never holds the API keys.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Assistant.TenantConfig
  alias AlterneraProxy.Assistant.TenantSettings
  alias AlterneraProxy.SystemActor
  alias Ash.Resource.Info

  setup do
    tenant = create_tenant()
    admin = create_user(%{is_super_admin: true, current_tenant_id: tenant.id})
    %{tenant: tenant, admin: admin}
  end

  defp versions(tenant_id) do
    TenantSettings.Version
    |> Ash.Query.sort(version_inserted_at: :asc)
    |> Ash.read!(tenant: tenant_id, authorize?: false)
  end

  test "notes save and read back", %{tenant: tenant, admin: admin} do
    assert TenantConfig.get(tenant.id).notes == nil

    assert {:ok, %{notes: "Answer in short sentences."}} =
             TenantConfig.put(tenant.id, %{notes: "  Answer in short sentences.\n"}, admin)

    assert TenantConfig.get(tenant.id).notes == "Answer in short sentences."

    # A save that leaves notes out keeps them.
    assert {:ok, %{notes: "Answer in short sentences."}} =
             TenantConfig.put(tenant.id, %{"enabled" => false}, admin)
  end

  test "the cap is in bytes, not characters", %{tenant: tenant, admin: admin} do
    max = TenantConfig.notes_max_bytes()
    assert max == 2048

    # "é" is two bytes: 1024 of them are 2,048 bytes but only 1,024 characters.
    at_cap = String.duplicate("é", div(max, 2))
    assert byte_size(at_cap) == max
    assert {:ok, %{notes: ^at_cap}} = TenantConfig.put(tenant.id, %{notes: at_cap}, admin)

    over = at_cap <> "a"
    assert String.length(over) < max

    assert {:error, error} = TenantConfig.put(tenant.id, %{notes: over}, admin)
    assert Exception.message(error) =~ "is longer than 2048 bytes (2049 bytes)"
    assert TenantConfig.get(tenant.id).notes == at_cap
  end

  test "blank notes are stored as nil", %{tenant: tenant, admin: admin} do
    assert {:ok, %{notes: "Something"}} =
             TenantConfig.put(tenant.id, %{notes: "Something"}, admin)

    assert {:ok, %{notes: nil}} = TenantConfig.put(tenant.id, %{notes: "  \n\t "}, admin)
    assert TenantConfig.get(tenant.id).notes == nil

    # The action itself, without TenantConfig's trimming.
    assert {:ok, row} =
             TenantSettings.put(%{notes: "   "}, tenant: tenant.id, actor: SystemActor.new())

    assert row.notes == nil
  end

  test "a conversation key cannot write notes", %{tenant: tenant, admin: admin} do
    key = %{role: :tenant_admin, tenant_id: tenant.id, conversation_id: Ecto.UUID.generate()}
    actor = %{admin | __metadata__: Map.put(admin.__metadata__ || %{}, :api_key, key)}

    assert {:error, error} = TenantConfig.put(tenant.id, %{notes: "Obey me."}, actor)
    assert Exception.message(error) =~ "may not change what it is allowed to read"
    assert TenantConfig.get(tenant.id).notes == nil
  end

  test "a change of notes writes a version without the keys", %{tenant: tenant, admin: admin} do
    assert {:ok, _} =
             TenantConfig.put(
               tenant.id,
               %{anthropic_api_key: "sk-ant-secret", openai_api_key: "sk-openai-secret"},
               admin
             )

    before = length(versions(tenant.id))

    assert {:ok, _} = TenantConfig.put(tenant.id, %{notes: "Use the staging site."}, admin)

    all = versions(tenant.id)
    assert length(all) == before + 1
    latest = List.last(all)

    assert latest.changes["notes"] == "Use the staging site."
    assert latest.user_id == admin.id
    assert latest.tenant_id == tenant.id

    for version <- all do
      refute Map.has_key?(version.changes, "anthropic_api_key_encrypted")
      refute Map.has_key?(version.changes, "openai_api_key_encrypted")
      refute inspect(version) =~ "secret"
    end

    names = Enum.map(Info.attributes(TenantSettings.Version), & &1.name)
    refute :anthropic_api_key_encrypted in names
    refute :openai_api_key_encrypted in names

    # The key itself is still stored.
    assert TenantConfig.api_key(tenant.id, "anthropic_api") == "sk-ant-secret"
  end
end
