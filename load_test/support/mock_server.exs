# Mock server for load testing
# This file is loaded via Code.require_file from the main load_test.exs

defmodule LoadTest.MockServer.CertGenerator do
  @moduledoc """
  Generates self-signed certificates for HTTPS mock servers.
  """

  alias X509.Certificate.Extension

  @cert_dir "priv/mock_server_certs"
  @key_file "server.key"
  @cert_file "server.crt"

  def ensure_certs do
    base_dir = Path.expand(@cert_dir)
    cert_path = Path.join(base_dir, @cert_file)
    key_path = Path.join(base_dir, @key_file)

    if File.exists?(cert_path) and File.exists?(key_path) do
      {:ok, key_path, cert_path}
    else
      generate_certs(base_dir, key_path, cert_path)
    end
  end

  defp generate_certs(base_dir, key_path, cert_path) do
    with :ok <- File.mkdir_p(base_dir),
         private_key <- X509.PrivateKey.new_rsa(2048),
         cert <-
           X509.Certificate.self_signed(
             private_key,
             "/CN=localhost/O=MockServer",
             validity: 365 * 2,
             extensions: [
               subject_alt_name: Extension.subject_alt_name(["localhost", "127.0.0.1", "::1"])
             ]
           ),
         :ok <- File.write(key_path, X509.PrivateKey.to_pem(private_key)),
         :ok <- File.write(cert_path, X509.Certificate.to_pem(cert)) do
      {:ok, key_path, cert_path}
    else
      {:error, reason} -> {:error, reason}
    end
  end
end

