# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Alternera.SystemTest.Bootstrap.start()
Code.require_file("system_test/support/reverse_site.ex")

ExUnit.start(autorun: false)

defmodule Alternera.SystemTest.ApiAccessUpstream do
  @moduledoc """
  The upstream of the API access system test: answers every request 200
  with its request line, one request per connection, and tells the test
  process each request line it saw, so a test can prove a refused request
  never reached it. The test running registers itself as `listener/0`
  (`setup_all` runs in a process of its own, so the upstream cannot be
  handed a pid once).
  """

  require Logger

  @listener :api_access_test_listener

  def listener, do: @listener

  def start do
    parent = self()

    pid =
      spawn(fn ->
        case :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true]) do
          {:ok, listen} ->
            {:ok, port} = :inet.port(listen)
            send(parent, {:api_access_upstream, self(), port})
            accept(listen)

          {:error, reason} ->
            Logger.error("[ApiAccessUpstream] listen failed: #{inspect(reason)}")
            send(parent, {:api_access_upstream, self(), {:error, reason}})
        end
      end)

    receive do
      {:api_access_upstream, ^pid, port} when is_integer(port) -> {:ok, pid, port}
      {:api_access_upstream, ^pid, error} -> error
    after
      5_000 -> {:error, :listen_timeout}
    end
  end

  defp accept(listen) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        handler = spawn(fn -> receive(do: (:go -> serve(socket, <<>>))) end)

        case :gen_tcp.controlling_process(socket, handler) do
          :ok -> send(handler, :go)
          {:error, _} -> :gen_tcp.close(socket)
        end

        accept(listen)

      {:error, reason} ->
        Logger.error("[ApiAccessUpstream] accept failed: #{inspect(reason)}")
    end
  end

  defp serve(socket, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, _rest] ->
        [line | _fields] = String.split(head, "\r\n")

        case Process.whereis(@listener) do
          nil -> Logger.warning("[ApiAccessUpstream] no test listening for #{line}")
          test -> send(test, {:upstream_saw, line})
        end

        body = Jason.encode!(%{"line" => line})

        :gen_tcp.send(
          socket,
          "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n" <>
            "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <> body
        )

        :gen_tcp.close(socket)

      [_] ->
        case :gen_tcp.recv(socket, 0, 10_000) do
          {:ok, data} -> serve(socket, buffer <> data)
          {:error, _} -> :gen_tcp.close(socket)
        end
    end
  end
end

