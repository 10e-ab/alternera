defmodule Alternera.Conversations.DocumentLimitsTest do
  @moduledoc """
  What a tenant's uploaded documents may take, and how many files one subject
  may have (`Conversations.Changes.WithinDocumentLimits`).
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Conversations.Changes.WithinDocumentLimits
  alias Alternera.Conversations.Document
  alias Alternera.Conversations.Threads
  alias Alternera.Landscape.Systems
  alias Alternera.ScopedEnv

  setup do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, crm} = Systems.create(tenant.id, admin, %{key: "crm", name: "CRM"})
    %{tenant: tenant, admin: admin, erp: {:system, erp.id}, crm: {:system, crm.id}}
  end

  defp upload(ctx, subject, bytes) do
    Threads.upload(ctx.tenant.id, ctx.admin, subject, %{
      name: "notes.txt",
      media_type: "text/plain",
      data: String.duplicate("a", bytes)
    })
  end

  test "an upload past the tenant's limit is refused and stores nothing", ctx do
    ScopedEnv.put_test_override(:storage_limits, documents_max_bytes: 100)

    assert {:ok, _} = upload(ctx, ctx.erp, 60)
    # The limit is the tenant's: another system has no room of its own.
    assert {:error, error} = upload(ctx, ctx.crm, 60)
    assert Exception.message(error) =~ "100 bytes in all"
    assert WithinDocumentLimits.used(ctx.tenant.id) == 60

    assert {:ok, _} = upload(ctx, ctx.crm, 40)

    # Another tenant's documents are not counted here.
    other = create_tenant()
    assert WithinDocumentLimits.used(other.id) == 0
  end

  test "a subject takes so many files, and a page is not one", ctx do
    ScopedEnv.put_test_override(:storage_limits, documents_per_subject: 2)

    assert {:ok, _} = upload(ctx, ctx.erp, 1)
    assert {:ok, first} = upload(ctx, ctx.erp, 1)
    assert {:error, error} = upload(ctx, ctx.erp, 1)
    assert Exception.message(error) =~ "2 files here already"

    assert {:ok, _} = upload(ctx, ctx.crm, 1)

    assert {:ok, _page} =
             Threads.write_page(ctx.tenant.id, ctx.admin, ctx.erp, %{name: "Page", body: ""})

    Ash.destroy!(first, actor: ctx.admin, tenant: ctx.tenant.id)
    assert {:ok, _} = upload(ctx, ctx.erp, 1)
  end

  test "an import is held to the limit, but may write a file it brought again", ctx do
    ScopedEnv.put_test_override(:storage_limits, documents_max_bytes: 100)
    {:system, system_id} = ctx.erp
    system = Alternera.SystemActor.new()

    import_file = fn bytes ->
      Ash.create(
        Document,
        %{
          system_id: system_id,
          kind: :file,
          name: "a.txt",
          author_name: "Someone",
          data: String.duplicate("a", bytes)
        },
        action: :import,
        actor: system,
        tenant: ctx.tenant.id
      )
    end

    assert {:ok, stored} = import_file.(80)
    assert {:error, _} = import_file.(80)

    again = fn bytes ->
      Ash.update(stored, %{data: String.duplicate("b", bytes)},
        action: :import_update,
        actor: system,
        tenant: ctx.tenant.id
      )
    end

    assert {:ok, _} = again.(90)
    assert {:error, _} = again.(110)
  end
end
