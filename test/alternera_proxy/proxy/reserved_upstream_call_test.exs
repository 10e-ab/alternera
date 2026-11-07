defmodule AlterneraProxy.Proxy.ReservedUpstreamCallTest do
  @moduledoc """
  A plugin's call to a name it claims (`Plugin.Provisional.Outbound.call/3`
  with `upstream:`, `Plugin.Provisional.Upstream`): it goes through the
  forward side as a recorded child exchange, dials where the plugin says even
  with no SSRF allowlist, sends the plugin's own headers without recording
  them, and is the only call that may reach the name.

  async: false: starts the forward listener, empties the VM-wide SSRF
  allowlist and installs a claim in a VM-wide `:persistent_term`.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.SecureIngressTestHelpers
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Plugin.Provisional.Outbound
  alias AlterneraProxy.Proxy.ForwardCall
  alias AlterneraProxy.ReservedUpstreams
  alias AlterneraProxy.ReservedUpstreamTestPlugin, as: TestPlugin
  alias AlterneraProxy.TrafficRepo

  @moduletag timeout: 60_000
  @host "m1.sdktest.internal"
  @token "alternera-test-member-token"

  setup do
    checkout_proxy_repos!()
    tenant = create_tenant(%{body_transformations_enabled: false})
    start_forward_proxy!()
    port = start_upstream()

    previous = Enum.map(ReservedUpstreams.claims(), & &1.module)
    :ok = ReservedUpstreams.install([TestPlugin])
    TestPlugin.serve(@host, port)

    on_exit(fn ->
      TestPlugin.reset()
      ReservedUpstreams.install(previous)
    end)

    %{tenant: tenant, port: port}
  end

  defp context(ctx),
    do: %{
      tenant_id: ctx.tenant.id,
      plugin: TestPlugin,
      view: %{request: %{id: Uniq.UUID.uuid7()}}
    }

  defp upstream(headers \\ [{"Member-Token", @token}]),
    do: %{plugin: TestPlugin, protocol: :http1, headers: headers}

  defp plugin_call(ctx, path, headers, upstream \\ upstream()) do
    Outbound.call(
      context(ctx),
      %{method: "GET", url: "http://#{@host}:#{ctx.port}#{path}", headers: headers},
      upstream: upstream,
      timeout_ms: 5_000
    )
  end

  test "reaches the claimed name with no allowlist, the plugin's headers sent, not recorded",
       ctx do
    parent = context(ctx)

    result =
      without_ssrf_allowlist(fn ->
        Outbound.call(
          parent,
          %{
            method: "GET",
            url: "http://#{@host}:#{ctx.port}/members",
            headers: [{"accept", "text/plain"}]
          },
          upstream: upstream(),
          timeout_ms: 5_000
        )
      end)

    assert {:ok, %{status: 200, body: "hello"}} = result
    assert_receive {:upstream_request, request}, 5_000
    assert request =~ "GET /members HTTP/1.1"
    assert request =~ ~r/\r\nmember-token: #{@token}\r\n/i
    assert request =~ ~r/\r\naccept: text\/plain\r\n/i

    [row] = rows(ctx.tenant.id, "/members")
    assert row.url == "http://#{@host}:#{ctx.port}/members"
    assert row.proxy_user_id == nil
    assert row.parent_exchange_id == parent.view.request.id
    assert row.status == 200
    refute Map.has_key?(row.headers, "member-token")
    assert row.headers["accept"] == "text/plain"
  end

  test "a call header that carries the plugin's header name is refused", ctx do
    assert {:error, "invalid_request", message} =
             plugin_call(ctx, "/override", [{"MEMBER-TOKEN", "forged"}])

    assert message =~ "the plugin's to send"
    refute_received {:upstream_request, _}
  end

  test "an upstream without headers reaches the name", ctx do
    assert {:ok, %{status: 200}} =
             plugin_call(ctx, "/bare", [], %{plugin: TestPlugin, protocol: :http1})

    assert_receive {:upstream_request, request}, 5_000
    refute request =~ ~r/member-token/i
  end

  test "a framing header or a malformed entry among the plugin's headers is refused", ctx do
    for headers <- [
          [{"Content-Length", "0"}],
          [{"transfer-encoding", "chunked"}],
          [{"Keep-Alive", "timeout=5"}],
          [{:member, "t"}],
          ["member-token: t"],
          :none
        ] do
      assert {:error, "invalid_request", _message} =
               ForwardCall.request(%{
                 method: "GET",
                 url: "http://#{@host}:#{ctx.port}/framing",
                 headers: [],
                 tenant_id: ctx.tenant.id,
                 upstream: %{plugin: "sdk_test_upstream", protocol: :http1, headers: headers},
                 parent_exchange_id: Uniq.UUID.uuid7(),
                 depth: 1,
                 timeout_ms: 5_000
               })
    end

    refute_received {:upstream_request, _}
  end

  test "a forward pipeline's header of the plugin's name does not leave beside it", ctx do
    insert_pipeline(%{
      tenant_id: ctx.tenant.id,
      name: "sets the member token",
      host_pattern: @host,
      enabled: true,
      priority: 10,
      continue: true,
      on_receive: [
        %{
          "plugin" => "rewrite",
          "settings" => %{
            "rewrites" => [%{"type" => "headers", "set" => %{"Member-Token" => "tenant-value"}}]
          }
        }
      ]
    })

    Pipelines.Engine.clear_cache(ctx.tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(ctx.tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(ctx.tenant.id)

    assert {:ok, %{status: 200}} = plugin_call(ctx, "/pipelined", [])
    assert_receive {:upstream_request, request}, 5_000
    assert [_one] = Regex.scan(~r/\r\nmember-token:/i, request)
    assert request =~ ~r/\r\nmember-token: #{@token}\r\n/i
    refute request =~ "tenant-value"

    # The step ran: the recording keeps the head as it left it.
    [row] = rows(ctx.tenant.id, "/pipelined")
    assert row.headers["member-token"] == "tenant-value"
  end

  test "a name the plugin does not claim is refused", ctx do
    assert {:error, "invalid_request", _message} =
             Outbound.call(
               context(ctx),
               %{method: "GET", url: "http://127.0.0.1:#{ctx.port}/unclaimed", headers: []},
               upstream: upstream(),
               timeout_ms: 5_000
             )

    refute_received {:upstream_request, _}
  end

  test "a protocol other than :http1 or :http2 is refused, by the SDK and by the proxy", ctx do
    assert_raise ArgumentError, fn ->
      plugin_call(ctx, "/h3", [], %{upstream() | protocol: :http3})
    end

    assert {:error, "invalid_request", _message} =
             ForwardCall.request(%{
               method: "GET",
               url: "http://#{@host}:#{ctx.port}/h3",
               headers: [],
               tenant_id: ctx.tenant.id,
               upstream: %{plugin: "sdk_test_upstream", protocol: :http3, headers: []},
               parent_exchange_id: Uniq.UUID.uuid7(),
               depth: 1,
               timeout_ms: 5_000
             })

    refute_received {:upstream_request, _}
  end

  test "an upstream that is not a map is refused, not raised", ctx do
    for upstream <- [nil, "sdk_test_upstream", []] do
      assert {:error, "invalid_request", _message} =
               ForwardCall.request(%{
                 method: "GET",
                 url: "http://#{@host}:#{ctx.port}/not-a-map",
                 headers: [],
                 tenant_id: ctx.tenant.id,
                 upstream: upstream,
                 parent_exchange_id: Uniq.UUID.uuid7(),
                 depth: 1,
                 timeout_ms: 5_000
               })
    end

    refute_received {:upstream_request, _}
  end

  test "a member the plugin does not dial fails the call, and nothing is sent", ctx do
    assert {:error, _type, _message} =
             Outbound.call(
               context(ctx),
               %{method: "GET", url: "http://m2.sdktest.internal:#{ctx.port}/gone", headers: []},
               upstream: upstream(),
               timeout_ms: 5_000
             )

    refute_received {:upstream_request, _}
  end

  test "a proxy user's call to the name is blocked as any client's is", ctx do
    user = create_proxy_user(ctx.tenant, %{pipelines_may_act_as: true})

    assert {:error, "blocked", _message} =
             ForwardCall.request(%{
               method: "GET",
               url: "http://#{@host}:#{ctx.port}/as-user",
               headers: [],
               tenant_id: ctx.tenant.id,
               proxy_user_id: user.id,
               parent_exchange_id: Uniq.UUID.uuid7(),
               depth: 1,
               timeout_ms: 5_000
             })

    refute_received {:upstream_request, _}
  end

  ## ── fixtures ──────────────────────────────────────────────────────────

  defp rows(tenant_id, path, attempts \\ 150) do
    result =
      TrafficRepo.query(
        "SELECT url, status_code, proxy_user_id, parent_exchange_id, request_headers " <>
          "FROM http_exchanges WHERE tenant_id = $1 AND url LIKE $2",
        [Ecto.UUID.dump!(tenant_id), "%" <> path]
      )

    case result do
      {:ok, %{rows: [_ | _] = rows}} ->
        Enum.map(rows, fn [url, status, user, parent, headers] ->
          %{
            url: url,
            status: status,
            proxy_user_id: user && Ecto.UUID.load!(user),
            parent_exchange_id: parent && Ecto.UUID.load!(parent),
            headers: Map.new(headers, fn {k, v} -> {String.downcase(k), v} end)
          }
        end)

      _ when attempts > 0 ->
        Process.sleep(20)
        rows(tenant_id, path, attempts - 1)
    end
  end

  # An upstream that answers 200 "hello" and reports the request head it got.
  defp start_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()
    pid = spawn_link(fn -> accept_loop(listener, parent) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    port
  end

  defp accept_loop(listener, parent) do
    case :gen_tcp.accept(listener, 30_000) do
      {:ok, sock} ->
        spawn(fn -> serve(sock, parent) end)
        accept_loop(listener, parent)

      {:error, _reason} ->
        :ok
    end
  end

  defp serve(sock, parent) do
    send(parent, {:upstream_request, read_head(sock, <<>>)})

    :gen_tcp.send(
      sock,
      "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\nhello"
    )

    :gen_tcp.close(sock)
  end

  defp read_head(sock, acc) do
    if String.contains?(acc, "\r\n\r\n") do
      acc
    else
      case :gen_tcp.recv(sock, 0, 5_000) do
        {:ok, bytes} -> read_head(sock, acc <> bytes)
        _closed -> acc
      end
    end
  end
end
