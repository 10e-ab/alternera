defmodule Alternera.Mcp.TestRefactorToolsTest do
  @moduledoc """
  The tools over every mock and spy at once: `grep_tests`,
  `find_test_references`, `lint_tests` (`Mcp.TestExploreTools`), the change
  sets (`check_test_changes`, `rename_in_tests`, `replace_in_tests`,
  `replay_test_changes`, `save_test_changes`, `Mcp.TestRefactorTools`) and
  `list_tests`' short rows.
  """
  use Alternera.DataCase, async: true

  alias Alternera.ListFixtures
  alias Alternera.Mcp.TestExploreTools
  alias Alternera.Mcp.TestingTools
  alias Alternera.Mcp.TestRefactorTools
  alias Alternera.TestHelpers
  alias Alternera.Testing.Test

  setup do
    tenant = TestHelpers.create_tenant(%{mask_headers: ["authorization"]})
    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    %{tenant: tenant, actor: TestHelpers.member_with_key(tenant, :tenant_admin)}
  end

  defp run(ctx, resource \\ TestRefactorTools, action, args) do
    resource
    |> Ash.ActionInput.for_action(action, args, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  defp mock(ctx, name, attrs \\ %{}) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: name,
          type: :mock,
          enabled: true,
          priority: 100,
          status_code: 200,
          response_text_body: "{}",
          conditions: %{
            "0" => %{"type" => "method", "operator" => "equals", "value" => "GET"},
            "1" => %{"type" => "path", "operator" => "equals", "pattern" => "/orders"}
          }
        },
        attrs
      ),
      authorize?: false,
      tenant: ctx.tenant.id
    )
    |> Ash.create!()
  end

  defp stored(ctx, test), do: Ash.get!(Test, test.id, authorize?: false, tenant: ctx.tenant.id)

  defp text(ctx, test) do
    {:ok, %{text: text}} = run(ctx, TestingTools, :get_test, %{test_id: test.id, as_text: true})
    text
  end

  describe "list_tests" do
    test "short rows with total and truncated; detail answers them whole", ctx do
      mock(ctx, "first")
      mock(ctx, "second", %{priority: 200})

      assert {:ok, %{tests: [row], count: 1, total: 2, truncated: true}} =
               run(ctx, TestingTools, :list_tests, %{limit: 1})

      assert row.name == "first"
      assert row.conditions == ["method equals GET", "path equals /orders"]
      refute Map.has_key?(row, :response_text_body)

      assert {:ok, %{tests: [whole | _]}} = run(ctx, TestingTools, :list_tests, %{detail: true})
      assert whole.response_text_body == "{}"
    end
  end

  describe "grep_tests and find_test_references" do
    test "a hit names its test, line and field", ctx do
      mock(ctx, "orders", %{host_pattern: "api.example.com"})
      mock(ctx, "users")

      assert {:ok, found} = run(ctx, TestExploreTools, :grep_tests, %{pattern: "api\\.example"})
      assert [%{test: "orders", field: "host_pattern"}] = found.matches
      assert found.searched == 2

      assert {:ok, found} = run(ctx, TestExploreTools, :grep_tests, %{pattern: "/orders"})
      assert found.count == 2
      assert Enum.all?(found.matches, &(&1.field == "conditions[1]"))
    end

    test "a masked value is searched as the mask", ctx do
      mock(ctx, "authorized", %{response_headers: %{"Authorization" => "Bearer s3cret"}})
      viewer = TestHelpers.member_with_key(ctx.tenant, :test_admin)
      ctx = %{ctx | actor: viewer}

      assert {:ok, %{count: 0}} = run(ctx, TestExploreTools, :grep_tests, %{pattern: "s3cret"})

      assert {:ok, %{count: 1}} =
               run(ctx, TestExploreTools, :grep_tests, %{pattern: "Authorization"})
    end

    test "references by host, path and header", ctx do
      mock(ctx, "pinned", %{host_pattern: "*.example.com"})
      mock(ctx, "anywhere", %{response_headers: %{"X-Trace" => "1"}})

      assert {:ok, hosts} =
               run(ctx, TestExploreTools, :find_test_references, %{
                 kind: "host",
                 name: "api.example.com"
               })

      assert [%{test: "pinned", in: "host_pattern"}] = hosts.places
      assert hosts.any_host.count == 1

      assert {:ok, paths} =
               run(ctx, TestExploreTools, :find_test_references, %{kind: "path", name: "/orders"})

      assert paths.count == 2

      assert {:ok, headers} =
               run(ctx, TestExploreTools, :find_test_references, %{
                 kind: "header",
                 name: "x-trace"
               })

      assert [%{test: "anywhere", in: "response_headers"}] = headers.places
    end
  end

  describe "lint_tests" do
    test "shadowed, duplicate, unconditioned and missing variables", ctx do
      broad =
        mock(ctx, "broad", %{
          priority: 10,
          conditions: %{
            "0" => %{"type" => "path", "operator" => "starts_with", "pattern" => "/orders"}
          }
        })

      narrow = mock(ctx, "narrow")
      twin = mock(ctx, "twin", %{priority: 10, conditions: broad.conditions})
      mock(ctx, "header only", %{conditions: %{}})

      mock(ctx, "templated", %{
        conditions: %{
          "0" => %{
            "type" => "header",
            "field" => "X-Key",
            "operator" => "equals",
            "value" => "{{API_KEY}}"
          }
        }
      })

      assert {:ok, %{findings: findings}} = run(ctx, TestExploreTools, :lint_tests, %{})
      by = Enum.group_by(findings, & &1.check)

      assert [%{test_id: narrow_id, by: "broad", fix: fix}] = by["shadowed"]
      assert narrow_id == to_string(narrow.id)
      assert fix == %{check: "shadowed", test_id: narrow_id, set: %{enabled: false}}
      assert [%{test_id: twin_id}] = by["duplicate"]
      assert twin_id == to_string(twin.id)
      assert [%{test: "header only"}] = by["unconditioned"]
      assert [%{test: "templated", name: "API_KEY", severity: "error"}] = by["missing_variable"]

      # The fix disables the shadowed mock, and the same fix is then gone.
      assert {:ok, %{saved: true}} = run(ctx, :save_test_changes, %{lint_fixes: [fix]})
      refute stored(ctx, narrow).enabled
      assert {:error, message} = run(ctx, :save_test_changes, %{lint_fixes: [fix]})
      assert Exception.message(message) =~ "no longer apply"
    end
  end

  describe "change sets" do
    test "update, create and delete in one save, and its undo", ctx do
      orders = mock(ctx, "orders")
      gone = mock(ctx, "gone")

      changed = String.replace(text(ctx, orders), "status_code: 200", "status_code: 503")

      new_text = """
      name: health
      type: mock
      priority: 50
      conditions:
        - type: path
          operator: equals
          pattern: /health
      status_code: 204
      """

      changes = [
        %{"test" => to_string(orders.id), "text" => changed},
        %{"text" => new_text, "create" => true},
        %{"test" => "gone", "delete" => true}
      ]

      assert {:ok, check} = run(ctx, :check_test_changes, %{changes: changes})
      assert %{saved: false, changed: 3} = check
      orders_row = Enum.find(check.tests, &(&1.test == "orders"))
      assert orders_row.fields == ["status_code"]
      assert "+ status_code: 503" in orders_row.diff
      assert stored(ctx, orders).status_code == 200

      assert {:ok, saved} = run(ctx, :save_test_changes, %{changes: changes})
      assert saved.saved
      assert stored(ctx, orders).status_code == 503
      assert {:error, _gone} = Ash.get(Test, gone.id, authorize?: false, tenant: ctx.tenant.id)

      health = Enum.find(saved.tests_saved, &(&1[:created] == true))
      assert health.test == "health"

      assert {:ok, _check} = run(ctx, :check_test_changes, %{undo: saved.undo})
      assert {:ok, %{saved: true}} = run(ctx, :save_test_changes, %{undo: saved.undo})
      assert stored(ctx, orders).status_code == 200
      assert stored(ctx, gone).name == "gone"

      assert {:error, _health} =
               Ash.get(Test, health.test_id, authorize?: false, tenant: ctx.tenant.id)
    end

    test "a stale test refuses the whole set", ctx do
      orders = mock(ctx, "orders")
      users = mock(ctx, "users")
      read_at = orders.updated_at

      Ash.update!(stored(ctx, orders), %{priority: 7}, authorize?: false, tenant: ctx.tenant.id)

      changes = [
        %{
          test: to_string(orders.id),
          text: String.replace(text(ctx, orders), "status_code: 200", "status_code: 201"),
          expected_updated_at: DateTime.to_iso8601(read_at)
        },
        %{
          test: "users",
          text: String.replace(text(ctx, users), "status_code: 200", "status_code: 202")
        }
      ]

      assert {:error, message} = run(ctx, :save_test_changes, %{changes: changes})
      assert Exception.message(message) =~ "stale"
      assert stored(ctx, users).status_code == 200
    end

    test "a text the save would refuse is refused before anything is saved", ctx do
      orders = mock(ctx, "orders")
      broken = String.replace(text(ctx, orders), "status_code: 200", "status_code: 99")

      assert {:error, message} =
               run(ctx, :check_test_changes, %{changes: [%{test: "orders", text: broken}]})

      assert Exception.message(message) =~ "orders"
    end

    test "rename a host and a header everywhere", ctx do
      a = mock(ctx, "a", %{host_pattern: "old.example.com", response_headers: %{"X-Old" => "1"}})
      b = mock(ctx, "b", %{host_pattern: "*.old.example.com"})
      mock(ctx, "c", %{host_pattern: "other.example.com"})

      args = %{kind: "host", name: "old.example.com", new_name: "new.example.com"}
      assert {:ok, preview} = run(ctx, :rename_in_tests, args)
      assert preview.tests |> Enum.map(& &1.test) |> Enum.sort() == ["a", "b"]

      assert {:ok, %{saved: true}} = run(ctx, :save_test_changes, %{rename: args})
      assert stored(ctx, a).host_pattern == "new.example.com"
      assert stored(ctx, b).host_pattern == "*.new.example.com"

      header = %{"kind" => "header", "name" => "x-old", "new_name" => "X-New"}
      assert {:ok, %{saved: true}} = run(ctx, :save_test_changes, %{rename: header})
      assert stored(ctx, a).response_headers == %{"X-New" => "1"}
    end

    test "replace previews per line and saves the same", ctx do
      a = mock(ctx, "a")
      args = %{pattern: "pattern: /orders", replacement: "pattern: /v2/orders", literal: true}

      assert {:ok, preview} = run(ctx, :replace_in_tests, args)
      assert [%{test: "a", lines_changed: 1}] = preview.tests

      assert {:ok, %{saved: true}} = run(ctx, :save_test_changes, %{replace: args})
      assert stored(ctx, a).conditions["1"]["pattern"] == "/v2/orders"
    end
  end

  describe "replay_test_changes" do
    test "lists the exchanges a change sends to another test, by name", ctx do
      orders = mock(ctx, "orders")

      mock(ctx, "fallback", %{
        priority: 200,
        conditions: %{
          "0" => %{"type" => "path", "operator" => "starts_with", "pattern" => "/"}
        }
      })

      exchange = ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://shop.test/orders"})
      ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://shop.test/users"})

      changed = String.replace(text(ctx, orders), "pattern: /orders", "pattern: /orders/new")

      assert {:ok, replay} =
               run(ctx, :replay_test_changes, %{
                 changes: [%{test: "orders", text: changed}]
               })

      assert replay.replayed == 2

      assert [%{exchange_id: id, before: %{test: "orders"}, after: %{test: "fallback"}}] =
               replay.differ

      assert id == to_string(exchange.id)
    end

    test "a new mock that catches unmatched exchanges is reported", ctx do
      mock(ctx, "orders")
      exchange = ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://shop.test/users"})

      text = """
      name: users
      type: mock
      conditions:
        - type: path
          operator: equals
          pattern: /users
      status_code: 200
      """

      assert {:ok, replay} =
               run(ctx, :replay_test_changes, %{changes: [%{text: text, create: true}]})

      assert [%{exchange_id: id, before: nil, after: %{test: "users"}}] = replay.differ
      assert id == to_string(exchange.id)
      assert replay.same == 0
    end

    test "the host filter compares the URL's host only", ctx do
      orders = mock(ctx, "orders")
      ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://shop.test/orders?token=abc"})
      ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://other.test/abc"})
      ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://bob:secret@third.test/"})
      changes = [%{test: "orders", text: text(ctx, orders)}]

      assert {:ok, %{replayed: 0}} =
               run(ctx, :replay_test_changes, %{changes: changes, host: "secret"})

      assert {:ok, %{replayed: 1}} =
               run(ctx, :replay_test_changes, %{changes: changes, host: "third"})

      assert {:ok, %{replayed: 1}} =
               run(ctx, :replay_test_changes, %{changes: changes, host: "shop"})

      assert {:ok, %{replayed: 0}} =
               run(ctx, :replay_test_changes, %{changes: changes, host: "abc"})

      assert {:error, message} =
               run(ctx, :replay_test_changes, %{changes: changes, host: "shop.test/orders?token"})

      assert Exception.message(message) =~ "not a URL"

      assert {:error, _message} =
               run(ctx, :replay_test_changes, %{changes: changes, host: "bob@third"})
    end

    test "an unchanged test replay cannot evaluate is left out of both sides", ctx do
      orders = mock(ctx, "orders")

      mock(ctx, "members", %{
        priority: 1,
        conditions: %{
          "0" => %{"type" => "client_group", "operator" => "equals", "value" => "partners"}
        }
      })

      mock(ctx, "guarded", %{
        priority: 2,
        conditions: %{
          "0" => %{
            "type" => "header",
            "field" => "Authorization",
            "operator" => "equals",
            "value" => "Bearer x"
          }
        }
      })

      mock(ctx, "post-quantum", %{
        priority: 3,
        conditions: %{
          "0" => %{"type" => "key_exchange", "field" => "client", "value" => "post_quantum"}
        }
      })

      changes = [%{test: "orders", text: text(ctx, orders)}]

      assert {:ok, replay} = run(ctx, :replay_test_changes, %{changes: changes})

      assert [%{test: "members", reason: reason}, %{test: "post-quantum", reason: kx_reason}] =
               Enum.sort_by(replay.left_out_tests, & &1.test)

      assert reason =~ "client_group"
      assert kx_reason =~ "key exchange"

      viewer = TestHelpers.member_with_key(ctx.tenant, :test_admin)

      assert {:ok, masked} =
               run(%{ctx | actor: viewer}, :replay_test_changes, %{changes: changes})

      assert masked.left_out_tests |> Enum.map(& &1.test) |> Enum.sort() == [
               "guarded",
               "members",
               "post-quantum"
             ]
    end

    test "a row on who signed in is refused", ctx do
      mock(ctx, "orders")

      text = """
      name: members
      type: mock
      conditions:
        - type: client_group
          operator: equals
          value: partners
      status_code: 200
      """

      assert {:error, message} =
               run(ctx, :replay_test_changes, %{changes: [%{text: text, create: true}]})

      assert Exception.message(message) =~ "client_group"
    end

    test "a masked reader cannot replay a url row that reads the query", ctx do
      mock(ctx, "orders")
      viewer = TestHelpers.member_with_key(ctx.tenant, :test_admin)

      create = fn operator, pattern ->
        text = """
        name: by-url
        type: mock
        conditions:
          - type: url
            operator: #{operator}
            pattern: #{pattern}
        status_code: 200
        """

        run(%{ctx | actor: viewer}, :replay_test_changes, %{
          changes: [%{text: text, create: true}]
        })
      end

      assert {:error, message} = create.("contains", "token=abc")
      assert Exception.message(message) =~ "query string"
      assert {:ok, _replay} = create.("starts_with", "https://shop.test/orders")
    end

    test "a masked reader cannot replay a row on a masked header", ctx do
      mock(ctx, "orders")
      viewer = TestHelpers.member_with_key(ctx.tenant, :test_admin)

      text = """
      name: guarded
      type: mock
      conditions:
        - type: header
          field: Authorization
          operator: equals
          value: Bearer x
      status_code: 200
      """

      assert {:error, message} =
               run(%{ctx | actor: viewer}, :replay_test_changes, %{
                 changes: [%{text: text, create: true}]
               })

      assert Exception.message(message) =~ "masked"
    end
  end
end
