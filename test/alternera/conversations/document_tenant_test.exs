defmodule Alternera.Conversations.DocumentTenantTest do
  @moduledoc "A document goes on nothing of another tenant (`Changes.InTenant`)."
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Conversations.Document
  alias Alternera.Landscape.Systems

  test "a file or a page of another tenant's system is refused; of one's own it is kept" do
    [ours, theirs] =
      for _ <- 1..2 do
        tenant = create_tenant()
        admin = create_user(%{current_tenant_id: tenant.id})
        {:ok, system} = Systems.create(tenant.id, admin, %{key: "crm", name: "CRM"})
        %{tenant: tenant, admin: admin, system: system}
      end

    create = fn action, attrs ->
      Document
      |> Ash.Changeset.for_create(action, attrs, actor: ours.admin, tenant: ours.tenant.id)
      |> Ash.create()
    end

    for {action, attrs} <- [
          upload: %{name: "a.txt", media_type: "text/plain", data: "hello"},
          write: %{name: "Notes", body: "hello"}
        ] do
      assert {:error, %Ash.Error.Invalid{} = error} =
               create.(action, Map.put(attrs, :system_id, theirs.system.id))

      assert Exception.message(error) =~ "this tenant"
      assert {:ok, _document} = create.(action, Map.put(attrs, :system_id, ours.system.id))
    end
  end
end
