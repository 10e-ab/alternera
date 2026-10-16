defmodule ReactiveProxy.Proxy.ForwardCallTest do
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

  import ReactiveProxy.PipelineFactory, only: [insert_pipeline: 1]
  import ReactiveProxy.SecureIngressTestHelpers
  import ReactiveProxy.TenantVarFixtures
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Accounts.ProxyUser
  alias ReactiveProxy.Pipelines
  alias ReactiveProxy.Pipelines.Body
  alias ReactiveProxy.Pipelines.WireSecrets
  alias ReactiveProxy.Proxy.ForwardCall
  alias ReactiveProxy.TrafficRepo

  @moduletag timeout: 60_000

  setup do
    checkout_proxy_repos!()
    tenant = create_tenant()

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

  defp recv_until_closed(sock, acc) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} -> recv_until_closed(sock, acc <> bytes)
      {:error, _reason} -> acc
    end
  end

  ## ── fixtures ──────────────────────────────────────────────────────────

  # An upstream that answers every request 200 and reports the request it
  # got. `/slow` never answers; `/status/<n>` answers n.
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

  # The body bytes the head declares, after the head.
  defp read_declared_body(request, sock) do
    [head, body] = :binary.split(request, "\r\n\r\n")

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

    assert {502, _} = through_port(ctx, "/port-fail")

    assert {{:error, "forward_pipeline_failed", message}, _} = via_call(ctx, "/call-fail")
    assert message =~ "no_key"
    refute_received {:upstream_request, _}

    [port_row] = row(ctx.tenant.id, "/port-fail")
    [call_row] = row(ctx.tenant.id, "/call-fail")
    assert parity_fields(port_row) == parity_fields(call_row)
  end

  test "the SSRF guard refuses both; the call fails blocked", ctx do
    without_ssrf_allowlist(fn ->
      assert {502, _} = through_port(ctx, "/port-ssrf")
      assert {{:error, "blocked", _}, _} = via_call(ctx, "/call-ssrf")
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
    import ReactiveProxy.BodySpoolHelpers

    setup ctx do
      tenant =
        ctx.tenant
        |> Ash.Changeset.for_update(:update, %{spool_threshold_bytes: 65_536}, authorize?: false)
        |> Ash.update!(authorize?: false)

      ReactiveProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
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

      assert {:error, "connection", message} = ForwardCall.request(call, cap: 100_000)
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

  # A Request step's source held in a file (`Pipelines.Body`) is written a
  # chunk at a time, with its length; the file is the caller's and stays.
  describe "a request body held in a file" do
    import ReactiveProxy.BodySpoolHelpers

    setup ctx do
      tenant =
        ctx.tenant
        |> Ash.Changeset.for_update(:update, %{spool_threshold_bytes: 65_536}, authorize?: false)
        |> Ash.update!(authorize?: false)

      ReactiveProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
      source = Path.join(System.tmp_dir!(), "call_source_#{System.unique_integer([:positive])}")
      File.mkdir_p!(source)
      on_exit(fn -> File.rm_rf(source) end)
      Map.put(spool_storage(), :source, source)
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

    # Over the tenant's cap the forward door does not read the call's body
    # for references: it streams on as it came.
    test "one over the tenant's cap goes on as it came", ctx do
      cap = ReactiveProxy.Settings.get_body_inspect_max_bytes(ctx.tenant.id)
      ref = WireSecrets.stamp("TOKEN", WireSecrets.new_token())
      bytes = String.duplicate("o", cap + 1 - byte_size(ref)) <> ref
      body = source_file(ctx, bytes)

      assert {{:ok, %{status: 200}}, _} =
               via_call(ctx, "/over-cap", %{method: "POST", body: body})

      assert_receive {:upstream_request, upstream}, 5_000
      [_head, sent] = :binary.split(upstream, "\r\n\r\n")
      assert sent == bytes
    end

    # The file is the exchange's until its phase ends, so it is there while
    # the step runs; if it is not, the call fails instead of crashing.
    test "one whose file is gone fails connection", ctx do
      {:file, path, _} = body = source_file(ctx, "gone")
      File.rm!(path)

      assert {{:error, "connection", message}, _} =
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
      ReactiveProxy.TaskSupervisor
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
    assert {{:error, "connection", _message}, _} = via_call(ctx, "/two-lengths")
  end

  test "a refused dial fails connection", ctx do
    {:ok, dead} = :gen_tcp.listen(0, [:binary])
    {:ok, dead_port} = :inet.port(dead)
    :gen_tcp.close(dead)

    assert {{:error, "connection", _}, _} =
             via_call(ctx, "/", %{url: "http://127.0.0.1:#{dead_port}/dead"})
  end

  test "no response within the step's timeout fails timeout", ctx do
    started = System.monotonic_time(:millisecond)
    assert {{:error, "timeout", _}, _} = via_call(ctx, "/slow", %{timeout_ms: 300})
    assert System.monotonic_time(:millisecond) - started < 2_000
  end

  ## ── the grant ─────────────────────────────────────────────────────────

  test "a grant removed after the step was saved fails not_found", ctx do
    ctx.user
    |> Ash.Changeset.for_update(:update, %{pipelines_may_act_as: false})
    |> Ash.update!(authorize?: false)

    assert {{:error, "not_found", _}, _} = via_call(ctx, "/revoked")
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
    injected = [{"X-Lang", "sv\r\nx-reactive-proxy-depth: 0"}]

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
