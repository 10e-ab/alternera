defmodule AlterneraProxyWeb.MonitorCreateTestFromExchangeTest do
  @moduledoc """
  Covers creating mocks and spies from an exchange in the monitor's HTTP tab.

  The handlers are `phx-target={@myself}` on the HttpTab LiveComponent, so they
  are driven at the component — pushing them at the parent view would not reach
  them at all.

  The click creates nothing: it navigates to the test editor on a seeded,
  unsaved test, and saving there is what writes it. So each case runs the tab's
  handler, follows the redirect and saves, through `CreateFromExchangeDriver`.
  What is pinned here is the test the monitor's click ultimately produces.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.CreateFromExchangeDriver
  alias AlterneraProxy.Proxy.HeaderUtils
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxyWeb.ProxyMonitor.HttpTab

  @header "ALTERNERA-PROXY-TEST-ID"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Monitor Create Test User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    %{tenant: tenant, user: user, conn: log_in_user(conn, user)}
  end

  defp component_socket(tenant, user) do
    socket = %Phoenix.LiveView.Socket{}
    socket = %{socket | assigns: Map.put(socket.assigns, :flash, %{})}

    socket
    |> Phoenix.Component.assign(:current_user, user)
    |> Phoenix.Component.assign(:tenant_id, tenant.id)
    |> Phoenix.Component.assign(:return_to, "/monitor")
  end

  # The monitor's click, then the editor it navigates to.
  defp create_from_monitor(ctx, event, exchange) do
    path =
      HttpTab.handle_event(
        event,
        %{"request_id" => exchange.id},
        component_socket(ctx.tenant, ctx.user)
      )
      |> CreateFromExchangeDriver.editor_path()

    CreateFromExchangeDriver.create_via_editor(ctx.conn, path)
  end

  defp create_exchange(tenant, attrs \\ %{}) do
    defaults = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com/users/123",
      status_code: 200,
      request_headers: %{"host" => "api.example.com"},
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"ok": true}),
      response_content_type: "application/json",
      response_time_us: 50_000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    }

    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp created_test(tenant) do
    {:ok, tests} =
      Test
      |> Ash.Query.for_read(:read, %{}, authorize?: false, tenant: tenant.id)
      |> Ash.read()

    List.first(tests)
  end

  defp test_id_conditions(test_record) do
    test_record.conditions
    |> Map.values()
    |> Enum.filter(fn c ->
      c["type"] == "header" and String.downcase(c["field"] || "") == "alternera-proxy-test-id"
    end)
  end

  test "a spy is bound to a suggested test id, like a mock", %{tenant: tenant} = ctx do
    exchange = create_exchange(tenant)

    create_from_monitor(ctx, "create_assertion", exchange)

    spy = created_test(tenant)
    assert spy.type == :spy

    assert [%{"value" => id, "operator" => "equals"}] = test_id_conditions(spy)
    assert {:ok, _} = Ecto.UUID.cast(id)
    assert spy.request_headers[@header] == id
  end

  test "the id the request sent is adopted, case-insensitively", %{tenant: tenant} = ctx do
    exchange =
      create_exchange(tenant, %{
        request_headers: %{"host" => "api.example.com", "alternera-proxy-test-id" => "order-9"}
      })

    create_from_monitor(ctx, "create_mock", exchange)

    mock = created_test(tenant)

    # One condition, not two: the exchange's own alternera-proxy-* header must not
    # be restated with a freshly generated id — that pair can never both match.
    assert [%{"value" => "order-9"}] = test_id_conditions(mock)
    assert HeaderUtils.get_header_case_insensitive(mock.request_headers, @header) == "order-9"
    refute Map.has_key?(mock.request_headers, @header)
  end

  test "other alternera-proxy headers still become conditions", %{tenant: tenant} = ctx do
    exchange =
      create_exchange(tenant, %{
        request_headers: %{
          "host" => "api.example.com",
          "ALTERNERA-PROXY-TEST-SEQ" => "4"
        }
      })

    create_from_monitor(ctx, "create_assertion", exchange)

    spy = created_test(tenant)

    conditions = Map.values(spy.conditions)

    assert Enum.any?(conditions, fn c ->
             c["field"] == "ALTERNERA-PROXY-TEST-SEQ" and c["value"] == "4"
           end)

    # Sequentially indexed, so nothing overwrites anything.
    assert Enum.sort(Map.keys(spy.conditions)) == ["0", "1", "2", "3"]
  end

  test "conditions on identity headers, never on creation instructions",
       %{tenant: tenant} = ctx do
    # TEST-SEQ identifies which call this is, so it is part of the identity.
    # TEST-CREATE and friends are instructions to the proxy — a mock requiring
    # `TEST-CREATE: true` could only ever match another creation request.
    exchange =
      create_exchange(tenant, %{
        request_headers: %{
          "host" => "api.example.com",
          "ALTERNERA-PROXY-TEST-SEQ" => "4",
          "alternera-proxy-test-flow" => "checkout",
          "ALTERNERA-PROXY-TEST-CREATE" => "true",
          "ALTERNERA-PROXY-TEST-LABELS" => "smoke",
          "ALTERNERA-PROXY-TEST-COUNT-EXCLUDE-PATH" => "/health"
        }
      })

    create_from_monitor(ctx, "create_mock", exchange)

    fields =
      created_test(tenant).conditions
      |> Map.values()
      |> Enum.filter(&(&1["type"] == "header"))
      |> Enum.map(&String.downcase(&1["field"]))
      |> Enum.sort()

    assert fields == [
             "alternera-proxy-test-flow",
             "alternera-proxy-test-id",
             "alternera-proxy-test-seq"
           ]
  end

  describe "ALTERNERA-PROXY-TEST-SEQ on a mock" do
    test "is copied into request_headers when present", %{tenant: tenant} = ctx do
      exchange =
        create_exchange(tenant, %{
          request_headers: %{"host" => "api.example.com", "ALTERNERA-PROXY-TEST-SEQ" => "5"}
        })

      create_from_monitor(ctx, "create_mock", exchange)

      assert created_test(tenant).request_headers["ALTERNERA-PROXY-TEST-SEQ"] == "5"
    end

    test "is not added to request_headers when absent", %{tenant: tenant} = ctx do
      exchange = create_exchange(tenant)

      create_from_monitor(ctx, "create_mock", exchange)

      mock = created_test(tenant)
      refute Map.has_key?(mock.request_headers || %{}, "ALTERNERA-PROXY-TEST-SEQ")
    end

    test "becomes an equals condition when present", %{tenant: tenant} = ctx do
      exchange =
        create_exchange(tenant, %{
          request_headers: %{"host" => "api.example.com", "ALTERNERA-PROXY-TEST-SEQ" => "3"}
        })

      create_from_monitor(ctx, "create_mock", exchange)

      assert Enum.any?(Map.values(created_test(tenant).conditions), fn c ->
               c["type"] == "header" and
                 c["field"] == "ALTERNERA-PROXY-TEST-SEQ" and
                 c["operator"] == "equals" and
                 c["value"] == "3"
             end)
    end

    test "adds no condition when absent", %{tenant: tenant} = ctx do
      exchange = create_exchange(tenant)

      create_from_monitor(ctx, "create_mock", exchange)

      refute Enum.any?(Map.values(created_test(tenant).conditions), fn c ->
               c["type"] == "header" and c["field"] == "ALTERNERA-PROXY-TEST-SEQ"
             end)
    end
  end

  test "a probe gets no test id", %{tenant: tenant} = ctx do
    set_feature_flag(:probes_enabled, true)
    exchange = create_exchange(tenant)

    create_from_monitor(ctx, "create_probe", exchange)

    probe = created_test(tenant)
    assert probe.type == :probe
    assert test_id_conditions(probe) == []
    refute Map.has_key?(probe.request_headers || %{}, @header)
  end

  test "a probe gets no conditions at all, even from a request full of them",
       %{tenant: tenant} = ctx do
    # `TestMatcher` rejects probes outright, so conditions on one are dead data.
    set_feature_flag(:probes_enabled, true)

    exchange =
      create_exchange(tenant, %{
        request_headers: %{
          "host" => "api.example.com",
          "ALTERNERA-PROXY-TEST-ID" => "order-9",
          "ALTERNERA-PROXY-TEST-SEQ" => "2"
        }
      })

    create_from_monitor(ctx, "create_probe", exchange)

    probe = created_test(tenant)

    assert probe.conditions == %{}
    # A probe runs by making its own request, so it needs a target and something
    # to assert — both taken from the exchange.
    assert probe.target_url == exchange.url
    assert probe.target_method == "GET"

    assert %{"0" => %{"type" => "status_code", "value" => 200}} = probe.assertions
  end

  test "an adopted id leaves the recorded request headers untouched", %{tenant: tenant} = ctx do
    # Padded on purpose: the condition value and the stored header must stay
    # identical, so the test can still match the request it was built from.
    recorded = %{"host" => "api.example.com", "Alternera-Proxy-Test-Id" => "  order-9  "}
    exchange = create_exchange(tenant, %{request_headers: recorded})

    create_from_monitor(ctx, "create_mock", exchange)

    mock = created_test(tenant)

    assert [%{"value" => "  order-9  "}] = test_id_conditions(mock)
    assert mock.request_headers == recorded
  end
end
