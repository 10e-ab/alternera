defmodule AlterneraProxy.SystemTest.ControllableMockServer do
  @moduledoc """
  A controllable HTTP/2 mock server for testing edge cases like:
  - Partial response sending with delays (simulate timeout scenarios)
  - Slow streaming with configurable chunk delays
  - SHA256 hash verification endpoints
  - Connection abort scenarios

  This server is specifically designed to reproduce the HTTP/2 corruption bug
  where partial data is sent before a timeout, followed by HTTP/1.1 fallback.

  ## Usage

      # Start the server
      {:ok, port} = ControllableMockServer.start()

      # The server handles these endpoints:
      # GET /partial/:bytes/:delay_ms - Send bytes, then delay (triggers timeout)
      # GET /file/:size_kb - Send file with SHA256 hash in header
      # GET /slow/:size_kb/:chunk_delay_ms - Slow streaming response
      # GET /abort-after/:bytes - Send bytes, then abort connection
      # GET /large/:size_kb - Random data of specified size

      # Stop the server
      ControllableMockServer.stop()
  """

  use Agent
  require Logger

  alias X509.Certificate.Extension

  # Let OS assign a port
  @default_port 0

  def start(opts \\ []) do
    port = Keyword.get(opts, :port, @default_port)

    # Start an Agent to store test state
    case Agent.start_link(fn -> %{requests: [], abort_after_bytes: nil} end,
           name: __MODULE__.State
         ) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    # Generate self-signed certs for HTTPS and write to temp files
    key = X509.PrivateKey.new_ec(:secp256r1)

    cert =
      X509.Certificate.self_signed(
        key,
        "/CN=localhost",
        validity: 1,
        extensions: [
          subject_alt_name:
            Extension.subject_alt_name(["localhost", "127.0.0.1"])
        ]
      )

    key_pem = X509.PrivateKey.to_pem(key)
    cert_pem = X509.Certificate.to_pem(cert)

    # Write certs to temp files (Bandit prefers file paths)
    tmp_dir = System.tmp_dir!()

    key_path =
      Path.join(tmp_dir, "controllable_mock_key_#{System.unique_integer([:positive])}.pem")

    cert_path =
      Path.join(tmp_dir, "controllable_mock_cert_#{System.unique_integer([:positive])}.pem")

    File.write!(key_path, key_pem)
    File.write!(cert_path, cert_pem)

    # Store paths for cleanup
    Process.put(:controllable_mock_key_path, key_path)
    Process.put(:controllable_mock_cert_path, cert_path)

    bandit_opts = [
      plug: __MODULE__.Router,
      port: port,
      scheme: :https,
      keyfile: key_path,
      certfile: cert_path,
      startup_log: false,
      http_2_options: [
        default_local_settings: [max_concurrent_streams: 100]
      ]
    ]

    case Bandit.start_link(bandit_opts) do
      {:ok, pid} ->
        {:ok, {_ip, actual_port}} = ThousandIsland.listener_info(pid)
        Process.put(:controllable_mock_pid, pid)
        Logger.info("[ControllableMockServer] Started on port #{actual_port}")
        {:ok, actual_port}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def stop do
    case Process.get(:controllable_mock_pid) do
      nil ->
        :ok

      pid ->
        ThousandIsland.stop(pid)
        Process.delete(:controllable_mock_pid)

        if key_path = Process.get(:controllable_mock_key_path) do
          File.rm(key_path)
          Process.delete(:controllable_mock_key_path)
        end

        if cert_path = Process.get(:controllable_mock_cert_path) do
          File.rm(cert_path)
          Process.delete(:controllable_mock_cert_path)
        end

        :ok
    end
  end

  @doc """
  Get recorded requests for verification.
  """
  def get_requests do
    Agent.get(__MODULE__.State, fn state -> state.requests end)
  end

  @doc """
  Clear recorded requests.
  """
  def clear_requests do
    Agent.update(__MODULE__.State, fn state -> %{state | requests: []} end)
  end

  @doc """
  Generate test data of specified size with SHA256 hash.
  Returns {data, sha256_hex}.
  """
  def generate_test_data(size_bytes) do
    data = :crypto.strong_rand_bytes(size_bytes)
    sha256 = :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
    {data, sha256}
  end

  defmodule Router do
    @moduledoc false
    use Plug.Router
    require Logger

    plug :match
    plug :dispatch

    # Partial response with delay - simulates timeout after partial data
    # GET /partial/:bytes/:delay_ms - Send bytes, then sleep for delay_ms
    get "/partial/:bytes/:delay_ms" do
      bytes = String.to_integer(bytes)
      delay = String.to_integer(delay_ms)

      # Record this request
      record_request(conn, :partial, %{bytes: bytes, delay: delay})

      # Generate partial data
      partial_data = :crypto.strong_rand_bytes(bytes)
      sha256 = :crypto.hash(:sha256, partial_data) |> Base.encode16(case: :lower)

      # Total response will have more data, but we'll delay after sending partial
      total_size = bytes * 2

      conn =
        conn
        |> put_resp_content_type("application/octet-stream")
        |> put_resp_header("x-sha256-partial", sha256)
        |> put_resp_header("x-expected-size", Integer.to_string(total_size))
        |> send_chunked(200)

      # Send partial data
      {:ok, conn} = chunk(conn, partial_data)

      # Sleep to trigger client timeout
      Process.sleep(delay)

      # Try to send remaining data (may fail if client disconnected)
      remaining_data = :crypto.strong_rand_bytes(bytes)

      case chunk(conn, remaining_data) do
        {:ok, conn} -> conn
        {:error, _} -> conn
      end
    end

    # File endpoint with SHA256 hash for verification
    # GET /file/:size_kb - Send file of specified size with hash header
    get "/file/:size_kb" do
      size = String.to_integer(size_kb) * 1024
      data = :crypto.strong_rand_bytes(size)
      sha256 = :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

      record_request(conn, :file, %{size_kb: size_kb})

      conn
      |> put_resp_content_type("application/octet-stream")
      |> put_resp_header("x-sha256", sha256)
      |> put_resp_header("x-content-size", Integer.to_string(size))
      |> send_resp(200, data)
    end

    # Slow streaming endpoint - configurable delay between chunks
    # GET /slow/:size_kb/:chunk_delay_ms - Stream with delays between 16KB chunks
    get "/slow/:size_kb/:chunk_delay_ms" do
      size = String.to_integer(size_kb) * 1024
      delay = String.to_integer(chunk_delay_ms)
      # 16KB chunks
      chunk_size = 16_384

      record_request(conn, :slow, %{size_kb: size_kb, delay: delay})

      # Generate all data upfront so we can compute hash
      data = :crypto.strong_rand_bytes(size)
      sha256 = :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

      conn =
        conn
        |> put_resp_content_type("application/octet-stream")
        |> put_resp_header("x-sha256", sha256)
        |> put_resp_header("x-content-size", Integer.to_string(size))
        |> send_chunked(200)

      # Send in chunks with delays
      send_slow_chunks(conn, data, chunk_size, delay)
    end

    defp send_slow_chunks(conn, <<>>, _chunk_size, _delay), do: conn

    defp send_slow_chunks(conn, data, chunk_size, delay) do
      {chunk_data, rest} = split_binary(data, min(chunk_size, byte_size(data)))

      case chunk(conn, chunk_data) do
        {:ok, conn} ->
          if byte_size(rest) > 0, do: Process.sleep(delay)
          send_slow_chunks(conn, rest, chunk_size, delay)

        {:error, _} ->
          conn
      end
    end

    defp split_binary(binary, size) when byte_size(binary) <= size do
      {binary, <<>>}
    end

    defp split_binary(binary, size) do
      <<chunk::binary-size(^size), rest::binary>> = binary
      {chunk, rest}
    end

    # Abort after sending specific bytes - for testing RST_STREAM scenarios
    # GET /abort-after/:bytes - Send bytes, then close connection abruptly
    get "/abort-after/:bytes" do
      bytes = String.to_integer(bytes)
      data = :crypto.strong_rand_bytes(bytes)

      record_request(conn, :abort, %{bytes: bytes})

      conn =
        conn
        |> put_resp_content_type("application/octet-stream")
        |> send_chunked(200)

      # Send the data
      {:ok, conn} = chunk(conn, data)

      # Force connection close - this will be handled differently by Bandit
      # but the effect is the connection terminates after partial data
      throw({:close_connection, conn})
    end

    # Large random data endpoint (same as Http2MockServer for compatibility)
    get "/large/:size_kb" do
      size = String.to_integer(size_kb) * 1024
      data = :crypto.strong_rand_bytes(size)
      sha256 = :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

      record_request(conn, :large, %{size_kb: size_kb})

      conn
      |> put_resp_content_type("application/octet-stream")
      |> put_resp_header("x-sha256", sha256)
      |> send_resp(200, data)
    end

    # Echo endpoint for POST with SHA256 verification
    post "/echo" do
      {:ok, body, conn} = Plug.Conn.read_body(conn, read_timeout: 120_000)
      sha256 = :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)

      record_request(conn, :echo, %{size: byte_size(body), sha256: sha256})

      conn
      |> put_resp_content_type("application/octet-stream")
      |> put_resp_header("x-sha256", sha256)
      |> put_resp_header("x-received-size", Integer.to_string(byte_size(body)))
      |> send_resp(200, body)
    end

    # Generic POST handler
    post _ do
      {:ok, body, conn} = Plug.Conn.read_body(conn, read_timeout: 120_000)

      record_request(conn, :post, %{path: conn.request_path, size: byte_size(body)})

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, ~s({"received": #{byte_size(body)}}))
    end

    # Health check
    get "/health" do
      send_resp(conn, 200, "OK")
    end

    # Catch-all
    match _ do
      send_resp(conn, 404, "Not Found")
    end

    defp record_request(conn, type, metadata) do
      request = %{
        type: type,
        method: conn.method,
        path: conn.request_path,
        metadata: metadata,
        timestamp: DateTime.utc_now()
      }

      Agent.update(AlterneraProxy.SystemTest.ControllableMockServer.State, fn state ->
        %{state | requests: [request | state.requests]}
      end)
    end
  end
end
