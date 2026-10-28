defmodule AlterneraProxy.SystemTest.Http2MockServer do
  @moduledoc """
  A simple HTTP/2 mock server for system tests that require large body handling.

  This server uses Bandit directly without TestServer's dispatch mechanism,
  which has a hardcoded 5-second GenServer.call timeout that causes issues
  with large payloads.

  ## Usage

      # Start the server
      {:ok, port} = Http2MockServer.start()

      # The server handles these endpoints:
      # POST /echo - echoes the request body
      # GET /large/:size_kb - returns a response of specified size
      # POST /store - accepts a body and stores it for later retrieval
      # GET /stored - returns the last stored body

      # Stop the server
      Http2MockServer.stop()
  """

  use Agent
  require Logger

  alias X509.Certificate.Extension

  # Let OS assign a port
  @default_port 0

  def start(opts \\ []) do
    port = Keyword.get(opts, :port, @default_port)

    # Start an Agent to store request bodies for verification
    case Agent.start_link(fn -> %{} end, name: __MODULE__.Store) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
    end

    # Generate self-signed certs for HTTPS and write to temp files
    key = X509.PrivateKey.new_ec(:secp256r1)
    cert = X509.Certificate.self_signed(
      key,
      "/CN=localhost",
      validity: 1,
      extensions: [
        subject_alt_name: Extension.subject_alt_name(["localhost", "127.0.0.1"])
      ]
    )

    key_pem = X509.PrivateKey.to_pem(key)
    cert_pem = X509.Certificate.to_pem(cert)

    # Write certs to temp files (Bandit prefers file paths)
    tmp_dir = System.tmp_dir!()
    key_path = Path.join(tmp_dir, "http2_mock_server_key_#{System.unique_integer([:positive])}.pem")
    cert_path = Path.join(tmp_dir, "http2_mock_server_cert_#{System.unique_integer([:positive])}.pem")

    File.write!(key_path, key_pem)
    File.write!(cert_path, cert_pem)

    # Store paths for cleanup
    Process.put(:http2_mock_server_key_path, key_path)
    Process.put(:http2_mock_server_cert_path, cert_path)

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
        # Get the actual port if we used port 0
        {:ok, {_ip, actual_port}} = ThousandIsland.listener_info(pid)
        Process.put(:http2_mock_server_pid, pid)
        Logger.info("[Http2MockServer] Started on port #{actual_port}")
        {:ok, actual_port}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def stop do
    case Process.get(:http2_mock_server_pid) do
      nil -> :ok
      pid ->
        # Use ThousandIsland.stop since Bandit doesn't export stop/1
        ThousandIsland.stop(pid)
        Process.delete(:http2_mock_server_pid)

        # Clean up temp cert files
        if key_path = Process.get(:http2_mock_server_key_path) do
          File.rm(key_path)
          Process.delete(:http2_mock_server_key_path)
        end

        if cert_path = Process.get(:http2_mock_server_cert_path) do
          File.rm(cert_path)
          Process.delete(:http2_mock_server_cert_path)
        end

        :ok
    end
  end

  def get_stored(key) do
    Agent.get(__MODULE__.Store, fn state -> Map.get(state, key) end)
  end

  def clear_stored do
    Agent.update(__MODULE__.Store, fn _ -> %{} end)
  end

  defmodule Router do
    @moduledoc false
    use Plug.Router

    plug :match
    plug :dispatch

    # Echo endpoint - returns the request body
    post "/echo" do
      {:ok, body, conn} = Plug.Conn.read_body(conn, read_timeout: 120_000)

      conn
      |> put_resp_content_type("application/octet-stream")
      |> send_resp(200, body)
    end

    # Store endpoint - stores body for later retrieval
    post "/store/:key" do
      {:ok, body, conn} = Plug.Conn.read_body(conn, read_timeout: 120_000)

      Agent.update(AlterneraProxy.SystemTest.Http2MockServer.Store, fn state ->
        Map.put(state, key, body)
      end)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, ~s({"stored": true, "size": #{byte_size(body)}}))
    end

    # Large response endpoint
    get "/large/:size_kb" do
      size = String.to_integer(size_kb) * 1024
      data = :crypto.strong_rand_bytes(size)

      conn
      |> put_resp_content_type("application/octet-stream")
      |> send_resp(200, data)
    end

    # Generic POST handler that just accepts body and responds OK
    post _ do
      {:ok, _body, conn} = Plug.Conn.read_body(conn, read_timeout: 120_000)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, ~s({"received": "ok"}))
    end

    # Catch-all
    match _ do
      send_resp(conn, 404, "Not Found")
    end
  end
end