defmodule LoadTest.MockServer.Router do
  @moduledoc """
  Simple Plug router for mock HTTP endpoints.
  Protocol is set dynamically based on the server configuration.
  """

  use Plug.Router

  plug :match
  # Uploads (octet-stream) pass unread: `/upload` reads and hashes them itself.
  plug Plug.Parsers,
    parsers: [:json],
    pass: ["application/json", "application/octet-stream"],
    json_decoder: Jason

  plug :dispatch

  # Protocol is stored in process dictionary during request handling
  # by the server setup, but we default to "unknown" here
  defp protocol do
    Process.get(:mock_server_protocol, "unknown")
  end

  get "/fast" do
    Process.sleep(20)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{message: "Fast", protocol: protocol()}))
  end

  get "/slow" do
    Process.sleep(300)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{message: "Slow", protocol: protocol()}))
  end

  get "/json" do
    Process.sleep(50)
    body = %{users: Enum.map(1..10, &%{id: &1, name: "User #{&1}"}), protocol: protocol()}
    conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
  end

  get "/medium" do
    Process.sleep(70)
    # Generate approximately 73KB of JSON data
    # Each item is ~730 bytes, 100 items = ~73KB
    data = Enum.map(1..100, &%{id: &1, data: String.duplicate("x", 700)})
    conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(data))
  end

  # POST endpoint - accepts and echoes back request body
  post "/small" do
    Process.sleep(30)
    body = conn.body_params || %{}

    response = %{
      method: "POST",
      received: body,
      protocol: protocol(),
      timestamp: System.system_time(:millisecond)
    }

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(201, Jason.encode!(response))
  end

  # PUT endpoint - simulates updating a resource
  put "/small/:id" do
    Process.sleep(30)
    body = conn.body_params || %{}

    response = %{
      method: "PUT",
      id: id,
      updated: body,
      protocol: protocol(),
      timestamp: System.system_time(:millisecond)
    }

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(response))
  end

  # PATCH endpoint - simulates partial update
  patch "/small/:id" do
    Process.sleep(20)
    body = conn.body_params || %{}

    response = %{
      method: "PATCH",
      id: id,
      patched: body,
      protocol: protocol(),
      timestamp: System.system_time(:millisecond)
    }

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(response))
  end

  # DELETE endpoint - simulates deleting a resource
  delete "/small/:id" do
    Process.sleep(10)

    response = %{
      method: "DELETE",
      id: id,
      deleted: true,
      protocol: protocol(),
      timestamp: System.system_time(:millisecond)
    }

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(response))
  end

  # Medium POST endpoint - accepts ~73KB payload and echoes size
  post "/medium" do
    Process.sleep(50)
    body = conn.body_params || %{}
    body_size = byte_size(Jason.encode!(body))

    response = %{
      method: "POST",
      received_size: body_size,
      protocol: protocol(),
      timestamp: System.system_time(:millisecond)
    }

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(201, Jason.encode!(response))
  end

  # Medium PUT endpoint - accepts ~73KB payload and echoes size
  put "/medium/:id" do
    Process.sleep(50)
    body = conn.body_params || %{}
    body_size = byte_size(Jason.encode!(body))

    response = %{
      method: "PUT",
      id: id,
      received_size: body_size,
      protocol: protocol(),
      timestamp: System.system_time(:millisecond)
    }

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(response))
  end

  # Medium PATCH endpoint - accepts ~73KB payload and echoes size
  patch "/medium/:id" do
    Process.sleep(50)
    body = conn.body_params || %{}
    body_size = byte_size(Jason.encode!(body))

    response = %{
      method: "PATCH",
      id: id,
      received_size: body_size,
      protocol: protocol(),
      timestamp: System.system_time(:millisecond)
    }

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(response))
  end

  # Large payload endpoints for throughput testing
  # These generate binary data of specified sizes
  get "/payload/:size_mb" do
    size_mb = String.to_integer(size_mb)
    # Cap at 100MB for safety
    size_mb = min(size_mb, 100)
    size_bytes = size_mb * 1024 * 1024

    # Generate payload in chunks to avoid memory issues
    # Use a repeating pattern that's easy to verify
    # 64KB chunks
    chunk_size = 64 * 1024

    chunk =
      :binary.copy(<<0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15>>, div(chunk_size, 16))

    conn =
      conn
      |> put_resp_content_type("application/octet-stream")
      |> put_resp_header("content-length", Integer.to_string(size_bytes))
      |> put_resp_header("x-payload-size-mb", Integer.to_string(size_mb))
      |> send_chunked(200)

    # Stream chunks
    num_chunks = div(size_bytes, chunk_size)
    remaining = rem(size_bytes, chunk_size)

    conn =
      Enum.reduce(1..num_chunks, conn, fn _, conn ->
        case Plug.Conn.chunk(conn, chunk) do
          {:ok, conn} -> conn
          {:error, :closed} -> conn
        end
      end)

    # Send remaining bytes if any
    if remaining > 0 do
      case Plug.Conn.chunk(conn, binary_part(chunk, 0, remaining)) do
        {:ok, conn} -> conn
        {:error, :closed} -> conn
      end
    else
      conn
    end
  end

  # Streaming payload with configurable chunk delay (simulates slow network)
  get "/payload/:size_mb/slow" do
    size_mb = String.to_integer(size_mb)
    size_mb = min(size_mb, 100)
    size_bytes = size_mb * 1024 * 1024

    chunk_size = 64 * 1024

    chunk =
      :binary.copy(<<0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15>>, div(chunk_size, 16))

    conn =
      conn
      |> put_resp_content_type("application/octet-stream")
      |> put_resp_header("content-length", Integer.to_string(size_bytes))
      |> put_resp_header("x-payload-size-mb", Integer.to_string(size_mb))
      |> send_chunked(200)

    num_chunks = div(size_bytes, chunk_size)
    remaining = rem(size_bytes, chunk_size)

    # Add 1ms delay between chunks to simulate network latency
    conn =
      Enum.reduce(1..num_chunks, conn, fn _, conn ->
        Process.sleep(1)

        case Plug.Conn.chunk(conn, chunk) do
          {:ok, conn} -> conn
          {:error, :closed} -> conn
        end
      end)

    if remaining > 0 do
      case Plug.Conn.chunk(conn, binary_part(chunk, 0, remaining)) do
        {:ok, conn} -> conn
        {:error, :closed} -> conn
      end
    else
      conn
    end
  end

  # Large uploads (spec 047, the large-body pipeline profiles): the body is
  # read in 1 MiB pieces and hashed as it arrives, never held, and the answer
  # says what came: `{"bytes": n, "sha256": "<hex>"}`.
  post "/upload" do
    upload(conn)
  end

  put "/upload" do
    upload(conn)
  end

  # The large_body:request profile's Request step (L-7) posts here.
  post "/upload/service" do
    upload(conn)
  end

  get "/health" do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{status: "healthy"}))
  end

  defp upload(conn) do
    {conn, bytes, hash} = read_upload(conn, 0, :crypto.hash_init(:sha256))
    sha = hash |> :crypto.hash_final() |> Base.encode16(case: :lower)

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(%{bytes: bytes, sha256: sha}))
  end

  defp read_upload(conn, bytes, hash) do
    case Plug.Conn.read_body(conn, length: 1_048_576, read_length: 1_048_576) do
      {:ok, data, conn} ->
        {conn, bytes + byte_size(data), :crypto.hash_update(hash, data)}

      {:more, data, conn} ->
        read_upload(conn, bytes + byte_size(data), :crypto.hash_update(hash, data))
    end
  end

  match _ do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(404, Jason.encode!(%{error: "Not found"}))
  end
end

