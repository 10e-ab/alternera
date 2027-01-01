defmodule Alternera.Proxy.ConnectMockedHeadTest do
  @moduledoc """
  An intercepted tunnel answered from a test's mock (`Connect.dispatch_mocked_stream/6`)
  is kept alive, so an answer to a HEAD carries its length and no body, the
  error answers included (an unknown test id answers 404), and a 205 says
  Content-Length 0: a body written after the head would be read by the
  client as its next response.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Proxy.Connect
  alias Alternera.Proxy.DraftCall
  alias Alternera.Repo
  alias Alternera.TestHelpers
  alias Alternera.Testing.Test
  alias Ecto.Adapters.SQL.Sandbox

  test "a HEAD answered 404 for an unknown test has no body, and the next answer follows" do
    {server, client} = tls_pair()
    serve_mocked(server, Ecto.UUID.generate(), %{})

    :ok = :ssl.send(client, "HEAD / HTTP/1.1\r\nHost: mocked.example\r\n\r\n")
    {status, headers, rest} = read_head(client, "")
    assert status =~ "404"
    length = headers |> Map.fetch!("content-length") |> String.to_integer()
    assert length > 0
    assert rest == ""

    :ok = :ssl.send(client, "GET / HTTP/1.1\r\nHost: mocked.example\r\n\r\n")
    {status, _headers, _rest} = read_head(client, rest)
    assert status =~ ~r/^HTTP\/1\.1 404/

    :ssl.close(client)
  end

  test "a 205 from a mock says Content-Length 0 and sends no body" do
    tenant = TestHelpers.create_tenant()

    mock =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "reset content",
        type: :mock,
        enabled: true,
        priority: 100,
        status_code: 205,
        response_text_body: "a body a 205 must not carry"
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {server, client} = tls_pair()
    serve_mocked(server, mock.id, %{tenant_id: tenant.id})

    :ok = :ssl.send(client, "GET / HTTP/1.1\r\nHost: mocked.example\r\n\r\n")
    {status, headers, rest} = read_head(client, "")
    assert status =~ ~r/^HTTP\/1\.1 205/
    assert headers["content-length"] == "0"
    assert rest == ""

    :ok = :ssl.send(client, "GET / HTTP/1.1\r\nHost: mocked.example\r\n\r\n")
    {status, _headers, _rest} = read_head(client, rest)
    assert status =~ ~r/^HTTP\/1\.1 205/

    :ssl.close(client)
  end

  test "a request that names a draft is refused, not answered from the mock" do
    {server, client} = tls_pair()
    serve_mocked(server, Ecto.UUID.generate(), %{})
    token = DraftCall.mint()

    request = "GET / HTTP/1.1\r\nHost: mocked.example\r\nAlternera-Draft: #{token}\r\n\r\n"
    :ok = :ssl.send(client, request)
    {status, headers, _rest} = read_head(client, "")
    assert status =~ ~r/^HTTP\/1\.1 403/
    assert headers["cache-control"] == "private, no-store"

    :ssl.close(client)
  end

  # The line that names the request is built only when info is logged, which
  # no test does by default: it once raised on the request target, and every
  # mocked tunnel of an installation that logs at info was closed unanswered.
  test "a request is answered when info is logged" do
    Logger.put_module_level(Connect, :info)
    on_exit(fn -> Logger.delete_module_level(Connect) end)

    {server, client} = tls_pair()
    serve_mocked(server, Ecto.UUID.generate(), %{})

    :ok = :ssl.send(client, "GET /served?token=s3cret HTTP/1.1\r\nHost: mocked.example\r\n\r\n")
    {status, _headers, _rest} = read_head(client, "")
    assert status =~ ~r/^HTTP\/1\.1 404/

    :ssl.close(client)
  end

  # Answers the tunnel's requests from `test_id`'s mock in a process of its
  # own, allowed this test's database connection.
  defp serve_mocked(server, test_id, auth_info) do
    handler =
      spawn(fn ->
        receive do
          :go ->
            Connect.dispatch_mocked_stream(
              server,
              "mocked.example",
              443,
              test_id,
              "127.0.0.1",
              auth_info
            )
        end
      end)

    Sandbox.allow(Repo, self(), handler)
    :ok = :ssl.controlling_process(server, handler)
    send(handler, :go)
  end

  defp read_head(socket, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, rest] ->
        [status | lines] = String.split(head, "\r\n")

        headers =
          Map.new(lines, fn line ->
            [name, value] = String.split(line, ":", parts: 2)
            {String.downcase(name), String.trim(value)}
          end)

        # Whatever else arrives within a moment would be a body the HEAD
        # must not have.
        rest =
          case :ssl.recv(socket, 0, 300) do
            {:ok, more} -> rest <> more
            {:error, _timeout_or_closed} -> rest
          end

        {status, headers, rest}

      [_partial] ->
        {:ok, data} = :ssl.recv(socket, 0, 5_000)
        read_head(socket, acc <> data)
    end
  end

  defp tls_pair do
    key = X509.PrivateKey.new_ec(:secp256r1)
    cert = X509.Certificate.self_signed(key, "/CN=mocked.example", template: :server)

    {:ok, lsock} =
      :ssl.listen(0,
        cert: X509.Certificate.to_der(cert),
        key: {:ECPrivateKey, X509.PrivateKey.to_der(key)},
        active: false,
        mode: :binary,
        reuseaddr: true
      )

    {:ok, {_addr, port}} = :ssl.sockname(lsock)
    parent = self()

    spawn(fn ->
      {:ok, tsock} = :ssl.transport_accept(lsock, 5_000)
      {:ok, ssock} = :ssl.handshake(tsock, 5_000)
      :ok = :ssl.controlling_process(ssock, parent)
      send(parent, {:server, ssock})
    end)

    {:ok, client} =
      :ssl.connect(
        ~c"127.0.0.1",
        port,
        [verify: :verify_none, active: false, mode: :binary],
        5_000
      )

    server =
      receive do
        {:server, ssock} -> ssock
      after
        5_000 -> flunk("no TLS server socket")
      end

    on_exit(fn -> :ssl.close(lsock) end)
    {server, client}
  end
end
