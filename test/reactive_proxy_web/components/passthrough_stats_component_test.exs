defmodule ReactiveProxyWeb.Components.PassthroughStatsComponentTest do
  use ReactiveProxyWeb.ConnCase
  import Phoenix.LiveViewTest

  alias ReactiveProxyWeb.Components.PassthroughStatsComponent

  describe "PassthroughStatsComponent rendering with tenant isolation" do
    @describetag :skip
    setup do
      tenant1_id = Ecto.UUID.generate()
      tenant2_id = Ecto.UUID.generate()

      stats_tenant1 = %{
        intentional: %{
          connections: 10,
          bytes_sent: 1024 * 100,
          bytes_received: 2048 * 100,
          hosts: %{"ignored1.com" => 10}
        },
        fallback: %{
          count: 5,
          fallback_rate: 2.5,
          reasons: %{
            certificate_generation_failed: 3,
            ssl_handshake_failed: 2
          },
          hosts: %{"failed1.com" => 5}
        },
        http: %{
          requests: 100,
          avg_response_time_ms: 50,
          requests_per_second: 10.5,
          status_codes: %{200 => 90, 500 => 10},
          hosts: %{"api1.com" => 100}
        }
      }

      stats_tenant2 = %{
        intentional: %{
          connections: 20,
          bytes_sent: 1024 * 200,
          bytes_received: 2048 * 200,
          hosts: %{"ignored2.com" => 20}
        },
        fallback: %{
          count: 10,
          fallback_rate: 5.0,
          reasons: %{
            ssl_handshake_failed: 10
          },
          hosts: %{"failed2.com" => 10}
        },
        http: %{
          requests: 200,
          avg_response_time_ms: 100,
          requests_per_second: 20.0,
          status_codes: %{200 => 180, 404 => 20},
          hosts: %{"api2.com" => 200}
        }
      }

      {:ok,
       tenant1_id: tenant1_id,
       tenant2_id: tenant2_id,
       stats_tenant1: stats_tenant1,
       stats_tenant2: stats_tenant2}
    end

    test "renders stats for specific tenant only", %{
      tenant1_id: tenant1_id,
      stats_tenant1: stats
    } do
      # This will fail initially as component doesn't exist
      html =
        render_component(&PassthroughStatsComponent.passthrough_stats_component/1, %{
          stats: stats,
          tenant_id: tenant1_id,
          streams: %{}
        })

      # Should show tenant 1 data
      assert html =~ "ignored1.com"
      assert html =~ "failed1.com"
      assert html =~ "api1.com"

      # Should not show tenant 2 data
      refute html =~ "ignored2.com"
      refute html =~ "failed2.com"
      refute html =~ "api2.com"
    end

    test "displays all three passthrough types", %{
      tenant1_id: tenant1_id,
      stats_tenant1: stats
    } do
      html =
        render_component(&PassthroughStatsComponent.passthrough_stats_component/1, %{
          stats: stats,
          tenant_id: tenant1_id,
          streams: %{}
        })

      # Check intentional section (will fail initially)
      assert html =~ "Intentional (Ignored Hosts)"
      assert html =~ "10 connections"
      assert html =~ "100 KB sent"
      assert html =~ "200 KB received"

      # Check fallback section
      assert html =~ "Fallback (MITM Failed)"
      assert html =~ "5 fallbacks"
      assert html =~ "2.5%"
      assert html =~ "certificate_generation_failed: 3"
      assert html =~ "ssl_handshake_failed: 2"

      # Check HTTP section
      assert html =~ "HTTP Passthrough"
      assert html =~ "100 requests"
      assert html =~ "50ms avg"
      assert html =~ "10.5 req/s"
    end

    test "handles empty stats gracefully", %{tenant1_id: tenant1_id} do
      empty_stats = %{
        intentional: %{
          connections: 0,
          bytes_sent: 0,
          bytes_received: 0,
          hosts: %{}
        },
        fallback: %{
          count: 0,
          fallback_rate: 0.0,
          reasons: %{},
          hosts: %{}
        },
        http: %{
          requests: 0,
          avg_response_time_ms: 0,
          requests_per_second: 0.0,
          status_codes: %{},
          hosts: %{}
        }
      }

      html =
        render_component(&PassthroughStatsComponent.passthrough_stats_component/1, %{
          stats: empty_stats,
          tenant_id: tenant1_id,
          streams: %{}
        })

      # Should show "no data" messages (will fail initially)
      assert html =~ "No passthrough traffic"
      refute html =~ "undefined"
      refute html =~ "NaN"
    end

    test "formats large numbers correctly", %{tenant1_id: tenant1_id} do
      stats = %{
        intentional: %{
          connections: 1_234_567,
          # 1 GB
          bytes_sent: 1_073_741_824,
          # 2 GB
          bytes_received: 2_147_483_648,
          hosts: %{}
        },
        fallback: %{count: 0, fallback_rate: 0.0, reasons: %{}, hosts: %{}},
        http: %{
          requests: 9_876_543,
          avg_response_time_ms: 1234,
          requests_per_second: 1234.56,
          status_codes: %{},
          hosts: %{}
        }
      }

      html =
        render_component(&PassthroughStatsComponent.passthrough_stats_component/1, %{
          stats: stats,
          tenant_id: tenant1_id,
          streams: %{}
        })

      # Check number formatting (will fail initially)
      # connections
      assert html =~ "1,234,567"
      # bytes sent
      assert html =~ "1.0 GB"
      # bytes received
      assert html =~ "2.0 GB"
      # requests
      assert html =~ "9,876,543"
      # req/s
      assert html =~ "1,234.56"
    end

    test "highlights problem hosts in fallback section", %{tenant1_id: tenant1_id} do
      stats = %{
        intentional: %{connections: 0, bytes_sent: 0, bytes_received: 0, hosts: %{}},
        fallback: %{
          count: 100,
          # High rate!
          fallback_rate: 15.5,
          reasons: %{
            ssl_handshake_failed: 100
          },
          hosts: %{
            "problem1.com" => 60,
            "problem2.com" => 30,
            "problem3.com" => 10
          }
        },
        http: %{
          requests: 0,
          avg_response_time_ms: 0,
          requests_per_second: 0.0,
          status_codes: %{},
          hosts: %{}
        }
      }

      html =
        render_component(&PassthroughStatsComponent.passthrough_stats_component/1, %{
          stats: stats,
          tenant_id: tenant1_id,
          streams: %{}
        })

      # Should highlight high fallback rate (will fail initially)
      assert html =~ "alert" or html =~ "warning"
      assert html =~ "15.5%"
      assert html =~ "problem1.com: 60"
      assert html =~ "problem2.com: 30"
    end

    test "shows status code distribution for HTTP", %{tenant1_id: tenant1_id} do
      stats = %{
        intentional: %{connections: 0, bytes_sent: 0, bytes_received: 0, hosts: %{}},
        fallback: %{count: 0, fallback_rate: 0.0, reasons: %{}, hosts: %{}},
        http: %{
          requests: 1000,
          avg_response_time_ms: 50,
          requests_per_second: 10.0,
          status_codes: %{
            200 => 800,
            201 => 50,
            400 => 50,
            404 => 50,
            500 => 50
          },
          hosts: %{"api.com" => 1000}
        }
      }

      html =
        render_component(&PassthroughStatsComponent.passthrough_stats_component/1, %{
          stats: stats,
          tenant_id: tenant1_id,
          streams: %{}
        })

      # Should show status code breakdown (will fail initially)
      assert html =~ "200: 800"
      assert html =~ "201: 50"
      assert html =~ "400: 50"
      assert html =~ "404: 50"
      assert html =~ "500: 50"
    end

    test "requires tenant_id prop" do
      # Should raise or handle missing tenant_id (will fail initially)
      assert_raise ArgumentError, fn ->
        render_component(&PassthroughStatsComponent.passthrough_stats_component/1, %{
          stats: %{},
          streams: %{}
          # Missing tenant_id
        })
      end
    end
  end
end
