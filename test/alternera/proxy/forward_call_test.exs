defmodule Alternera.Proxy.ForwardCallTest do
  @moduledoc """
  FR-045b: a Request step's call (`Proxy.ForwardCall`) and a client of the
  forward port, as the same proxy user, get the same forward side: the same
  pipelines matched on host and proxy user, the same headers at the
  upstream, the same recorded fields and the same refusals. The call keeps
  the error type where the client gets a status (FR-055).

  async: false — starts the forward listener (its bound port is global), the
  rows are written by the application's recorder in shared sandbox mode, and
  one case empties the VM-wide SSRF allowlist.
  """
  use ExUnit.Case, async: false

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.SecureIngressTestHelpers
  import Alternera.TenantVarFixtures
  import Alternera.TestHelpers

  alias Alternera.Accounts.ProxyUser
  alias Alternera.Pipelines
  alias Alternera.Pipelines.SecretParts
  alias Alternera.Pipelines.WireSecrets
  alias Alternera.Plugin.Body
  alias Alternera.Proxy.CallerAssertion
  alias Alternera.Proxy.ForwardCall
  alias Alternera.Proxy.HeldBytesBudget
  alias Alternera.Proxy.InternalHttpClient
  alias Alternera.Proxy.ReplayExecutor
  alias Alternera.Settings.Defaults
  alias Alternera.TrafficRepo

  @moduletag timeout: 60_000

  setup do
    checkout_proxy_repos!()
    tenant = create_tenant(%{body_transformations_enabled: false})

    user =
      create_proxy_user(tenant, %{
        auth_methods: [:password],
        auth_match: :any,
        pipelines_may_act_as: true
      })

    %{port: port} = start_forward_proxy!()
    upstream = start_upstream()

    %{
      tenant: tenant,
      user: user,
      port: port,
      upstream: upstream,
      auth: basic_auth_header(user.username, user.__metadata__[:plaintext_password])
    }
  end

  ## ── the two paths ─────────────────────────────────────────────────────

  # A client of the forward port, authenticated as the user.
  defp through_port(ctx, path, headers \\ []) do
    sock = tcp_connect!(ctx.port)
    url = "http://127.0.0.1:#{ctx.upstream.port}#{path}"

    head =
      ["GET #{url} HTTP/1.1", "Host: 127.0.0.1:#{ctx.upstream.port}", ctx.auth] ++
        Enum.map(headers, fn {k, v} -> "#{k}: #{v}" end) ++ ["Connection: close"]

    :ok = :gen_tcp.send(sock, Enum.join(head, "\r\n") <> "\r\n\r\n")
    response = recv_until_closed(sock, <<>>)
    :gen_tcp.close(sock)
    [status_line | _] = String.split(response, "\r\n")
    [_, status | _] = String.split(status_line, " ")
    {String.to_integer(status), response}
  end

  defp via_call(ctx, path, overrides \\ %{}) do
    call =
      Map.merge(
        %{
          method: "GET",
          url: "http://127.0.0.1:#{ctx.upstream.port}#{path}",
          headers: [],
          tenant_id: ctx.tenant.id,
          proxy_user_id: ctx.user.id,
          parent_exchange_id: Uniq.UUID.uuid7(),
          depth: 1,
          timeout_ms: 5_000
        },
        overrides
      )

    {ForwardCall.request(call), call}
  end

  # A call that ends at its deadline. The forward side's own deadline is a
  # fixed `@handler_reserve_ms` before the call's (a tenth of it otherwise,
  # `ForwardCall.handler_deadline/2`), so its answer has more room to arrive
  # than the forward side had to get there (200 ms), under load too.
  @deadline_call_ms 500
  @handler_reserve_ms 300

  defp deadline_call(ctx, path, overrides \\ %{}) do
    Alternera.ScopedEnv.put_test_override(:forward_call_handler_reserve_ms, @handler_reserve_ms)
    via_call(ctx, path, Map.put(overrides, :timeout_ms, @deadline_call_ms))
  end

  defp recv_until_closed(sock, acc) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} -> recv_until_closed(sock, acc <> bytes)
      {:error, _reason} -> acc
    end
  end

  ## ── fixtures ──────────────────────────────────────────────────────────

  # An upstream that answers every request 200 and reports the request it
  # got, and each connection it accepts (`:upstream_accept`, sent before the
  # connection is served). `/slow` never answers; `/status/<n>` answers n.
  defp start_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()
    pid = spawn_link(fn -> accept_loop(listener, parent) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    %{port: port}
  end

  defp accept_loop(listener, parent) do
    case :gen_tcp.accept(listener, 30_000) do
      {:ok, sock} ->
        send(parent, :upstream_accept)
        spawn(fn -> serve_upstream(sock, parent) end)
        accept_loop(listener, parent)

      {:error, _} ->
        :ok
    end
  end

  defp serve_upstream(sock, parent) do
    request = sock |> read_head(<<>>) |> read_declared_body(sock)
    send(parent, {:upstream_request, request})
    [line | _] = String.split(request, "\r\n")

    cond do
      line =~ " /slow " ->
        # Never answers, and never closes either while the test runs: a
        # fixed sleep ended in a close, which the forwarder answered with a
        # 502, finishing the call under a test that still expected it open.
        ref = Process.monitor(parent)

        receive do
          {:DOWN, ^ref, :process, ^parent, _reason} -> :ok
        end

      # The entity's length, no body: a HEAD's answer, and a 304's.
      line =~ " /head-only " ->
        :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n")

      line =~ " /two-lengths " ->
        :gen_tcp.send(
          sock,
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 5\r\n\r\nhello"
        )

      line =~ " /big " ->
        body = String.duplicate("b", 200_000)
        :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\nContent-Length: 200000\r\n\r\n" <> body)

      line =~ " /big-chunked " ->
        chunk = String.duplicate("c", 50_000)
        framed = String.duplicate("C350\r\n" <> chunk <> "\r\n", 4) <> "0\r\n\r\n"
        :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" <> framed)

      line =~ " /chunked " ->
        :gen_tcp.send(
          sock,
          "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"
        )

      line =~ " /not-modified " ->
        :gen_tcp.send(sock, "HTTP/1.1 304 Not Modified\r\nContent-Length: 5\r\n\r\n")

      match = Regex.run(~r{ /status/(\d+) }, line) ->
        [_, status] = match
        :gen_tcp.send(sock, "HTTP/1.1 #{status} X\r\nContent-Length: 3\r\n\r\nnay")

      true ->
        :gen_tcp.send(
          sock,
          "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\nhello"
        )
    end

    :gen_tcp.close(sock)
  end

  defp read_head(sock, acc) do
    if String.contains?(acc, "\r\n\r\n") do
      acc
    else
      case :gen_tcp.recv(sock, 0, 5_000) do
        {:ok, bytes} -> read_head(sock, acc <> bytes)
        _ -> acc
      end
    end
  end

  # The body bytes the head declares, after the head: by its
  # Content-Length, or a chunked body up to its last chunk.
  defp read_declared_body(request, sock) do
    [head, body] = :binary.split(request, "\r\n\r\n")

    if head =~ ~r/transfer-encoding:\s*chunked/i,
      do: read_chunked_body(request, sock),
      else: read_length_body(request, sock, head, body)
  end

  defp read_chunked_body(request, sock) do
    if String.ends_with?(request, "\r\n0\r\n\r\n") do
      request
    else
      case :gen_tcp.recv(sock, 0, 5_000) do
        {:ok, more} -> read_chunked_body(request <> more, sock)
        _ -> request
      end
    end
  end

  defp read_length_body(request, sock, head, body) do
    declared =
      case Regex.run(~r/content-length:\s*(\d+)/i, head) do
        [_, n] -> String.to_integer(n)
        nil -> 0
      end

    if byte_size(body) >= declared do
      request
    else
      case :gen_tcp.recv(sock, declared - byte_size(body), 5_000) do
        {:ok, more} -> request <> more
        _ -> request
      end
    end
  end

  # The upstream accepted exactly `count` connections so far. One process
  # accepts them in turn and reports each before serving it, so once a call
  # it answered has returned, every earlier accept is in the mailbox too:
  # no wait is needed to know that a call before it never connected.
  defp assert_upstream_connections(count) do
    for _ <- 1..count//1, do: assert_received(:upstream_accept)
    refute_received :upstream_accept
  end

  # A call the upstream answers, after a call that must not have reached
  # it: the upstream then holds this connection alone.
  defp assert_upstream_untouched(ctx) do
    assert {{:ok, %{status: 200}}, _} = via_call(ctx, "/after")
    assert next_upstream_request() =~ "get /after http/1.1"
    assert_upstream_connections(1)
  end

  defp next_upstream_request do
    receive do
      {:upstream_request, request} -> String.downcase(request)
    after
      5_000 -> flunk("the upstream got no request")
    end
  end

  # A forward-side pipeline matched on the upstream's host and the proxy
  # user, as the one that adds a service's credentials (FR-047).
  defp credentials_pipeline(ctx, on_receive) do
    insert_pipeline(%{
      tenant_id: ctx.tenant.id,
      name: "credentials #{System.unique_integer([:positive])}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: [%{"type" => "proxy_user", "value" => ctx.user.id}],
      on_receive: on_receive
    })

    Pipelines.Engine.clear_cache(ctx.tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(ctx.tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(ctx.tenant.id)
  end

  # A step that changes nothing and cannot stream (`Runner.plan_body/4`),
  # and one that appends and streams.
  @holds %{
    "type" => "body",
    "action" => "regex_replace",
    "pattern" => "(?!)",
    "replacement" => ""
  }
  @append %{"type" => "body", "action" => "append", "value" => "!"}

  # A forward-side pipeline matched on the call with request body steps.
  defp body_step_pipeline(ctx, steps, extra \\ %{}) do
    %{
      tenant_id: ctx.tenant.id,
      name: "body steps #{System.unique_integer([:positive])}",
      host_pattern: "127.0.0.1",
      enabled: true,
      priority: 10,
      continue: true,
      conditions: [%{"type" => "proxy_user", "value" => ctx.user.id}],
      request_transformations: steps
    }
    |> Map.merge(extra)
    |> insert_pipeline()

    Pipelines.Engine.clear_cache(ctx.tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(ctx.tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(ctx.tenant.id)
  end

  defp body_transformations_on(ctx) do
    tenant =
      ctx.tenant
      |> Ash.Changeset.for_update(:update, %{body_transformations_enabled: true},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
  end

  # A POST call with its caller's token whose body is among the parts it
  # names as carrying references, and one whose body is not.
  defp marked(body, token),
    do: %{method: "POST", body: body, secret_token: token, secrets: [:request_body]}

  defp unmarked(body, token),
    do: %{method: "POST", body: body, secret_token: token, secrets: [:request_headers]}

  defp upstream_request_parts do
    assert_receive {:upstream_request, request}, 5_000
    [head, body] = :binary.split(request, "\r\n\r\n")
    {head, body}
  end

  defp upstream_body, do: elem(upstream_request_parts(), 1)

  defp dechunk(framed) do
    case :binary.split(framed, "\r\n") do
      ["0", _] ->
        <<>>

      [size, rest] ->
        n = String.to_integer(size, 16)
        <<chunk::binary-size(^n), "\r\n", rest::binary>> = rest
        chunk <> dechunk(rest)
    end
  end

  defp set_header(name, value) do
    %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{name => value}}]}
    }
  end

  defp row(tenant_id, url_suffix, attempts \\ 150) do
    result =
      TrafficRepo.query(
        "SELECT id, url, status_code, direction, proxy_user_id, " <>
          "cardinality(applied_pipeline_ids) > 0, " <>
          "answered_by, auth_method, parent_exchange_id " <>
          "FROM http_exchanges WHERE tenant_id = $1 AND url LIKE $2 " <>
          "ORDER BY requested_at",
        [Ecto.UUID.dump!(tenant_id), "%" <> url_suffix]
      )

    case result do
      {:ok, %{rows: [_ | _] = rows}} ->
        Enum.map(rows, fn [id, url, status, direction, user, applied, answered, auth, parent] ->
          %{
            id: Ecto.UUID.load!(id),
            url: url,
            status: status,
            direction: direction,
            proxy_user_id: user && Ecto.UUID.load!(user),
            pipelines_applied: applied,
            answered_by: answered,
            auth_method: auth,
            parent_exchange_id: parent && Ecto.UUID.load!(parent)
          }
        end)

      _ when attempts > 0 ->
        Process.sleep(20)
        row(tenant_id, url_suffix, attempts - 1)

      other ->
        flunk("no recorded exchange for #{url_suffix}: #{inspect(other)}")
    end
  end

  # The fields the two paths must record alike.
  defp parity_fields(row),
    do: Map.take(row, [:direction, :proxy_user_id, :pipelines_applied, :answered_by, :status])

  ## ── parity ────────────────────────────────────────────────────────────

  test "the same forward-side pipeline adds the same credentials, recorded alike", ctx do
    credentials_pipeline(ctx, [set_header("X-Api-Key", "secret-1")])

    assert {200, _} = through_port(ctx, "/port")
    assert next_upstream_request() =~ "x-api-key: secret-1"

    assert {{:ok, response}, call} = via_call(ctx, "/call")
    assert response.status == 200
    assert response.body == "hello"

    assert {"content-type", "text/plain"} in Enum.map(response.headers, fn {k, v} ->
             {String.downcase(k), v}
           end)

    upstream = next_upstream_request()
    assert upstream =~ "x-api-key: secret-1"
    # The call's own framing reached the upstream; the depth header did not
    # (the forward door strips it, FR-056).
    refute upstream =~ ForwardCall.depth_header()

    [port_row] = row(ctx.tenant.id, "/port")
    [call_row] = row(ctx.tenant.id, "/call")

    assert parity_fields(port_row) == parity_fields(call_row)
    assert call_row.proxy_user_id == ctx.user.id
    assert call_row.pipelines_applied
    assert call_row.auth_method == "pipeline"
    assert call_row.id == response.exchange_id
    assert call_row.parent_exchange_id == call.parent_exchange_id
    assert port_row.parent_exchange_id == nil
  end

  ## ── the caller the call is made for ───────────────────────────────────

  test "an Assert caller step on the forward side names the original caller, the user in act",
       ctx do
    on_exit(&CallerAssertion.clear/0)

    credentials_pipeline(ctx, [
      set_header("X-Caller", "${caller.id}|${caller.method}"),
      %{"plugin" => "assert_caller", "settings" => %{"audience" => "orders-service"}}
    ])

    caller = %{
      method: :jwt,
      proxy_user_id: nil,
      display_name: "svc-7",
      subject: "svc-7",
      token_iss: "https://login.example.com/",
      scopes: ["orders:read"],
      trusted_issuer_id: "not carried"
    }

    on_behalf_of = CallerAssertion.on_behalf_of(caller)
    refute Map.has_key?(on_behalf_of, :trusted_issuer_id)

    assert {{:ok, %{status: 200}}, _call} =
             via_call(ctx, "/for-a-caller", %{on_behalf_of: on_behalf_of})

    upstream =
      receive do
        {:upstream_request, request} -> request
      after
        5_000 -> flunk("the upstream got no request")
      end

    # The forward side's pipelines see the proxy user the call is made as.
    assert String.downcase(upstream) =~ "x-caller: #{ctx.user.id}|pipeline"

    [_, assertion] = Regex.run(~r/alternera-caller: ([^\r\n]+)/i, upstream)
    {:ok, %{"keys" => [key]}} = CallerAssertion.key_set(ctx.tenant.id)

    assert {true, %JOSE.JWT{fields: claims}, _} =
             JOSE.JWT.verify_strict(JOSE.JWK.from_map(key), ["ES256"], assertion)

    assert claims["sub"] == "svc-7"
    assert claims["auth_method"] == "jwt"
    assert claims["token_iss"] == "https://login.example.com/"
    assert claims["scope"] == "orders:read"
    assert claims["act"] == %{"sub" => ctx.user.id}
  end

  ## ── the trace (spec 054) ──────────────────────────────────────────────

  defp trace_row(tenant_id, url_suffix, attempts \\ 150) do
    case TrafficRepo.query(
           "SELECT trace_id, parent_exchange_id FROM http_exchanges " <>
             "WHERE tenant_id = $1 AND url LIKE $2",
           [Ecto.UUID.dump!(tenant_id), "%" <> url_suffix]
         ) do
      {:ok, %{rows: [[trace_id, parent]]}} ->
        %{
          trace_id: trace_id && Ecto.UUID.load!(trace_id),
          parent_exchange_id: parent && Ecto.UUID.load!(parent)
        }

      _ when attempts > 0 ->
        Process.sleep(20)
        trace_row(tenant_id, url_suffix, attempts - 1)

      other ->
        flunk("no recorded exchange for #{url_suffix}: #{inspect(other)}")
    end
  end

  test "a call records the trace it was given, beside its parent", ctx do
    trace_id = Uniq.UUID.uuid7()

    assert {{:ok, %{status: 200}}, call} = via_call(ctx, "/traced-call", %{trace_id: trace_id})
    _ = next_upstream_request()

    assert trace_row(ctx.tenant.id, "/traced-call") == %{
             trace_id: trace_id,
             parent_exchange_id: call.parent_exchange_id
           }
  end

  test "the given trace wins over a traceparent in the call's own headers", ctx do
    trace_id = Uniq.UUID.uuid7()
    other = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"

    assert {{:ok, %{status: 200}}, _call} =
             via_call(ctx, "/traced-own-header", %{
               trace_id: trace_id,
               headers: [{"traceparent", other}]
             })

    # The step's header is sent as written; only the recorded trace is the
    # inherited one.
    assert next_upstream_request() =~ "traceparent: " <> other
    assert trace_row(ctx.tenant.id, "/traced-own-header").trace_id == trace_id
  end

  ## ── sending traceparent (spec 054 FR-011) ─────────────────────────────

  defp header_lines(request, name) do
    request
    |> String.split("\r\n")
    |> Enum.filter(&String.starts_with?(String.downcase(&1), name <> ":"))
  end

  test "off: the call carries no traceparent the step did not write", ctx do
    assert {{:ok, %{status: 200}}, _call} =
             via_call(ctx, "/tp-off", %{trace_id: Uniq.UUID.uuid7()})

    assert header_lines(next_upstream_request(), "traceparent") == []
  end

  test "on: one traceparent naming the trace and the call's own row", ctx do
    trace_id = Uniq.UUID.uuid7()

    assert {{:ok, %{status: 200, exchange_id: exchange_id}}, _call} =
             via_call(ctx, "/tp-on", %{trace_id: trace_id, send_traceparent?: true})

    hex = String.replace(trace_id, "-", "")
    parent = exchange_id |> String.replace("-", "") |> binary_part(16, 16)

    upstream = next_upstream_request()
    assert header_lines(upstream, "traceparent") == ["traceparent: 00-#{hex}-#{parent}-01"]
    assert header_lines(upstream, "tracestate") == []
  end

  test "on, adopted trace: its flags and tracestate travel unchanged", ctx do
    assert {{:ok, %{status: 200}}, _call} =
             via_call(ctx, "/tp-adopted", %{
               trace_id: "4bf92f35-77b3-4da6-a3ce-929d0e0e4736",
               trace_flags: 0,
               tracestate: "vendor=abc,other=1",
               send_traceparent?: true
             })

    upstream = next_upstream_request()

    assert [<<"traceparent: 00-4bf92f3577b34da6a3ce929d0e0e4736-", _parent::binary-16, "-00">>] =
             header_lines(upstream, "traceparent")

    assert header_lines(upstream, "tracestate") == ["tracestate: vendor=abc,other=1"]
  end

  test "on: a traceparent the step wrote is replaced, not sent twice", ctx do
    trace_id = Uniq.UUID.uuid7()

    assert {{:ok, %{status: 200}}, _call} =
             via_call(ctx, "/tp-replaced", %{
               trace_id: trace_id,
               send_traceparent?: true,
               headers: [
                 {"TraceParent", "00-11111111111111111111111111111111-2222222222222222-01"},
                 {"TraceState", "mine=1"}
               ]
             })

    upstream = next_upstream_request()
    assert [line] = header_lines(upstream, "traceparent")
    assert line =~ String.replace(trace_id, "-", "")
    assert header_lines(upstream, "tracestate") == []
  end

  test "off: a traceparent the step wrote goes as written", ctx do
    written = "00-11111111111111111111111111111111-2222222222222222-01"

    assert {{:ok, %{status: 200}}, _call} =
             via_call(ctx, "/tp-written", %{
               trace_id: Uniq.UUID.uuid7(),
               headers: [{"TraceParent", written}]
             })

    # `next_upstream_request/0` lowercases the request it hands back.
    assert header_lines(next_upstream_request(), "traceparent") == ["traceparent: " <> written]
  end

  test "an internal request through the proxy records the trace its sender gave", ctx do
    trace_id = Uniq.UUID.uuid7()
    url = "http://127.0.0.1:#{ctx.upstream.port}"

    assert {:ok, %{status: 200}} =
             InternalHttpClient.request("GET", url <> "/internal-traced", [], nil,
               tenant_id: ctx.tenant.id,
               trace_id: trace_id
             )

    assert {:ok, %{status: 200}} =
             InternalHttpClient.request("GET", url <> "/internal-untraced", [], nil,
               tenant_id: ctx.tenant.id
             )

    _ = next_upstream_request()
    _ = next_upstream_request()

    assert trace_row(ctx.tenant.id, "/internal-traced").trace_id == trace_id
    assert trace_row(ctx.tenant.id, "/internal-untraced").trace_id == nil
  end

  test "a replay through the proxy records the trace it was given", ctx do
    trace_id = Uniq.UUID.uuid7()

    assert {:ok, %{status: 200}} =
             ReplayExecutor.replay(%{
               mode: :proxy,
               method: "GET",
               url: "http://127.0.0.1:#{ctx.upstream.port}/replay-traced",
               headers: [],
               body: nil,
               tenant_id: ctx.tenant.id,
               trace_id: trace_id
             })

    _ = next_upstream_request()
    assert trace_row(ctx.tenant.id, "/replay-traced").trace_id == trace_id
  end

  # Two forward-side pipelines, each with a Request step: the client's
  # request to /chain-client makes a call to /chain-hop1, whose own pipeline
  # makes a call to /chain-hop2.
  defp chain_pipelines(ctx, tag) do
    for {from, to} <- [{"/#{tag}-client", "/#{tag}-hop1"}, {"/#{tag}-hop1", "/#{tag}-hop2"}] do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "chain #{from}",
        host_pattern: "127.0.0.1",
        enabled: true,
        priority: 10,
        continue: true,
        conditions: [%{"type" => "path", "pattern" => from, "operator" => "matches"}],
        on_receive: [
          %{
            "plugin" => "request",
            "id" => "hop",
            "settings" => %{
              "method" => "GET",
              "url" => "http://127.0.0.1:#{ctx.upstream.port}#{to}",
              "target" => %{"in" => "vars", "name" => "hop"},
              "proxy_user_id" => ctx.user.id
            }
          }
        ]
      })
    end

    Pipelines.Engine.clear_cache(ctx.tenant.id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(ctx.tenant.id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(ctx.tenant.id)
  end

  # The chain's three rows by path suffix: %{suffix => %{id, trace_id, parent}}.
  defp chain_rows(tenant_id, tag, attempts \\ 250) do
    {:ok, %{rows: rows}} =
      TrafficRepo.query(
        "SELECT url, id, trace_id, parent_exchange_id FROM http_exchanges " <>
          "WHERE tenant_id = $1 AND url LIKE $2",
        [Ecto.UUID.dump!(tenant_id), "%/#{tag}-%"]
      )

    load = fn
      nil -> nil
      uuid -> Ecto.UUID.load!(uuid)
    end

    if length(rows) == 3 or attempts == 0 do
      Map.new(rows, fn [url, id, trace_id, parent] ->
        {url |> String.split("/") |> List.last(),
         %{id: load.(id), trace_id: load.(trace_id), parent: load.(parent)}}
      end)
    else
      Process.sleep(20)
      chain_rows(tenant_id, tag, attempts - 1)
    end
  end

  test "every call of a chain, at any depth, is in the client exchange's trace", ctx do
    chain_pipelines(ctx, "chain")

    assert {200, _} = through_port(ctx, "/chain-client")

    rows = chain_rows(ctx.tenant.id, "chain")
    client = rows["chain-client"]
    hop1 = rows["chain-hop1"]
    hop2 = rows["chain-hop2"]

    # The client exchange's own id is the trace: nothing stored for it.
    assert client.trace_id == nil
    assert hop1 == %{id: hop1.id, trace_id: client.id, parent: client.id}
    assert hop2 == %{id: hop2.id, trace_id: client.id, parent: hop1.id}
  end

  test "a client's traceparent is the trace of every call it causes", ctx do
    chain_pipelines(ctx, "adopted")
    trace_uuid = "4bf92f35-77b3-4da6-a3ce-929d0e0e4736"

    assert {200, _} =
             through_port(ctx, "/adopted-client", [
               {"traceparent", "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"}
             ])

    rows = chain_rows(ctx.tenant.id, "adopted")

    assert Enum.map(["adopted-client", "adopted-hop1", "adopted-hop2"], &rows[&1].trace_id) ==
             [trace_uuid, trace_uuid, trace_uuid]

    assert rows["adopted-hop2"].parent == rows["adopted-hop1"].id
  end

  test "with the tenant's setting on, a Request step's call sends the client exchange's trace",
       ctx do
    set_tenant!(ctx.tenant, %{pipeline_calls_send_traceparent: true})
    chain_pipelines(ctx, "sent")

    assert {200, _} = through_port(ctx, "/sent-client")

    rows = chain_rows(ctx.tenant.id, "sent")
    hex = String.replace(rows["sent-client"].id, "-", "")
    hop1_parent = rows["sent-hop1"].id |> String.replace("-", "") |> binary_part(16, 16)

    requests = for _ <- 1..3, do: next_upstream_request()
    hop1 = Enum.find(requests, &(&1 =~ "/sent-hop1 "))
    client = Enum.find(requests, &(&1 =~ "/sent-client "))

    assert header_lines(hop1, "traceparent") == ["traceparent: 00-#{hex}-#{hop1_parent}-01"]
    # The client's own forwarded request is never given one.
    assert header_lines(client, "traceparent") == []
  end

  test "a call's secret references are resolved at its upstream write, recorded as written",
       ctx do
    create_variable(ctx.tenant.id, "TOKEN", "s3cr3t-value", secret: true)
    token = WireSecrets.new_token()
    ref = WireSecrets.stamp("TOKEN", token)

    # The step sends the references stamped with its exchange's token: in
    # the URL percent-encoded, as a query value is; in a header and the body
    # as written. `X-Echo` carries one without the token, as a step copying
    # the client's text would.
    {{:ok, %{status: 200}}, _call} =
      via_call(ctx, "/secret?key=%7B%7Bsecret.TOKEN.#{token}%7D%7D", %{
        method: "POST",
        headers: [
          {"X-Api-Key", "k=#{ref}"},
          {"X-Echo", "{{secret.TOKEN}}"},
          {"Content-Type", "application/json"}
        ],
        body: ~s({"token":"#{ref}"}),
        secret_token: token
      })

    assert_receive {:upstream_request, upstream}, 5_000
    assert upstream =~ "key=s3cr3t-value"
    assert upstream =~ "k=s3cr3t-value"
    assert upstream =~ ~s("token":"s3cr3t-value")
    assert upstream =~ ~r/x-echo: \{\{secret\.TOKEN\}\}/i
    refute upstream =~ token

    row = await_secret_row(ctx.tenant.id)
    encoded = Jason.encode!(row)
    refute encoded =~ "s3cr3t"
    refute encoded =~ token
    assert URI.decode_www_form(row.url) =~ "key={{secret.TOKEN}}"
    assert row.query["key"] == "{{secret.TOKEN}}"
    assert row.body == ~s({"token":"{{secret.TOKEN}}"})

    assert Enum.any?(row.headers, fn {name, value} ->
             String.downcase(name) == "x-api-key" and value == "k={{secret.TOKEN}}"
           end)
  end

  test "a call without its parent's token sends the references as written", ctx do
    create_variable(ctx.tenant.id, "TOKEN", "s3cr3t-value", secret: true)
    ref = WireSecrets.stamp("TOKEN", WireSecrets.new_token())

    {{:ok, %{status: 200}}, _call} =
      via_call(ctx, "/secret", %{headers: [{"X-Api-Key", ref}]})

    assert_receive {:upstream_request, upstream}, 5_000
    refute upstream =~ "s3cr3t-value"
    assert upstream =~ "secret.TOKEN"
  end

  defp await_secret_row(tenant_id, attempts \\ 250) do
    result =
      TrafficRepo.query(
        "SELECT url, request_headers, query_params, request_text_body FROM http_exchanges " <>
          "WHERE tenant_id = $1 AND parent_exchange_id IS NOT NULL LIMIT 1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    case result do
      {:ok, %{rows: [[url, headers, query, body]]}} ->
        %{url: url, headers: headers, query: query, body: body}

      _ when attempts > 0 ->
        Process.sleep(20)
        await_secret_row(tenant_id, attempts - 1)

      other ->
        flunk("no recorded call: #{inspect(other)}")
    end
  end

  test "a forward-side Respond answers both, without the upstream", ctx do
    credentials_pipeline(ctx, [
      %{"plugin" => "respond", "settings" => %{"status" => 201, "body" => "local"}}
    ])

    assert {201, wire} = through_port(ctx, "/port-respond")
    assert wire =~ "local"

    assert {{:ok, %{status: 201, body: "local"}}, _} = via_call(ctx, "/call-respond")
    refute_received {:upstream_request, _}

    [port_row] = row(ctx.tenant.id, "/port-respond")
    [call_row] = row(ctx.tenant.id, "/call-respond")
    assert parity_fields(port_row) == parity_fields(call_row)
    assert call_row.answered_by == "pipeline"
  end

  test "a failing forward-side step fails both; the call keeps the type", ctx do
    credentials_pipeline(ctx, [
      %{"plugin" => "fail", "settings" => %{"type" => "no_key", "message" => "no key"}}
    ])

    assert {500, _} = through_port(ctx, "/port-fail")

    assert {{:error, "forward_pipeline_failed", message, %{exchange_id: _}}, _} =
             via_call(ctx, "/call-fail")

    assert message =~ "no_key"
    refute_received {:upstream_request, _}

    [port_row] = row(ctx.tenant.id, "/port-fail")
    [call_row] = row(ctx.tenant.id, "/call-fail")
    assert parity_fields(port_row) == parity_fields(call_row)
  end

  test "a forward-side step that would outlast the call fails there, recorded, " <>
         "and the call names its exchange",
       ctx do
    credentials_pipeline(ctx, [
      %{
        "id" => "spin",
        "plugin" => "script",
        "settings" => %{
          "source" => "local i = 0\nwhile true do i = i + 1 end\nreturn i",
          "target" => %{"in" => "vars", "name" => "n"}
        }
      }
    ])

    started = System.monotonic_time(:millisecond)

    assert {{:error, "forward_pipeline_failed", _message, %{exchange_id: exchange_id}}, _} =
             deadline_call(ctx, "/call-spin")

    # The forward side's step stopped at its deadline, before the call's own.
    assert System.monotonic_time(:millisecond) - started < @deadline_call_ms
    refute_received {:upstream_request, _}

    [call_row] = row(ctx.tenant.id, "/call-spin")
    assert call_row.id == exchange_id

    [success, error_message, summary] = await_execution(exchange_id)
    refute success
    assert error_message =~ "spin"

    assert [%{"id" => "spin", "outcome" => "failed", "error_type" => "deadline"}] =
             summary["steps"]
  end

  defp await_execution(exchange_id, attempts \\ 150) do
    result =
      Alternera.Repo.query(
        "SELECT success, error_message, summary FROM pipeline_executions WHERE exchange_id = $1",
        [Ecto.UUID.dump!(exchange_id)]
      )

    case result do
      {:ok, %{rows: [row]}} ->
        row

      _ when attempts > 0 ->
        Process.sleep(20)
        await_execution(exchange_id, attempts - 1)

      other ->
        flunk("no pipeline execution recorded: #{inspect(other)}")
    end
  end

  test "the SSRF guard refuses both; the call fails blocked", ctx do
    without_ssrf_allowlist(fn ->
      assert {502, _} = through_port(ctx, "/port-ssrf")
      assert {{:error, "blocked", _, %{exchange_id: _}}, _} = via_call(ctx, "/call-ssrf")
    end)

    refute_received {:upstream_request, _}
    [port_row] = row(ctx.tenant.id, "/port-ssrf")
    [call_row] = row(ctx.tenant.id, "/call-ssrf")
    assert parity_fields(port_row) == parity_fields(call_row)
  end

  test "a non-success status is a response, not an error: the step decides", ctx do
    assert {{:ok, %{status: 503, body: "nay"}}, _} = via_call(ctx, "/status/503")
  end

  test "a HEAD and a 304 have no body whatever their content-length says", ctx do
    assert {{:ok, %{status: 200, body: ""}}, _} =
             via_call(ctx, "/head-only", %{method: "HEAD"})

    assert {{:ok, %{status: 304, body: ""}}, _} = via_call(ctx, "/not-modified")
  end

  test "a chunked response is read whole", ctx do
    assert {{:ok, %{status: 200, body: "hello"}}, _} = via_call(ctx, "/chunked")
  end

  describe "a response over the spool threshold" do
    import Alternera.BodySpoolHelpers

    setup ctx do
      tenant =
        ctx.tenant
        |> Ash.Changeset.for_update(:update, %{spool_threshold_bytes: 65_536}, authorize?: false)
        |> Ash.update!(authorize?: false)

      Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
      spool_storage()
    end

    test "comes back spooled, its raw read gone", ctx do
      assert {{:ok, %{status: 200, body: {:file, path, 200_000} = body}}, _} =
               via_call(ctx, "/big")

      assert File.read!(path) == String.duplicate("b", 200_000)
      assert path =~ "-held-call"
      Body.release(body)
      assert_no_held_files(ctx.scratch)
    end

    test "a chunked one is decoded into the spool", ctx do
      assert {{:ok, %{body: {:file, path, 200_000} = body}}, _} = via_call(ctx, "/big-chunked")
      assert File.read!(path) == String.duplicate("c", 200_000)
      Body.release(body)
      assert_no_held_files(ctx.scratch)
    end

    test "one over the cap the caller passes fails connection, nothing left", ctx do
      call = %{
        method: "GET",
        url: "http://127.0.0.1:#{ctx.upstream.port}/big",
        headers: [],
        tenant_id: ctx.tenant.id,
        proxy_user_id: ctx.user.id,
        parent_exchange_id: Uniq.UUID.uuid7(),
        depth: 1,
        timeout_ms: 5_000
      }

      assert {:error, "response_too_large", message, %{exchange_id: _}} =
               ForwardCall.request(call, cap: 100_000)

      assert message =~ "larger than 100000"
      assert_no_held_files(ctx.scratch)
    end

    test "a small response is still a binary", ctx do
      assert {{:ok, %{body: "hello"}}, _} = via_call(ctx, "/")
    end

    test "an unlimited cap reads the whole response", ctx do
      call = %{
        method: "GET",
        url: "http://127.0.0.1:#{ctx.upstream.port}/big-chunked",
        headers: [],
        tenant_id: ctx.tenant.id,
        proxy_user_id: ctx.user.id,
        parent_exchange_id: Uniq.UUID.uuid7(),
        depth: 1,
        timeout_ms: 5_000
      }

      assert {:ok, %{body: {:file, _path, 200_000} = body}} =
               ForwardCall.request(call, cap: :infinity)

      Body.release(body)
      assert_no_held_files(ctx.scratch)
    end
  end

  # A Request step's source held in a file (`Plugin.Body`) is written a
  # chunk at a time, with its length; the file is the caller's and stays.
  describe "a request body held in a file" do
    import Alternera.BodySpoolHelpers

    setup ctx do
      tenant =
        ctx.tenant
        |> Ash.Changeset.for_update(:update, %{spool_threshold_bytes: 65_536}, authorize?: false)
        |> Ash.update!(authorize?: false)

      Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
      source = Path.join(System.tmp_dir!(), "call_source_#{System.unique_integer([:positive])}")
      File.mkdir_p!(source)
      on_exit(fn -> File.rm_rf(source) end)
      spool_storage() |> Map.put(:source, source) |> Map.put(:tenant, tenant)
    end

    defp source_file(ctx, bytes) do
      path = Path.join(ctx.source, "held-#{System.unique_integer([:positive])}")
      File.write!(path, bytes)
      {:file, path, byte_size(bytes)}
    end

    test "is sent whole with its content-length, and left in place", ctx do
      {:file, path, _} = body = source_file(ctx, String.duplicate("u", 200_000))

      assert {{:ok, %{status: 200}}, _} =
               via_call(ctx, "/upload", %{method: "POST", body: body})

      upstream = next_upstream_request()
      assert upstream =~ "content-length: 200000"
      [_head, sent] = :binary.split(upstream, "\r\n\r\n")
      assert sent == String.duplicate("u", 200_000)
      assert File.exists?(path)
      assert_no_held_files(ctx.scratch)
    end

    test "a stamped reference in it is resolved when the forward door holds it", ctx do
      create_variable(ctx.tenant.id, "TOKEN", "s3cr3t-value", secret: true)
      token = WireSecrets.new_token()
      ref = WireSecrets.stamp("TOKEN", token)
      body = source_file(ctx, String.duplicate("a", 100_000) <> ref)

      assert {{:ok, %{status: 200}}, _} =
               via_call(ctx, "/secret-file", %{method: "POST", body: body, secret_token: token})

      assert_receive {:upstream_request, upstream}, 5_000
      assert String.ends_with?(upstream, "s3cr3t-value")
      refute upstream =~ token
    end

    # A spool that cannot spill fails with every byte it read still in
    # memory: they go back, and a body that carries no stamped reference
    # goes on as it came.
    test "one whose spool fails goes on as it came when it carries no reference", ctx do
      bytes = String.duplicate("s", 100_000)
      body = source_file(ctx, bytes)
      break_storage(ctx.scratch)

      assert {{:ok, %{status: 200}}, _} =
               via_call(ctx, "/spool-failed", %{
                 method: "POST",
                 body: body,
                 secret_token: WireSecrets.new_token(),
                 secrets: [:request_headers]
               })

      assert_receive {:upstream_request, upstream}, 5_000
      [_head, sent] = :binary.split(upstream, "\r\n\r\n")
      assert sent == bytes
    end

    # A body that carries one cannot go on unresolved: the call fails
    # closed, and nothing reaches the upstream.
    test "one whose spool fails fails closed when it carries a reference", ctx do
      create_variable(ctx.tenant.id, "TOKEN", "s3cr3t-value", secret: true)
      token = WireSecrets.new_token()
      bytes = String.duplicate("s", 100_000) <> WireSecrets.stamp("TOKEN", token)
      body = source_file(ctx, bytes)
      break_storage(ctx.scratch)

      assert {{:ok, %{status: 502}}, _} =
               via_call(ctx, "/spool-failed", %{
                 method: "POST",
                 body: body,
                 secret_token: token,
                 secrets: [:request_body]
               })

      refute_received {:upstream_request, _}
      assert_upstream_untouched(ctx)
    end

    # The parts a Request step names for a call that sends its caller's
    # request body (`SecretParts.of_call/4`): the body is marked only when
    # the caller's body holds a reference.
    defp body_call_secrets(caller_parts),
      do: SecretParts.of_call("http://x/a", [], %{in: :request_body, path: nil}, caller_parts)

    test "with the spool broken, a caller's reference only in a header leaves its body whole",
         ctx do
      bytes = String.duplicate("h", 100_000)
      body = source_file(ctx, bytes)
      break_storage(ctx.scratch)

      secrets = body_call_secrets([:request_headers])
      refute :request_body in secrets

      assert {{:ok, %{status: 200}}, _} =
               via_call(ctx, "/header-only", %{
                 method: "POST",
                 body: body,
                 secret_token: WireSecrets.new_token(),
                 secrets: secrets
               })

      assert_receive {:upstream_request, upstream}, 5_000
      [_head, sent] = :binary.split(upstream, "\r\n\r\n")
      assert sent == bytes
    end

    test "with the spool broken, a caller's reference in its body still fails the call closed",
         ctx do
      create_variable(ctx.tenant.id, "TOKEN", "s3cr3t-value", secret: true)
      token = WireSecrets.new_token()
      bytes = String.duplicate("b", 100_000) <> WireSecrets.stamp("TOKEN", token)
      body = source_file(ctx, bytes)
      break_storage(ctx.scratch)

      assert {{:ok, %{status: 502}}, _} =
               via_call(ctx, "/body-ref", %{
                 method: "POST",
                 body: body,
                 secret_token: token,
                 secrets: body_call_secrets([:request_headers, :request_body])
               })

      refute_received {:upstream_request, _}
      assert_upstream_untouched(ctx)
    end

    # Over the tenant's cap the forward door does not read the call's body
    # for references: a call without its caller's token carries none it
    # could resolve, and its body streams on as it came.
    test "one over the tenant's cap goes on as it came without the caller's token", ctx do
      cap = Alternera.Settings.get_body_inspect_max_bytes(ctx.tenant.id)
      ref = WireSecrets.stamp("TOKEN", WireSecrets.new_token())
      bytes = String.duplicate("o", cap + 1 - byte_size(ref)) <> ref
      body = source_file(ctx, bytes)

      assert {{:ok, %{status: 200}}, _} =
               via_call(ctx, "/over-cap", %{method: "POST", body: body})

      assert_receive {:upstream_request, upstream}, 5_000
      [_head, sent] = :binary.split(upstream, "\r\n\r\n")
      assert sent == bytes
    end

    test "one over the tenant's cap goes on as it came when its body carries no reference",
         ctx do
      cap = Alternera.Settings.get_body_inspect_max_bytes(ctx.tenant.id)
      bytes = String.duplicate("o", cap + 1)
      body = source_file(ctx, bytes)

      assert {{:ok, %{status: 200}}, _} =
               via_call(ctx, "/over-cap", %{
                 method: "POST",
                 body: body,
                 secret_token: WireSecrets.new_token(),
                 secrets: body_call_secrets([:request_headers])
               })

      assert_receive {:upstream_request, upstream}, 5_000
      [_head, sent] = :binary.split(upstream, "\r\n\r\n")
      assert sent == bytes
    end

    # A body that carries one and cannot be read for it fails the call
    # closed: the reference never reaches the upstream unresolved.
    test "one over the tenant's cap fails closed when its body carries a reference", ctx do
      create_variable(ctx.tenant.id, "TOKEN", "s3cr3t-value", secret: true)
      cap = Alternera.Settings.get_body_inspect_max_bytes(ctx.tenant.id)
      token = WireSecrets.new_token()
      ref = WireSecrets.stamp("TOKEN", token)
      bytes = String.duplicate("o", cap + 1 - byte_size(ref)) <> ref
      body = source_file(ctx, bytes)

      assert {{:ok, %{status: 502}}, _} =
               via_call(ctx, "/over-cap", %{
                 method: "POST",
                 body: body,
                 secret_token: token,
                 secrets: body_call_secrets([:request_body])
               })

      refute_received {:upstream_request, _}
      assert_upstream_untouched(ctx)
    end

    # A forward-side body step that holds the body and changes nothing
    # leaves it in its file, which the steps' own resolution passes on as
    # it is (`BodyRewrite.wire_body/2`): the door resolves a marked one.
    test "held in its file by a body step that changes nothing: a marked one is resolved, " <>
           "an unmarked one goes on whole",
         ctx do
      create_variable(ctx.tenant.id, "TOKEN", "s3cr3t-value", secret: true)
      body_transformations_on(ctx)
      body_step_pipeline(ctx, [@holds], %{over_limit: "bypass"})
      token = WireSecrets.new_token()
      bytes = String.duplicate("f", 100_000) <> WireSecrets.stamp("TOKEN", token)

      assert {{:ok, %{status: 200}}, _} =
               via_call(ctx, "/held-file", marked(source_file(ctx, bytes), token))

      assert upstream_body() == String.duplicate("f", 100_000) <> "s3cr3t-value"

      assert {{:ok, %{status: 200}}, _} =
               via_call(ctx, "/held-file", unmarked(source_file(ctx, bytes), token))

      assert upstream_body() == bytes
    end

    # The file is the exchange's until its phase ends, so it is there while
    # the step runs; if it is not, the call fails instead of crashing.
    test "one whose file is gone fails connection", ctx do
      {:file, path, _} = body = source_file(ctx, "gone")
      File.rm!(path)

      assert {{:error, "connection", message, %{exchange_id: _}}, _} =
               via_call(ctx, "/gone", %{method: "POST", body: body})

      assert message =~ "enoent"
    end

    # A forward-side Respond answers on the head, while the call is still
    # writing a body the handler will never read.
    test "an answer that comes before the body is written is the call's response", ctx do
      credentials_pipeline(ctx, [
        %{"plugin" => "respond", "settings" => %{"status" => 201, "body" => "early"}}
      ])

      body = source_file(ctx, String.duplicate("e", 8 * 1024 * 1024))

      assert {{:ok, %{status: 201, body: "early"}}, _} =
               via_call(ctx, "/early", %{method: "POST", body: body})

      refute_received {:upstream_request, _}
    end
  end

  # A Request step's call body that carries its caller's stamped references
  # goes upstream resolved whatever the forward-side body steps did with it,
  # and fails the call closed when the door cannot read it for that
  # (`H1PoolForwarder.resolve_after_body_steps/3`). A body that carries none
  # goes on as the steps left it.
  describe "a marked call body past forward-side body steps" do
    setup ctx do
      create_variable(ctx.tenant.id, "TOKEN", "s3cr3t-value", secret: true)
      token = WireSecrets.new_token()
      %{token: token, ref: WireSecrets.stamp("TOKEN", token)}
    end

    test "with body transformations off: a marked one is resolved, an unmarked one goes on whole",
         ctx do
      body_step_pipeline(ctx, [@append], %{over_limit: "bypass"})

      assert {{:ok, %{status: 200}}, _} =
               via_call(ctx, "/off", marked("x=#{ctx.ref}", ctx.token))

      assert upstream_body() == "x=s3cr3t-value"

      assert {{:ok, %{status: 200}}, _} =
               via_call(ctx, "/off", unmarked("x=#{ctx.ref}", ctx.token))

      assert upstream_body() == "x=#{ctx.ref}"
    end

    test "over the cap of a bypassing pipeline: a marked one fails closed, " <>
           "an unmarked one goes on whole",
         ctx do
      body_transformations_on(ctx)
      body_step_pipeline(ctx, [@holds], %{over_limit: "bypass"})
      cap = Alternera.Settings.get_body_inspect_max_bytes(ctx.tenant.id)
      bytes = String.duplicate("o", cap + 1 - byte_size(ctx.ref)) <> ctx.ref

      assert {{:ok, %{status: 502}}, _} = via_call(ctx, "/over", marked(bytes, ctx.token))
      refute_received {:upstream_request, _}

      assert {{:ok, %{status: 200}}, _} = via_call(ctx, "/over", unmarked(bytes, ctx.token))
      assert upstream_body() == bytes
      # The marked call never connected: this one's is the only connection.
      assert_upstream_connections(1)
    end

    test "with the held-bytes budget spent: a marked one is resolved, " <>
           "an unmarked one goes on whole",
         ctx do
      body_transformations_on(ctx)
      body_step_pipeline(ctx, [@holds], %{over_limit: "bypass"})
      before = HeldBytesBudget.set_limit(1)
      on_exit(fn -> HeldBytesBudget.set_limit(before) end)

      assert {{:ok, %{status: 200}}, _} =
               via_call(ctx, "/budget", marked("x=#{ctx.ref}", ctx.token))

      assert upstream_body() == "x=s3cr3t-value"

      assert {{:ok, %{status: 200}}, _} =
               via_call(ctx, "/budget", unmarked("x=#{ctx.ref}", ctx.token))

      assert upstream_body() == "x=#{ctx.ref}"
    end

    # The filters of a streamed body resolve nothing, and a reference can
    # straddle two pieces: a marked body is held for its steps instead.
    test "with steps that stream: a marked one is held and resolved, an unmarked one streams",
         ctx do
      body_transformations_on(ctx)
      body_step_pipeline(ctx, [@append])

      assert {{:ok, %{status: 200}}, _} =
               via_call(ctx, "/streamed", marked("x=#{ctx.ref}", ctx.token))

      {head, body} = upstream_request_parts()
      assert head =~ ~r/content-length: 15/i
      assert body == "x=s3cr3t-value!"

      assert {{:ok, %{status: 200}}, _} =
               via_call(ctx, "/streamed", unmarked("x=#{ctx.ref}", ctx.token))

      {head, body} = upstream_request_parts()
      assert head =~ ~r/transfer-encoding: chunked/i
      assert dechunk(body) == "x=#{ctx.ref}!"
    end

    test "in a coding the proxy cannot decode: a marked one fails closed, " <>
           "an unmarked one goes on whole",
         ctx do
      body_transformations_on(ctx)
      body_step_pipeline(ctx, [@holds], %{over_limit: "bypass"})
      coded = %{headers: [{"Content-Encoding", "compress"}]}

      assert {{:ok, %{status: 502}}, _} =
               via_call(ctx, "/coded", Map.merge(marked("x=#{ctx.ref}", ctx.token), coded))

      refute_received {:upstream_request, _}

      assert {{:ok, %{status: 200}}, _} =
               via_call(ctx, "/coded", Map.merge(unmarked("x=#{ctx.ref}", ctx.token), coded))

      assert upstream_body() == "x=#{ctx.ref}"
      # The marked call never connected: this one's is the only connection.
      assert_upstream_connections(1)
    end

    # Resolved, the body is over the cap: a bypassing pipeline's steps are
    # undone and the call's own body goes on, which the door resolves.
    test "resolving past the cap of a bypassing pipeline: a marked one is resolved, " <>
           "an unmarked one goes on whole",
         ctx do
      long = String.duplicate("v", 300)
      create_variable(ctx.tenant.id, "LONG", long, secret: true)
      body_transformations_on(ctx)
      body_step_pipeline(ctx, [@holds], %{over_limit: "bypass"})
      cap = Alternera.Settings.get_body_inspect_max_bytes(ctx.tenant.id)
      ref = WireSecrets.stamp("LONG", ctx.token)
      filler = String.duplicate("p", cap - byte_size(ref))

      assert {{:ok, %{status: 200}}, _} =
               via_call(ctx, "/past-cap", marked(filler <> ref, ctx.token))

      assert upstream_body() == filler <> long

      assert {{:ok, %{status: 200}}, _} =
               via_call(ctx, "/past-cap", unmarked(filler <> ref, ctx.token))

      assert upstream_body() == filler <> ref
    end
  end

  test "a caller killed mid-call takes the call's handler with it", ctx do
    parent = self()

    caller =
      spawn(fn ->
        send(parent, {:caller, self()})
        via_call(ctx, "/slow", %{timeout_ms: 30_000})
      end)

    assert_receive {:caller, ^caller}

    # Monitored as soon as it exists, before the upstream has the request:
    # found and monitored afterwards, a handler that had already exited
    # showed only as `:noproc` (twice in CI), hiding why it went.
    handler = await_handler(caller, 5_000)
    ref = Process.monitor(handler)
    # The monitor is a signal, and it returns before the handler has taken
    # it in. Signals are ordered only per sender, so a handler that took the
    # caller's exit first died before the monitor was set, which reads as
    # `:noproc` (CI, 2026-10-14 and 2026-10-15). `Process.info/2` is a signal
    # from this process too: its answer comes after the monitor is in place.
    assert {:monitored_by, monitors} = Process.info(handler, :monitored_by)
    assert self() in monitors
    assert_receive {:upstream_request, _}, 5_000
    refute_received {:DOWN, ^ref, :process, ^handler, _early_reason}

    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^handler, reason}, 2_000
    assert reason == :killed
  end

  defp await_handler(caller, wait_ms) when wait_ms > 0 do
    linked =
      Alternera.TaskSupervisor
      |> Task.Supervisor.children()
      |> Enum.filter(fn pid ->
        case Process.info(pid, :links) do
          {:links, links} -> caller in links
          nil -> false
        end
      end)

    case linked do
      [handler] ->
        handler

      [] ->
        Process.sleep(10)
        await_handler(caller, wait_ms - 10)
    end
  end

  defp await_handler(_caller, _wait_ms), do: flunk("the call's handler never started")

  # The forward side refuses such an upstream response itself (a 502 the
  # handler reports); ForwardCall's own check guards the bytes it reads.
  test "content-length headers that disagree fail the call connection", ctx do
    assert {{:error, "connection", _message, %{exchange_id: _}}, _} =
             via_call(ctx, "/two-lengths")
  end

  test "a refused dial fails connection", ctx do
    {:ok, dead} = :gen_tcp.listen(0, [:binary])
    {:ok, dead_port} = :inet.port(dead)
    :gen_tcp.close(dead)

    assert {{:error, "connection", _, %{exchange_id: _}}, _} =
             via_call(ctx, "/", %{url: "http://127.0.0.1:#{dead_port}/dead"})
  end

  test "no response within the step's timeout fails timeout", ctx do
    started = System.monotonic_time(:millisecond)

    assert {{:error, "timeout", _, %{exchange_id: _}}, _} =
             via_call(ctx, "/slow", %{timeout_ms: 150})

    assert System.monotonic_time(:millisecond) - started < 2_000
  end

  test "an upstream slower than the call ends on the forward side, recorded", ctx do
    # The tenant's read timeout is far longer than the call: the forward
    # side's wait for its upstream ends at the call's deadline instead, so
    # it answers and records the exchange the call names before the caller
    # stops it.
    started = System.monotonic_time(:millisecond)

    assert {{:error, _type, message, %{exchange_id: exchange_id}}, _} =
             deadline_call(ctx, "/slow")

    assert message =~ "before the deadline of the step that made this call"

    assert System.monotonic_time(:millisecond) - started < @deadline_call_ms
    assert_received {:upstream_request, _}

    assert [%{id: ^exchange_id, status: 504}] = row(ctx.tenant.id, "/slow")
  end

  test "a read timeout shorter than the call is named as the read timeout", ctx do
    # About 0.26 s of the call are left when the 0.3 s read timeout ends the wait:
    # less than a read timeout, but the deadline did not end it. The
    # tenant sets none, so the installation's applies, set here for this
    # test's process tree (the tenant's own may not go under 1 s).
    assert Alternera.Settings.get_pool_setting(ctx.tenant.id, :read_timeout_ms) ==
             Defaults.pool_defaults().read_timeout_ms

    outbound = Alternera.ScopedEnv.get(:outbound, [])
    Alternera.ScopedEnv.put_test_override(:outbound, Keyword.put(outbound, :read_timeout_ms, 300))

    assert {{:error, _type, message, %{exchange_id: _}}, _} =
             via_call(ctx, "/slow", %{timeout_ms: 560})

    assert message =~ "within the read timeout"
    refute message =~ "deadline"
  end

  # F57: a call cut off at its deadline named an exchange that was never
  # recorded when the forward side was still dialing or waiting for a pool
  # worker: those waits took their own timeouts (the connect timeout, the
  # pool's checkout timeout), and the caller killed the handler first.
  test "a dial slower than the call ends on the forward side, recorded", ctx do
    # A TLS upstream that accepts and never answers the ClientHello.
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    test = self()

    holder =
      spawn_link(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 10_000)
        send(test, :accepted)
        Process.sleep(:infinity)
        :gen_tcp.close(sock)
      end)

    on_exit(fn -> Process.exit(holder, :kill) end)
    started = System.monotonic_time(:millisecond)

    assert {{:error, "timeout", message, %{exchange_id: exchange_id}}, _} =
             deadline_call(ctx, "/stalled-dial", %{
               url: "https://127.0.0.1:#{port}/stalled-dial"
             })

    assert System.monotonic_time(:millisecond) - started < @deadline_call_ms + 500
    assert_received :accepted
    assert message =~ "could not be reached before the deadline of the step that made this call"
    assert [%{id: ^exchange_id, status: 504}] = row(ctx.tenant.id, "/stalled-dial")
  end

  test "a wait for a pool worker longer than the call ends on the forward side, recorded",
       ctx do
    tenant =
      ctx.tenant
      |> Ash.Changeset.for_update(
        :update,
        %{streaming_h1_pool_size: 1, http1_pool_timeout_ms: 10_000},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    # The pool's one worker is held by a call its upstream never answers.
    holding = Task.async(fn -> via_call(ctx, "/slow", %{timeout_ms: 5_000}) end)
    assert_receive {:upstream_request, _}, 2_000

    test = self()
    tenant_id = ctx.tenant.id
    handler = "call-deadline-checkout-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:alternera, :streaming, :h1_pool, :checkout_full],
      fn _event, _measurements, meta, pid ->
        if meta[:tenant_id] == tenant_id, do: send(pid, :checkout_full)
      end,
      test
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    started = System.monotonic_time(:millisecond)

    assert {{:error, "timeout", message, %{exchange_id: exchange_id}}, _} =
             deadline_call(ctx, "/queued")

    assert System.monotonic_time(:millisecond) - started < @deadline_call_ms + 500
    assert message =~ "had no free connection before the deadline of the step that made this call"
    assert [%{id: ^exchange_id, status: 504}] = row(ctx.tenant.id, "/queued")
    # The call's deadline ended the wait, not a full pool.
    refute_received :checkout_full

    Task.shutdown(holding, :brutal_kill)
  end

  describe "through the bridge to an HTTP/2 upstream" do
    # A tenant preferring HTTP/2 dials an `http://` upstream with h2c prior
    # knowledge, through the H1→H2 bridge.
    setup ctx do
      tenant =
        ctx.tenant
        |> Ash.Changeset.for_update(:update, %{outbound_protocol_preference: :http2},
          authorize?: false
        )
        |> Ash.update!(authorize?: false)

      Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
      %{tenant: tenant}
    end

    test "an upstream slower than the call ends on the forward side, recorded", ctx do
      test = self()

      port =
        Alternera.H2TestClient.start_bandit(
          {Alternera.ResponderPlug,
           fn conn ->
             send(test, {:h2_upstream_request, Plug.Conn.get_http_protocol(conn)})
             ref = Process.monitor(test)

             receive do
               {:DOWN, ^ref, :process, _pid, _reason} -> conn
             end
           end}
        )

      started = System.monotonic_time(:millisecond)

      assert {{:error, "timeout", message, %{exchange_id: exchange_id}}, _} =
               deadline_call(ctx, "/h2-slow", %{
                 url: "http://127.0.0.1:#{port}/h2-slow"
               })

      assert System.monotonic_time(:millisecond) - started < @deadline_call_ms + 500
      assert_received {:h2_upstream_request, :"HTTP/2"}
      assert message =~ "before the deadline of the step that made this call"
      assert [%{id: ^exchange_id, status: 504}] = row(ctx.tenant.id, "/h2-slow")
    end

    test "a body slower than the call ends on the forward side, recorded", ctx do
      test = self()

      port =
        Alternera.H2TestClient.start_bandit(
          {Alternera.ResponderPlug,
           fn conn ->
             conn = Plug.Conn.send_chunked(conn, 200)
             {:ok, conn} = Plug.Conn.chunk(conn, "first")
             ref = Process.monitor(test)

             receive do
               {:DOWN, ^ref, :process, _pid, _reason} -> conn
             end
           end}
        )

      started = System.monotonic_time(:millisecond)

      result =
        deadline_call(ctx, "/h2-slow-body", %{
          url: "http://127.0.0.1:#{port}/h2-slow-body"
        })

      assert System.monotonic_time(:millisecond) - started < @deadline_call_ms + 500

      assert {{:error, "timeout", message, %{exchange_id: exchange_id}}, _} = result
      assert message =~ "did not finish its response before the deadline"
      assert [%{id: ^exchange_id, status: 200}] = row(ctx.tenant.id, "/h2-slow-body")
    end

    test "a body the upstream never takes ends at the deadline, recorded", ctx do
      # The upstream reads nothing, so the upload stalls on its flow-control
      # window while the forward side is still sending it.
      test = self()

      port =
        Alternera.H2TestClient.start_bandit(
          {Alternera.ResponderPlug,
           fn conn ->
             send(test, :h2_upstream_request)
             ref = Process.monitor(test)

             receive do
               {:DOWN, ^ref, :process, _pid, _reason} -> conn
             end
           end}
        )

      started = System.monotonic_time(:millisecond)

      assert {{:error, "timeout", message, %{exchange_id: exchange_id}}, _} =
               deadline_call(ctx, "/h2-stalled-upload", %{
                 method: "POST",
                 url: "http://127.0.0.1:#{port}/h2-stalled-upload",
                 body: String.duplicate("u", 4_000_000)
               })

      assert System.monotonic_time(:millisecond) - started < @deadline_call_ms + 500
      assert_received :h2_upstream_request
      assert message =~ "before the deadline of the step that made this call"
      assert [%{id: ^exchange_id, status: 504}] = row(ctx.tenant.id, "/h2-stalled-upload")
    end

    test "an On error past the deadline cannot answer: the 504 stands, recorded", ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "answers upstream failures #{System.unique_integer([:positive])}",
        host_pattern: "127.0.0.1",
        enabled: true,
        priority: 10,
        continue: true,
        conditions: [%{"type" => "proxy_user", "value" => ctx.user.id}],
        implementation: [%{"id" => "upstream", "type" => "upstream"}],
        on_error: [%{"plugin" => "respond", "settings" => %{"status" => "200", "body" => "ok"}}]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)
      Pipelines.Evaluator.invalidate_host_pipelines_cache(ctx.tenant.id)
      Pipelines.Evaluator.invalidate_eval_mode_cache(ctx.tenant.id)
      test = self()

      port =
        Alternera.H2TestClient.start_bandit(
          {Alternera.ResponderPlug,
           fn conn ->
             ref = Process.monitor(test)

             receive do
               {:DOWN, ^ref, :process, _pid, _reason} -> conn
             end
           end}
        )

      assert {{:error, "timeout", message, %{exchange_id: exchange_id}}, _} =
               deadline_call(ctx, "/h2-on-error", %{
                 url: "http://127.0.0.1:#{port}/h2-on-error"
               })

      assert message =~ "before the deadline of the step that made this call"

      assert [%{id: ^exchange_id, status: 504, pipelines_applied: true}] =
               row(ctx.tenant.id, "/h2-on-error")
    end

    test "a dial slower than the call ends on the forward side, recorded", ctx do
      # Accepts and never answers the client preface with its SETTINGS.
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)
      test = self()

      holder =
        spawn_link(fn ->
          {:ok, sock} = :gen_tcp.accept(listener, 10_000)
          send(test, :accepted)
          Process.sleep(:infinity)
          :gen_tcp.close(sock)
        end)

      on_exit(fn -> Process.exit(holder, :kill) end)
      started = System.monotonic_time(:millisecond)

      assert {{:error, "timeout", message, %{exchange_id: exchange_id}}, _} =
               deadline_call(ctx, "/h2-stalled-dial", %{
                 url: "http://127.0.0.1:#{port}/h2-stalled-dial"
               })

      assert System.monotonic_time(:millisecond) - started < @deadline_call_ms + 500
      assert_received :accepted
      assert message =~ "could not be reached before the deadline of the step that made this call"
      assert [%{id: ^exchange_id, status: 504}] = row(ctx.tenant.id, "/h2-stalled-dial")
    end
  end

  ## ── the grant ─────────────────────────────────────────────────────────

  test "a grant removed after the step was saved fails not_found", ctx do
    ctx.user
    |> Ash.Changeset.for_update(:update, %{pipelines_may_act_as: false})
    |> Ash.update!(authorize?: false)

    assert {{:error, "not_found", _}, _} = via_call(ctx, "/revoked")
    refute_received {:upstream_request, _}
  end

  test "a grant removed after a call cached it fails the next call", ctx do
    assert {{:ok, %{status: _}}, _} = via_call(ctx, "/cached")
    assert_receive {:upstream_request, _}, 2_000

    ctx.user
    |> Ash.Changeset.for_update(:update, %{pipelines_may_act_as: false})
    |> Ash.update!(authorize?: false)

    assert {{:error, "not_found", _}, _} = via_call(ctx, "/revoked-after-cache")
    refute_received {:upstream_request, _}
  end

  test "a call as the exchange's own user (an Async step's run) needs no grant", ctx do
    ctx.user
    |> Ash.Changeset.for_update(:update, %{pipelines_may_act_as: false})
    |> Ash.update!(authorize?: false)

    assert {{:error, "not_found", _}, _} = via_call(ctx, "/granted-only")
    assert {{:ok, %{status: _, exchange_id: _}}, _} = via_call(ctx, "/own", %{as_own_user: true})
    assert_receive {:upstream_request, _}, 2_000
  end

  test "a call as an own user that is inactive or another tenant's fails not_found", ctx do
    inactive = create_proxy_user(ctx.tenant, %{active: false})
    stranger = create_proxy_user(create_tenant())

    for user <- [inactive, stranger] do
      assert {{:error, "not_found", _}, _} =
               via_call(ctx, "/own", %{as_own_user: true, proxy_user_id: user.id})
    end

    refute_received {:upstream_request, _}
  end

  test "another tenant's user fails not_found", ctx do
    other = create_tenant()

    stranger =
      create_proxy_user(other, %{
        auth_methods: [:password],
        auth_match: :any,
        pipelines_may_act_as: true
      })

    assert {:ok, _} = ProxyUser.fetch_granted_proxy_user(other.id, stranger.id)

    assert {{:error, "not_found", _}, _} =
             via_call(ctx, "/stranger", %{proxy_user_id: stranger.id})
  end

  test "a line break in a resolved header or path is refused, never sent", ctx do
    injected = [{"X-Lang", "sv\r\nalternera-depth: 0"}]

    assert {{:error, "invalid_request", _}, _} =
             via_call(ctx, "/inject", %{headers: injected, depth: 7})

    assert {{:error, "invalid_request", _}, _} =
             via_call(ctx, "/inject", %{headers: [{"X-Nul", "a" <> <<0>> <> "b"}]})

    assert {{:error, "connection", _}, _} =
             via_call(ctx, "/", %{
               url: "http://127.0.0.1:#{ctx.upstream.port}/a\r\nX-Evil: 1"
             })

    assert {{:error, "invalid_request", _}, _} =
             via_call(ctx, "/inject", %{method: "GET /x HTTP/1.1\r\nX-Evil: 1\r\n\r\nGET"})

    refute_received {:upstream_request, _}
  end

  test "a fragment is never sent; userinfo and a name that is not a token are refused", ctx do
    assert {{:ok, %{status: 200}}, _} =
             via_call(ctx, "/", %{url: "http://127.0.0.1:#{ctx.upstream.port}/frag#secret"})

    assert next_upstream_request() =~ "get /frag http/1.1"

    assert {{:error, "invalid_request", _}, _} =
             via_call(ctx, "/", %{url: "http://user:pass@127.0.0.1:#{ctx.upstream.port}/x"})

    for name <- ["X-A: b", "X A", ""] do
      assert {{:error, "invalid_request", _}, _} = via_call(ctx, "/x", %{headers: [{name, "v"}]})
    end

    refute_received {:upstream_request, _}
  end

  ## ── the upstream connection ───────────────────────────────────────────

  # An upstream that keeps every connection open and answers each request on
  # it 200, reporting each accept and each request head.
  defp start_keep_alive_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()
    pid = spawn_link(fn -> keep_alive_accept_loop(listener, parent) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    %{port: port}
  end

  defp keep_alive_accept_loop(listener, parent) do
    case :gen_tcp.accept(listener, 30_000) do
      {:ok, sock} ->
        send(parent, :keep_alive_accept)
        spawn(fn -> keep_alive_serve(sock, parent) end)
        keep_alive_accept_loop(listener, parent)

      {:error, _} ->
        :ok
    end
  end

  defp keep_alive_serve(sock, parent) do
    case read_head(sock, <<>>) do
      <<>> ->
        :gen_tcp.close(sock)

      request ->
        send(parent, {:keep_alive_request, String.downcase(request)})
        :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello")
        keep_alive_serve(sock, parent)
    end
  end

  test "a call asks the upstream for no close, and the next call reuses its connection", ctx do
    upstream = start_keep_alive_upstream()
    url = "http://127.0.0.1:#{upstream.port}"

    assert {{:ok, %{status: 200, body: "hello"}}, _} = via_call(ctx, "/", %{url: url <> "/one"})
    assert_receive {:keep_alive_request, first}, 5_000
    refute first =~ "connection:"

    assert {{:ok, %{status: 200, body: "hello"}}, _} = via_call(ctx, "/", %{url: url <> "/two"})
    assert_receive {:keep_alive_request, second}, 5_000
    assert second =~ "get /two http/1.1"

    assert_received :keep_alive_accept
    refute_received :keep_alive_accept
  end

  test "a client's Connection is recorded as sent, and not forwarded", ctx do
    assert {200, _} = through_port(ctx, "/client-close")
    upstream = next_upstream_request()
    refute upstream =~ "connection:"

    [%{id: id}] = row(ctx.tenant.id, "/client-close")

    {:ok, %{rows: [[headers]]}} =
      TrafficRepo.query("SELECT request_headers FROM http_exchanges WHERE id = $1", [
        Ecto.UUID.dump!(id)
      ])

    assert %{"connection" => "close"} = Map.new(headers, fn {k, v} -> {String.downcase(k), v} end)
  end

  test "a call at the depth cap fails depth_exceeded before it is sent", ctx do
    max = Pipelines.Runner.max_call_depth()
    assert {{:error, "depth_exceeded", _}, _} = via_call(ctx, "/deep", %{depth: max})
    refute_received {:upstream_request, _}
  end
end