defmodule LoadTest.MockServer do
  @moduledoc """
  Starts mock HTTP/HTTPS servers for load testing.
  """

  alias __MODULE__.CertGenerator

  @default_num_ports 100

  @doc """
  Gracefully stops all mock servers, giving connections time to close.
  Takes a list of {port, pid} tuples from start().
  """
  def stop(servers) when is_list(servers) do
    IO.puts("🛑 Stopping #{length(servers)} mock servers...")

    # Stop each server gracefully - Bandit will drain connections
    Enum.each(servers, fn
      {_port, pid} when is_pid(pid) ->
        if Process.alive?(pid) do
          # Use Supervisor.stop which gives processes time to cleanup
          try do
            Supervisor.stop(pid, :normal, 5000)
          catch
            :exit, _ -> :ok
          end
        end

      _ ->
        :ok
    end)

    # Give a moment for connection close notifications to propagate
    Process.sleep(100)
    IO.puts("✅ Mock servers stopped")
    :ok
  end

  def stop(_), do: :ok

  def start(protocol, opts \\ []) do
    base_port = opts[:base_port] || default_base_port(protocol)
    num_ports = opts[:num_ports] || @default_num_ports

    case protocol do
      :http ->
        start_http_servers(base_port, num_ports)

      :h2c ->
        # h2c (HTTP/2 cleartext) servers for HTTP/2 over plain HTTP
        start_h2c_servers(base_port, num_ports)

      :https ->
        start_https_servers(base_port, num_ports)

      :http2 ->
        # HTTP/2 uses HTTPS servers (ALPN negotiates h2)
        start_https_servers(base_port, num_ports)

      :https1_https2 ->
        # HTTPS1_HTTPS2 uses HTTPS servers for HTTP/2 outbound from proxy
        start_https_servers(base_port, num_ports)
    end
  end

  def default_base_port(:http), do: 9999
  def default_base_port(:h2c), do: 9999
  def default_base_port(:https), do: 9443
  def default_base_port(:http2), do: 9443
  def default_base_port(:https1_https2), do: 9443

  def default_num_ports, do: @default_num_ports

  defp start_http_servers(base_port, num_ports) do
    results =
      Enum.map(0..(num_ports - 1), fn offset ->
        port = base_port + offset

        opts = [
          port: port,
          plug: LoadTest.MockServer.Router,
          scheme: :http,
          startup_log: false,
          thousand_island_options: [num_acceptors: 100]
        ]

        case Bandit.start_link(opts) do
          {:ok, pid} -> {:ok, {port, pid}}
          {:error, reason} -> {:error, {port, reason}}
        end
      end)

    successes = Enum.filter(results, &match?({:ok, _}, &1))
    servers = Enum.map(successes, fn {:ok, server} -> server end)
    ports = Enum.map(servers, fn {port, _pid} -> port end)

    IO.puts(
      "✅ Started #{length(successes)} HTTP mock servers (ports #{base_port}-#{base_port + num_ports - 1})"
    )

    {:ok, ports, servers}
  end

  # Start h2c (HTTP/2 cleartext) servers that accept HTTP/2 over plain TCP
  # These servers accept HTTP/2 connections using the "prior knowledge" method
  # (direct HTTP/2 without TLS ALPN negotiation)
  defp start_h2c_servers(base_port, num_ports) do
    results =
      Enum.map(0..(num_ports - 1), fn offset ->
        port = base_port + offset

        opts = [
          port: port,
          plug: LoadTest.MockServer.Router,
          scheme: :http,
          startup_log: false,
          thousand_island_options: [num_acceptors: 100],
          # Enable HTTP/2 over cleartext (h2c) with prior knowledge mode
          # http_2_options at top level configures HTTP/2 settings
          http_2_options: [
            default_local_settings: [
              max_concurrent_streams: 500
            ]
          ]
        ]

        case Bandit.start_link(opts) do
          {:ok, pid} -> {:ok, {port, pid}}
          {:error, reason} -> {:error, {port, reason}}
        end
      end)

    successes = Enum.filter(results, &match?({:ok, _}, &1))
    servers = Enum.map(successes, fn {:ok, server} -> server end)
    ports = Enum.map(servers, fn {port, _pid} -> port end)

    IO.puts(
      "✅ Started #{length(successes)} h2c (HTTP/2 cleartext) mock servers (ports #{base_port}-#{base_port + num_ports - 1})"
    )

    {:ok, ports, servers}
  end

  defp start_https_servers(base_port, num_ports) do
    case CertGenerator.ensure_certs() do
      {:ok, key_path, cert_path} ->
        results =
          Enum.map(0..(num_ports - 1), fn offset ->
            port = base_port + offset

            opts = [
              port: port,
              plug: LoadTest.MockServer.Router,
              scheme: :https,
              certfile: cert_path,
              keyfile: key_path,
              startup_log: false,
              thousand_island_options: [num_acceptors: 100],
              # Allow more concurrent HTTP/2 streams for load testing
              # NOTE: Don't set initial_window_size - Bandit has a bug where large values
              # cause WINDOW_UPDATE to exceed HTTP/2 max (2^31-1) on subsequent requests
              http_2_options: [
                default_local_settings: [
                  max_concurrent_streams: 500
                ]
              ]
            ]

            case Bandit.start_link(opts) do
              {:ok, pid} -> {:ok, {port, pid}}
              {:error, reason} -> {:error, {port, reason}}
            end
          end)

        successes = Enum.filter(results, &match?({:ok, _}, &1))
        servers = Enum.map(successes, fn {:ok, server} -> server end)
        ports = Enum.map(servers, fn {port, _pid} -> port end)

        IO.puts(
          "✅ Started #{length(successes)} HTTPS mock servers (ports #{base_port}-#{base_port + num_ports - 1})"
        )

        {:ok, ports, servers}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
