defmodule Mix.Tasks.TestSsl do
  @moduledoc """
  Mix task to test SSL connections and debug handshake issues.

  Usage: mix test_ssl [hostname]
  """
  use Mix.Task
  require Logger

  @shortdoc "Test SSL connections to debug handshake issues"

  def run(args) do
    # Start the application
    Mix.Task.run("app.start")

    host = List.first(args) || "static.bonniernews.se"

    IO.puts("Testing SSL connections with exact proxy parameters...")
    IO.puts(String.duplicate("=", 60))

    test_host(host)

    # Test a known working host for comparison
    if host != "httpbin.dev" do
      IO.puts("\n" <> String.duplicate("=", 60))
      IO.puts("For comparison, testing httpbin.dev...")
      test_host("httpbin.dev")
    end
  end

  def test_host(host) do
    IO.puts("\n=== Testing SSL connection to #{host} ===\n")

    # First, test if we can connect and get a certificate for this host
    IO.puts("1. Testing certificate generation...")
    test_certificate_generation(host)

    # Test direct SSL connection (client role)
    IO.puts("\n2. Testing direct SSL connection to #{host}:443...")
    test_direct_ssl_client(host)

    # Test acting as SSL server (what proxy does)
    IO.puts("\n3. Testing SSL server handshake (mimicking proxy behavior)...")
    test_ssl_server_handshake(host)
  end

  defp test_certificate_generation(host) do
    # Initialize certificate manager
    case ReactiveProxy.SSL.CertificateManager.init() do
      :ok -> IO.puts("   ✓ Certificate manager initialized")
      error -> IO.puts("   ✗ Failed to init cert manager: #{inspect(error)}")
    end

    # Get certificate for the host
    case ReactiveProxy.SSL.CertificateManager.get_certificate_for_domain(host) do
      {:ok, {_private_key, _certificate}} ->
        IO.puts("   ✓ Successfully generated/loaded certificate for #{host}")

        # Check the actual certificate files
        cert_name = ReactiveProxy.SSL.CertificateManager.get_cert_name_for_host(host)
        cert_file = Path.join("priv/ssl/certs", "#{cert_name}.pem")
        key_file = Path.join("priv/ssl/certs", "#{cert_name}-key.pem")

        IO.puts("   Certificate name: #{cert_name}")
        IO.puts("   Cert file exists: #{File.exists?(cert_file)}")
        IO.puts("   Key file exists: #{File.exists?(key_file)}")

        # Verify cert/key match
        {cert_modulus, _} =
          System.cmd("openssl", ["x509", "-noout", "-modulus", "-in", cert_file])

        {key_modulus, _} = System.cmd("openssl", ["rsa", "-noout", "-modulus", "-in", key_file])

        cert_mod = :crypto.hash(:md5, cert_modulus) |> Base.encode16()
        key_mod = :crypto.hash(:md5, key_modulus) |> Base.encode16()

        if cert_mod == key_mod do
          IO.puts("   ✓ Certificate and key modulus match")
        else
          IO.puts("   ✗ Certificate and key modulus MISMATCH!")
        end

      {:error, reason} ->
        IO.puts("   ✗ Failed to get certificate: #{inspect(reason)}")
    end
  end

  defp test_direct_ssl_client(host) do
    # Test connecting as a client (like the proxy does to upstream)
    ssl_opts = [
      verify: :verify_none,
      server_name_indication: String.to_charlist(host),
      versions: [:tlsv1, :"tlsv1.1", :"tlsv1.2", :"tlsv1.3"],
      log_level: :info
    ]

    IO.puts("   Connecting to #{host}:443...")

    case :ssl.connect(String.to_charlist(host), 443, ssl_opts, 10_000) do
      {:ok, socket} ->
        IO.puts("   ✓ Connected successfully")

        # Get connection info
        case :ssl.connection_information(socket) do
          {:ok, info} ->
            IO.puts("   Protocol: #{inspect(info[:protocol])}")
            IO.puts("   Cipher: #{inspect(info[:selected_cipher_suite])}")

          _ ->
            :ok
        end

        # Send HTTP request
        :ssl.send(socket, "GET / HTTP/1.1\r\nHost: #{host}\r\nConnection: close\r\n\r\n")

        case :ssl.recv(socket, 0, 5000) do
          {:ok, data} ->
            first_line = data |> to_string() |> String.split("\r\n") |> List.first()
            IO.puts("   Response: #{first_line}")

          {:error, reason} ->
            IO.puts("   Failed to read response: #{inspect(reason)}")
        end

        :ssl.close(socket)

      {:error, reason} ->
        IO.puts("   ✗ Connection failed: #{inspect(reason)}")
    end
  end

  defp test_ssl_server_handshake(host) do
    # This mimics what the proxy does when acting as SSL server
    cert_name = ReactiveProxy.SSL.CertificateManager.get_cert_name_for_host(host)
    cert_file = Path.join("priv/ssl/certs", "#{cert_name}.pem")
    key_file = Path.join("priv/ssl/certs", "#{cert_name}-key.pem")

    unless File.exists?(cert_file) and File.exists?(key_file) do
      IO.puts("   ✗ Certificate files don't exist, generating...")
      ReactiveProxy.SSL.CertificateManager.get_certificate_for_domain(host)
    end

    # Create a test server socket
    {:ok, listen_socket} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen_socket)
    IO.puts("   Test server listening on port #{port}")

    # Spawn a client to connect to our test server
    spawn(fn ->
      Process.sleep(100)

      case :gen_tcp.connect(~c"localhost", port, [:binary, active: false]) do
        {:ok, client_socket} ->
          IO.puts("   [Client] Connected to test server")

          # Client initiates SSL handshake
          case :ssl.connect(
                 client_socket,
                 [
                   verify: :verify_none,
                   versions: [:"tlsv1.2", :"tlsv1.3"]
                 ],
                 5000
               ) do
            {:ok, ssl_socket} ->
              IO.puts("   [Client] ✓ SSL handshake successful")
              :ssl.close(ssl_socket)

            {:error, reason} ->
              IO.puts("   [Client] ✗ SSL handshake failed: #{inspect(reason)}")
          end

        {:error, reason} ->
          IO.puts("   [Client] Failed to connect: #{inspect(reason)}")
      end
    end)

    # Accept connection and do SSL handshake (server side)
    case :gen_tcp.accept(listen_socket, 5000) do
      {:ok, socket} ->
        IO.puts("   [Server] Client connected, starting SSL handshake...")

        # These are the exact SSL options used by the proxy
        ssl_opts = [
          certfile: cert_file,
          keyfile: key_file,
          verify: :verify_none,
          fail_if_no_peer_cert: false,
          mode: :binary,
          active: false,
          packet: :raw,
          versions: [:"tlsv1.2", :"tlsv1.3"],
          middlebox_comp_mode: true,
          honor_cipher_order: false
        ]

        IO.puts("   [Server] Using SSL options:")
        IO.puts("   - certfile: #{cert_file}")
        IO.puts("   - keyfile: #{key_file}")
        IO.puts("   - versions: #{inspect(ssl_opts[:versions])}")
        IO.puts("   - middlebox_comp_mode: #{ssl_opts[:middlebox_comp_mode]}")

        case :ssl.handshake(socket, ssl_opts, 10_000) do
          {:ok, ssl_socket} ->
            IO.puts("   [Server] ✓ SSL handshake successful!")

            case :ssl.connection_information(ssl_socket) do
              {:ok, info} ->
                IO.puts("   [Server] Protocol: #{inspect(info[:protocol])}")
                IO.puts("   [Server] Cipher: #{inspect(info[:selected_cipher_suite])}")

              _ ->
                :ok
            end

            :ssl.close(ssl_socket)

          {:error, {:options, :incompatible, incompatible_opts}} ->
            IO.puts("   [Server] ✗ Incompatible SSL options: #{inspect(incompatible_opts)}")

          {:error, {:tls_alert, {:decrypt_error, msg}}} ->
            IO.puts("   [Server] ✗ TLS decrypt error: #{inspect(msg)}")

          {:error, reason} ->
            IO.puts("   [Server] ✗ SSL handshake failed: #{inspect(reason)}")
        end

        :gen_tcp.close(socket)

      {:error, :timeout} ->
        IO.puts("   [Server] ✗ Accept timeout")

      {:error, reason} ->
        IO.puts("   [Server] ✗ Accept failed: #{inspect(reason)}")
    end

    :gen_tcp.close(listen_socket)
  end
end
