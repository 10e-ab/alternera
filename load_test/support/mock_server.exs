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

  Every JSON body it sends is an array (spec 047), so the load profiles'
  body steps, which stream over a root array, work on every answer: GETs
  answer with records, and POST/PUT/PATCH/DELETE with one element saying
  what came (`echo/3`). `/health` stays an object; it is the health check
  and the `request_step` profile's service, not a load endpoint.
  """

  use Plug.Router

  alias LoadTest.JsonPayload

  plug :match
  plug :parse_unless_upload
  plug :dispatch

  @parsers Plug.Parsers.init(
             parsers: [:json],
             pass: ["application/json", "application/octet-stream"],
             json_decoder: Jason
           )

  # Uploads are read and counted as they arrive (`upload/1`), never parsed:
  # they run to 100 MiB, past any parser limit.
  defp parse_unless_upload(%{path_info: ["upload" | _]} = conn, _opts), do: conn
  defp parse_unless_upload(conn, _opts), do: Plug.Parsers.call(conn, @parsers)

  # Protocol is stored in process dictionary during request handling
  # by the server setup, but we default to "unknown" here
  defp protocol do
    Process.get(:mock_server_protocol, "unknown")
  end

  defp send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end

  get "/fast" do
    Process.sleep(20)
    send_json(conn, 200, [%{id: 1, message: "Fast", protocol: protocol()}])
  end

  get "/slow" do
    Process.sleep(300)
    send_json(conn, 200, [%{id: 1, message: "Slow", protocol: protocol()}])
  end

  get "/json" do
    Process.sleep(50)
    send_json(conn, 200, Enum.map(1..10, &%{id: &1, name: "User #{&1}", protocol: protocol()}))
  end

  # The small GET rotation's third endpoint (it was `/health`).
  get "/list" do
    send_json(conn, 200, Enum.map(1..3, &%{id: &1, name: "Item #{&1}"}))
  end

  get "/medium" do
    Process.sleep(70)
    # Generate approximately 73KB of JSON data
    # Each item is ~730 bytes, 100 items = ~73KB
    send_json(conn, 200, Enum.map(1..100, &%{id: &1, data: String.duplicate("x", 700)}))
  end

  post "/small" do
    Process.sleep(30)
    echo(conn, 201, %{method: "POST"})
  end

  put "/small/:id" do
    Process.sleep(30)
    echo(conn, 200, %{method: "PUT", id: id})
  end

  patch "/small/:id" do
    Process.sleep(20)
    echo(conn, 200, %{method: "PATCH", id: id})
  end

  delete "/small/:id" do
    Process.sleep(10)

    send_json(conn, 200, [
      %{method: "DELETE", id: id, deleted: true, protocol: protocol(), timestamp: now()}
    ])
  end

  post "/medium" do
    Process.sleep(50)
    echo(conn, 201, %{method: "POST"})
  end

  put "/medium/:id" do
    Process.sleep(50)
    echo(conn, 200, %{method: "PUT", id: id})
  end

  patch "/medium/:id" do
    Process.sleep(50)
    echo(conn, 200, %{method: "PATCH", id: id})
  end

  # Large payloads: a JSON array of exactly the asked size
  # (`LoadTest.JsonPayload`), sent in chunks of 64 records.
  get "/payload/:size_mb" do
    send_payload(conn, size_mb, 0)
  end

  # The same with 1 ms between chunks (simulates slow network)
  get "/payload/:size_mb/slow" do
    send_payload(conn, size_mb, 1)
  end

  # Large uploads (spec 047): the body is read in 1 MiB pieces and hashed
  # and counted as it arrives, never held, and the answer says what came:
  # `[{"bytes": n, "sha256": "<hex>", "records": r, "marks": m}]`, where
  # `records` counts `"id":` and `marks` counts `"lt":"req"`, the mark the
  # body pipeline profiles put on the request.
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
    send_json(conn, 200, %{status: "healthy"})
  end

  match _ do
    send_json(conn, 404, %{error: "Not found"})
  end

  defp now, do: System.system_time(:millisecond)

  # The answer to a body the mock received: one element saying what the
  # upstream got, so a load run can see what a request-side pipeline step
  # did. `records` counts the objects with an `id` (in nested arrays too,
  # since the transform profiles wrap the array in another), `marks` the
  # objects with `"lt": "req"`, and `first` is the body's first element.
  defp echo(conn, status, fields) do
    body =
      case conn.body_params do
        %{"_json" => json} -> json
        %Plug.Conn.Unfetched{} -> nil
        params -> params
      end

    send_json(conn, status, [
      Map.merge(fields, %{
        protocol: protocol(),
        timestamp: now(),
        records: count_records(body),
        marks: count_marks(body),
        first: if(is_list(body), do: List.first(body), else: body)
      })
    ])
  end

  defp count_records(list) when is_list(list),
    do: list |> Enum.map(&count_records/1) |> Enum.sum()

  defp count_records(%{"id" => _}), do: 1
  defp count_records(_other), do: 0

  defp count_marks(list) when is_list(list), do: list |> Enum.map(&count_marks/1) |> Enum.sum()
  defp count_marks(%{"lt" => "req"}), do: 1
  defp count_marks(_other), do: 0

  defp send_payload(conn, size_mb, delay_ms) do
    # Cap at 100MB for safety
    size_mb = min(String.to_integer(size_mb), 100)
    size_bytes = size_mb * 1024 * 1024

    conn =
      conn
      |> put_resp_content_type("application/json")
      |> put_resp_header("content-length", Integer.to_string(size_bytes))
      |> put_resp_header("x-payload-size-mb", Integer.to_string(size_mb))
      |> send_chunked(200)

    size_bytes
    |> JsonPayload.stream()
    |> Enum.reduce_while(conn, fn chunk, conn ->
      if delay_ms > 0, do: Process.sleep(delay_ms)

      case Plug.Conn.chunk(conn, chunk) do
        {:ok, conn} -> {:cont, conn}
        {:error, :closed} -> {:halt, conn}
      end
    end)
  end

  defp upload(conn) do
    acc = %{
      bytes: 0,
      hash: :crypto.hash_init(:sha256),
      records: JsonPayload.counter(~s("id":)),
      marks: JsonPayload.counter(~s("lt":"req"))
    }

    {conn, acc} = read_upload(conn, acc)

    send_json(conn, 200, [
      %{
        bytes: acc.bytes,
        sha256: acc.hash |> :crypto.hash_final() |> Base.encode16(case: :lower),
        records: JsonPayload.total(acc.records),
        marks: JsonPayload.total(acc.marks)
      }
    ])
  end

  defp read_upload(conn, acc) do
    case Plug.Conn.read_body(conn, length: 1_048_576, read_length: 1_048_576) do
      {:ok, data, conn} -> {conn, take(acc, data)}
      {:more, data, conn} -> read_upload(conn, take(acc, data))
    end
  end

  defp take(acc, data) do
    %{
      bytes: acc.bytes + byte_size(data),
      hash: :crypto.hash_update(acc.hash, data),
      records: JsonPayload.count(acc.records, data),
      marks: JsonPayload.count(acc.marks, data)
    }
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
