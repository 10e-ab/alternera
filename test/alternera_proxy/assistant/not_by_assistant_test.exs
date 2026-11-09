defmodule AlterneraProxy.Assistant.NotByAssistantTest do
  @moduledoc """
  The assistant's conversation key may not widen what it may read: the
  tenant refuses any change to its masking group (assistant_data_access,
  the mask and redaction lists) made with that key, on every action that
  accepts them, even for a super admin. Anyone else keeps the usual rules.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Assistant.TenantConfig
  alias AlterneraProxy.Assistant.ToolScope

  setup do
    tenant = create_tenant()
    admin = create_user(%{is_super_admin: true, current_tenant_id: tenant.id})
    %{tenant: tenant, admin: admin}
  end

  defp with_key(user, key),
    do: %{user | __metadata__: Map.put(user.__metadata__ || %{}, :api_key, key)}

  defp conversation_key(tenant),
    do: %{role: :tenant_admin, tenant_id: tenant.id, conversation_id: Ecto.UUID.generate()}

  defp update(tenant, action, params, actor) do
    tenant
    |> Ash.Changeset.for_update(action, params, actor: actor)
    |> Ash.update()
  end

  for action <- [:update_masking, :update] do
    test "#{action}: a conversation key may not raise assistant_data_access", ctx do
      actor = with_key(ctx.admin, conversation_key(ctx.tenant))

      assert {:error, error} =
               update(ctx.tenant, unquote(action), %{assistant_data_access: :unmasked}, actor)

      assert Exception.message(error) =~ "may not change what it is allowed to read"
    end

    test "#{action}: a conversation key may not loosen the mask list", ctx do
      actor = with_key(ctx.admin, conversation_key(ctx.tenant))
      assert {:error, _} = update(ctx.tenant, unquote(action), %{mask_headers: []}, actor)
    end
  end

  test "a conversation key may still change other settings", ctx do
    actor = with_key(ctx.admin, conversation_key(ctx.tenant))
    assert {:ok, tenant} = update(ctx.tenant, :update, %{name: "Renamed by the assistant"}, actor)
    assert tenant.name == "Renamed by the assistant"
  end

  test "a conversation key may not let card tools run without a card", ctx do
    actor = with_key(ctx.admin, conversation_key(ctx.tenant))

    assert {:error, error} =
             ctx.admin
             |> Ash.Changeset.for_update(
               :update_assistant_preferences,
               %{assistant_auto_approve: [:deletes]},
               actor: actor
             )
             |> Ash.update()

    assert Exception.message(error) =~ "assistant_auto_approve"

    assert {:error, _} =
             TenantConfig.put(
               ctx.tenant.id,
               %{auto_approve: [:writes]},
               actor
             )

    assert {:ok, user} =
             Ash.update(ctx.admin, %{assistant_auto_approve: [:deletes]},
               action: :update_assistant_preferences,
               actor: ctx.admin
             )

    assert user.assistant_auto_approve == [:deletes]
  end

  test "the same super admin without the conversation key may change it", ctx do
    assert {:ok, tenant} =
             update(ctx.tenant, :update_masking, %{assistant_data_access: :masked}, ctx.admin)

    assert tenant.assistant_data_access == :masked

    ordinary = with_key(ctx.admin, %{role: :tenant_admin, tenant_id: ctx.tenant.id})

    assert {:ok, _} =
             update(tenant, :update_masking, %{assistant_data_access: :unmasked}, ordinary)
  end

  test "the tools that would widen access are never offered to the assistant" do
    for tool <- [:update_tenant_masking, :import_apply, :add_tenant_member, :update_member_role] do
      for level <- [:config_only, :masked, :unmasked] do
        refute tool in ToolScope.narrow([tool], %{conversation_id: "c"}, level)
      end
    end
  end
end
