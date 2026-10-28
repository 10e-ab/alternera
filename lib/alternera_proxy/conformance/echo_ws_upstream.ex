defmodule AlterneraProxy.Conformance.EchoWsUpstream do
  @moduledoc """
  Upstream for the Autobahn server-role run: a Bandit server on an
  ephemeral 127.0.0.1 port that upgrades every request to a WebSocket echo
  (`AlterneraProxy.Conformance.EchoWsHandler`) and answers `200 OK` to
  anything that is not an upgrade.

  ## Why in-process rather than `wstest -m echoserver`

  Autobahn ships an echo server, but `echo.py`'s `EchoServerFactory` sets
  no `perMessageCompressionAccept`, so it never negotiates
  permessage-deflate and the fuzzer marks every 12.\\* / 13.\\* case
  `UNIMPLEMENTED` — roughly 200 of the ~500 cases, the half that exercises
  RFC 7692 through the relay. `wstest -m testeeserver` does negotiate it,
  but costs a second container and a published port. Bandit does it in
  process, is already a dependency, and is itself green against Autobahn.

  ## Limits

  The limits below are deliberately generous: this fixture is scaffolding,
  not the thing under test, so it must never be the reason a case goes
  red. Autobahn's 9.\\* cases send 16 MiB messages (Bandit defaults to
  8 MiB per frame and per fragmented message) and the 12.\\* / 13.\\*
  cases send highly compressible payloads that exceed Bandit's default
  25:1 inflate ratio.
  """

  alias AlterneraProxy.Conformance.EchoWsHandler

  @behaviour Plug

  # Autobahn's largest case payload is 16 MiB; leave headroom.
  @max_bytes 20_000_000
  # 9.* sends 16 MiB messages that would otherwise trip Bandit's inflate
  # guard once compressed; the relay is what we are measuring, not this.
  @max_inflate_ratio 1_000

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    if upgrade?(conn) do
      conn
      |> WebSockAdapter.upgrade(EchoWsHandler, nil,
        compress: true,
        max_frame_size: @max_bytes,
        validate_utf8: true,
        timeout: 120_000
      )
      |> Plug.Conn.halt()
    else
      Plug.Conn.send_resp(conn, 200, "OK")
    end
  end

  defp upgrade?(conn) do
    conn
    |> Plug.Conn.get_req_header("upgrade")
    |> Enum.any?(&(String.downcase(&1) =~ "websocket"))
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
             websocket_options: [
               compress: true,
               max_frame_size: @max_bytes,
               max_fragmented_message_size: @max_bytes,
               max_inflate_ratio: @max_inflate_ratio,
               validate_text_frames: true,
               log_protocol_errors: false
             ]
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
