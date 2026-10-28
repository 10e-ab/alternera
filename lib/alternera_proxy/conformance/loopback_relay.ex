defmodule AlterneraProxy.Conformance.LoopbackRelay do
  @moduledoc """
  A verbatim TCP relay that dials its upstream from a chosen SOURCE
  address.

  Built for `http-garden-forward`: the garden's driver runs in a container
  and reaches the host as `127.0.0.1`, which is a real tenant's IP-authed
  identity. The forward proxy attributes a connection by its source
  address, so the driver's connections have to *come from* the loopback
  alias bound to the test tenant (`127.0.0.3`, the system tests' address).
  A container cannot bind a host alias; the runner's BEAM can.

      driver (container) ──► host.docker.internal:<listen port>
                                 LoopbackRelay ──► 127.0.0.1:8888  from 127.0.0.3

  ## It must not change the measurement

    * Bytes are spliced in both directions with no parsing, no buffering
      beyond a socket read, and no timeouts — the garden closes its own
      connections after a silence window.
    * A half-close is propagated: EOF from one side becomes
      `:gen_tcp.shutdown(other, :write)`, and the connection ends only when
      both sides have closed. A relay that dropped a FIN would turn a
      proxy that *refused and closed* into one that looks *silent*.
    * One process per connection, linked to the relay, so stopping the
      relay drops every connection and the listen socket together.

  Runs in the RUNNER's BEAM (`mix run --no-start`), never in the proxy's.
  """

  use GenServer

  require Logger

  @type opts :: [
          listen_ip: :inet.ip_address(),
          listen_port: :inet.port_number(),
          connect_host: charlist() | :inet.ip_address(),
          connect_port: :inet.port_number(),
          source_ip: :inet.ip_address(),
          name: GenServer.name()
        ]

  @doc """
  Starts the relay. `:listen_ip`, `:listen_port`, `:connect_port` and
  `:source_ip` are required; `:connect_host` defaults to `{127, 0, 0, 1}`.
  A `:listen_port` of `0` picks a free port (see `port/1`).
  """
  @spec start_link(opts()) :: GenServer.on_start()
  def start_link(opts) do
    {name_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, name_opts)
  end

  @doc """
  Like `start_link/1` but unlinked: a listen failure comes back as
  `{:error, reason}` without also sending the caller an exit signal. The
  runner uses this and stops the relay itself in an `after`.
  """
  @spec start(opts()) :: GenServer.on_start()
  def start(opts) do
    {name_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start(__MODULE__, opts, name_opts)
  end

  @doc "The port the relay is listening on."
  @spec port(GenServer.server()) :: :inet.port_number()
  def port(relay), do: GenServer.call(relay, :port)

  @doc "Stops the relay and every connection it is carrying."
  @spec stop(GenServer.server()) :: :ok
  def stop(relay), do: GenServer.stop(relay, :normal)

  @doc """
  Parses a dotted IPv4/IPv6 address into the tuple `:gen_tcp` wants.
  `{:error, message}` names the value, so an env-var typo is an operator
  message rather than a crash inside the runner.
  """
  @spec parse_ip(String.t()) :: {:ok, :inet.ip_address()} | {:error, String.t()}
  def parse_ip(value) when is_binary(value) do
    case :inet.parse_address(String.to_charlist(value)) do
      {:ok, ip} -> {:ok, ip}
      {:error, :einval} -> {:error, "#{inspect(value)} is not an IP address"}
    end
  end

  # ── GenServer ─────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    listen_ip = Keyword.fetch!(opts, :listen_ip)
    listen_port = Keyword.fetch!(opts, :listen_port)

    target = %{
      host: Keyword.get(opts, :connect_host, {127, 0, 0, 1}),
      port: Keyword.fetch!(opts, :connect_port),
      source_ip: Keyword.fetch!(opts, :source_ip)
    }

    # `exit_on_close: false` on BOTH sockets is the half-close contract:
    # OTP's default closes the local socket the moment the peer's FIN
    # arrives, which would make it impossible to deliver the bytes the
    # other side sends AFTER seeing that FIN (a proxy's response to a
    # request the client finished with a half-close, say).
    listen_opts = [
      :binary,
      ip: listen_ip,
      active: false,
      reuseaddr: true,
      backlog: 64,
      exit_on_close: false
    ]

    case :gen_tcp.listen(listen_port, listen_opts) do
      {:ok, listen_socket} ->
        {:ok, port} = :inet.port(listen_socket)
        relay = self()
        acceptor = spawn_link(fn -> accept_loop(listen_socket, target, relay) end)
        {:ok, %{listen: listen_socket, port: port, acceptor: acceptor, target: target}}

      {:error, reason} ->
        {:stop, {:listen_failed, listen_ip, listen_port, reason}}
    end
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, state.port, state}

  @impl true
  def handle_info({:EXIT, pid, reason}, %{acceptor: pid} = state) do
    # The acceptor only exits when the listen socket is gone (we closed it
    # in terminate) or on something we cannot recover from.
    if reason in [:normal, :shutdown] do
      {:noreply, state}
    else
      Logger.error("[LoopbackRelay] acceptor exited: #{inspect(reason)}")
      {:stop, {:acceptor_exited, reason}, state}
    end
  end

  def handle_info({:EXIT, _connection, _reason}, state), do: {:noreply, state}
  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{listen: listen_socket}) do
    :gen_tcp.close(listen_socket)
    :ok
  end

  # ── acceptor ──────────────────────────────────────────────────────────

  defp accept_loop(listen_socket, target, relay) do
    case :gen_tcp.accept(listen_socket) do
      {:ok, client} ->
        # Linked to the RELAY, not the acceptor, so the acceptor can die
        # without taking live connections with it, and the relay stopping
        # takes everything.
        pid = spawn_link_to(relay, fn -> splice(client, target, relay) end)
        :ok = :gen_tcp.controlling_process(client, pid)
        send(pid, :go)
        accept_loop(listen_socket, target, relay)

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        exit({:accept_failed, reason})
    end
  end

  defp spawn_link_to(linker, fun) do
    spawn(fn ->
      Process.link(linker)
      fun.()
    end)
  end

  # ── per-connection splice ─────────────────────────────────────────────

  defp splice(client, target, relay) do
    receive do
      :go -> :ok
    end

    # The link above carries a relay CRASH to every connection; a normal
    # stop does not travel over a link, so the monitor is what makes
    # `stop/1` drop live connections too.
    relay_ref = Process.monitor(relay)

    connect_opts = [
      :binary,
      active: false,
      ip: target.source_ip,
      nodelay: true,
      exit_on_close: false
    ]

    case :gen_tcp.connect(target.host, target.port, connect_opts, 5_000) do
      {:ok, upstream} ->
        :inet.setopts(client, active: :once)
        :inet.setopts(upstream, active: :once)

        loop(%{
          client: client,
          upstream: upstream,
          client_open: true,
          upstream_open: true,
          relay_ref: relay_ref
        })

      {:error, reason} ->
        # The driver sees a connection that closed with no bytes. The
        # suite's preflight makes this an operator message long before a
        # case can be mis-scored because of it.
        Logger.error(
          "[LoopbackRelay] could not dial #{inspect(target.host)}:#{target.port} " <>
            "from #{:inet.ntoa(target.source_ip)}: #{inspect(reason)}"
        )

        :gen_tcp.close(client)
    end
  end

  defp loop(%{client_open: false, upstream_open: false} = s) do
    :gen_tcp.close(s.client)
    :gen_tcp.close(s.upstream)
    :ok
  end

  defp loop(s) do
    receive do
      {:tcp, socket, data} when socket == s.client ->
        forward(s.upstream, data)
        :inet.setopts(socket, active: :once)
        loop(s)

      {:tcp, socket, data} when socket == s.upstream ->
        forward(s.client, data)
        :inet.setopts(socket, active: :once)
        loop(s)

      {:tcp_closed, socket} when socket == s.client ->
        :gen_tcp.shutdown(s.upstream, :write)
        loop(%{s | client_open: false})

      {:tcp_closed, socket} when socket == s.upstream ->
        :gen_tcp.shutdown(s.client, :write)
        loop(%{s | upstream_open: false})

      {:tcp_error, _socket, _reason} ->
        loop(%{s | client_open: false, upstream_open: false})

      {:DOWN, ref, :process, _relay, _reason} when ref == s.relay_ref ->
        loop(%{s | client_open: false, upstream_open: false})
    end
  end

  defp forward(socket, data) do
    case :gen_tcp.send(socket, data) do
      :ok -> :ok
      # The peer is gone; its close message is already on the way.
      {:error, _reason} -> :ok
    end
  end
end
