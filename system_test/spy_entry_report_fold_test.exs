# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

Code.require_file("system_test/support/protocol_request_helper.ex")

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.SpyEntryReportFoldTest do
  @moduledoc """
  The entry spy's verdict is folded into the upstream's aggregated
  `Alternera-Proxy-Test-Report` (`SpyInjection.fold_entry_into_report/2`).

  The report is written by the app under test (the instrumenting policy) from its OWN
  outbound calls — before the proxy has evaluated the spy on the entry
  request. A client that asserts on the report alone therefore never saw an
  entry-spy failure. The proxy now adds the entry as `calls["0"] =
  "spy:<result>"` and bumps `summary.count/matched/success|failure`, on every
  leg that injects spy headers:

    * H1→H1 raw splice (spy without body assertions);
    * H1→H1 buffered (spy with a response_body assertion);
    * H2 inbound (`H2HolderCodec.inject_spy_result_headers/4`);
    * H1→H2 bridge (`H1ToH2Translator`, streaming and buffered legs).
  """

  use ExUnit.Case, async: false

  alias AlterneraProxy.SystemTest.ProtocolRequestHelper
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @moduletag :system_test
  @moduletag :streaming

  @report ~s({"summary": {"count": 1,"matched": 1,"success": 1,"failure": 0,"excluded": 0},"calls": {"1": "mock:success"},"subtrees": {}})

  setup_all do
    {proxy_running, _} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running")

    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
    end)

    {:ok, tenant: tenant}
  end

  describe "H1 upstream" do
    setup do
      TestServer.start(scheme: :http)
      :ok
    end

    test "H1 raw-splice leg: a failing status spy lands in the report as call 0", %{
      tenant: tenant
    } do
      path = unique_path("raw-fail")
      spy = create_spy(tenant.id, path, status_assertion(201))
      on_exit(fn -> cleanup_spy(spy) end)
      serve_with_report(path)

      {:ok, response, _} = request(:http1, path)

      assert find_header(response.headers, "alternera-proxy-test-result") == "failure"
      report = decoded_report(response.headers)
      assert report["calls"] == %{"0" => "spy:failure", "1" => "mock:success"}

      assert %{"count" => 2, "matched" => 2, "success" => 1, "failure" => 1, "excluded" => 0} =
               report["summary"]
    end

    test "H1 raw-splice leg: a passing status spy is counted as a success", %{tenant: tenant} do
      path = unique_path("raw-ok")
      spy = create_spy(tenant.id, path, status_assertion(200))
      on_exit(fn -> cleanup_spy(spy) end)
      serve_with_report(path)

      {:ok, response, _} = request(:http1, path)

      assert find_header(response.headers, "alternera-proxy-test-result") == "success"
      report = decoded_report(response.headers)
      assert report["calls"]["0"] == "spy:success"
      assert %{"count" => 2, "matched" => 2, "success" => 2, "failure" => 0} = report["summary"]
    end

    test "H1 buffered leg: a failing body spy lands in the report", %{tenant: tenant} do
      path = unique_path("buffered-fail")
      spy = create_spy(tenant.id, path, body_assertion("needle-that-is-not-there"))
      on_exit(fn -> cleanup_spy(spy) end)
      serve_with_report(path)

      {:ok, response, _} = request(:http1, path)

      assert response.body == ~s({"ok":true})
      assert find_header(response.headers, "alternera-proxy-test-result") == "failure"
      report = decoded_report(response.headers)
      assert report["calls"]["0"] == "spy:failure"
      assert %{"count" => 2, "failure" => 1} = report["summary"]
    end

    test "H2 inbound leg: a failing status spy lands in the report", %{tenant: tenant} do
      path = unique_path("h2-fail")
      spy = create_spy(tenant.id, path, status_assertion(201))
      on_exit(fn -> cleanup_spy(spy) end)
      serve_with_report(path)

      {:ok, response, _} = request(:http2, path)

      assert find_header(response.headers, "alternera-proxy-test-result") == "failure"
      report = decoded_report(response.headers)
      assert report["calls"]["0"] == "spy:failure"
      assert %{"count" => 2, "failure" => 1} = report["summary"]
    end

    test "a response without a report gains none", %{tenant: tenant} do
      path = unique_path("no-report")
      spy = create_spy(tenant.id, path, status_assertion(201))
      on_exit(fn -> cleanup_spy(spy) end)

      TestServer.add(path,
        via: :get,
        to: fn conn -> Plug.Conn.send_resp(conn, 200, ~s({"ok":true})) end
      )

      {:ok, response, _} = request(:http1, path)

      assert find_header(response.headers, "alternera-proxy-test-result") == "failure"
      assert find_header(response.headers, "alternera-proxy-test-report") == nil
    end
  end

  describe "H2 upstream (H1→H2 bridge)" do
    setup %{tenant: tenant} do
      {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
      on_exit(fn -> SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1) end)

      # h2c-only upstream so the bridge engages rather than falling back to
      # the H1 pool (mirrors bridge_h1_to_h2_spy_test.exs).
      TestServer.start(
        scheme: :http,
        http_server: {
          TestServer.HTTPServer.Bandit,
          [http_1_options: [enabled: false], http_2_options: [enabled: true]]
        }
      )

      Process.sleep(100)
      :ok
    end

    test "streaming leg: a failing status spy lands in the report", %{tenant: tenant} do
      path = unique_path("bridge-raw-fail")
      spy = create_spy(tenant.id, path, status_assertion(201))
      on_exit(fn -> cleanup_spy(spy) end)
      serve_with_report(path)

      {:ok, response, _} = request(:http1, path)

      assert find_header(response.headers, "alternera-proxy-test-result") == "failure"
      report = decoded_report(response.headers)
      assert report["calls"]["0"] == "spy:failure"
      assert %{"count" => 2, "failure" => 1} = report["summary"]
    end

    test "buffered leg: a failing body spy lands in the report", %{tenant: tenant} do
      path = unique_path("bridge-buffered-fail")
      spy = create_spy(tenant.id, path, body_assertion("needle-that-is-not-there"))
      on_exit(fn -> cleanup_spy(spy) end)
      serve_with_report(path)

      {:ok, response, _} = request(:http1, path)

      assert response.body == ~s({"ok":true})
      assert find_header(response.headers, "alternera-proxy-test-result") == "failure"
      report = decoded_report(response.headers)
      assert report["calls"]["0"] == "spy:failure"
      assert %{"count" => 2, "failure" => 1} = report["summary"]
    end
  end

  ## ── helpers ──────────────────────────────────────────────────────────

  defp unique_path(tag), do: "/spy-report-fold-#{tag}-#{:erlang.unique_integer([:positive])}"

  defp request(protocol, path) do
    ProtocolRequestHelper.make_request(
      protocol: protocol,
      method: :get,
      url: TestServer.url(path)
    )
  end

  # The origin plays the policy: it answers with an aggregated report that
  # already covers ITS one outbound (mocked) call.
  defp serve_with_report(path) do
    TestServer.add(path,
      via: :get,
      to: fn conn ->
        conn
        |> Plug.Conn.put_resp_header("alternera-proxy-test-report", @report)
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, ~s({"ok":true}))
      end
    )
  end

  defp status_assertion(expected) do
    %{
      "id" => "a-status",
      "type" => "status_code",
      "operator" => "equals",
      "value" => expected,
      "enabled" => true
    }
  end

  defp body_assertion(needle) do
    %{
      "id" => "a-body",
      "type" => "response_body",
      "operator" => "contains",
      "value" => needle,
      "enabled" => true
    }
  end

  defp create_spy(tenant_id, path, assertion) do
    {:ok, spy} =
      AlterneraProxy.Testing.Test
      |> Ash.Changeset.for_create(:create, %{
        name: "report-fold#{path}",
        tenant_id: tenant_id,
        type: :spy,
        enabled: true,
        status_code: 200,
        conditions: %{
          "1" => %{"type" => "path", "operator" => "equals", "value" => path}
        },
        assertions: %{
          "enabled" => true,
          "combinator" => "and",
          "not" => false,
          "groups" => [],
          "assertions" => [assertion]
        }
      })
      |> Ash.create(authorize?: false, tenant: tenant_id)

    SystemTestHelper.invalidate_tests_cache(tenant_id)
    Process.sleep(100)
    spy
  end

  defp cleanup_spy(spy) do
    Ash.destroy!(spy, authorize?: false, tenant: spy.tenant_id)
    AlterneraProxy.Settings.refresh()
  end

  defp decoded_report(headers) do
    raw = find_header(headers, "alternera-proxy-test-report")

    assert is_binary(raw),
           "expected a alternera-proxy-test-report header, got: #{inspect(headers)}"

    Jason.decode!(raw)
  end

  defp find_header(headers, name) do
    name = String.downcase(name)
    Enum.find_value(headers, fn {k, v} -> if String.downcase(k) == name, do: v, else: nil end)
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