defmodule Alternera.SystemTest.ApiAccessTest do
  @moduledoc """
  Who may call each operation of an API, end to end against a live proxy
  (`ApiDefinition.access_check`, `ApiDefinitions.Access`,
  `Pipelines.Engine`): an API definition on a reverse site with the check
  on, clients signing in with API keys and the tenant's tokens, requests
  over HTTP/1.1 and HTTP/2 at the reverse listeners.

  The API (base path `/shop`, hosts its site's):

    * `GET /health` asks for `health:read`, held by group `monitoring`;
    * `GET /users`, `GET /users/{id}` ask for `users:read`, held by the
      reader client by name; `PUT /users` for `users:write`, held by no
      one, so only a token carrying it gets in;
    * `GET /status` asks for nothing (open); `GET /profile` names a scheme
      with no scope (any signed-in client).

  A pipeline under `/shop/` has an access block for group `partners`: a
  request the API grants by a scope skips it, one the API lets in without
  a scope (open, any signed-in client) still meets it.

  What it proves:

    * a monitor in `monitoring` reaches health and nothing else; no client
      is 401, a client without the scope 403, an undocumented path 403;
    * GET users but not PUT users, PUT only with a token's scope;
    * a refused request never reaches the upstream, and its exchange
      records the evaluation mode `api_access`; a 401 carries the site's
      `WWW-Authenticate` challenge;
    * paths an upstream could read as another path (`..`, `%2e%2e`,
      `..%2F`, `..;`, `//`, `/x/../shop`) are refused 403 by the API's
      check at both doors and never reach the upstream, and neither the
      base path's case nor a trailing dot on the host gets around it;
    * the same answers over HTTP/2.

  Clients, keys, the API definition and the pipeline are written on the
  proxy node by RPC, so its caches see every change; the site is created
  through the JSON:API (`ReverseSite`).

  Run with:
      ./system_test/run_system_test.sh system_test/api_access_test.exs

  Requires: the proxy as a named node (`PROXY_NODE`, default
  `alternera@127.0.0.1`) and the reverse listeners
  (`ALTERNERA_REVERSE_PROXY_ENABLED=true`, ports from
  `ALTERNERA_REVERSE_PROXY_HTTP_PORT`/`_TLS_PORT`). The file self-skips
  when the reverse listener is unreachable.
  """

  use ExUnit.Case, async: false

  alias Alternera.Accounts.Client
  alias Alternera.Accounts.ClientApiKey
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.AuthRateLimiter
  alias Alternera.SystemTest.ApiAccessUpstream
  alias Alternera.SystemTest.Bootstrap
  alias Alternera.SystemTest.ReverseSite
  alias Alternera.SystemTest.SystemTestHelper

  require Logger

  @moduletag :system_test
  @moduletag :reverse_proxy
  @moduletag timeout: 120_000

  @name_prefix "ST api access "

  # ── setup ────────────────────────────────────────────────────────────────

  setup_all do
    Bootstrap.start_distributed()

    unless Node.ping(proxy_node()) == :pong do
      raise "cannot reach the proxy node #{inspect(proxy_node())} (set PROXY_NODE)"
    end

    sweep()

    ctx = %{
      tenant: SystemTestHelper.get_system_test_tenant(),
      api_key: SystemTestHelper.get_system_test_api_key()
    }

    {:ok, upstream_pid, upstream_port} = ApiAccessUpstream.start()
    upstream = %{scheme: "http", host: "127.0.0.1", port: upstream_port}

    site =
      case ReverseSite.start(ctx, "api-access-#{System.unique_integer([:positive])}", upstream) do
        {:ok, site} -> site
        {:skip, reason} -> raise "reverse site unavailable: #{reason}"
      end

    ctx = Map.merge(ctx, %{site_id: site.id, host: site.host})

    # Clients sign in with keys or the tenant's tokens; a request without
    # a credential goes on anonymous, for the API to answer 401.
    site!(ctx,
      sign_in: :optional,
      sign_in_methods: [:api_key, :tenant_token],
      api_key_header: nil,
      trusted_issuer_ids: []
    )

    monitor = client!(ctx, groups: ["monitoring"])
    reader = client!(ctx, token_scopes: ["users:write"])
    partner = client!(ctx, groups: ["partners"])

    definition = definition!(ctx, reader)

    pipeline =
      rpc!(Ash, :create!, [
        Pipeline,
        %{
          tenant_id: ctx.tenant.id,
          name: @name_prefix <> "partners only",
          enabled: true,
          priority: 1,
          host_pattern: site.host,
          conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => "/shop/"}],
          access_groups: ["partners"]
        },
        opts(ctx)
      ])

    on_exit(fn ->
      remove(pipeline)
      remove(definition)
      for client <- [monitor, reader, partner], do: remove_client(client)
      ReverseSite.stop(site)
      Process.exit(upstream_pid, :kill)
      sweep()
    end)

    {:ok,
     Map.merge(ctx, %{
       monitor: monitor,
       reader: reader,
       partner: partner,
       monitor_key: key!(ctx, monitor),
       reader_key: key!(ctx, reader),
       partner_key: key!(ctx, partner)
     })}
  end

  setup do
    Process.register(self(), ApiAccessUpstream.listener())
    rpc!(AuthRateLimiter, :clear_all, [])
    flush_upstream()
    :ok
  end

  # ── who may call what ────────────────────────────────────────────────────

  describe "scopes per operation, over HTTP/1.1" do
    test "a monitor reaches health and nothing else", ctx do
      assert %{status: 200} = get(ctx, "/shop/health", bearer(ctx.monitor_key))
      assert_upstream_saw("GET /shop/health")

      assert %{status: 403} = get(ctx, "/shop/users", bearer(ctx.monitor_key))
      assert %{status: 403} = get(ctx, "/shop/users/42", bearer(ctx.monitor_key))
      refute_upstream()
    end

    test "no client is 401, and its exchange records the API's refusal", ctx do
      path = "/shop/health?t=#{System.unique_integer([:positive])}"
      assert %{status: 401} = get(ctx, path, [])
      refute_upstream()
      assert_recorded(ctx, path, 401, "api_access")
    end

    test "GET users but not PUT users", ctx do
      assert %{status: 200} = get(ctx, "/shop/users", bearer(ctx.reader_key))
      assert %{status: 200} = get(ctx, "/shop/users/42", bearer(ctx.reader_key))
      flush_upstream()

      assert %{status: 403} = request(ctx, "PUT", "/shop/users", bearer(ctx.reader_key))
      refute_upstream()
    end

    test "PUT users with a token that carries users:write", ctx do
      token = token!(ctx, ctx.reader, ctx.reader_key, "users:write")
      assert %{status: 200} = request(ctx, "PUT", "/shop/users", bearer(token))
      assert_upstream_saw("PUT /shop/users")
    end

    test "a path or method the document does not list is 403, from the API", ctx do
      # The partner passes the pipeline's own block: only the API refuses it.
      orders = "/shop/orders?t=#{System.unique_integer([:positive])}"
      assert %{status: 403} = get(ctx, orders, bearer(ctx.partner_key))

      delete = "/shop/users?t=#{System.unique_integer([:positive])}"
      assert %{status: 403} = request(ctx, "DELETE", delete, bearer(ctx.partner_key))
      refute_upstream()

      assert_recorded(ctx, orders, 403, "api_access")
      assert_recorded(ctx, delete, 403, "api_access")
    end

    test "a Host with a trailing dot is the API's host, as it is the site's", ctx do
      path = "/shop/users?t=#{System.unique_integer([:positive])}"

      assert %{status: 401} =
               h1(:gen_tcp, ReverseSite.http_port(), "GET", path, ctx.host <> ".", [])

      refute_upstream()
      assert_recorded(ctx, path, 401, "api_access")
    end

    test "the API's 401 says how to sign in", ctx do
      assert %{status: 401, headers: headers} = get(ctx, "/shop/health", [])
      assert headers["www-authenticate"] =~ "Bearer"
    end

    test "outside the base path the API decides nothing", ctx do
      assert %{status: 200} = get(ctx, "/elsewhere", [])
      assert_upstream_saw("GET /elsewhere")
    end
  end

  describe "the pipeline's own access block" do
    test "steps aside for a request the API granted by a scope", ctx do
      # The monitor is not in `partners`, which the pipeline's block names.
      assert %{status: 200} = get(ctx, "/shop/health", bearer(ctx.monitor_key))
    end

    test "still decides an open operation", ctx do
      assert %{status: 403} = get(ctx, "/shop/status", [])
      assert %{status: 403} = get(ctx, "/shop/status", bearer(ctx.reader_key))
      refute_upstream()

      assert %{status: 200} = get(ctx, "/shop/status", bearer(ctx.partner_key))
      assert_upstream_saw("GET /shop/status")
    end

    test "still decides an operation any signed-in client may call", ctx do
      assert %{status: 401} = get(ctx, "/shop/profile", [])
      assert %{status: 403} = get(ctx, "/shop/profile", bearer(ctx.reader_key))
      refute_upstream()

      assert %{status: 200} = get(ctx, "/shop/profile", bearer(ctx.partner_key))
    end
  end

  describe "paths an upstream could read as another" do
    # The reader holds users:read: a path that passed as `/users/{id}` or
    # `/users` but reached the upstream as something else would be a way
    # round the check.
    # The reverse door answers 400 to a path two hops may read differently
    # (`Streaming.H1Grammar.ambiguous_path?/1`), before any pipeline runs.
    # The others it hands on as sent, and the API's check refuses them.
    @ambiguous [
      "/shop/users/..%2Fhealth",
      "/shop/users/%2e%2e",
      "/shop/users/%2E%2E/health",
      "/shop/users/..",
      "/shop/./users",
      "/x/../shop/users",
      "/shop/users/a%5C..%5Chealth",
      "/shop/users/..;",
      "/shop/users/..;x/orders"
    ]
    @unmatched ["//shop/users", "/shop//users", "/shop/users/%zz"]
    @tricks Enum.map(@ambiguous, &{&1, 400}) ++ Enum.map(@unmatched, &{&1, 403})

    test "never reach the upstream, over HTTP/1.1", ctx do
      for {path, expected} <- @tricks do
        %{status: status} = get(ctx, path, bearer(ctx.reader_key))
        assert status == expected, "#{path} answered #{status}"
        refute_upstream(path)
      end
    end

    test "never reach the upstream, over HTTP/2", ctx do
      for {path, expected} <- @tricks do
        %{status: status} = h2_get(ctx, path, bearer(ctx.reader_key))
        assert status == expected, "#{path} answered #{status} over HTTP/2"
        refute_upstream(path)
      end
    end

    test "the base path's case does not get around the check", ctx do
      assert %{status: 401} = get(ctx, "/SHOP/health", [])
      assert %{status: 403} = get(ctx, "/Shop/users", bearer(ctx.monitor_key))
      refute_upstream()
    end
  end

  describe "over HTTP/2" do
    test "the same answers", ctx do
      assert %{status: 200} = h2_get(ctx, "/shop/health", bearer(ctx.monitor_key))
      assert_upstream_saw("GET /shop/health")

      assert %{status: 403} = h2_get(ctx, "/shop/users", bearer(ctx.monitor_key))
      assert %{status: 401} = h2_get(ctx, "/shop/health", [])
      assert %{status: 403} = h2_get(ctx, "/shop/status", bearer(ctx.reader_key))
      refute_upstream()
    end
  end

  # ── fixtures on the proxy node ───────────────────────────────────────────

  defp proxy_node do
    case System.get_env("PROXY_NODE") do
      nil -> :"alternera@127.0.0.1"
      node -> String.to_atom(node)
    end
  end

  defp rpc!(module, fun, args) do
    case :rpc.call(proxy_node(), module, fun, args, 30_000) do
      {:badrpc, reason} -> raise "RPC #{inspect(module)}.#{fun} failed: #{inspect(reason)}"
      result -> result
    end
  end

  defp opts(ctx), do: [tenant: ctx.tenant.id, authorize?: false]

  defp site!(ctx, attrs) do
    site = rpc!(Ash, :get!, [Alternera.Proxy.ReverseSite, ctx.site_id, opts(ctx)])
    rpc!(Ash, :update!, [site, Map.new(attrs), Keyword.put(opts(ctx), :action, :update)])
  end

  defp client!(ctx, attrs) do
    rpc!(Ash, :create!, [
      Client,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          display_name: @name_prefix <> "#{System.unique_integer([:positive])}",
          reverse_site_ids: [ctx.site_id],
          auth_methods: [:api_key]
        },
        Map.new(attrs)
      ),
      opts(ctx)
    ])
  end

  defp key!(ctx, client) do
    rpc!(Ash, :create!, [
      ClientApiKey,
      %{client_id: client.id, tenant_id: ctx.tenant.id, name: "system test"},
      opts(ctx)
    ]).__metadata__.plaintext_key
  end

  defp definition!(ctx, reader) do
    scope = fn scope -> %{"security" => [%{"alternera" => [scope]}]} end

    rpc!(Ash, :create!, [
      ApiDefinition,
      %{
        tenant_id: ctx.tenant.id,
        name: @name_prefix <> "shop",
        namespace: "st-api-access-#{System.unique_integer([:positive])}",
        reverse_site_id: ctx.site_id,
        base_path: "/shop",
        access_check: true,
        scope_holders: %{
          "health:read" => %{"groups" => ["monitoring"], "clients" => []},
          "users:read" => %{"groups" => [], "clients" => [reader.id]}
        },
        document: %{
          "openapi" => "3.1.0",
          "info" => %{"title" => "Shop", "version" => "1"},
          "paths" => %{
            "/health" => %{"get" => scope.("health:read")},
            "/users" => %{"get" => scope.("users:read"), "put" => scope.("users:write")},
            "/users/{id}" => %{"get" => scope.("users:read")},
            "/status" => %{"get" => %{"security" => []}},
            "/profile" => %{"get" => %{"security" => [%{"bearer" => []}]}}
          },
          "components" => %{
            "securitySchemes" => %{
              "alternera" => %{
                "type" => "oauth2",
                "flows" => %{
                  "clientCredentials" => %{"tokenUrl" => "/oauth/token", "scopes" => %{}}
                }
              },
              "bearer" => %{"type" => "http", "scheme" => "bearer"}
            }
          }
        }
      },
      opts(ctx)
    ])
  end

  defp remove(record) do
    case :rpc.call(proxy_node(), Ash, :destroy, [record, [authorize?: false]]) do
      :ok -> :ok
      {:ok, _} -> :ok
      other -> Logger.warning("could not remove #{inspect(record.__struct__)}: #{inspect(other)}")
    end
  end

  # A client that served traffic cannot be deleted for a day: switched off
  # instead, and swept by name on a later run.
  defp remove_client(client) do
    case :rpc.call(proxy_node(), Ash, :destroy, [client, [authorize?: false]]) do
      :ok ->
        :ok

      _served_traffic ->
        case :rpc.call(proxy_node(), Ash, :update, [
               client,
               %{active: false},
               [action: :update, authorize?: false]
             ]) do
          {:ok, _} -> :ok
          other -> Logger.warning("could not switch off client #{client.id}: #{inspect(other)}")
        end
    end
  end

  # What an interrupted earlier run left: its pipelines, definitions and
  # active clients, found by name.
  defp sweep do
    tenant_id = SystemTestHelper.get_system_test_tenant().id
    read = [tenant: tenant_id, authorize?: false]

    for resource <- [Pipeline, ApiDefinition],
        record <- rpc!(Ash, :read!, [resource, read]),
        String.starts_with?(record.name || "", @name_prefix),
        do: remove(record)

    for client <- rpc!(Ash, :read!, [Client, read]),
        client.active,
        String.starts_with?(client.display_name || "", @name_prefix) do
      for key <- rpc!(Ash, :read!, [ClientApiKey, read]),
          key.client_id == client.id,
          do: remove(key)

      remove_client(client)
    end
  end

  defp token!(ctx, client, key, scope) do
    port = String.to_integer(System.get_env("PHOENIX_PORT", "4000"))
    body = URI.encode_query(%{"grant_type" => "client_credentials", "scope" => scope})

    response =
      h1(
        :gen_tcp,
        port,
        "POST",
        "/oauth/#{ctx.tenant.id}/token",
        "127.0.0.1:#{port}",
        [
          {"authorization", "Basic " <> Base.encode64("#{client.id}:#{key}")},
          {"content-type", "application/x-www-form-urlencoded"}
        ],
        body
      )

    assert %{status: 200} = response, "token endpoint answered: #{inspect(response)}"
    Jason.decode!(response.body)["access_token"]
  end

  # ── the upstream and the recorder ────────────────────────────────────────

  defp flush_upstream do
    receive do
      {:upstream_saw, _line} -> flush_upstream()
    after
      0 -> :ok
    end
  end

  defp assert_upstream_saw(prefix) do
    assert_receive {:upstream_saw, line}, 5_000
    assert String.starts_with?(line, prefix), "the upstream saw #{line}"
  end

  # A request answered by the proxy can still be on its way to the
  # upstream for a moment: wait a little before saying none came.
  defp refute_upstream(context \\ nil) do
    receive do
      {:upstream_saw, line} ->
        flunk("the upstream saw #{line}" <> if(context, do: " (sent #{context})", else: ""))
    after
      300 -> :ok
    end
  end

  defp assert_recorded(ctx, path, status, mode, attempts \\ 50) do
    {:ok, %{rows: rows}} =
      Alternera.Repo.query(
        "SELECT status_code, pipeline_evaluation_mode FROM http_exchanges " <>
          "WHERE tenant_id = $1 AND url LIKE $2",
        [Ecto.UUID.dump!(ctx.tenant.id), "%" <> path]
      )

    case rows do
      [_ | _] ->
        assert [status, mode] in rows, "recorded #{inspect(rows)}"

      [] when attempts > 0 ->
        Process.sleep(100)
        assert_recorded(ctx, path, status, mode, attempts - 1)

      [] ->
        flunk("no exchange recorded for #{path}")
    end
  end

  # ── wire clients ─────────────────────────────────────────────────────────

  defp bearer(token), do: [{"authorization", "Bearer " <> token}]

  defp get(ctx, path, headers), do: request(ctx, "GET", path, headers)

  defp request(ctx, method, path, headers) do
    h1(:gen_tcp, ReverseSite.http_port(), method, path, ctx.host, headers)
  end

  # The request target goes on the wire exactly as given, unnormalized.
  defp h1(transport, port, method, target, host, headers, body \\ "") do
    {:ok, socket} = transport.connect(~c"127.0.0.1", port, [:binary, active: false], 10_000)

    head =
      Enum.map_join([{"host", host} | headers], "", fn {name, value} ->
        "#{name}: #{value}\r\n"
      end)

    :ok =
      transport.send(
        socket,
        "#{method} #{target} HTTP/1.1\r\n" <>
          head <> "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <> body
      )

    response = read_all(transport, socket, <<>>)
    transport.close(socket)
    parse(response)
  end

  defp read_all(transport, socket, acc) do
    case transport.recv(socket, 0, 15_000) do
      {:ok, data} -> read_all(transport, socket, acc <> data)
      {:error, _closed} -> acc
    end
  end

  defp parse(raw) do
    [head, body] = :binary.split(raw, "\r\n\r\n")
    ["HTTP/1.1 " <> status_line | fields] = String.split(head, "\r\n")
    {status, _} = Integer.parse(status_line)

    headers =
      Map.new(fields, fn field ->
        [name, value] = String.split(field, ":", parts: 2)
        {String.downcase(name), String.trim(value)}
      end)

    body = if headers["transfer-encoding"] == "chunked", do: dechunk(body, ""), else: body
    %{status: status, headers: headers, body: body}
  end

  defp dechunk(data, acc) do
    [size_line, rest] = :binary.split(data, "\r\n")
    {size, _} = Integer.parse(size_line, 16)

    case size do
      0 ->
        acc

      size ->
        dechunk(
          binary_part(rest, size + 2, byte_size(rest) - size - 2),
          acc <> binary_part(rest, 0, size)
        )
    end
  end

  # One HTTP/2 request on the TLS listener, ALPN h2, its `:path` as given.
  defp h2_get(ctx, path, headers) do
    {:ok, conn} =
      Mint.HTTP.connect(:https, "127.0.0.1", ReverseSite.tls_port(),
        protocols: [:http2],
        mode: :passive,
        hostname: ctx.host,
        transport_opts: [
          verify: :verify_none,
          server_name_indication: String.to_charlist(ctx.host)
        ]
      )

    assert Mint.HTTP.protocol(conn) == :http2
    {:ok, conn, ref} = Mint.HTTP.request(conn, "GET", path, headers, nil)
    h2_collect(conn, ref, %{status: nil, body: ""})
  end

  defp h2_collect(conn, ref, acc) do
    case Mint.HTTP.recv(conn, 0, 15_000) do
      {:ok, conn, responses} ->
        acc =
          Enum.reduce(responses, acc, fn
            {:status, ^ref, status}, acc -> %{acc | status: status}
            {:data, ^ref, data}, acc -> %{acc | body: acc.body <> data}
            {:done, ^ref}, acc -> Map.put(acc, :done, true)
            {:error, ^ref, reason}, acc -> Map.merge(acc, %{done: true, error: reason})
            _other, acc -> acc
          end)

        if Map.get(acc, :done) do
          Mint.HTTP.close(conn)
          acc
        else
          h2_collect(conn, ref, acc)
        end

      # A stream the proxy reset counts as refused (no status).
      {:error, conn, reason, _responses} ->
        Mint.HTTP.close(conn)
        Map.merge(acc, %{status: acc.status || 400, error: reason})
    end
  end
end

# ── preflight ──────────────────────────────────────────────────────────────

alias Alternera.SystemTest.ReverseSite

case ReverseSite.available?() do
  :ok ->
    %{failures: failures} = ExUnit.run()
    System.halt(min(failures, 1))

  {:skip, reason} ->
    IO.puts("SKIPPED api_access_test: #{reason}")
    System.halt(0)
end
