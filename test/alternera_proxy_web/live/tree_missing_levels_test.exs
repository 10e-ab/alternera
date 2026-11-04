defmodule AlterneraProxyWeb.TreeMissingLevelsTest do
  @moduledoc """
  Opening a tree group whose only child is a level the rows have no value for
  ("(no app)") opens that level too, on down to the first level with a real
  choice in it, and opens the row at the bottom when it is the only one. The
  rule itself is `TreePaths.missing_chain/1`; these check that each of the
  three trees — tests, pipelines, search — applies it on a plain click.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.Test

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Tree #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "tree_missing_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  describe "tests tree" do
    test "opening a group walks through the missing levels and opens the test", %{
      conn: conn,
      tenant: tenant
    } do
      test_record = create_labeled_test(tenant, %{"api" => "billing"})

      {:ok, view, _html} = live(conn, "/tests?tests_view=labels&tests_group_by=api,env,method")

      path = expand(view, "#tree-group-toggle-0")

      assert param(path, "tests_expanded") ==
               MapSet.new(~w(0 0.0 0.0.0 0.0.0.t0))

      # The row's details only render once it is open.
      assert has_element?(view, "#copy-tree-test-id-#{test_record.id}")
    end

    test "a level with real values stops the walk", %{conn: conn, tenant: tenant} do
      create_labeled_test(tenant, %{"api" => "billing", "env" => "prod"})
      create_labeled_test(tenant, %{"api" => "billing"})

      {:ok, view, _html} = live(conn, "/tests?tests_view=labels&tests_group_by=api,env,method")

      assert param(expand(view, "#tree-group-toggle-0"), "tests_expanded") == MapSet.new(~w(0))
    end
  end

  describe "pipelines tree" do
    test "opening a group walks through the missing levels and opens the pipeline", %{
      conn: conn,
      tenant: tenant
    } do
      create_labeled_pipeline(tenant, %{"api" => "billing"}, "only")

      {:ok, view, _html} =
        live(conn, "/pipelines?pipelines_view=labels&pipelines_group_by=api,env,method")

      path = expand(view, "#pipelines-tree-group-toggle-0")

      assert param(path, "pipelines_expanded") == MapSet.new(~w(0 0.0 0.0.0 0.0.0.r0))
    end

    test "several pipelines at the bottom stay closed", %{conn: conn, tenant: tenant} do
      create_labeled_pipeline(tenant, %{"api" => "billing"}, "one")
      create_labeled_pipeline(tenant, %{"api" => "billing"}, "two")

      {:ok, view, _html} =
        live(conn, "/pipelines?pipelines_view=labels&pipelines_group_by=api,env")

      path = expand(view, "#pipelines-tree-group-toggle-0")

      assert param(path, "pipelines_expanded") == MapSet.new(~w(0 0.0))
    end

    test "collapsing still closes only the clicked group", %{conn: conn, tenant: tenant} do
      create_labeled_pipeline(tenant, %{"api" => "billing"}, "only")

      {:ok, view, _html} =
        live(conn, "/pipelines?pipelines_view=labels&pipelines_group_by=api,env")

      expand(view, "#pipelines-tree-group-toggle-0")
      path = expand(view, "#pipelines-tree-group-toggle-0")

      assert param(path, "pipelines_expanded") == MapSet.new(~w(0.0 0.0.r0))
    end
  end

  describe "search tree" do
    test "opening a (no host) group opens its only exchange", %{conn: conn, tenant: tenant} do
      exchange = create_http_exchange(tenant, %{url: "relative-only"})

      {:ok, view, _html} = live(conn, "/search")
      render_click(view, "set_view_mode", %{"mode" => "tree"})
      assert_patch(view)

      toggle =
        "#search-tree-group-toggle-g" <>
          Integer.to_string(:erlang.phash2({"host", "(no host)"}, 1_000_000_000), 36)

      path = expand(view, toggle)

      # The URL carries a short tail of the id, so the details panel is the proof.
      assert param(path, "search_tree_exchanges") |> MapSet.size() == 1
      assert has_element?(view, "#search-tree-exchange-details-#{exchange.id}")
    end

    test "a host whose only path is a real value opens one level", %{conn: conn, tenant: tenant} do
      host = "real.example.test"

      # Two exchanges, so the path level stays a group rather than a lone row.
      create_http_exchange(tenant, %{url: "https://#{host}/one?q=1"})
      create_http_exchange(tenant, %{url: "https://#{host}/one?q=2"})

      {:ok, view, _html} = live(conn, "/search")
      render_click(view, "set_view_mode", %{"mode" => "tree"})
      assert_patch(view)

      toggle =
        "#search-tree-group-toggle-g" <>
          Integer.to_string(:erlang.phash2({"host", host}, 1_000_000_000), 36)

      path = expand(view, toggle)

      assert param(path, "search_tree_expanded") |> MapSet.size() == 1
      refute path =~ "search_tree_exchanges"
    end
  end

  defp expand(view, selector) do
    view |> element(selector) |> render_click()
    assert_patch(view)
  end

  defp param(path, key) do
    path
    |> URI.parse()
    |> Map.get(:query)
    |> Kernel.||("")
    |> URI.decode_query()
    |> Map.get(key, "")
    |> String.split(",", trim: true)
    |> MapSet.new()
  end

  defp create_labeled_test(tenant, labels) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Missing Levels #{System.unique_integer([:positive])}",
        type: :mock,
        enabled: true,
        priority: 50,
        status_code: 200,
        response_text_body: ~s({"ok": true}),
        labels: labels,
        conditions: %{"0" => %{"type" => "method", "value" => "GET"}}
      },
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp create_labeled_pipeline(tenant, labels, suffix) do
    AlterneraProxy.Pipelines.Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "R-#{suffix}",
        host_pattern: "#{suffix}.example.com",
        priority: 10,
        enabled: true,
        labels: labels
      },
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp create_http_exchange(tenant, attrs) do
    attrs =
      Map.merge(
        %{
          tenant_id: tenant.id,
          method: "GET",
          url: "https://example.com",
          status_code: 200,
          response_time_us: 100,
          client_ip: "127.0.0.1",
          request_headers: %{"user-agent" => "test-client"},
          response_headers: %{"content-type" => "application/json"},
          requested_at: DateTime.utc_now(),
          responded_at: DateTime.utc_now()
        },
        attrs
      )

    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end
end
