defmodule AlterneraProxy.SSL.CertificateExtractorCloseRaceTest do
  @moduledoc """
  `extract_from_host/3` against a local TLS listener that closes the
  connection the instant its own handshake completes.

  `:ssl.connect/4` returns for the client as soon as it has sent its Finished,
  so such a server used to win the race against the `:ssl.peercert/1` that
  followed: the client's TLS connection process handles close_notify and
  terminates, and OTP answers the gen_statem call into a dead process with
  `{:error, :closed}` — surfacing in the SSL Verification tab as
  "Connection failed: :closed". Measured before the fix: with no pause between
  connect and peercert 20/20 succeeded, with a 5 ms pause 20/20 failed.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.ReverseProxyTestHelpers
  alias AlterneraProxy.SSL.CertificateExtractor

  setup do
    cert = ReverseProxyTestHelpers.generate_self_signed_cert("localhost")

    dir =
      Path.join(System.tmp_dir!(), "alternera_extract_race_#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    certfile = Path.join(dir, "cert.pem")
    keyfile = Path.join(dir, "key.pem")
    File.write!(certfile, cert.cert_pem)
    File.write!(keyfile, cert.key_pem)

    {:ok, lsock} =
      :ssl.listen(0,
        certfile: certfile,
        keyfile: keyfile,
        active: false,
        mode: :binary,
        reuseaddr: true
      )

    {:ok, {_addr, port}} = :ssl.sockname(lsock)
    acceptor = spawn(fn -> accept_loop(lsock) end)

    on_exit(fn ->
      :ssl.close(lsock)
      Process.exit(acceptor, :kill)
      File.rm_rf(dir)
    end)

    {:ok, port: port, fingerprint: cert.fingerprint_sha256}
  end

  # Closes the moment the handshake is done — no recv, no grace.
  defp accept_loop(lsock) do
    with {:ok, tsock} <- :ssl.transport_accept(lsock),
         {:ok, ssock} <- :ssl.handshake(tsock, 5_000) do
      :ssl.close(ssock)
    end

    accept_loop(lsock)
  end

  test "extracts from a host that closes right after the handshake", %{
    port: port,
    fingerprint: fingerprint
  } do
    assert {:ok, cert_info} = CertificateExtractor.extract_from_host("localhost", port, 5_000)
    assert cert_info.fingerprint_sha256 == fingerprint
    assert cert_info.subject =~ "CN=localhost"
  end

  test "reading the certificate off the socket afterwards loses to this server", %{port: port} do
    # Pins the fixture as genuinely adversarial: this is the strategy the
    # extractor used to use, and against this server it cannot work. The
    # `{:ssl_closed, _}` message makes the loss deterministic rather than a
    # matter of scheduling — once it has arrived the client's TLS connection
    # process is gone, and OTP answers a gen_statem call into it with
    # `{:error, :closed}`.
    opts = [
      verify: :verify_none,
      server_name_indication: ~c"localhost",
      customize_hostname_check: [match_fun: fn _, _ -> true end]
    ]

    assert {:ok, socket} = :ssl.connect(~c"localhost", port, opts, 5_000)
    assert_receive {:ssl_closed, ^socket}, 5_000
    assert {:error, :closed} = :ssl.peercert(socket)
    :ssl.close(socket)
  end

  test "leaves nothing behind in the caller's mailbox", %{port: port} do
    # The caller is usually a LiveView, where a stray message reaches
    # `handle_info/2`: neither the handshake captures nor OTP's own
    # `{:ssl_closed, _}` (the socket is opened passive) may survive the call.
    assert {:ok, _} = CertificateExtractor.extract_from_host("localhost", port, 5_000)
    refute_receive _, 100
  end

  test "parse_certificate/1 hands back an exception struct the caller cannot interpolate" do
    # This is the value `extract_from_host/3` used to pass straight through as
    # `{:error, reason}`, which then raised `Protocol.UndefinedError` in the
    # LiveViews that interpolate it into a flash message.
    assert {:error, error} = CertificateExtractor.parse_certificate(<<0, 1, 2, 3>>)
    assert_raise Protocol.UndefinedError, fn -> "#{error}" end
  end

  test "a refused connection is reported as a string, not a raw reason" do
    {:ok, lsock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, {_addr, port}} = :inet.sockname(lsock)
    :ok = :gen_tcp.close(lsock)

    assert {:error, message} = CertificateExtractor.extract_from_host("localhost", port, 2_000)
    assert is_binary(message)
    # Interpolating is what the LiveView callers do with this value.
    assert "#{message}" =~ ~r/Connection (refused|failed)/
  end
end
