# Load-test configuration
# Loaded via Code.require_file from load_test.exs (AFTER Mix.install).

defmodule LoadTest.SecureTunnelClient do
  @moduledoc """
  Opens a CONNECT tunnel through the secure forward proxy's TLS leg and hands
  back a ready Mint connection (029 phase 2).

  This is the path Mint cannot dial on its own. `Mint.HTTP.connect/4` with an
  `:https` target through an `:https` proxy raises "nested SSL sessions are
  not supported" — and only after the CONNECT has already succeeded, so there
  is no option that avoids it. The steps are therefore driven by hand:

    1. outer TLS to the proxy port, presenting the run's client certificate
    2. `CONNECT host:port` over it, plus proxy auth when the identity mode
       uses credentials
    3. the inner TLS handshake through `LoadTest.NestedTls`, whose `cb_info`
       transport lets `:ssl` treat the outer socket as its transport
    4. `Mint.HTTP1.initiate/5` or `Mint.HTTP2.initiate/5` over the resulting
       socket

  Step 4 is what keeps this small: Mint refuses to *upgrade* into nested TLS
  but has no objection to *adopting* a socket someone else handshook, so the
  existing HTTP/1 and HTTP/2 clients work unchanged on top of the tunnel.

  Whether the inner TLS terminates at the proxy (interception) or at the
  origin (passthrough) is the PROXY's decision — the client is identical
  either way, which is exactly what makes the two comparable.
  """

  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))

  @connect_timeout 10_000
  @handshake_timeout 10_000

  @doc """
  Open a tunnel to `host:port` and return `{:ok, mint_conn}`.

  Options:

    * `:protocols` — `[:http1]` (default) or `[:http2]`. Drives the inner
      handshake's ALPN offer and which Mint module adopts the socket.
    * `:mode` — Mint's `:passive` (default) or `:active`.

  With `protocols: [:http2]` the negotiated ALPN is ASSERTED rather than
  assumed: the inner handshake's protocol list is decided by the TENANT's
  allowed inbound/outbound protocol settings, so a misconfigured tenant would
  otherwise silently negotiate http/1.1 and report HTTP/1 numbers under an
  HTTP/2 label.
  """
  def connect(host, port, opts \\ []) do
    protocols = Keyword.get(opts, :protocols, [:http1])
    mode = Keyword.get(opts, :mode, :passive)

    with {:ok, outer} <- connect_outer(),
         {:ok, leftover} <- send_connect(outer, host, port),
         {:ok, inner, _proxy} <- handshake_inner(outer, host, protocols, leftover),
         :ok <- assert_alpn(inner, protocols) do
      report_tunnel_mode_once(inner)
      initiate(inner, host, port, protocols, mode)
    end
  end

  @tunnel_mode_table :load_test_tunnel_mode

  @doc """
  Whether the proxy TERMINATED the inner TLS (`:intercepted`) or passed it
  through to the origin (`:passthrough`), read from the inner peer
  certificate.

  Interception is conditional on the tenant having an active CA to forge with,
  so `mtls_proxy_https` silently degrades to passthrough on a tenant without
  one — and would then report "interception" numbers that are really its own
  control's. The certificate settles it: the load test's origins are
  self-signed (issuer == subject), while a proxy-minted leaf is issued BY the
  tenant CA (issuer != subject).
  """
  def tunnel_mode(inner) do
    case :ssl.peercert(inner) do
      {:ok, der} ->
        cert = X509.Certificate.from_der!(der)
        subject = cert |> X509.Certificate.subject() |> X509.RDNSequence.to_string()
        issuer = cert |> X509.Certificate.issuer() |> X509.RDNSequence.to_string()
        if subject == issuer, do: :passthrough, else: :intercepted

      {:error, _reason} ->
        :unknown
    end
  end

  # Checked on the FIRST tunnel only: per-connection certificate inspection
  # would show up in the very measurement this exists to keep honest.
  #
  # The winner is picked with `:ets.insert_new/2` because it is ATOMIC. A
  # read-then-write guard races — every worker in the opening burst reads
  # "not yet reported" before any of them writes, and the line prints once per
  # concurrent connection (10 times at scenario 1, 1000 at scenario 5).
  defp report_tunnel_mode_once(inner) do
    if :ets.whereis(@tunnel_mode_table) != :undefined and
         :ets.insert_new(@tunnel_mode_table, {:reported, true}) do
      mode = tunnel_mode(inner)
      expected = LoadTest.Setup.expected_tunnel_mode()

      cond do
        expected == nil ->
          IO.puts("  Tunnel mode: #{mode}")

        mode == expected ->
          IO.puts("  Tunnel mode: #{mode} (as expected)")

        true ->
          IO.puts(
            "\n#{IO.ANSI.red()}⚠️  TUNNEL MODE MISMATCH: expected #{expected}, got #{mode}." <>
              "\n    Interception needs an ACTIVE CA on the tenant; without one the proxy" <>
              "\n    passes the tunnel through and these numbers are the passthrough" <>
              "\n    control's, under an interception label.#{IO.ANSI.reset()}\n"
          )
      end
    end

    :ok
  end

  # Outer leg: TLS to the proxy port, with the run's bind address and client
  # certificate (LoadTest.Setup decides which apply for this ingress mode).
  defp connect_outer do
    opts =
      LoadTest.Setup.proxy_transport_opts() ++
        [
          mode: :binary,
          active: false,
          packet: :raw,
          versions: [:"tlsv1.3", :"tlsv1.2"]
        ]

    case :ssl.connect(String.to_charlist(@proxy_host), @proxy_port, opts, @connect_timeout) do
      {:ok, outer} -> {:ok, outer}
      {:error, reason} -> {:error, {:outer_tls_failed, reason}}
    end
  end

  defp send_connect(outer, host, port) do
    request =
      "CONNECT #{host}:#{port} HTTP/1.1\r\n" <>
        "Host: #{host}:#{port}\r\n" <>
        LoadTest.Setup.proxy_auth_line() <>
        "\r\n"

    with :ok <- ssl_send(outer, request) do
      read_connect_response(outer, <<>>)
    end
  end

  defp ssl_send(outer, data) do
    case :ssl.send(outer, data) do
      :ok -> :ok
      {:error, reason} -> {:error, {:connect_send_failed, reason}}
    end
  end

  # Reads until the end of the CONNECT response head. Whatever follows it in
  # the same read belongs to the inner handshake and MUST be handed to the
  # transport proxy — it is no longer in the socket to be re-read.
  defp read_connect_response(outer, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, leftover] ->
        if success?(head) do
          {:ok, leftover}
        else
          :ssl.close(outer)
          {:error, {:connect_refused, first_line(head)}}
        end

      [_partial] ->
        case :ssl.recv(outer, 0, @connect_timeout) do
          {:ok, data} ->
            read_connect_response(outer, acc <> data)

          {:error, reason} ->
            :ssl.close(outer)
            {:error, {:connect_response_failed, reason}}
        end
    end
  end

  defp success?(head) do
    case first_line(head) do
      "HTTP/1." <> <<_minor::binary-size(1)>> <> " 2" <> _rest -> true
      _other -> false
    end
  end

  defp first_line(head), do: head |> String.split("\r\n") |> hd()

  defp handshake_inner(outer, host, protocols, leftover) do
    ssl_opts = [
      verify: :verify_none,
      server_name_indication: String.to_charlist(host),
      alpn_advertised_protocols: alpn_for(protocols),
      versions: [:"tlsv1.3", :"tlsv1.2"],
      mode: :binary,
      active: false,
      packet: :raw
    ]

    case LoadTest.NestedTls.connect(outer, ssl_opts, leftover, @handshake_timeout) do
      {:ok, inner, proxy} ->
        {:ok, inner, proxy}

      {:error, reason} ->
        :ssl.close(outer)
        {:error, {:inner_tls_failed, reason}}
    end
  end

  defp alpn_for([:http2]), do: ["h2", "http/1.1"]
  defp alpn_for(_http1), do: ["http/1.1"]

  defp assert_alpn(inner, [:http2]) do
    case :ssl.negotiated_protocol(inner) do
      {:ok, "h2"} ->
        :ok

      other ->
        :ssl.close(inner)
        {:error, {:alpn_not_h2, other}}
    end
  end

  defp assert_alpn(_inner, _protocols), do: :ok

  # Mint adopts the socket we handshook. The scheme is `:https` so Mint drives
  # it through `:ssl` — correct, since the inner socket is a real sslsocket
  # whose transport happens to be our callback module.
  defp initiate(inner, host, port, [:http2], mode) do
    wrap(Mint.HTTP2.initiate(:https, inner, host, port, mode: mode), inner)
  end

  defp initiate(inner, host, port, _http1, mode) do
    wrap(Mint.HTTP1.initiate(:https, inner, host, port, mode: mode), inner)
  end

  defp wrap({:ok, conn}, _inner), do: {:ok, conn}

  defp wrap({:error, reason}, inner) do
    :ssl.close(inner)
    {:error, {:mint_initiate_failed, reason}}
  end
end
