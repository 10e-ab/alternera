defmodule AlterneraProxy.Search.TableLayoutTest do
  use AlterneraProxy.DataCase, async: true
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Search.{SavedSearch, TableLayout, TableLayoutDefault}

  setup do
    tenant = create_tenant(%{name: "Layout Tenant #{System.unique_integer([:positive])}"})
    owner = create_user(%{current_tenant_id: tenant.id})
    other = create_user(%{current_tenant_id: tenant.id})
    {:ok, tenant: tenant, owner: owner, other: other}
  end

  defp create_layout(tenant, user, attrs \\ %{}) do
    attrs =
      Map.merge(
        %{
          name: "Layout #{System.unique_integer([:positive])}",
          search_type: "http",
          columns: [%{key: "url", width: nil}, %{key: "status", width: 120}]
        },
        attrs
      )

    TableLayout.create(attrs, actor: user, tenant: tenant.id)
  end

  defp read_all(tenant, user) do
    Ash.read!(TableLayout, actor: user, tenant: tenant.id)
  end

  describe "columns" do
    test "are stored as string-keyed maps, and the creator owns the layout", ctx do
      {:ok, layout} = create_layout(ctx.tenant, ctx.owner)

      assert layout.user_id == ctx.owner.id

      assert layout.columns == [
               %{"key" => "url", "width" => nil},
               %{"key" => "status", "width" => 120}
             ]
    end

    test "refuse an empty list, a key named twice, a bad key and an out-of-range width", ctx do
      for columns <- [
            [],
            [%{key: "url"}, %{key: "url"}],
            [%{key: "Not A Slug"}],
            [%{key: "url", width: 5}],
            [%{key: "url", width: 12.5}]
          ] do
        assert {:error, %Ash.Error.Invalid{}} =
                 create_layout(ctx.tenant, ctx.owner, %{columns: columns}),
               "accepted #{inspect(columns)}"
      end
    end
  end

  describe "fit and fill column" do
    test "default to fitting the window and the type's own fill column", ctx do
      {:ok, layout} = create_layout(ctx.tenant, ctx.owner)
      assert %{fit: "window", fill_column: nil} = layout
    end

    test "refuse a fit other than window or scroll, and a fill column that is not a slug", ctx do
      assert {:error, %Ash.Error.Invalid{}} =
               create_layout(ctx.tenant, ctx.owner, %{fit: "sideways"})

      assert {:error, %Ash.Error.Invalid{}} =
               create_layout(ctx.tenant, ctx.owner, %{fill_column: "Not A Slug"})

      assert {:ok, %{fit: "scroll", fill_column: "status"}} =
               create_layout(ctx.tenant, ctx.owner, %{fit: "scroll", fill_column: "status"})
    end
  end

  describe "policies" do
    test "another member reads a shared layout but not a personal one", ctx do
      {:ok, personal} = create_layout(ctx.tenant, ctx.owner, %{shared: false})
      {:ok, shared} = create_layout(ctx.tenant, ctx.owner, %{shared: true})

      ids = ctx.tenant |> read_all(ctx.other) |> Enum.map(& &1.id)
      assert shared.id in ids
      refute personal.id in ids
    end

    test "only the owner updates or deletes a layout", ctx do
      {:ok, shared} = create_layout(ctx.tenant, ctx.owner, %{shared: true})

      assert {:error, %Ash.Error.Forbidden{}} =
               TableLayout.update(shared, %{name: "Renamed"},
                 actor: ctx.other,
                 tenant: ctx.tenant.id
               )

      assert {:error, %Ash.Error.Forbidden{}} =
               TableLayout.destroy(shared, actor: ctx.other, tenant: ctx.tenant.id)

      assert {:ok, %{name: "Renamed"}} =
               TableLayout.update(shared, %{name: "Renamed"},
                 actor: ctx.owner,
                 tenant: ctx.tenant.id
               )
    end
  end

  describe "defaults" do
    test "setting a default again replaces it, one per user and type", ctx do
      {:ok, first} = create_layout(ctx.tenant, ctx.owner)
      {:ok, second} = create_layout(ctx.tenant, ctx.owner)

      {:ok, _} = TableLayoutDefault.set("http", first.id, actor: ctx.owner, tenant: ctx.tenant.id)

      {:ok, _} =
        TableLayoutDefault.set("http", second.id, actor: ctx.owner, tenant: ctx.tenant.id)

      assert [%{table_layout_id: id, user_id: user_id}] =
               Ash.read!(TableLayoutDefault, actor: ctx.owner, tenant: ctx.tenant.id)

      assert id == second.id
      assert user_id == ctx.owner.id
      assert [] == Ash.read!(TableLayoutDefault, actor: ctx.other, tenant: ctx.tenant.id)
    end
  end

  describe "deleting a layout" do
    test "unlinks the saved searches that open with it and drops the defaults naming it", ctx do
      {:ok, layout} = create_layout(ctx.tenant, ctx.owner, %{shared: true})

      {:ok, _} =
        TableLayoutDefault.set("http", layout.id, actor: ctx.other, tenant: ctx.tenant.id)

      saved =
        SavedSearch
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "Linked",
            query_structure: %{"comb" => "and", "cond" => [], "enabled" => true, "g" => []},
            tenant_id: ctx.tenant.id,
            user_id: ctx.owner.id,
            table_layout_id: layout.id
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      :ok = TableLayout.destroy(layout, actor: ctx.owner, tenant: ctx.tenant.id)

      assert %{table_layout_id: nil} = Ash.reload!(saved, authorize?: false)
      assert [] == Ash.read!(TableLayoutDefault, actor: ctx.other, tenant: ctx.tenant.id)
    end
  end
end
