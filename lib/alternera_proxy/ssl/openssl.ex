defmodule AlterneraProxy.SSL.OpenSSL do
  @moduledoc """
  Runs the `openssl` executable with a deadline.

  `System.cmd/3` waits for as long as the program runs, and `openssl` can
  run forever: asked to read a passphrase-protected key it prints a prompt
  and waits for an answer nobody can give. `AlterneraProxy.SSL.CertificateManager`
  mints each leaf in a process of its own and keeps a tenant's mints in
  order, so a call that never returns stops leaf minting for that tenant.
  `cmd/2` kills the program when the deadline passes; `SSL.Pkcs12` opens a
  port of its own, with its own deadline.

  The result has the shape of `System.cmd/3`'s, `{output, exit_status}`,
  with `:timeout` in place of the status when the program was killed, so a
  caller that treats anything but `0` as a failure needs no clause of its
  own for it. A missing executable raises `ErlangError` with `:enoent`, as
  `System.cmd/3` does.

  A call that reads a private key should also pass `no_passphrase/0` in its
  arguments: the program then fails on an encrypted key at once instead of
  prompting, and the deadline is left for what cannot be foreseen.
  """

  require Logger

  @default_timeout_ms 15_000

  @doc """
  Arguments that answer any passphrase prompt with the empty passphrase, so
  an encrypted key is a failed read rather than a prompt. Ignored by
  `openssl` when the key is not encrypted.
  """
  @spec no_passphrase() :: [String.t()]
  def no_passphrase, do: ["-passin", "pass:"]

  @doc """
  Runs `openssl` with `args`.

  Options:

    * `:stderr_to_stdout` — include the program's stderr in the output
      (default `false`, like `System.cmd/3`)
    * `:timeout_ms` — the deadline (default #{@default_timeout_ms})
  """
  @spec cmd([String.t()], keyword()) :: {binary(), non_neg_integer() | :timeout}
  def cmd(args, opts \\ []) when is_list(args) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    executable = System.find_executable("openssl") || :erlang.error(:enoent)

    port =
      Port.open(
        {:spawn_executable, executable},
        [:binary, :exit_status, :hide, {:args, args}] ++ stderr_option(opts)
      )

    deadline = System.monotonic_time(:millisecond) + timeout_ms

    collect(port, [], deadline, timeout_ms, hd(args))
  end

  defp stderr_option(opts) do
    if Keyword.get(opts, :stderr_to_stdout, false), do: [:stderr_to_stdout], else: []
  end

  defp collect(port, acc, deadline, timeout_ms, subcommand) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, chunk}} ->
        collect(port, [acc | [chunk]], deadline, timeout_ms, subcommand)

      {^port, {:exit_status, status}} ->
        {IO.iodata_to_binary(acc), status}
    after
      remaining ->
        kill(port)

        Logger.error(
          "openssl #{subcommand} did not finish within #{timeout_ms}ms; the process was killed"
        )

        {IO.iodata_to_binary(acc), :timeout}
    end
  end

  # Closing the port only closes the program's stdin and stdout, which ends
  # one that is reading stdin and nothing else, so the process is signalled
  # first. `kill` goes through `/bin/sh`: slim images ship it as a shell
  # builtin only.
  defp kill(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} ->
        System.cmd("/bin/sh", ["-c", "kill -KILL #{os_pid}"], stderr_to_stdout: true)

      nil ->
        :ok
    end

    Port.close(port)
  rescue
    # The port may have closed between the timeout and here.
    ArgumentError -> :ok
  after
    flush(port)
  end

  defp flush(port) do
    receive do
      {^port, _message} -> flush(port)
    after
      0 -> :ok
    end
  end
end
