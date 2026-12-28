# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Alternera.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/pipeline_matrix.ex")

ExUnit.start(autorun: false)

defmodule Alternera.SystemTest.PipelineAuthorizeRenewalTest do
  @moduledoc """
  An Authorize step's token renewed on a 401, through the live proxy, in
  every door × evaluation mode × client protocol the matrix has: HTTP/1.1,
  h2c and HTTP/2 clients, HTTPS through a tunnel, and both bridges (an
  HTTP/1.1 client to an HTTP/2 upstream, an HTTP/2 client to an HTTP/1.1
  one).

  The upstream (`PipelineUpstream`, `?token=`) answers 401 to every token
  but the one a test names; its token endpoint (`/tokens/<key>`) hands out
  `tok-1`, `tok-2`, … per profile, so the first token the Authorize step
  writes is rejected and the renewed one accepted.

    1. A 401 renews the token and the request goes once more: the client
       gets the 200, the upstream saw both tokens, the exchange records
       `auth_renewal: renewed`.
    2. A renewal whose token fetch fails passes the upstream's 401 on.
    3. A 401 to the renewed token goes to the client: one renewal, never
       a loop.
    4. A request body: sent again where the door holds it whole (an
       HTTP/2 request to an HTTP/2 upstream, the H1-to-H2 bridge), passed
       on with the 401 where it streamed (an HTTP/1.1 request to an
       HTTP/1.1 upstream, the H2-to-H1 bridge).
    5. A Request step's call through a forward-side pipeline whose
       Authorize adds the service's token: the forward door renews, and
       the step gets the 200.

  A WebSocket handshake rejected with a 401 is made again with the renewed
  token (`describe "a WebSocket upgrade"`, forward door, HTTP/1.1 only:
  the matrix does not run upgrades).

  Run with: ./system_test/run_system_test.sh system_test/pipeline_authorize_renewal_test.exs
  Requires: the proxy as a named node (`PROXY_NODE`, default
  alternera@127.0.0.1): the test clears the live node's auth caches.
  """

  alias Alternera.SystemTest.PipelineMatrix

  use ExUnit.Case,
    async: false,
    parameterize:
      PipelineMatrix.rows(protocols: [:http1, :h2c, :http2, :https1, :bridge_h1_h2, :bridge_h2_h1])

  alias Alternera.SystemTest.Bootstrap
  alias Alternera.SystemTest.PipelineScenarioHelper, as: H
  alias Alternera.SystemTest.PipelineUpstream
  alias Alternera.SystemTest.TestIdentity
  alias Alternera.Testing.AuthHostMatcher
  alias Alternera.Testing.AuthProfile
  alias Alternera.Testing.AuthTokenCache

  @moduletag :system_test

  defp proxy_node do
    case System.get_env("PROXY_NODE") do
      nil -> :"alternera@127.0.0.1"
      node -> String.to_atom(node)
    end
  end

  defp rpc!(module, fun, args) do
    case :rpc.call(proxy_node(), module, fun, args) do
      {:badrpc, reason} -> raise "RPC #{inspect(module)}.#{fun} failed: #{inspect(reason)}"
      result -> result
    end
  end

  setup_all ctx do
    ctx = PipelineMatrix.setup!(ctx, "ST401 Authorize")

    Bootstrap.start_distributed()

    unless Node.ping(proxy_node()) == :pong do
      raise "cannot reach the proxy node #{inspect(proxy_node())} (set PROXY_NODE)"
    end

    # AuthProfile's write hooks encrypt with the local Vault and invalidate
    # the local token cache; this BEAM runs neither, so both start here. The
    # caches under test are the live node's, cleared by RPC.
    for start <- [&Alternera.Vault.start_link/1, &AuthTokenCache.start_link/1] do
      case start.([]) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
      end
    end

    sweep_profiles(ctx.tenant.id)
    ExUnit.Callbacks.on_exit(fn -> sweep_profiles(ctx.tenant.id) end)

    # A token fetched less than 5 s ago is not renewed, and every test here
    # has its first token rejected at once: the live node renews without the
    # wait while this file runs.
    before = rpc!(Application, :get_env, [:alternera, AuthTokenCache])

    rpc!(Application, :put_env, [
      :alternera,
      AuthTokenCache,
      Keyword.put(before || [], :renew_cooldown_ms, 0)
    ])

    ExUnit.Callbacks.on_exit(fn ->
      if before,
        do: rpc!(Application, :put_env, [:alternera, AuthTokenCache, before]),
        else: rpc!(Application, :delete_env, [:alternera, AuthTokenCache])
    end)

    {:ok, Map.put(ctx, :caller, H.caller!(ctx))}
  end

  # ── fixtures ─────────────────────────────────────────────────────────────

  @profile_prefix "ST401 "

  defp sweep_profiles(tenant_id) do
    AuthProfile
    |> Ash.Query.for_read(:read)
    |> Ash.read!(tenant: tenant_id, authorize?: false)
    |> Enum.filter(&String.starts_with?(&1.name, @profile_prefix))
    |> Enum.each(fn profile ->
      Ash.destroy!(profile, tenant: tenant_id, authorize?: false)
      rpc!(AuthTokenCache, :invalidate_profile, [profile.id])
    end)

    rpc!(AuthHostMatcher, :invalidate, [tenant_id])
  end

  # A path unique to the test and row, so each one's pipelines, profile
  # and token counter are its own.
  defp path(ctx, base), do: "/#{base}-#{ctx.door}-#{ctx.mode}-#{ctx.protocol}"

  # Where the Authorize step's request goes, the profile's host and port:
  # the forward door's upstream, or the reverse site's fixed one.
  defp target(%{door: :reverse} = ctx), do: {"127.0.0.1", ctx.upstreams.plain.port}
  defp target(ctx), do: {ctx.upstream.host, ctx.upstream.port}

  # A profile for `{host, port}` whose token endpoint is the upstream's
  # `/tokens/<key>` (`down: n` fails every fetch after the n-th).
  defp profile!(ctx, {host, port}, key, opts \\ []) do
    token_path =
      case Keyword.get(opts, :down) do
        nil -> "/st401/tokens/#{key}"
        n -> "/st401/tokens-down/#{key}/#{n}"
      end

    profile =
      AuthProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "#{@profile_prefix}#{key}",
          host_pattern: host,
          port: port,
          allow_http: true,
          grant_type: :oauth2_client_credentials,
          token_url: "http://localhost:#{ctx.upstreams.plain.port}#{token_path}",
          client_id: "st401",
          client_secret: "st401-secret"
        },
        tenant: ctx.tenant.id
      )
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

    rpc!(AuthHostMatcher, :invalidate, [ctx.tenant.id])
    rpc!(AuthTokenCache, :invalidate_profile, [profile.id])

    ExUnit.Callbacks.on_exit(fn ->
      Ash.destroy!(profile, tenant: ctx.tenant.id, authorize?: false)
      rpc!(AuthTokenCache, :invalidate_profile, [profile.id])
      rpc!(AuthHostMatcher, :invalidate, [ctx.tenant.id])
    end)

    profile
  end

  defp authorize, do: %{"plugin" => "authorize", "settings" => %{}}

  # Before: Authorize; Implementation: the upstream.
  defp authorize_pipeline!(ctx, path) do
    H.create_pipeline!(ctx, path, path, %{
      before: [authorize()],
      implementation: [H.upstream_step()]
    })
  end

  defp authorizations(ctx, test_id) do
    ctx.upstreams
    |> PipelineUpstream.seen(test_id)
    |> Enum.map(fn %{headers: headers} ->
      Enum.find_value(headers, fn {k, v} -> if k == "authorization", do: v end)
    end)
  end

  defp recorded_renewal(ctx, test_id) do
    (H.recorded!(ctx, test_id).metadata || %{})["auth_renewal"]
  end

  defp accepting(token), do: "?token=" <> URI.encode_www_form("Bearer #{token}")

  # Where a request body is held whole, so it can go again: an HTTP/2 client
  # to an HTTP/2 upstream (`H2HolderCodec`), or an HTTP/1.1 client through
  # the bridge to HTTP/2 (`H1ToH2Translator`). An HTTP/1.1 client to an
  # HTTP/1.1 upstream streams it, and so does the H2-to-H1 bridge.
  defp body_replayed?(%{door: :forward, protocol: protocol}),
    do: protocol in [:h2c, :http2, :bridge_h1_h2]

  defp body_replayed?(%{door: :reverse}), do: false

  # ── the matrix ───────────────────────────────────────────────────────────

  test "1. a 401 renews the token and the request goes once more", ctx do
    path = path(ctx, "ar-renew")
    profile!(ctx, target(ctx), "renew-#{ctx.door}-#{ctx.mode}-#{ctx.protocol}")
    authorize_pipeline!(ctx, path)

    response = PipelineMatrix.send!(ctx, path: path <> "/echo" <> accepting("tok-2"))

    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert authorizations(ctx, response.test_id) == ["Bearer tok-1", "Bearer tok-2"]
    assert recorded_renewal(ctx, response.test_id) == "renewed"
  end

  test "2. a renewal that fails passes the upstream's 401 on", ctx do
    path = path(ctx, "ar-down")
    profile!(ctx, target(ctx), "down-#{ctx.door}-#{ctx.mode}-#{ctx.protocol}", down: 1)
    authorize_pipeline!(ctx, path)

    response = PipelineMatrix.send!(ctx, path: path <> "/echo" <> accepting("tok-2"))

    assert response.status == 401, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "expired"
    assert authorizations(ctx, response.test_id) == ["Bearer tok-1"]
    assert recorded_renewal(ctx, response.test_id) == "failed"
  end

  test "3. a 401 to the renewed token goes to the client", ctx do
    path = path(ctx, "ar-twice")
    profile!(ctx, target(ctx), "twice-#{ctx.door}-#{ctx.mode}-#{ctx.protocol}")
    authorize_pipeline!(ctx, path)

    response = PipelineMatrix.send!(ctx, path: path <> "/echo" <> accepting("never"))

    assert response.status == 401, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "expired"
    assert authorizations(ctx, response.test_id) == ["Bearer tok-1", "Bearer tok-2"]
  end

  test "4. a request body goes again where the door holds it whole", ctx do
    path = path(ctx, "ar-body")
    profile!(ctx, target(ctx), "body-#{ctx.door}-#{ctx.mode}-#{ctx.protocol}")
    authorize_pipeline!(ctx, path)
    body = ~s({"part":"P1","qty":3})

    response =
      PipelineMatrix.send!(ctx,
        method: "POST",
        path: path <> "/echo" <> accepting("tok-2"),
        body: body,
        headers: [{"content-type", "application/json"}]
      )

    if body_replayed?(ctx) do
      assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
      assert Jason.decode!(response.body)["body"] == body
      assert authorizations(ctx, response.test_id) == ["Bearer tok-1", "Bearer tok-2"]
    else
      assert response.status == 401, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
      assert authorizations(ctx, response.test_id) == ["Bearer tok-1"]
    end
  end

  test "5. a Request step's call is renewed for at the forward door", ctx do
    path = path(ctx, "ar-call")
    callee = path(ctx, "ar-callee")
    plain = ctx.upstreams.plain

    # The call goes out on the forward side to localhost, whatever door the
    # client used: the credential pipeline matches there.
    profile!(ctx, {"localhost", plain.port}, "call-#{ctx.door}-#{ctx.mode}-#{ctx.protocol}")

    H.create_pipeline!(%{ctx | host_pattern: "localhost"}, "credentials #{callee}", callee, %{
      conditions: [
        %{"type" => "path", "operator" => "starts_with", "pattern" => callee},
        %{"type" => "client", "value" => ctx.caller.id}
      ],
      before: [authorize()],
      implementation: [H.upstream_step()]
    })

    H.create_pipeline!(ctx, path, path, %{
      before: [
        H.request_as(ctx.caller, %{
          "url" => "http://localhost:#{plain.port}#{callee}/echo" <> accepting("tok-2"),
          "targets" => [%{"output" => "status", "to" => %{"in" => "vars", "name" => "st"}}]
        }),
        H.respond(200, "service ${var.st}")
      ]
    })

    response = PipelineMatrix.send!(ctx, path: path <> "/echo")

    assert response.status == 200, "#{ctx.label}: #{response.status} #{inspect(response.error)}"
    assert response.body == "service 200"
  end

  # ── a WebSocket upgrade ──────────────────────────────────────────────────

  describe "a WebSocket upgrade" do
    # An upstream that answers the handshake 101 to `Bearer tok-2` and 401 to
    # anything else, telling the test the Authorization each handshake had.
    defp ws_upstream do
      test = self()
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)

      pid =
        spawn(fn ->
          ws_accept_loop(listener, test)
        end)

      :ok = :gen_tcp.controlling_process(listener, pid)
      ExUnit.Callbacks.on_exit(fn -> Process.exit(pid, :kill) end)
      port
    end

    defp ws_accept_loop(listener, test) do
      case :gen_tcp.accept(listener, 30_000) do
        {:ok, sock} ->
          head = ws_read_head(sock, <<>>)
          authorization = ws_header(head, "authorization")
          send(test, {:ws_handshake, authorization})

          if authorization == "Bearer tok-2" do
            key = ws_header(head, "sec-websocket-key")

            accept =
              :crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
              |> Base.encode64()

            :gen_tcp.send(
              sock,
              "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n" <>
                "Connection: Upgrade\r\nSec-WebSocket-Accept: #{accept}\r\n\r\n"
            )
          else
            :gen_tcp.send(sock, "HTTP/1.1 401 Unauthorized\r\nContent-Length: 7\r\n\r\nexpired")
          end

          ws_accept_loop(listener, test)

        _ ->
          :ok
      end
    end

    defp ws_read_head(sock, acc) do
      if String.contains?(acc, "\r\n\r\n") do
        acc
      else
        {:ok, bytes} = :gen_tcp.recv(sock, 0, 10_000)
        ws_read_head(sock, acc <> bytes)
      end
    end

    defp ws_header(head, name) do
      head
      |> String.split("\r\n")
      |> Enum.find_value(fn line ->
        case String.split(line, ":", parts: 2) do
          [k, v] -> if String.downcase(k) == name, do: String.trim(v)
          _ -> nil
        end
      end)
    end

    defp ws_handshake(port) do
      proxy_port = String.to_integer(System.get_env("PROXY_PORT", "8888"))
      {:ok, sock} =
        :gen_tcp.connect(
          ~c"127.0.0.1",
          proxy_port,
          [:binary, active: false] ++ TestIdentity.bind_opts()
        )
      key = :crypto.strong_rand_bytes(16) |> Base.encode64()

      request =
        "GET http://127.0.0.1:#{port}/st401-ws HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n" <>
          "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: #{key}\r\n" <>
          "Sec-WebSocket-Version: 13\r\n" <> TestIdentity.proxy_auth_line() <> "\r\n"

      :ok = :gen_tcp.send(sock, request)
      {:ok, response} = :gen_tcp.recv(sock, 0, 10_000)
      :gen_tcp.close(sock)
      response
    end

    test "a 401 to the handshake renews the token and the handshake goes again", ctx do
      if ctx.door != :forward or ctx.protocol != :http1 or ctx.mode != :interpreted do
        # One row is enough: the upgrade does not go through the matrix's
        # client, and it is the same code in every mode.
        :ok
      else
        port = ws_upstream()
        profile!(ctx, {"127.0.0.1", port}, "ws")

        H.create_pipeline!(%{ctx | host_pattern: "127.0.0.1"}, "ws", "/st401-ws", %{
          before: [authorize()],
          implementation: [H.upstream_step()]
        })

        response = ws_handshake(port)

        assert response =~ "HTTP/1.1 101", response
        assert_receive {:ws_handshake, "Bearer tok-1"}, 5_000
        assert_receive {:ws_handshake, "Bearer tok-2"}, 5_000
      end
    end
  end
end

%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
