defmodule AlterneraProxy.Conformance.OkUpstream do
  @moduledoc """
  Upstream for conformance runs: a Bandit HTTP/1.1 server on an ephemeral
  127.0.0.1 port that drains the request body and answers `200 OK` to every
  method and path.

  h2spec's `generic` cases need `GET /` and `POST /` to succeed; everything
  else a suite sends is a malformed-frame case the proxy must answer (or
  refuse) on its own, before anything reaches the upstream.
  """

  @behaviour Plug

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    conn
    |> drain_body()
    # testssl-reverse grades the response it gets THROUGH the listener, and
    # two of its findings are about this origin, not the proxy: `HSTS` asks
    # for the header, and `BREACH` flags any compressed body. Send the header
    # and (below) turn Bandit's default compression off so neither is
    # permanent fixture noise in the TLS matrix.
    |> Plug.Conn.put_resp_header("strict-transport-security", "max-age=31536000")
    |> Plug.Conn.send_resp(200, "OK")
  end

  defp drain_body(conn) do
    case Plug.Conn.read_body(conn, length: 16_000_000) do
      {:ok, _body, conn} -> conn
      {:more, _chunk, conn} -> drain_body(conn)
    end
  end

  @doc """
  Starts the server linked to the caller. Returns `{:ok, pid, port}`.
  """
  def start_link do
    with {:ok, pid} <-
           Bandit.start_link(
             plug: __MODULE__,
             scheme: :http,
             ip: {127, 0, 0, 1},
             port: 0,
             startup_log: false,
             http_options: [compress: false]
           ),
         {:ok, {_ip, port}} <- ThousandIsland.listener_info(pid) do
      {:ok, pid, port}
    end
  end

  def stop(pid) when is_pid(pid) do
    Process.unlink(pid)
    Process.exit(pid, :shutdown)
    :ok
  end
end
