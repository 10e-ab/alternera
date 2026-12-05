defmodule Alternera.FakeAgent.Server do
  @moduledoc """
  The fake agent's replay, served from the test VM. `fake_agent.sh` is still
  the OS process a turn spawns, signals and kills; when
  `FAKE_AGENT_REPLAY_PORT` names this server it connects over loopback
  instead of starting `fake_agent.escript` in a BEAM of its own, which spared
  each turn about 100 ms of start-up, a turn's largest cost.

  The replay is the escript's own code: its `replay/2` is compiled from
  `fake_agent.escript` and loaded here once, then run per connection with a
  context that writes to the socket. A pause in the replay ends early when
  the script goes away (Stop, the ceiling, a kill), so a held or sleeping
  replay does not outlive its agent.

  Started on first use (`port/0`) and left running for the rest of the run.
  """

  use GenServer

  require Logger

  # Compiled from the escript at run time (`load_replay/0`).
  @compile {:no_warn_undefined, :fake_agent_replay}

  # The FAKE_AGENT_* values fake_agent.sh sends after its arguments, in order.
  @env ~w(FAKE_AGENT_FIXTURE FAKE_AGENT_DELAY_MS FAKE_AGENT_SLEEP_BEFORE_RESULT
          FAKE_AGENT_SLEEP_AT_END FAKE_AGENT_DOCUMENT_ID FAKE_AGENT_HOLD_FILE)

  @dir Path.expand("fake_agent", __DIR__)

  @doc "The loopback port the server listens on, starting it on first use."
  @spec port() :: :inet.port_number()
  def port do
    pid =
      case GenServer.start(__MODULE__, :ok, name: __MODULE__) do
        {:ok, pid} -> pid
        {:error, {:already_started, pid}} -> pid
      end

    GenServer.call(pid, :port)
  end

  @impl true
  def init(:ok) do
    load_replay()

    case :gen_tcp.listen(0, [
           :binary,
           ip: {127, 0, 0, 1},
           active: false,
           reuseaddr: true,
           backlog: 128
         ]) do
      {:ok, listen} ->
        {:ok, port} = :inet.port(listen)
        server = self()
        spawn_link(fn -> accept(listen, server) end)
        {:ok, %{listen: listen, port: port}}

      {:error, reason} = error ->
        Logger.error("Fake agent replay server: could not listen: #{inspect(reason)}")
        {:stop, error}
    end
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, state.port, state}

  defp load_replay do
    if :code.is_loaded(:fake_agent_replay) == false do
      path = String.to_charlist(Path.join(@dir, "fake_agent.escript"))
      {:ok, parts} = :escript.extract(path, [:compile_source])
      {:source, beam} = List.keyfind(parts, :source, 0)
      {:module, :fake_agent_replay} = :code.load_binary(:fake_agent_replay, path, beam)
    end

    :ok
  end

  defp accept(listen, server) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        pid = spawn(fn -> receive(do: (:go -> serve(socket))) end)

        case :gen_tcp.controlling_process(socket, pid) do
          :ok ->
            send(pid, :go)

          {:error, reason} ->
            Logger.error(
              "Fake agent replay server: could not hand over a connection: #{inspect(reason)}"
            )

            Process.exit(pid, :kill)
            :gen_tcp.close(socket)
        end

        accept(listen, server)

      {:error, reason} ->
        Logger.error("Fake agent replay server: accept failed: #{inspect(reason)}")
        exit({:accept_failed, reason})
    end
  end

  defp serve(socket) do
    case read_header(socket, "") do
      {:ok, args, env} ->
        :ok = :inet.setopts(socket, active: true)
        run(socket, args, env)

      {:error, reason} ->
        Logger.error("Fake agent replay server: no header from the script: #{inspect(reason)}")
    end

    :gen_tcp.close(socket)
  end

  defp run(socket, args, env) do
    ctx = %{
      dir: String.to_charlist(Path.join(@dir, "fixtures")),
      env: fn name -> Map.get(env, List.to_string(name), false) end,
      out: fn iodata -> write(socket, iodata) end,
      sleep: fn ms -> pause(socket, ms) end,
      warn: fn format, format_args ->
        Logger.warning(IO.chardata_to_string(:io_lib.format(format, format_args)))
      end
    }

    :ok = :fake_agent_replay.replay(args, ctx)
  catch
    :exit, :script_gone ->
      :ok

    kind, reason ->
      Logger.error(
        "Fake agent replay server: the replay failed: " <>
          Exception.format(kind, reason, __STACKTRACE__)
      )
  end

  # The script was killed or stopped: the rest of the replay has no reader.
  defp write(socket, iodata) do
    case :gen_tcp.send(socket, iodata) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.debug("Fake agent replay server: the script went away (#{inspect(reason)})")
        exit(:script_gone)
    end
  end

  defp pause(socket, ms) do
    receive do
      {:tcp_closed, ^socket} ->
        Logger.debug("Fake agent replay server: the script went away during a pause")
        exit(:script_gone)
    after
      ms -> :ok
    end
  end

  # `argc\0arg\0…\0` then one value per `@env` name, each `\0`-terminated;
  # an empty value is an unset variable.
  defp read_header(socket, buffer) do
    fields = buffer |> :binary.split(<<0>>, [:global]) |> Enum.drop(-1)

    with [count | rest] <- fields,
         {argc, ""} <- Integer.parse(count),
         true <- length(rest) >= argc + length(@env) do
      {args, values} = Enum.split(rest, argc)

      env =
        for {name, value} <- Enum.zip(@env, values), value != "", into: %{} do
          {name, String.to_charlist(value)}
        end

      {:ok, Enum.map(args, &String.to_charlist/1), env}
    else
      _incomplete ->
        case :gen_tcp.recv(socket, 0, 10_000) do
          {:ok, data} -> read_header(socket, buffer <> data)
          {:error, _reason} = error -> error
        end
    end
  end
end
