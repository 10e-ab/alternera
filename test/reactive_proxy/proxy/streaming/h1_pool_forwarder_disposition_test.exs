defmodule ReactiveProxy.Proxy.Streaming.H1PoolForwarderDispositionTest do
  @moduledoc """
  Feature 038 on the HTTP/1.1 codec: every way an exchange can end through
  `H1PoolForwarder` records WHO ended it, WHERE, and WHY — and `status_code`
  stays whatever the client actually received (nil when nothing was sent).

  Drives real requests through `H1PoolForwarder.handle_connection/2` against
  a scripted TCP upstream (pattern: `h1_pending_row_test.exs`). Client-side
  aborts close with `linger {true, 0}` so the proxy's next write or read
  fails at once — a plain FIN lets one more write into the kernel buffer
  succeed, which would make the abort phase timing-dependent.
  """
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.Streaming.H1PoolForwarder
  alias ReactiveProxy.TrafficRepo

  setup do
    ReactiveProxy.TestHelpers.checkout_proxy_repos!()
    tenant = ReactiveProxy.TestHelpers.create_tenant(%{})
    %{tenant: tenant}
  end

  # ── upstream ──────────────────────────────────────────────────────────

  # A scripted upstream: `script.(sock, parent)` runs once the connection is
  # accepted. Returns the port. The listener is closed after the first accept
  # so a retry on a fresh connection cannot silently succeed.
  defp start_upstream(script) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()

    spawn_link(fn ->
      case :gen_tcp.accept(listener, 5_000) do
        {:ok, sock} ->
          :gen_tcp.close(listener)
          script.(sock, parent)
          :gen_tcp.close(sock)

        _ ->
          :ok
      end
    end)

    port
  end

  # A port nobody listens on.
  defp closed_port do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    :gen_tcp.close(listener)
    port
  end

  defp read_head(sock, acc \\ <<>>) do
    if String.contains?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      case :gen_tcp.recv(sock, 0, 5_000) do
        {:ok, bytes} -> read_head(sock, acc <> bytes)
        err -> err
      end
    end
  end

  # Drain whatever the peer sends until it closes; returns the bytes.
  defp drain(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 3_000) do
      {:ok, bytes} -> drain(sock, acc <> bytes)
      _ -> acc
    end
  end

  # ── forwarder + client ────────────────────────────────────────────────

  defp start_forwarder(opts) do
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

    {:ok, client_sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound_sock =
      receive do
        {^ref, s} -> s
      after
        2_000 -> raise "inbound accept timeout"
      end

    task = Task.async(fn -> H1PoolForwarder.handle_connection(inbound_sock, opts) end)
    {client_sock, task}
  end

  # Close with an RST so the proxy's next socket op on this connection fails
  # immediately instead of after one buffered write.
  defp abort_client(sock) do
    :inet.setopts(sock, linger: {true, 0})
    :gen_tcp.close(sock)
  end

  defp finish(task) do
    Task.shutdown(task, :brutal_kill)
  end

  defp set_pool_settings(tenant, attrs) do
    {:ok, tenant} =
      tenant
      |> Ash.Changeset.for_update(:update_pool_settings, attrs)
      |> Ash.update(authorize?: false)

    tenant
  end

  # ── row ───────────────────────────────────────────────────────────────

  defp fetch_row(tenant_id, attempts \\ 100) do
    case TrafficRepo.query(
           "SELECT status_code, disposition, abort_phase, abort_reason, response_body_size " <>
             "FROM http_exchanges WHERE tenant_id = $1 ORDER BY id DESC LIMIT 1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[status, disp, phase, reason, size]]}} ->
        %{
          status_code: status,
          disposition: disp,
          abort_phase: phase,
          abort_reason: reason,
          response_body_size: size
        }

      _ when attempts > 0 ->
        Process.sleep(30)
        fetch_row(tenant_id, attempts - 1)

      other ->
        flunk("no exchange row recorded: #{inspect(other)}")
    end
  end

  defp get_request(port, path \\ "/") do
    "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nConnection: close\r\n\r\n"
  end

  @big_len 1_000_000

  # ── scenarios ─────────────────────────────────────────────────────────

  test "(a) client gone before the head ⇒ real status, client_aborted, awaiting_response_head",
       %{tenant: tenant} do
    port =
      start_upstream(fn sock, parent ->
        {:ok, _} = read_head(sock)
        send(parent, :upstream_has_request)
        # The client has time to go away before the head exists.
        Process.sleep(700)

        :gen_tcp.send(
          sock,
          "HTTP/1.1 200 OK\r\nContent-Length: #{@big_len}\r\n\r\n" <> :binary.copy("x", 65_536)
        )

        Process.sleep(200)
      end)

    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
    :ok = :gen_tcp.send(client, get_request(port, "/big"))
    assert_receive :upstream_has_request, 3_000
    abort_client(client)

    row = fetch_row(tenant.id)
    finish(task)

    assert row.status_code == 200
    assert row.disposition == "client_aborted"
    assert row.abort_phase == "awaiting_response_head"
    assert row.abort_reason == "inbound_send_failed"
  end

  test "(b) client gone mid-body ⇒ real status, client_aborted, response_body", %{
    tenant: tenant
  } do
    port =
      start_upstream(fn sock, parent ->
        {:ok, _} = read_head(sock)
        :ok = :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\nContent-Length: #{@big_len}\r\n\r\n")
        send(parent, :head_sent)

        # Stream the body slowly; a send error means the proxy gave up.
        Enum.reduce_while(1..40, :ok, fn _, _ ->
          Process.sleep(25)

          case :gen_tcp.send(sock, :binary.copy("y", 25_000)) do
            :ok -> {:cont, :ok}
            _ -> {:halt, :ok}
          end
        end)
      end)

    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
    :ok = :gen_tcp.send(client, get_request(port, "/stream"))
    assert_receive :head_sent, 3_000
    # Read the head (and maybe some body), then vanish.
    assert {:ok, first} = :gen_tcp.recv(client, 0, 3_000)
    assert first =~ "HTTP/1.1 200"
    abort_client(client)

    row = fetch_row(tenant.id)
    finish(task)

    assert row.status_code == 200
    assert row.disposition == "client_aborted"
    assert row.abort_phase == "response_body"
    assert row.abort_reason == "inbound_send_failed"
  end

  test "(c) upstream closes mid-body ⇒ real status, upstream_aborted, response_body", %{
    tenant: tenant
  } do
    port =
      start_upstream(fn sock, _parent ->
        {:ok, _} = read_head(sock)

        :ok =
          :gen_tcp.send(
            sock,
            "HTTP/1.1 200 OK\r\nContent-Length: #{@big_len}\r\n\r\n" <> :binary.copy("z", 65_536)
          )

        # Close well short of the advertised length.
        Process.sleep(50)
      end)

    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
    :ok = :gen_tcp.send(client, get_request(port, "/truncated"))
    received = drain(client)
    assert received =~ "HTTP/1.1 200"

    row = fetch_row(tenant.id)
    finish(task)

    assert row.status_code == 200
    assert row.disposition == "upstream_aborted"
    assert row.abort_phase == "response_body"
    assert row.abort_reason == "upstream_closed"
  end

  test "(d) upstream unreachable ⇒ synthesized 502, upstream_aborted, awaiting_response_head",
       %{tenant: tenant} do
    port = closed_port()

    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
    :ok = :gen_tcp.send(client, get_request(port, "/nobody-home"))
    received = drain(client)
    assert received =~ "HTTP/1.1 502"

    row = fetch_row(tenant.id)
    finish(task)

    assert row.status_code == 502
    assert row.disposition == "upstream_aborted"
    assert row.abort_phase == "awaiting_response_head"
    assert row.abort_reason == "upstream_unreachable"
  end

  test "(e) upstream never answers ⇒ synthesized 504, upstream_timeout", %{tenant: tenant} do
    tenant = set_pool_settings(tenant, %{read_timeout_ms: 1_000})

    port =
      start_upstream(fn sock, _parent ->
        {:ok, _} = read_head(sock)
        # Hold the request past the tenant's read timeout, never answer.
        _ = :gen_tcp.recv(sock, 0, 4_000)
      end)

    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
    :ok = :gen_tcp.send(client, get_request(port, "/silent"))
    received = drain(client)
    assert received =~ "HTTP/1.1 504"

    row = fetch_row(tenant.id)
    finish(task)

    assert row.status_code == 504
    assert row.disposition == "upstream_aborted"
    assert row.abort_phase == "awaiting_response_head"
    assert row.abort_reason == "upstream_timeout"
  end

  test "(f) FR-006: client drops mid-upload ⇒ nil status, client_aborted, request_body — never a 502",
       %{tenant: tenant} do
    port =
      start_upstream(fn sock, parent ->
        {:ok, _} = read_head(sock)
        send(parent, :upstream_has_head)
        # Keep reading the upload until the proxy gives up on us.
        _ = drain(sock)
      end)

    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

    :ok =
      :gen_tcp.send(
        client,
        "POST /upload HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n" <>
          "Content-Length: #{@big_len}\r\nConnection: close\r\n\r\n" <> :binary.copy("u", 10_000)
      )

    assert_receive :upstream_has_head, 3_000
    Process.sleep(100)
    abort_client(client)

    row = fetch_row(tenant.id)
    finish(task)

    assert row.status_code == nil
    assert row.disposition == "client_aborted"
    assert row.abort_phase == "request_body"
    assert row.abort_reason == "inbound_recv_failed"
  end

  test "(g) upload under the rate floor ⇒ 408, client_aborted, inbound_body_timeout, request_body",
       %{tenant: tenant} do
    tenant =
      set_pool_settings(tenant, %{
        # 1000 is the setting's floor.
        read_timeout_ms: 1_000,
        inbound_body_min_rate_bytes_per_sec: 100_000
      })

    port =
      start_upstream(fn sock, _parent ->
        {:ok, _} = read_head(sock)
        _ = drain(sock)
      end)

    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

    :ok =
      :gen_tcp.send(
        client,
        "POST /drip HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n" <>
          "Content-Length: #{@big_len}\r\nConnection: close\r\n\r\n" <> "ten bytes!"
      )

    # Go silent; the floor expires and the proxy answers 408.
    received = drain(client)
    assert received =~ "HTTP/1.1 408"

    row = fetch_row(tenant.id)
    finish(task)

    assert row.status_code == 408
    assert row.disposition == "client_aborted"
    assert row.abort_phase == "request_body"
    assert row.abort_reason == "inbound_body_timeout"
  end

  test "(h) bad request framing ⇒ 400, proxy_error, request_framing, request_body", %{
    tenant: tenant
  } do
    port =
      start_upstream(fn sock, _parent ->
        {:ok, _} = read_head(sock)
        _ = drain(sock)
      end)

    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

    :ok =
      :gen_tcp.send(
        client,
        "POST /chunked HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n" <>
          "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n" <>
          "zz\r\nnot a chunk\r\n"
      )

    received = drain(client)
    assert received =~ "HTTP/1.1 400"

    row = fetch_row(tenant.id)
    finish(task)

    assert row.status_code == 400
    assert row.disposition == "proxy_error"
    assert row.abort_phase == "request_body"
    assert row.abort_reason == "request_framing"
  end

  test "(i) a complete exchange ⇒ delivered, no abort fields", %{tenant: tenant} do
    port =
      start_upstream(fn sock, _parent ->
        {:ok, _} = read_head(sock)
        :ok = :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
      end)

    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)
    :ok = :gen_tcp.send(client, get_request(port, "/ok"))
    received = drain(client)
    assert received =~ "HTTP/1.1 200"
    assert String.ends_with?(received, "ok")

    row = fetch_row(tenant.id)
    finish(task)

    assert row.status_code == 200
    assert row.disposition == "delivered"
    assert row.abort_phase == nil
    assert row.abort_reason == nil
    assert row.response_body_size == 2
  end
end
