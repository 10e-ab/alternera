defmodule AlterneraProxy.Proxy.Streaming.RequestStepDoorTest do
  @moduledoc """
  A Request step at the doors, with the forward side stubbed
  (`:forward_call`):

    * FR-057: in On receive, with body matching on, the request phase runs
      provisionally on the head first; the step sends nothing then and
      fires once, in the pass that decides.
    * FR-056: a request arrives with the depth `alternera-proxy-depth`
      carries; the door reads it into the exchange, never forwards it, and
      refuses an exchange that arrives at the cap before any step. The H2
      door reads and scrubs it the same way.

  async: false — the forwarder runs in a process of its own and reads the
  tenant's settings from the global cache; the stub is installed through
  the application env.
  """
  use AlterneraProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.DataRedactor.Scope
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Proxy.ForwardCall
  alias AlterneraProxy.Proxy.Streaming.Bridge.{HeaderTranslator, TrailerTranslator}
  alias AlterneraProxy.Proxy.Streaming.{H1Grammar, H1PoolForwarder, H2HolderCodec}
  alias AlterneraProxy.SettingsCache

  defmodule StubCall do
    @moduledoc false
    @behaviour AlterneraProxy.Proxy.ForwardCall

    # The test is the first process in the step's `$callers` chain.
    @impl true
    def request(call, _opts) do
      send(List.last(Process.get(:"$callers")), {:called, call})
      {:ok, %{status: 200, headers: [], body: ~s({"ok":true}), exchange_id: "child"}}
    end
  end

  setup do
    previous = Application.get_env(:alternera_proxy, :forward_call)
    Application.put_env(:alternera_proxy, :forward_call, StubCall)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :forward_call, previous),
        else: Application.delete_env(:alternera_proxy, :forward_call)
    end)

    tenant = create_tenant()

    user =
      create_proxy_user(tenant, %{
        auth_methods: [:password],
        auth_match: :any,
        pipelines_may_act_as: true
      })

    {:ok, tenant: tenant, user: user}
  end

  defp allow_body_matching(tenant) do
    tenant =
      tenant
      |> Ash.Changeset.for_update(
        :update,
        %{body_matching_enabled: true, body_match_max_bytes: 1_024},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  defp create_pipeline(tenant, on_receive) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "request step #{System.unique_integer([:positive])}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: [%{"type" => "path", "pattern" => "/orders", "operator" => "equals"}],
      on_receive: on_receive
    })

    Pipelines.Engine.clear_cache(tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant.id)
  end

  defp request_step(user) do
    %{
      "plugin" => "request",
      "settings" => %{
        "url" => "https://service.example/check",
        "target" => %{"in" => "vars", "name" => "checked"},
        "proxy_user_id" => user.id
      }
    }
  end

  defp set_header(name, value) do
    %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }
  end

  defp start_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()

    spawn_link(fn ->
      case :gen_tcp.accept(listener, 5_000) do
        {:ok, sock} ->
          {:ok, bytes} = :gen_tcp.recv(sock, 0, 2_000)
          send(parent, {:upstream_request, bytes})

          :gen_tcp.send(
            sock,
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
          )

          :gen_tcp.close(sock)

        {:error, _} ->
          :ok
      end
    end)

    port
  end

  # Sends `raw` (`{upstream}` for the upstream's authority) through the H1
  # codec; returns the response.
  defp h1(tenant, raw) do
    upstream_port = start_upstream()
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()
    ref = make_ref()

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound =
      receive do
        {^ref, sock} -> sock
      after
        2_000 -> raise "inbound accept timeout"
      end

    task =
      Task.async(fn ->
        H1PoolForwarder.handle_connection(inbound, tenant_id: tenant.id, upstream_scheme: :http)
      end)

    :ok = :gen_tcp.send(client, String.replace(raw, "{upstream}", "127.0.0.1:#{upstream_port}"))
    response = recv_all(client)
    Task.await(task, 5_000)
    response
  end

  defp recv_all(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} -> recv_all(sock, acc <> bytes)
      {:error, _} -> acc
    end
  end

  defp post_orders(extra_headers \\ "") do
    "POST /orders HTTP/1.1\r\nHost: {upstream}\r\n#{extra_headers}" <>
      "Content-Length: 7\r\nConnection: close\r\n\r\n{\"a\":1}"
  end

  describe "the provisional pass (FR-057)" do
    test "with body matching on, the step fires once, in the deciding pass", ctx do
      tenant = allow_body_matching(ctx.tenant)
      create_pipeline(tenant, [request_step(ctx.user)])

      assert h1(tenant, post_orders()) =~ "200 OK"
      assert_received {:called, %{url: "https://service.example/check"}}
      refute_received {:called, _}
      assert_received {:upstream_request, _}
    end

    test "with body matching off, the head pass is the only one and the step fires once", ctx do
      create_pipeline(ctx.tenant, [request_step(ctx.user)])

      assert h1(ctx.tenant, post_orders()) =~ "200 OK"
      assert_received {:called, _}
      refute_received {:called, _}
    end
  end

  describe "the depth across a hop (FR-056)" do
    test "the H1 door reads the depth into the exchange and never forwards the header", ctx do
      create_pipeline(ctx.tenant, [request_step(ctx.user)])

      assert h1(ctx.tenant, post_orders("alternera-proxy-depth: 2\r\n")) =~ "200 OK"
      assert_received {:called, %{depth: 3}}
      assert_received {:upstream_request, upstream}
      refute String.downcase(upstream) =~ ForwardCall.depth_header()
    end

    test "the H1 door matches the header in any case and strips it from the wire", ctx do
      create_pipeline(ctx.tenant, [request_step(ctx.user)])

      assert h1(ctx.tenant, post_orders("Alternera-Proxy-Depth: 2\r\n")) =~ "200 OK"
      assert_received {:called, %{depth: 3}}
      assert_received {:upstream_request, upstream}
      refute String.downcase(upstream) =~ "alternera-proxy-depth"
    end

    test "a step cannot send the header upstream at the H1 door, in any case", ctx do
      create_pipeline(ctx.tenant, [
        set_header("alternera-proxy-depth", "5"),
        set_header("Alternera-Proxy-Depth", "6"),
        set_header("X-Seen", "1")
      ])

      assert h1(ctx.tenant, post_orders()) =~ "200 OK"
      assert_received {:upstream_request, upstream}
      assert upstream =~ "X-Seen: 1"
      refute String.downcase(upstream) =~ "alternera-proxy-depth"
    end

    test "a step cannot send the header upstream on the H2 paths" do
      headers = [
        {":method", "GET"},
        {":scheme", "https"},
        {":authority", "h.example"},
        {":path", "/x"},
        {"accept", "*/*"}
      ]

      request = %{
        H2HolderCodec.build_pipeline_request(%{tenant_id: nil}, headers)
        | headers: %{"accept" => "*/*", "Alternera-Proxy-Depth" => "5"}
      }

      transformed = H2HolderCodec.pipeline_request_to_h2_headers(request, headers)

      refute List.keymember?(
               HeaderTranslator.scrub_h2_request_headers(transformed),
               "alternera-proxy-depth",
               0
             )

      {_line, bridged} = HeaderTranslator.h2_to_h1(transformed)
      refute List.keymember?(bridged, "alternera-proxy-depth", 0)
    end

    test "the H1 door never sends the header on as a trailer", ctx do
      raw =
        "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nTransfer-Encoding: chunked\r\n" <>
          "Trailer: alternera-proxy-depth\r\nConnection: close\r\n\r\n" <>
          "7\r\n{\"a\":1}\r\n0\r\nalternera-proxy-depth: 3\r\n\r\n"

      assert h1(ctx.tenant, raw) =~ "400"

      receive do
        {:upstream_request, upstream} -> refute upstream =~ "alternera-proxy-depth: 3"
      after
        0 -> :ok
      end
    end

    test "the H2 paths drop the header from a trailer section" do
      trailers = [{"alternera-proxy-depth", "3"}, {"grpc-status", "0"}]

      assert ForwardCall.depth_header() in HeaderTranslator.compute_hop_set(trailers)
      assert TrailerTranslator.h2_trailers_to_chunked(trailers) == [{"grpc-status", "0"}]
      assert TrailerTranslator.chunked_trailers_to_h2(trailers) == [{"grpc-status", "0"}]
    end

    test "the forbidden trailer list names the depth header" do
      assert ForwardCall.depth_header() in H1Grammar.forbidden_trailer_fields()
    end

    test "the H1 door never sends a release preview token on as a trailer", ctx do
      raw =
        "POST /orders HTTP/1.1\r\nHost: {upstream}\r\nTransfer-Encoding: chunked\r\n" <>
          "Trailer: alternera-release-preview\r\nConnection: close\r\n\r\n" <>
          "7\r\n{\"a\":1}\r\n0\r\nAlternera-Release-Preview: secret\r\n\r\n"

      assert h1(ctx.tenant, raw) =~ "400"

      receive do
        {:upstream_request, upstream} -> refute upstream =~ "secret"
      after
        0 -> :ok
      end
    end

    test "the H2 paths drop a release preview token from a trailer section" do
      trailers = [{"alternera-release-preview", "secret"}, {"grpc-status", "0"}]

      assert TrailerTranslator.h2_trailers_to_chunked(trailers) == [{"grpc-status", "0"}]
      assert TrailerTranslator.chunked_trailers_to_h2(trailers) == [{"grpc-status", "0"}]
    end

    test "the forbidden trailer list names the release preview header" do
      assert Scope.release_token_header() in H1Grammar.forbidden_trailer_fields()
    end

    test "an exchange that arrives at the cap is failed before any step", ctx do
      create_pipeline(ctx.tenant, [set_header("X-Seen", "1")])
      cap = Pipelines.Runner.max_call_depth()

      response = h1(ctx.tenant, post_orders("alternera-proxy-depth: #{cap}\r\n"))
      assert response =~ "500 Internal Server Error"
      refute_received {:upstream_request, _}
    end

    test "a depth that is not a small number counts as none" do
      assert ForwardCall.call_depth([{"alternera-proxy-depth", "3"}]) == 3
      assert ForwardCall.call_depth([{"alternera-proxy-depth", " 3 "}]) == 3
      assert ForwardCall.call_depth([{"alternera-proxy-depth", "-1"}]) == 0
      assert ForwardCall.call_depth([{"alternera-proxy-depth", "9999"}]) == 0
      assert ForwardCall.call_depth([{"alternera-proxy-depth", "x"}]) == 0
      assert ForwardCall.call_depth([]) == 0
    end

    test "the H2 door reads it, hides it from the pipelines and scrubs it upstream" do
      headers = [
        {":method", "GET"},
        {":scheme", "https"},
        {":authority", "h.example"},
        {":path", "/x"},
        {"alternera-proxy-depth", "4"},
        {"accept", "*/*"}
      ]

      request = H2HolderCodec.build_pipeline_request(%{tenant_id: nil}, headers)
      assert request.call_depth == 4
      refute Map.has_key?(request.headers, "alternera-proxy-depth")

      refute Enum.any?(
               HeaderTranslator.scrub_h2_request_headers(headers),
               &match?({"alternera-proxy-depth", _}, &1)
             )

      {_line, bridged} = HeaderTranslator.h2_to_h1(headers)
      refute List.keymember?(bridged, "alternera-proxy-depth", 0)

      {_pseudo, h1_to_h2} =
        HeaderTranslator.h1_to_h2(
          {"GET", "/x", "HTTP/1.1"},
          [{"host", "h.example"}, {"alternera-proxy-depth", "4"}],
          :https
        )
        |> Enum.split_with(fn {name, _value} -> String.starts_with?(name, ":") end)

      refute List.keymember?(h1_to_h2, "alternera-proxy-depth", 0)
    end
  end
end
