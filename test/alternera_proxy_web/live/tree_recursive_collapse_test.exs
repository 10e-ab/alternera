defmodule AlterneraProxyWeb.TreeRecursiveCollapseTest do
  @moduledoc """
  Alt/Option-click on a tree node acts on everything BELOW it: closing it all
  if any of it is open, opening it all otherwise. A group acts on its own
  subtree; a leaf row acts on its parent's, so clicking one of the rows you want
  closed closes it and its siblings. The node itself stays as it was — the
  branch is tidied in place, not folded away. The toolbar "Collapse all" button
  clears the tree outright.

  The `recursive: "1"` key is what the `TreeRecursiveToggle` JS hook adds to a
  node's own event when the click carried the Alt modifier, so these tests fire
  the real node elements with that extra value rather than inventing a separate
  event — the same payload the browser produces.

  The assertions are mostly about the URL, because that is where the bug lives:
  the tests and pipelines trees do not prune their expansion param to what is
  visible, so a descendant left behind stays in the link and springs back open
  the next time its parent is expanded.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.Test

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Tree #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "tree_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user}
  end

  # ── tests tree ────────────────────────────────────────────────────────

  describe "tests tree" do
    setup %{tenant: tenant} do
      # One api group with two env groups under it, so there is a real subtree
      # to collapse rather than a single level.
      for env <- ["prod", "staging"], n <- 1..2 do
        create_labeled_test(tenant, %{"api" => "billing", "env" => env}, "#{env}-#{n}")
      end

      :ok
    end

    test "alt-click on a group closes its descendants and stays open itself", %{conn: conn} do
      {:ok, view, _html} = live(conn, tests_tree_url())

      expand(view, "#tree-group-toggle-0")
      expand(view, "#tree-group-toggle-0-0")
      path = expand(view, "#tree-group-toggle-0-1")

      assert param(path, "tests_expanded") |> MapSet.equal?(MapSet.new(~w(0 0.0 0.1)))

      path = alt_click(view, "#tree-group-toggle-0")

      # Both children go — leaving one behind would ride along in the URL and
      # spring back open on the next expand — but "0" stays, so the branch is
      # tidied in place rather than folded away.
      assert param(path, "tests_expanded") |> MapSet.equal?(MapSet.new(~w(0)))
      assert has_element?(view, "#tree-group-toggle-0-0")
    end

    # The use case this gesture exists for: several rows expanded under one
    # group, close them without touching anything else.
    test "alt-click on a test row closes it and its siblings, group stays open", %{
      conn: conn,
      tenant: tenant
    } do
      rows =
        for n <- 1..3 do
          create_labeled_test(tenant, %{"api" => "billing", "env" => "prod"}, "sib-#{n}")
        end

      {:ok, view, _html} = live(conn, tests_tree_url())
      expand(view, "#tree-group-toggle-0")
      expand(view, "#tree-group-toggle-0-0")

      path = Enum.reduce(rows, nil, fn row, _ -> expand(view, leaf_selector(row)) end)
      assert param(path, "tests_expanded") |> Enum.count(&String.contains?(&1, ".t")) == 3

      # Clicked on ONE of the open rows — the other two close with it.
      path = alt_click(view, leaf_selector(hd(rows)))

      assert param(path, "tests_expanded") |> MapSet.equal?(MapSet.new(~w(0 0.0)))
    end

    # Regression: this did nothing at all. A leaf's scope is its parent, the
    # parent is already open, and one level down from it is leaf rows — which a
    # recursive expand does not open — so the set came out identical and the
    # click was swallowed for no effect.
    test "alt-click on a CLOSED row opens it, like a plain click", %{
      conn: conn,
      tenant: tenant
    } do
      row = create_labeled_test(tenant, %{"api" => "billing", "env" => "prod"}, "closed")

      {:ok, view, _html} = live(conn, tests_tree_url())
      expand(view, "#tree-group-toggle-0")
      expand(view, "#tree-group-toggle-0-0")

      path = alt_click(view, leaf_selector(row))

      assert param(path, "tests_expanded") |> Enum.any?(&String.contains?(&1, ".t"))
    end

    test "alt-click toggles: a second one re-opens the groups below", %{conn: conn} do
      {:ok, view, _html} = live(conn, tests_tree_url())

      expand(view, "#tree-group-toggle-0")
      expand(view, "#tree-group-toggle-0-0")

      # Collapsing children leaves the node expanded, so the direction cannot be
      # read from the node itself — it comes from whether anything below is open.
      assert param(alt_click(view, "#tree-group-toggle-0"), "tests_expanded")
             |> MapSet.equal?(MapSet.new(~w(0)))

      assert param(alt_click(view, "#tree-group-toggle-0"), "tests_expanded")
             |> MapSet.equal?(MapSet.new(~w(0 0.0 0.1)))
    end

    test "alt-click on a collapsed group opens it and its direct children", %{conn: conn} do
      {:ok, view, _html} = live(conn, tests_tree_url())

      path = alt_click(view, "#tree-group-toggle-0")

      assert param(path, "tests_expanded") |> MapSet.equal?(MapSet.new(~w(0 0.0 0.1)))
    end

    test "the expand stops one level down, however deep the branch goes", %{
      conn: conn,
      tenant: tenant
    } do
      # api → env → method, so there is a third level for the expand to skip.
      for method <- ["GET", "POST"] do
        create_labeled_test(
          tenant,
          %{"api" => "billing", "env" => "prod", "method" => method},
          "deep-#{method}"
        )
      end

      {:ok, view, _html} = live(conn, "/tests?tests_view=labels&tests_group_by=api,env,method")

      path = alt_click(view, "#tree-group-toggle-0")

      # The env groups open; their method groups do not. Opening the whole
      # branch at once varies per branch, so you could never predict how much
      # one click would give you.
      # The set is the proof, not the markup: a collapsed group still renders
      # its toggle, so `has_element?` cannot tell the two states apart.
      assert param(path, "tests_expanded") |> MapSet.equal?(MapSet.new(~w(0 0.0 0.1)))

      # A second click on the env group opens ITS children — one level at a time.
      path = alt_click(view, "#tree-group-toggle-0-0")
      assert param(path, "tests_expanded") |> Enum.any?(&(&1 =~ ~r/^0\.0\.\d+$/))
    end

    test "a recursive expand leaves the test rows themselves closed", %{conn: conn} do
      {:ok, view, _html} = live(conn, tests_tree_url())

      path = alt_click(view, "#tree-group-toggle-0")

      # Expanding a test row loads its executions and update candidates, so a
      # recursive expand that included leaves would fire a query per test.
      refute param(path, "tests_expanded") |> Enum.any?(&String.contains?(&1, "t"))
    end

    test "a collapsed subtree can be reopened and still renders its rows", %{
      conn: conn,
      tenant: tenant
    } do
      test_record = create_labeled_test(tenant, %{"api" => "billing", "env" => "prod"}, "reopen")

      {:ok, view, _html} = live(conn, tests_tree_url())

      expand(view, "#tree-group-toggle-0")
      expand(view, "#tree-group-toggle-0-0")
      expand(view, leaf_selector(test_record))

      alt_click(view, "#tree-group-toggle-0")

      # The group itself stayed open — only what was under it closed — so the
      # env group is one click away, not two. The collapse freed the cached
      # executions, and re-expanding has to reload them rather than render a hole.
      expand(view, "#tree-group-toggle-0-0")

      html = expand_html(view, leaf_selector(test_record))

      assert html =~ test_record.name
    end

    test "Collapse all clears the tree and drops the param", %{conn: conn} do
      {:ok, view, _html} = live(conn, tests_tree_url())

      expand(view, "#tree-group-toggle-0")
      path = expand(view, "#tree-group-toggle-0-0")
      assert path =~ "tests_expanded"

      # Assert on the patched URL, not the returned markup: the layout's nav
      # links are rendered from the pre-patch URI and still carry the old param.
      view |> element(collapse_all_button()) |> render_click()
      refute assert_patch(view) =~ "tests_expanded"
    end

    test "the Collapse all button only appears while something is expanded", %{conn: conn} do
      {:ok, view, _html} = live(conn, tests_tree_url())

      refute has_element?(view, collapse_all_button())

      expand(view, "#tree-group-toggle-0")
      assert has_element?(view, collapse_all_button())
    end

    test "Collapse all leaves the table view's expanded rows alone", %{
      conn: conn,
      tenant: tenant
    } do
      test_record = create_labeled_test(tenant, %{"api" => "billing", "env" => "prod"}, "row")
      row_param = String.slice(test_record.id, -12, 12)

      {:ok, view, _html} = live(conn, tests_tree_url() <> "&tests_row_expanded=#{row_param}")

      expand(view, "#tree-group-toggle-0")

      view |> element(collapse_all_button()) |> render_click()
      path = assert_patch(view)

      # `test_executions` is shared with the table view's row expansion — the
      # tree clearing itself must not blank a row expanded over there.
      refute path =~ "tests_expanded"
      assert path =~ "tests_row_expanded=#{row_param}"
    end

    defp tests_tree_url, do: "/tests?tests_view=labels&tests_group_by=api,env"

    defp collapse_all_button,
      do: ~s(button[phx-click="collapse_all_labels_nodes"])

    defp leaf_selector(test_record),
      do: ~s([phx-click="toggle_tree_expand"][phx-value-test-id="#{test_record.id}"])

    defp create_labeled_test(tenant, labels, suffix) do
      Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Tree Test #{suffix} #{System.unique_integer([:positive])}",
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
  end

  # ── pipelines tree ────────────────────────────────────────────────

  describe "pipelines tree" do
    setup %{tenant: tenant} do
      for env <- ["prod", "staging"], n <- 1..2 do
        create_labeled_pipeline(tenant, %{"api" => "billing", "env" => env}, "#{env}-#{n}", n)
      end

      :ok
    end

    test "alt-click on a group collapses its descendants out of the URL", %{conn: conn} do
      {:ok, view, _html} = live(conn, pipelines_tree_url())

      expand(view, "#pipelines-tree-group-toggle-0")
      expand(view, "#pipelines-tree-group-toggle-0-0")
      path = expand(view, "#pipelines-tree-group-toggle-0-1")

      assert param(path, "pipelines_expanded") |> MapSet.equal?(MapSet.new(~w(0 0.0 0.1)))

      assert param(alt_click(view, "#pipelines-tree-group-toggle-0"), "pipelines_expanded")
             |> MapSet.equal?(MapSet.new(~w(0)))
    end

    test "alt-click on a pipeline row closes it and its siblings", %{conn: conn} do
      {:ok, view, _html} = live(conn, pipelines_tree_url())

      expand(view, "#pipelines-tree-group-toggle-0")
      expand(view, "#pipelines-tree-group-toggle-0-0")

      rows = leaf_paths(view)
      assert length(rows) == 2
      for row <- rows, do: expand(view, ~s([data-tree-node="leaf"][phx-value-path="#{row}"]))

      path = alt_click(view, ~s([data-tree-node="leaf"][phx-value-path="#{hd(rows)}"]))

      assert param(path, "pipelines_expanded") |> MapSet.equal?(MapSet.new(~w(0 0.0)))
    end

    test "alt-click on a collapsed group opens it and its direct children", %{conn: conn} do
      {:ok, view, _html} = live(conn, pipelines_tree_url())

      path = alt_click(view, "#pipelines-tree-group-toggle-0")

      assert param(path, "pipelines_expanded") |> MapSet.equal?(MapSet.new(~w(0 0.0 0.1)))
    end

    test "the expand stops one level down, however deep the branch goes", %{
      conn: conn,
      tenant: tenant
    } do
      create_labeled_pipeline(
        tenant,
        %{"api" => "billing", "env" => "prod", "method" => "GET"},
        "deep",
        9
      )

      {:ok, view, _html} =
        live(conn, "/pipelines?pipelines_view=labels&pipelines_group_by=api,env,method")

      path = alt_click(view, "#pipelines-tree-group-toggle-0")

      assert param(path, "pipelines_expanded") |> MapSet.equal?(MapSet.new(~w(0 0.0 0.1)))
    end

    test "Collapse all clears the tree and drops the param", %{conn: conn} do
      {:ok, view, _html} = live(conn, pipelines_tree_url())

      expand(view, "#pipelines-tree-group-toggle-0")
      assert expand(view, "#pipelines-tree-group-toggle-0-0") =~ "pipelines_expanded"

      view |> element(~s(button[phx-click="collapse_all_labels_nodes"])) |> render_click()
      refute assert_patch(view) =~ "pipelines_expanded"
    end

    test "alt-click on a CLOSED row opens it, like a plain click", %{conn: conn} do
      {:ok, view, _html} = live(conn, pipelines_tree_url())

      expand(view, "#pipelines-tree-group-toggle-0")
      expand(view, "#pipelines-tree-group-toggle-0-0")

      row = hd(leaf_paths(view))
      path = alt_click(view, ~s([data-tree-node="leaf"][phx-value-path="#{row}"]))

      assert param(path, "pipelines_expanded") |> Enum.member?(row)
    end

    defp pipelines_tree_url, do: "/pipelines?pipelines_view=labels&pipelines_group_by=api,env"

    defp leaf_paths(view) do
      view
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.find(~s([data-tree-node="leaf"]))
      |> Floki.attribute("phx-value-path")
    end

    # `insert_pipeline/1` builds a fixed attribute map and drops `:labels`,
    # so the tree would put every pipeline in one "(no env)" group.
    defp create_labeled_pipeline(tenant, labels, suffix, priority) do
      AlterneraProxy.Pipelines.Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "R-#{suffix}",
          host_pattern: "#{suffix}.example.com",
          priority: 10 * priority,
          enabled: true,
          labels: labels
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)
    end
  end

  # ── search tree ───────────────────────────────────────────────────────

  describe "search tree" do
    test "alt-click on a host group takes its path groups and leaf state with it", %{
      conn: conn,
      tenant: tenant
    } do
      host = "recursive.example.test"

      # Two exchanges per path: a path group holding a single exchange collapses
      # straight to a leaf, and this needs a real second level.
      ex1 = create_http_exchange(tenant, %{url: "https://#{host}/one?q=1"})
      create_http_exchange(tenant, %{url: "https://#{host}/one?q=2"})
      create_http_exchange(tenant, %{url: "https://#{host}/two?q=1"})
      create_http_exchange(tenant, %{url: "https://#{host}/two?q=2"})

      view = mount_tree(conn)

      host_toggle = search_group_toggle([{"host", host}])
      expand(view, host_toggle)
      expand(view, search_group_toggle([{"host", host}, {"path", "/one"}]))
      path = expand(view, "#search-tree-exchange-#{ex1.id}")

      assert path =~ "search_tree_expanded"
      assert path =~ "search_tree_exchanges"

      path = alt_click(view, host_toggle)

      # The nested path group goes, and so do the leaf's id and its cached body.
      # `prune_expansion_state/1` cannot do that second part: the host stays
      # expanded, so its rows still count as visible.
      assert param(path, "search_tree_expanded") |> MapSet.size() == 1
      refute path =~ "search_tree_exchanges"
    end

    test "alt-click on an exchange row closes it and its siblings", %{
      conn: conn,
      tenant: tenant
    } do
      host = "siblings.example.test"
      ex1 = create_http_exchange(tenant, %{url: "https://#{host}/one?q=1"})
      ex2 = create_http_exchange(tenant, %{url: "https://#{host}/one?q=2"})

      view = mount_tree(conn)

      expand(view, search_group_toggle([{"host", host}]))
      expand(view, search_group_toggle([{"host", host}, {"path", "/one"}]))
      expand(view, "#search-tree-exchange-#{ex1.id}")
      path = expand(view, "#search-tree-exchange-#{ex2.id}")

      assert path =~ "search_tree_exchanges"

      path = alt_click(view, "#search-tree-exchange-#{ex1.id}")

      # Both rows closed; the path group they sit in is still open.
      refute path =~ "search_tree_exchanges"
      assert param(path, "search_tree_expanded") |> MapSet.size() == 2
    end

    test "alt-click on a collapsed host opens the path groups below it", %{
      conn: conn,
      tenant: tenant
    } do
      host = "expand.example.test"
      create_http_exchange(tenant, %{url: "https://#{host}/one?q=1"})
      create_http_exchange(tenant, %{url: "https://#{host}/one?q=2"})

      view = mount_tree(conn)

      alt_click(view, search_group_toggle([{"host", host}]))

      assert has_element?(view, search_group_toggle([{"host", host}, {"path", "/one"}]))
    end

    test "a recursive expand leaves the exchange rows themselves closed", %{
      conn: conn,
      tenant: tenant
    } do
      host = "leaves.example.test"
      create_http_exchange(tenant, %{url: "https://#{host}/one?q=1"})
      create_http_exchange(tenant, %{url: "https://#{host}/one?q=2"})

      view = mount_tree(conn)

      # Each expanded leaf fetches its own body, so a recursive expand must not
      # open them.
      refute alt_click(view, search_group_toggle([{"host", host}])) =~ "search_tree_exchanges"
      assert has_element?(view, search_group_toggle([{"host", host}, {"path", "/one"}]))
    end

    test "Collapse all clears the tree and drops the tree param", %{
      conn: conn,
      tenant: tenant
    } do
      host = "collapse-all.example.test"
      create_http_exchange(tenant, %{url: "https://#{host}/one"})
      create_http_exchange(tenant, %{url: "https://#{host}/two"})

      view = mount_tree(conn)

      refute has_element?(view, "#search-tree-collapse-all")

      expand(view, search_group_toggle([{"host", host}]))
      assert has_element?(view, "#search-tree-collapse-all")

      view |> element("#search-tree-collapse-all") |> render_click()

      refute assert_patch(view) =~ "search_tree_expanded"
      refute has_element?(view, "#search-tree-collapse-all")
    end

    test "alt-click on a CLOSED exchange row opens it, like a plain click", %{
      conn: conn,
      tenant: tenant
    } do
      host = "closed-row.example.test"
      ex1 = create_http_exchange(tenant, %{url: "https://#{host}/one?q=1"})
      create_http_exchange(tenant, %{url: "https://#{host}/one?q=2"})

      view = mount_tree(conn)

      expand(view, search_group_toggle([{"host", host}]))
      expand(view, search_group_toggle([{"host", host}, {"path", "/one"}]))

      path = alt_click(view, "#search-tree-exchange-#{ex1.id}")

      assert path =~ "search_tree_exchanges"
    end

    # Mounts /search and switches to tree mode, which loads the current result
    # set synchronously — no async search task to poll for.
    defp mount_tree(conn) do
      {:ok, view, _html} = live(conn, "/search")
      render_click(view, "set_view_mode", %{"mode" => "tree"})
      assert_patch(view)
      view
    end

    # Mirrors SearchLive's content-keyed path segments.
    defp search_group_toggle(key_values) do
      dom_path =
        Enum.map_join(key_values, "-", fn {key, value} ->
          "g" <> Integer.to_string(:erlang.phash2({key, value}, 1_000_000_000), 36)
        end)

      "#search-tree-group-toggle-#{dom_path}"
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

  # ── shared helpers ────────────────────────────────────────────────────

  # Clicks a node normally and returns the patched URL.
  defp expand(view, selector) do
    view |> element(selector) |> render_click()
    assert_patch(view)
  end

  defp expand_html(view, selector) do
    view |> element(selector) |> render_click()
  end

  # Clicks a node the way the JS hook does when Alt is held: the node's own
  # event and values, plus `recursive: "1"`.
  defp alt_click(view, selector) do
    view |> element(selector) |> render_click(%{"recursive" => "1"})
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
end
