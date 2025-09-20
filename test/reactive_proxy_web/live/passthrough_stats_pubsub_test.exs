defmodule ReactiveProxyWeb.PassthroughStatsPubSubTest do
  use ReactiveProxyWeb.ConnCase
  import Phoenix.LiveViewTest

  alias Phoenix.PubSub

  describe "PubSub updates with tenant-specific channels" do
    @describetag :skip
    setup %{conn: conn} do
      # Generate tenant IDs
      tenant1_id = Ecto.UUID.generate()
      tenant2_id = Ecto.UUID.generate()

      # Create simple user structs that match what the test expects
      user1 = create_test_user(tenant1_id)
      user2 = create_test_user(tenant2_id)

      # Log in users using the local helper
      conn1 = conn |> log_in_user(user1)
      conn2 = build_conn() |> log_in_user(user2)

      {:ok,
       conn1: conn1,
       conn2: conn2,
       user1: user1,
       user2: user2,
       tenant1_id: tenant1_id,
       tenant2_id: tenant2_id}
    end

    test "subscribes to tenant-specific channel on mount", %{
      conn1: conn,
      tenant1_id: tenant_id
    } do
      {:ok, view, _html} = live(conn, ~p"/monitor")

      # Switch to passthrough tab
      view
      |> element("button", "Passthrough Traffic")
      |> render_click()

      # Verify subscription (will fail initially)
      channel = "proxy:#{tenant_id}:passthrough_stats"
      subscribers = PubSub.subscribers(ReactiveProxy.PubSub, channel)

      assert view.pid in subscribers
    end

    test "receives updates only for own tenant", %{
      conn1: conn1,
      conn2: conn2,
      tenant1_id: tenant1_id,
      tenant2_id: tenant2_id
    } do
      {:ok, view1, _html} = live(conn1, ~p"/monitor")
      {:ok, view2, _html} = live(conn2, ~p"/monitor")

      # Switch both to passthrough tab
      view1 |> element("button", "Passthrough Statistics") |> render_click()
      view2 |> element("button", "Passthrough Statistics") |> render_click()

      # Broadcast to tenant 1 (will fail initially)
      stats1 = %{
        current: %{
          http: %{requests: 100, hosts: %{"tenant1.com" => 100}}
        }
      }

      PubSub.broadcast(
        ReactiveProxy.PubSub,
        "proxy:#{tenant1_id}:passthrough_stats",
        {:passthrough_stats_update, stats1}
      )

      # Broadcast to tenant 2
      stats2 = %{
        current: %{
          http: %{requests: 200, hosts: %{"tenant2.com" => 200}}
        }
      }

      PubSub.broadcast(
        ReactiveProxy.PubSub,
        "proxy:#{tenant2_id}:passthrough_stats",
        {:passthrough_stats_update, stats2}
      )

      # Give time for updates
      Process.sleep(50)

      # Verify tenant 1 sees only their data
      html1 = render(view1)
      assert html1 =~ "tenant1.com"
      assert html1 =~ "100"
      refute html1 =~ "tenant2.com"
      refute html1 =~ "200"

      # Verify tenant 2 sees only their data
      html2 = render(view2)
      assert html2 =~ "tenant2.com"
      assert html2 =~ "200"
      refute html2 =~ "tenant1.com"
      refute html2 =~ "100"
    end

    test "updates UI when stats broadcast received", %{
      conn1: conn,
      tenant1_id: tenant_id
    } do
      {:ok, view, _html} = live(conn, ~p"/monitor")

      # Switch to passthrough tab
      view |> element("button", "Passthrough Statistics") |> render_click()

      # Initial state (will fail initially)
      html_before = render(view)
      refute html_before =~ "test-update.com"

      # Broadcast update
      updated_stats = %{
        current: %{
          intentional: %{connections: 50, hosts: %{"test-update.com" => 50}},
          fallback: %{count: 0, reasons: %{}, hosts: %{}},
          http: %{requests: 0, hosts: %{}}
        },
        timestamp: DateTime.utc_now()
      }

      PubSub.broadcast(
        ReactiveProxy.PubSub,
        "proxy:#{tenant_id}:passthrough_stats",
        {:passthrough_stats_update, updated_stats}
      )

      # Give time for update
      Process.sleep(50)

      # Check UI updated
      html_after = render(view)
      assert html_after =~ "test-update.com"
      assert html_after =~ "50"
    end

    test "handles rapid updates without losing data", %{
      conn1: conn,
      tenant1_id: tenant_id
    } do
      {:ok, view, _html} = live(conn, ~p"/monitor")

      # Switch to passthrough tab
      view |> element("button", "Passthrough Statistics") |> render_click()

      # Send multiple rapid updates (will fail initially)
      for i <- 1..10 do
        stats = %{
          current: %{
            http: %{
              requests: i * 10,
              hosts: %{"rapid#{i}.com" => i * 10}
            }
          }
        }

        PubSub.broadcast(
          ReactiveProxy.PubSub,
          "proxy:#{tenant_id}:passthrough_stats",
          {:passthrough_stats_update, stats}
        )

        Process.sleep(10)
      end

      # Final state should show last update
      html = render(view)
      assert html =~ "rapid10.com"
      # 10 * 10
      assert html =~ "100"
    end

    test "unsubscribes when leaving page", %{
      conn1: conn,
      tenant1_id: tenant_id
    } do
      {:ok, view, _html} = live(conn, ~p"/monitor")

      # Switch to passthrough tab
      view |> element("button", "Passthrough Statistics") |> render_click()

      channel = "proxy:#{tenant_id}:passthrough_stats"

      # Verify subscribed
      subscribers_before = PubSub.subscribers(ReactiveProxy.PubSub, channel)
      assert view.pid in subscribers_before

      # Navigate away (will fail initially)
      {:ok, _view2, _html} = live(conn, ~p"/")

      # Original view should be unsubscribed
      subscribers_after = PubSub.subscribers(ReactiveProxy.PubSub, channel)
      refute view.pid in subscribers_after
    end

    test "maintains subscription across tab switches", %{
      conn1: conn,
      tenant1_id: tenant_id
    } do
      {:ok, view, _html} = live(conn, ~p"/monitor")

      # Switch to passthrough tab
      view |> element("button", "Passthrough Statistics") |> render_click()

      channel = "proxy:#{tenant_id}:passthrough_stats"

      # Verify subscribed
      assert view.pid in PubSub.subscribers(ReactiveProxy.PubSub, channel)

      # Switch back to recorded tab
      view |> element("button", "Recorded Traffic") |> render_click()

      # Should still be subscribed (will fail initially)
      assert view.pid in PubSub.subscribers(ReactiveProxy.PubSub, channel)

      # Switch back to passthrough
      view |> element("button", "Passthrough Statistics") |> render_click()

      # Still subscribed
      assert view.pid in PubSub.subscribers(ReactiveProxy.PubSub, channel)
    end
  end

  # Helper functions
  defp create_test_user(tenant_id) do
    %{
      id: Ecto.UUID.generate(),
      email: "test#{System.unique_integer()}@example.com",
      current_tenant_id: tenant_id
    }
  end

  defp log_in_user(conn, user) do
    conn
    |> Plug.Test.init_test_session(user_id: user.id, current_tenant_id: user.current_tenant_id)
    |> assign(:current_user, user)
    |> assign(:current_tenant_id, user.current_tenant_id)
  end
end
