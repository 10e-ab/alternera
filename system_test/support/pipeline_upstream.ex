defmodule ReactiveProxy.SystemTest.PipelineUpstream do
  @moduledoc """
  The upstream the pipeline matrix tests talk to: one plain and one TLS
  Bandit listener for the whole test file, on ports that stay put, because
  a reverse site's upstream is fixed when the site is created.

  It answers by path:

    * `/gen/<bytes>/<seed>/<kind>` — a `BodyGen` body (`?length=1` sends a
      content-length, otherwise chunked); `?status=N` sets the status.
    * `/status/<code>` — that status with a short body.
    * anything else — an echo: JSON with the method, path, query string,
      request headers (lower-case names, list values), the request body's
      size and SHA-256 (hex), whether it came chunked, and the body itself
      when it is 64 KiB or less. The response carries
      `x-pipeline-upstream: 1` so a test can tell an upstream answer from a
      pipeline's own.

  The request body is read in 1 MiB pieces and hashed as it arrives, so a
  large upload never sits in memory here either.
  """

  alias ReactiveProxy.SystemTest.BodyGen
  alias X509.Certificate.Extension

  @echo_body_limit 65_536

  defmodule Router do
    @moduledoc false
    @behaviour Plug

    alias ReactiveProxy.SystemTest.PipelineUpstream

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, log), do: PipelineUpstream.handle(conn, log)
  end

  @doc """
  Starts both listeners, detached from the calling process (a `setup_all`
  process exits before the tests run). Returns
  `%{plain: %{scheme: "http", host, port}, tls: %{scheme: "https", host, port}, pids}`.
  """
  def start! do
    {:ok, _} = Application.ensure_all_started(:bandit)
    parent = self()

    holder =
      spawn(fn ->
        log = :ets.new(:pipeline_upstream_log, [:bag, :public])

        {:ok, plain} =
          Bandit.start_link(plug: {Router, log}, port: 0, ip: {127, 0, 0, 1}, startup_log: false)

        {:ok, {_, plain_port}} = ThousandIsland.listener_info(plain)

        %{cert: cert, key: key} = self_signed()

        {:ok, tls} =
          Bandit.start_link(
            plug: {Router, log},
            port: 0,
            ip: {127, 0, 0, 1},
            scheme: :https,
            startup_log: false,
            thousand_island_options: [transport_options: [certs_keys: [%{cert: cert, key: key}]]]
          )

        {:ok, {_, tls_port}} = ThousandIsland.listener_info(tls)
        send(parent, {:upstream_up, self(), plain_port, tls_port, log})

        receive do
          :stop -> :ok
        end
      end)

    receive do
      {:upstream_up, ^holder, plain_port, tls_port, log} ->
        %{
          plain: %{scheme: "http", host: "localhost", port: plain_port},
          tls: %{scheme: "https", host: "localhost", port: tls_port},
          holder: holder,
          log: log
        }
    after
      10_000 -> raise "pipeline upstream did not start"
    end
  end

  @doc "Stops both listeners."
  def stop(%{holder: holder}), do: send(holder, :stop)

  @doc """
  The requests that reached either listener carrying `x-test-request-id:
  test_id`, as `%{method, path, headers}` maps, oldest first. `[]` proves
  a request never got past the proxy.
  """
  def seen(%{log: log}, test_id) do
    log |> :ets.lookup(test_id) |> Enum.map(&elem(&1, 1))
  end

  @doc false
  def handle(conn, log) do
    conn = Plug.Conn.fetch_query_params(conn)

    case Plug.Conn.get_req_header(conn, "x-test-request-id") do
      [test_id | _] ->
        entry = %{method: conn.method, path: conn.request_path, headers: conn.req_headers}
        :ets.insert(log, {test_id, entry})

      [] ->
        :ok
    end

    case conn.path_info do
      ["gen", bytes, seed, kind] -> generated(conn, bytes, seed, kind)
      ["status", code] -> Plug.Conn.send_resp(conn, String.to_integer(code), "status #{code}")
      _ -> echo(conn)
    end
  end

  defp echo(conn) do
    {conn, size, hash, kept} = read_body(conn, 0, :crypto.hash_init(:sha256), [])

    reply = %{
      method: conn.method,
      path: conn.request_path,
      query: conn.query_string,
      headers: Enum.group_by(conn.req_headers, &elem(&1, 0), &elem(&1, 1)),
      body_bytes: size,
      body_sha256: hash |> :crypto.hash_final() |> Base.encode16(case: :lower),
      chunked: Plug.Conn.get_req_header(conn, "transfer-encoding") != [],
      content_length: List.first(Plug.Conn.get_req_header(conn, "content-length")),
      body: if(size <= @echo_body_limit, do: IO.iodata_to_binary(kept), else: nil)
    }

    conn
    |> Plug.Conn.put_resp_header("x-pipeline-upstream", "1")
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(String.to_integer(conn.query_params["status"] || "200"), Jason.encode!(reply))
  end

  defp read_body(conn, size, hash, kept) do
    case Plug.Conn.read_body(conn, length: 1_048_576, read_length: 1_048_576) do
      {:ok, data, conn} ->
        {conn, size + byte_size(data), :crypto.hash_update(hash, data), keep(kept, size, data)}

      {:more, data, conn} ->
        hash = :crypto.hash_update(hash, data)
        read_body(conn, size + byte_size(data), hash, keep(kept, size, data))
    end
  end

  defp keep(kept, size, data) when size + byte_size(data) <= @echo_body_limit, do: [kept, data]
  defp keep(_kept, _size, _data), do: []

  defp generated(conn, bytes, seed, kind) do
    bytes = String.to_integer(bytes)
    seed = String.to_integer(seed)
    kind = String.to_existing_atom(kind)
    status = String.to_integer(conn.query_params["status"] || "200")
    content_type = if kind == :binary, do: "text/plain", else: "application/json"

    conn =
      conn
      |> Plug.Conn.put_resp_header("x-pipeline-upstream", "1")
      |> Plug.Conn.put_resp_content_type(content_type, nil)

    if conn.query_params["length"] == "1" do
      # A content-length answer is built whole: Plug has no streamed body
      # with a length. Fine up to the sizes the tests ask for with a length.
      body = bytes |> BodyGen.stream(seed, kind) |> Enum.to_list() |> IO.iodata_to_binary()
      Plug.Conn.send_resp(conn, status, body)
    else
      conn = Plug.Conn.send_chunked(conn, status)

      Enum.reduce_while(BodyGen.stream(bytes, seed, kind), conn, fn chunk, conn ->
        case Plug.Conn.chunk(conn, chunk) do
          {:ok, conn} -> {:cont, conn}
          {:error, _closed} -> {:halt, conn}
        end
      end)
    end
  end

  defp self_signed do
    key = X509.PrivateKey.new_ec(:secp256r1)

    cert =
      X509.Certificate.self_signed(key, "/CN=localhost",
        template: :server,
        extensions: [
          subject_alt_name: Extension.subject_alt_name(["localhost", "127.0.0.1"])
        ]
      )

    %{cert: X509.Certificate.to_der(cert), key: {:ECPrivateKey, X509.PrivateKey.to_der(key)}}
  end
end
