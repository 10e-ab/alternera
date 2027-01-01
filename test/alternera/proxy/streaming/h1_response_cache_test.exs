defmodule Alternera.Proxy.Streaming.H1ResponseCacheTest do
  @moduledoc """
  The response cache at the HTTP/1.1 door (spec 062 S3, held bodies): a
  pipeline whose Implementation is `cache { upstream }`. A miss calls the
  upstream, holds the body and keeps the response as it came; a hit
  answers from it with `Age`, the upstream not called, recorded as the
  cache's, and the pipeline's After runs on it (A1). The response rules
  (FR-030) leave other responses alone.
  """
  # async: false — the application's recorder writes the rows, reaching the
  # sandbox only in shared mode (`checkout_proxy_repos!/0`).
  use ExUnit.Case, async: false

  alias Alternera.Pipelines.Pipeline
  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.TrafficRepo

  setup do
    Alternera.TestHelpers.checkout_proxy_repos!()
    %{tenant: Alternera.TestHelpers.create_tenant()}
  end

  defp pipeline!(tenant, cache_extra \\ %{}, sections \\ %{}) do
    cache =
      Map.update!(
        %{
          "type" => "around",
          "plugin" => "response_cache",
          "settings" => %{},
          "id" => "rc",
          "steps" => [%{"id" => "up", "type" => "upstream"}]
        },
        "settings",
        &Map.merge(&1, cache_extra)
      )

    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "response cache",
          host_pattern: "127.0.0.1",
          enabled: true,
          implementation: [cache]
        },
        sections
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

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
        {^ref, sock} -> sock
      after
        2_000 -> raise "inbound accept timeout"
      end

    task = Task.async(fn -> H1PoolForwarder.handle_connection(inbound_sock, opts) end)
    {client_sock, task}
  end

  defp drain(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} -> drain(sock, acc <> bytes)
      _ -> acc
    end
  end

  # An upstream that answers every request with `head` (status line and
  # headers, without the blank line) and `body`, and counts the requests.
  defp upstream(head, body) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    counter = :counters.new(1, [])
    spawn_link(fn -> serve(listener, counter, head, body) end)
    {port, counter}
  end

  defp serve(listener, counter, head, body) do
    case :gen_tcp.accept(listener, 10_000) do
      {:ok, sock} ->
        {:ok, _request} = :gen_tcp.recv(sock, 0, 5_000)
        :counters.add(counter, 1, 1)

        :ok =
          :gen_tcp.send(
            sock,
            "#{head}\r\nContent-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n#{body}"
          )

        :gen_tcp.close(sock)
        serve(listener, counter, head, body)

      _closed ->
        :ok
    end
  end

  # An upstream that answers with a chunked body and keep-alive framing.
  defp chunked_upstream(chunks) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    counter = :counters.new(1, [])
    spawn_link(fn -> serve_chunked(listener, counter, chunks) end)
    {port, counter}
  end

  defp serve_chunked(listener, counter, chunks) do
    case :gen_tcp.accept(listener, 10_000) do
      {:ok, sock} ->
        {:ok, _request} = :gen_tcp.recv(sock, 0, 5_000)
        :counters.add(counter, 1, 1)

        body =
          Enum.map_join(chunks, fn chunk ->
            Integer.to_string(byte_size(chunk), 16) <> "\r\n" <> chunk <> "\r\n"
          end) <> "0\r\n\r\n"

        :ok =
          :gen_tcp.send(
            sock,
            "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\n" <>
              "Connection: keep-alive, X-Hop\r\nX-Hop: 1\r\nKeep-Alive: timeout=5\r\n\r\n" <> body
          )

        :gen_tcp.close(sock)
        serve_chunked(listener, counter, chunks)

      _closed ->
        :ok
    end
  end

  defp calls({_port, counter}), do: :counters.get(counter, 1)

  defp exchange(tenant, {port, _counter}, request_line \\ "GET /rates", headers \\ "") do
    {client, task} = start_forwarder(tenant_id: tenant.id, upstream_scheme: :http)

    :ok =
      :gen_tcp.send(
        client,
        "#{request_line} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\n#{headers}Connection: close\r\n\r\n"
      )

    response = drain(client)
    Task.shutdown(task, :brutal_kill)
    response
  end

  defp last_row(tenant_id, after_count, attempts \\ 100) do
    case TrafficRepo.query(
           "SELECT count(*) OVER (), status_code, answered_by, upstream " <>
             "FROM http_exchanges WHERE tenant_id = $1 ORDER BY id DESC LIMIT 1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[count, status, answered_by, upstream]]}} when count > after_count ->
        %{status: status, answered_by: answered_by, upstream: upstream}

      _ when attempts > 0 ->
        Process.sleep(30)
        last_row(tenant_id, after_count, attempts - 1)

      other ->
        flunk("no exchange row recorded: #{inspect(other)}")
    end
  end

  @ok_head "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nX-Rate-Source: upstream"

  test "a miss is kept; the hit answers from it, the upstream not called", %{tenant: t} do
    pipeline!(t)
    up = upstream(@ok_head, ~s({"rate":1}))

    miss = exchange(t, up)
    assert miss =~ "HTTP/1.1 200"
    assert miss =~ ~s({"rate":1})
    assert %{answered_by: nil, upstream: "called"} = last_row(t.id, 0)

    hit = exchange(t, up)
    assert hit =~ "HTTP/1.1 200"
    assert hit =~ ~s({"rate":1})
    # The upstream's headers, in the case it sent them, and Age.
    assert hit =~ "X-Rate-Source: upstream"
    assert hit =~ ~r/\r\nAge: \d+\r\n/
    assert calls(up) == 1
    assert %{status: 200, answered_by: "cache", upstream: "not_called"} = last_row(t.id, 1)
  end

  test "a hit of a chunked response is framed by the door, not by the upstream's headers",
       %{tenant: t} do
    pipeline!(t)
    up = chunked_upstream(["hello ", "world"])

    assert exchange(t, up) =~ "hello"
    hit = exchange(t, up)
    [head, body] = String.split(hit, "\r\n\r\n", parts: 2)
    header_lines = head |> String.split("\r\n") |> Enum.map(&String.downcase/1)

    assert calls(up) == 1
    assert hit =~ "Age:"
    # One framing, the door's: a Content-Length matching the decoded body.
    assert "content-length: 11" in header_lines
    refute Enum.any?(header_lines, &String.starts_with?(&1, "transfer-encoding"))
    refute Enum.any?(header_lines, &String.starts_with?(&1, "keep-alive"))
    # A header the upstream's Connection named is the upstream connection's.
    refute Enum.any?(header_lines, &String.starts_with?(&1, "x-hop"))
    assert body == "hello world"
  end

  test "a HEAD answered from a GET's entry is a head without a body", %{tenant: t} do
    pipeline!(t, %{"key" => "${path}"})
    up = upstream(@ok_head, "twelve bytes")

    assert exchange(t, up) =~ "twelve bytes"
    head = exchange(t, up, "HEAD /rates")
    assert calls(up) == 1
    assert head =~ "HTTP/1.1 200"
    assert head =~ "Age:"
    # The length the GET's body has, and no body.
    assert head =~ "Content-Length: 12\r\n"
    assert String.ends_with?(head, "\r\n\r\n")
    refute head =~ "twelve bytes"
  end

  test "After runs on a hit (A1)", %{tenant: t} do
    after_step = %{
      "id" => "tag",
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-After" => "ran"}}]}
    }

    pipeline!(t, %{}, %{after: [after_step]})
    up = upstream(@ok_head, "body")

    # A header After adds goes out as the transform writes it (lower case).
    assert exchange(t, up) =~ ~r/x-after: ran/i
    hit = exchange(t, up)
    assert hit =~ ~r/x-after: ran/i
    assert hit =~ "Age:"
    assert calls(up) == 1
  end

  test "a hit an After body step rewrote records the cache's body as its own", %{tenant: t} do
    rewritten_hit(t, @ok_head, ~s({"rate":1}))
    assert {~s({"rate":1}), %{"response" => %{"text" => ~s({"rate":1}!)}}} = last_bodies(t.id)
    # The size reported is what went out, the rewrite's.
    assert last_size(t.id) == byte_size(~s({"rate":1}!))
  end

  test "a hit records the Upstream inside the cache as skipped, its outputs the answer",
       %{tenant: t} do
    pipeline!(t)
    up = upstream(@ok_head, ~s({"rate":1}))

    assert exchange(t, up) =~ "HTTP/1.1 200"
    _ = last_row(t.id, 0)
    assert exchange(t, up) =~ "HTTP/1.1 200"
    assert %{answered_by: "cache"} = last_row(t.id, 1)

    assert [miss, hit] = upstream_entries(t.id)
    assert %{"outcome" => "applied", "summary" => %{"status" => 200}} = miss

    assert %{
             "outcome" => "skipped",
             "summary" => %{"reason" => "the cache answered"},
             "outputs" => %{"status" => 200}
           } = hit
  end

  # The Upstream entry of each execution, oldest first.
  defp upstream_entries(tenant_id) do
    Alternera.PipelineExecutionHelpers.await_exchange_row(tenant_id)
    poll_upstream_entries(tenant_id, 100)
  end

  defp poll_upstream_entries(tenant_id, attempts) do
    {:ok, %{rows: rows}} =
      Alternera.Repo.query(
        "SELECT summary FROM pipeline_executions WHERE tenant_id = $1 ORDER BY id",
        [Ecto.UUID.dump!(tenant_id)]
      )

    entries =
      for [%{"steps" => steps}] <- rows,
          step <- steps,
          step["id"] == "up",
          do: step

    cond do
      length(entries) >= 2 ->
        entries

      attempts > 0 ->
        Process.sleep(30)
        poll_upstream_entries(tenant_id, attempts - 1)

      true ->
        flunk("no Upstream entries recorded: #{inspect(rows)}")
    end
  end

  defp last_size(tenant_id) do
    {:ok, %{rows: [[size]]}} =
      TrafficRepo.query(
        "SELECT response_body_size FROM http_exchanges " <>
          "WHERE tenant_id = $1 AND answered_by = 'cache' ORDER BY id DESC LIMIT 1",
        [Ecto.UUID.dump!(tenant_id)]
      )

    size
  end

  test "a compressed hit an After body step rewrote is recorded decoded, the door alive",
       %{tenant: t} do
    rewritten_hit(t, @ok_head <> "\r\nContent-Encoding: deflate", :zlib.compress(~s({"rate":2})))
    assert {~s({"rate":2}), %{"response" => %{"text" => ~s({"rate":2}!)}}} = last_bodies(t.id)
  end

  # A miss, then a hit, of a pipeline whose After appends "!" to the body.
  defp rewritten_hit(t, head, body) do
    t =
      t
      |> Ash.Changeset.for_update(:update, %{body_transformations_enabled: true},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    Alternera.SettingsCache.update_tenant_settings_sync(t.id, t)

    after_step = %{
      "id" => "bang",
      "plugin" => "transform",
      "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
    }

    pipeline!(t, %{}, %{after: [after_step]})
    up = upstream(head, body)

    assert exchange(t, up) =~ "HTTP/1.1 200"
    _ = last_row(t.id, 0)
    assert exchange(t, up) =~ "HTTP/1.1 200"
    assert calls(up) == 1
    # The answer's own body is recorded, before After; the rewrite apart,
    # as for an upstream's response.
    assert %{status: 200, answered_by: "cache"} = last_row(t.id, 1)
  end

  defp last_bodies(tenant_id, attempts \\ 100) do
    case TrafficRepo.query(
           "SELECT response_text_body, rewritten_bodies FROM http_exchanges " <>
             "WHERE tenant_id = $1 AND answered_by = 'cache' ORDER BY id DESC LIMIT 1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[body, %{} = rewritten]]}} ->
        {body, rewritten}

      _ when attempts > 0 ->
        Process.sleep(30)
        last_bodies(tenant_id, attempts - 1)

      other ->
        flunk("no rewritten exchange recorded: #{inspect(other)}")
    end
  end

  test "a POST, an Authorization and a Set-Cookie are not cached", %{tenant: t} do
    pipeline!(t)
    up = upstream(@ok_head, "x")
    exchange(t, up, "POST /rates", "Content-Length: 0\r\n")
    exchange(t, up, "POST /rates", "Content-Length: 0\r\n")
    assert calls(up) == 2

    exchange(t, up, "GET /authed", "Authorization: Bearer a\r\n")
    exchange(t, up, "GET /authed", "Authorization: Bearer a\r\n")
    assert calls(up) == 4

    cookie = upstream(@ok_head <> "\r\nSet-Cookie: s=1", "x")
    exchange(t, cookie)
    exchange(t, cookie)
    assert calls(cookie) == 2
  end

  test "a status outside the list is not cached", %{tenant: t} do
    pipeline!(t)
    up = upstream("HTTP/1.1 500 Internal Server Error\r\nContent-Type: text/plain", "boom")
    assert exchange(t, up) =~ "HTTP/1.1 500"
    assert exchange(t, up) =~ "HTTP/1.1 500"
    assert calls(up) == 2
  end

  test "Accept-Encoding makes its own entry (A4)", %{tenant: t} do
    pipeline!(t)
    up = upstream(@ok_head, "plain")
    exchange(t, up)
    exchange(t, up, "GET /rates", "Accept-Encoding: gzip\r\n")
    assert calls(up) == 2
    exchange(t, up, "GET /rates", "Accept-Encoding: gzip\r\n")
    assert calls(up) == 2
  end

  test "status_header adds X-Cache-Status", %{tenant: t} do
    pipeline!(t, %{"response" => %{"status_header" => true}})
    up = upstream(@ok_head, "x")
    assert exchange(t, up) =~ "x-cache-status: miss"
    assert exchange(t, up) =~ "x-cache-status: hit"
  end
end
