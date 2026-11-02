defmodule AlterneraProxy.Proxy.Streaming.H1ResponseTrailersTest do
  @moduledoc """
  The upstream's chunked trailers reach an HTTP/1.1 client through every
  response path of the HTTP/1.1 door: the plain relay, the streamed path
  (a Map step in After) and the held path (a step that holds the body),
  after the last chunk, as the HTTP/2 codec passes them. A held body a
  step rewrote is framed chunked for them rather than by its length. An
  HTTP/1.0 client, which cannot take chunked, gets the length and no
  trailers. Until 2026-11-02 the streamed and held paths sent the chunked
  terminator alone and the trailers were lost on the wire (the recording
  kept them).
  """
  # async: false — the application's recorder writes the rows, reaching the
  # sandbox only in shared mode (`checkout_proxy_repos!/0`).
  use ExUnit.Case, async: false

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder
  alias AlterneraProxy.SettingsCache

  @trailers [{"X-Checksum", "abc"}, {"X-Count", "2"}]

  setup do
    AlterneraProxy.TestHelpers.checkout_proxy_repos!()
    tenant = AlterneraProxy.TestHelpers.create_tenant()

    tenant =
      tenant
      |> Ash.Changeset.for_update(:update, %{body_transformations_enabled: true},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    %{tenant: tenant}
  end

  defp pipeline!(tenant, after_steps) do
    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "trailers",
      host_pattern: "127.0.0.1",
      enabled: true,
      implementation: [%{"id" => "up", "plugin" => "upstream"}],
      after: after_steps
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # A regex replace cannot stream (`Runner.plan_body/4`): the body is held.
  @holds %{
    "id" => "h",
    "plugin" => "transform",
    "settings" => %{
      "actions" => [
        %{"action" => "append", "value" => "!"},
        %{"action" => "regex_replace", "pattern" => "(?!)", "replacement" => ""}
      ]
    }
  }

  # A Map step over the array streams.
  @maps %{
    "id" => "m",
    "plugin" => "map",
    "settings" => %{"each" => "", "fields" => [%{"to" => "id", "from" => "Id"}]}
  }

  # -- the upstream: a chunked body in two pieces, then the trailers ----------

  defp upstream(first, rest, type) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    spawn_link(fn -> serve(listener, first, rest, type) end)
    port
  end

  defp serve(listener, first, rest, type) do
    case :gen_tcp.accept(listener, 20_000) do
      {:ok, sock} ->
        {:ok, _request} = :gen_tcp.recv(sock, 0, 5_000)

        :gen_tcp.send(
          sock,
          "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\nTrailer: X-Checksum, X-Count\r\n" <>
            "Transfer-Encoding: chunked\r\n\r\n"
        )

        :gen_tcp.send(sock, chunk(first))
        trailers = Enum.map_join(@trailers, fn {k, v} -> "#{k}: #{v}\r\n" end)
        :gen_tcp.send(sock, chunk(rest) <> "0\r\n" <> trailers <> "\r\n")
        :gen_tcp.close(sock)
        serve(listener, first, rest, type)

      _closed ->
        :ok
    end
  end

  defp chunk(bytes), do: Integer.to_string(byte_size(bytes), 16) <> "\r\n" <> bytes <> "\r\n"

  # -- the client -------------------------------------------------------------

  defp exchange(tenant, port, version \\ "HTTP/1.1") do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, inbound_port} = :inet.port(listener)
    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, inbound_port, [:binary, active: false])
    {:ok, inbound} = :gen_tcp.accept(listener, 2_000)
    :gen_tcp.close(listener)

    task =
      Task.async(fn ->
        H1PoolForwarder.handle_connection(inbound, tenant_id: tenant.id, upstream_scheme: :http)
      end)

    :ok = :gen_tcp.controlling_process(inbound, task.pid)

    :ok =
      :gen_tcp.send(
        client,
        "GET /a #{version}\r\nHost: 127.0.0.1:#{port}\r\nConnection: close\r\n\r\n"
      )

    response = drain(client)
    Task.await(task, 10_000)
    parse(response)
  end

  defp drain(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} -> drain(sock, acc <> bytes)
      _closed -> acc
    end
  end

  defp parse(response) do
    [head, body] = :binary.split(response, "\r\n\r\n")
    chunked? = head =~ ~r/transfer-encoding: chunked/i
    {body, trailers} = if chunked?, do: dechunk(body), else: {body, ""}
    %{head: head, body: body, trailers: trailers, chunked?: chunked?}
  end

  defp dechunk(data, acc \\ []) do
    [size_line, rest] = :binary.split(data, "\r\n")
    size = size_line |> String.split(";") |> hd() |> String.to_integer(16)

    if size == 0 do
      {IO.iodata_to_binary(acc), rest}
    else
      <<piece::binary-size(^size), "\r\n", rest::binary>> = rest
      dechunk(rest, [acc, piece])
    end
  end

  defp assert_trailers(%{trailers: trailers}) do
    # The names come lower-cased from the chunked decoder, as the recording
    # keeps them.
    assert trailers =~ ~r/^x-checksum: abc\r\n/im
    assert trailers =~ ~r/^x-count: 2\r\n/im
  end

  test "the plain relay passes the trailers through", %{tenant: t} do
    port = upstream("hello ", "world", "text/plain")
    response = exchange(t, port)

    assert response.chunked?
    assert response.body == "hello world"
    assert_trailers(response)
  end

  test "a held body goes out chunked, the trailers after it", %{tenant: t} do
    pipeline!(t, [@holds])
    port = upstream("held ", "body", "text/plain")
    response = exchange(t, port)

    assert response.chunked?
    refute response.head =~ ~r/content-length/i
    assert response.body == "held body!"
    assert_trailers(response)
  end

  test "a streamed body ends with the trailers", %{tenant: t} do
    pipeline!(t, [@maps])
    port = upstream(~s([{"Id":1},), ~s({"Id":2}]), "application/json")
    response = exchange(t, port)

    assert response.chunked?
    assert Jason.decode!(response.body) == [%{"id" => 1}, %{"id" => 2}]
    assert_trailers(response)
  end

  test "an HTTP/1.0 client gets a held body by its length and no trailers", %{tenant: t} do
    pipeline!(t, [@holds])
    port = upstream("held ", "body", "text/plain")
    response = exchange(t, port, "HTTP/1.0")

    refute response.chunked?
    assert response.head =~ "Content-Length: 10"
    assert response.body == "held body!"
  end
end
