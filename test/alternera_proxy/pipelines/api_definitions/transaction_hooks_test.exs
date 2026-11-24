defmodule AlterneraProxy.Pipelines.ApiDefinitions.TransactionHooksTest do
  @moduledoc """
  An API definition written inside a transaction of its own
  (`ApiDefinitions.create/2`, `ApiDefinitions.Versions.release/4`) logs no
  Ash warning about a hook run inside a surrounding transaction, and a
  created definition is announced once that transaction committed.
  """

  # async: false — sets a global module log level on `Ash.Changeset` to see its warning.
  use AlterneraProxy.DataCase, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.Versions
  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.TestHelpers

  setup do
    {:ok, _pid} = SettingsCache.start_test_instance(self())

    tenant = TestHelpers.create_tenant()
    user = TestHelpers.create_user(%{current_tenant_id: tenant.id})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    opts = [actor: user, tenant: tenant.id]

    {:ok, _schema} =
      Schema.create(
        %{tenant_id: tenant.id, name: "common/Address", body: %{"type" => "object"}},
        opts
      )

    # The test log level is `:none`: let Ash's transaction-hook warning through.
    Logger.put_module_level(Ash.Changeset, :warning)
    on_exit(fn -> Logger.delete_module_level(Ash.Changeset) end)

    {:ok, tenant: tenant, user: user, opts: opts}
  end

  test "a release logs no warning about its hook inside the transaction", ctx do
    {:ok, definitions} = ApiDefinition.list_for_tenant(ctx.tenant.id, ctx.opts)
    common = Enum.find(definitions, &(&1.namespace == "common"))

    log =
      capture_log([level: :warning], fn ->
        assert {:ok, _release} =
                 Versions.release(ctx.tenant.id, common.id, "1.0.0", actor: ctx.user)
      end)

    refute log =~ "after_transaction"
  end

  test "a created definition is announced once committed, with no warning", ctx do
    tenant_id = ctx.tenant.id
    Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, ApiDefinitions.topic(tenant_id))
    Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, ApiDefinitions.change_topic(tenant_id))

    log =
      capture_log([level: :warning], fn ->
        assert {:ok, definition} =
                 ApiDefinition.create(
                   %{
                     tenant_id: tenant_id,
                     name: "Shared",
                     namespace: "shared",
                     document: %{
                       "openapi" => "3.1.0",
                       "info" => %{"title" => "Shared", "version" => "1"},
                       "paths" => %{}
                     }
                   },
                   ctx.opts
                 )

        send(self(), {:made, definition})
      end)

    refute log =~ "after_transaction"
    assert_receive {:made, definition}
    id = to_string(definition.id)
    assert_receive {:api_definitions_changed, ^tenant_id}
    assert_receive {:api_definition_changed, ^tenant_id, ^id, %{}}
  end
end
