defmodule Alternera.Pipelines.Git do
  @moduledoc """
  Runs the `git` executable against a tenant's repository
  (`Pipelines.GitConnection`), with its credential and a deadline.

  Each run gets a working directory of its own under the system's temp
  directory, readable by this user alone and removed afterwards. It is the
  run's `HOME`, and the system and global git configuration are switched
  off, so nothing of the machine's own git or ssh setup (a user's keys, an
  agent, a credential helper, a `~/.ssh/config`) takes part:

    * **`ssh_key`**: the key is written to a file of mode 0600 there and
      handed to `ssh` with `-i`, `IdentitiesOnly`, `BatchMode` and `-F
      /dev/null`; `SSH_AUTH_SOCK` is unset. With `known_hosts` stored the
      host key is checked against it (`StrictHostKeyChecking=yes`); with
      none, the first key the host shows is taken (`accept-new`) and handed
      back, for the caller to store, so later runs check against it.
    * **`token`**: the username and token reach git through the
      environment and a credential helper given on the command line, never
      through its arguments, so no process list shows the token.
    * **`none`**: a public repository.

  `GIT_ALLOW_PROTOCOL` limits git to the protocols the installation allows
  (`:git_allowed_protocols`, `ssh` and `https` by default), which
  `repository_error/1` checks first, so neither a local path, `file://` nor
  a transport that runs a command (`ext::`) reaches it. `GIT_TERMINAL_PROMPT=0`
  makes a missing credential a failure rather than a prompt, and a run
  that passes its deadline is killed.

  The repository's host gets the check a reverse site's upstream gets
  (`SsrfProtection`): its address, when it is one, on save
  (`repository_error/1`), and before each run the addresses it resolves
  to (`SsrfProtection.resolve_reverse_upstream/3`), so a tenant cannot
  reach the installation's own machine or private network through it
  unless the installation allows the host. Git then connects to the
  address that was checked, not to a second lookup of the name: over
  https `http.curloptResolve` pins it and `http.followRedirects=false`
  keeps a redirect from leading elsewhere; over ssh `HostName` is the
  address and `HostKeyAlias` keeps the host keys under the name.

  Killing git leaves its `ssh` or `git-remote-https` child behind, so
  neither may stall on a silent host: `ssh` gives up after three
  unanswered keep-alives ten seconds apart, and an https transfer below
  1,000 bytes a second for 20 seconds is abandoned.
  """

  require Logger

  alias Alternera.SsrfAllowlist
  alias Alternera.SsrfProtection
  alias Alternera.Vault

  @default_timeout_ms 30_000
  @default_protocols ~w(ssh https)
  @message_max_bytes 1_000
  @default_ports %{"https" => 443, "http" => 80, "ssh" => 22}

  @typedoc "The connection fields a run reads."
  @type connection :: %{
          required(:repository) => String.t(),
          required(:auth) => :ssh_key | :token | :none,
          optional(:username) => String.t() | nil,
          optional(:credential_encrypted) => binary() | nil,
          optional(:known_hosts) => String.t() | nil
        }

  @doc """
  The protocols a repository may be reached by on this installation:
  `:git_allowed_protocols`, else `ssh` and `https`.
  """
  @spec allowed_protocols() :: [String.t()]
  def allowed_protocols,
    do: Application.get_env(:alternera, :git_allowed_protocols, @default_protocols)

  @doc """
  The protocol git would use for `repository`: the scheme of a URL
  (`https://…`, `ssh://…`), `ssh` for the short form `user@host:path`, the
  transport of `<transport>::…` and `file` for anything else, a local path.
  """
  @spec protocol(String.t()) :: String.t()
  def protocol(repository) do
    cond do
      match = Regex.run(~r{\A([A-Za-z][A-Za-z0-9+.-]*)://}, repository) ->
        String.downcase(Enum.at(match, 1))

      match = Regex.run(~r{\A([A-Za-z][A-Za-z0-9+.-]*)::}, repository) ->
        String.downcase(Enum.at(match, 1))

      # git's own rule: a colon before any slash is the scp-like ssh form.
      Regex.match?(~r{\A[^/]+:}, repository) ->
        "ssh"

      true ->
        "file"
    end
  end

  @doc """
  The host and port git connects to for `repository`, `:local` for a path
  or `file://`, or why none can be read.
  """
  @spec endpoint(String.t()) ::
          {:ok, %{host: String.t(), port: pos_integer()}} | :local | {:error, String.t()}
  def endpoint(repository) do
    case protocol(repository) do
      "file" ->
        :local

      protocol when is_map_key(@default_ports, protocol) ->
        if String.contains?(repository, "://"),
          do: url_endpoint(repository, protocol),
          else: scp_endpoint(repository)

      protocol ->
        {:error, "uses #{protocol}, which names no host"}
    end
  end

  defp url_endpoint(repository, protocol) do
    case URI.new(repository) do
      {:ok, %URI{host: host, port: port}} when is_binary(host) and host != "" ->
        {:ok, %{host: host, port: port || Map.fetch!(@default_ports, protocol)}}

      _ ->
        {:error, "is not an address git can read"}
    end
  end

  # `[user@]host:path`, the host in brackets when it is an IPv6 address.
  defp scp_endpoint(repository) do
    case Regex.run(~r{\A(?:[^@/]+@)?(?:\[([^\]/]+)\]|([^:/\[\]]+)):}, repository) do
      [_all, "", host] -> {:ok, %{host: host, port: 22}}
      [_all, host | _] -> {:ok, %{host: host, port: 22}}
      nil -> {:error, "is not an address git can read"}
    end
  end

  @doc """
  Why `repository` cannot be used, or nil: blank, white space or control
  characters, a leading `-` (git would read an option), a protocol the
  installation does not allow, or a host written as an address the
  installation does not let a tenant reach (a name is checked on each run,
  since what it resolves to can change).
  """
  @spec repository_error(String.t() | nil) :: String.t() | nil
  def repository_error(repository) when is_binary(repository) do
    protocol = protocol(repository)

    cond do
      repository == "" ->
        "is needed"

      Regex.match?(~r/[\s[:cntrl:]]/u, repository) ->
        "must not hold spaces or control characters"

      String.starts_with?(repository, "-") ->
        "must not start with '-'"

      protocol not in allowed_protocols() ->
        "uses #{protocol}; this installation reaches a repository over " <>
          Enum.join(allowed_protocols(), " or ")

      message = host_error(repository) ->
        message

      true ->
        nil
    end
  end

  def repository_error(_repository), do: "is needed"

  defp host_error(repository) do
    case endpoint(repository) do
      :local ->
        nil

      {:ok, %{host: host}} ->
        if match?({:ok, _ip}, :inet.parse_ipv6strict_address(String.to_charlist(host))) do
          "names an IPv6 address; the proxy reaches a repository over IPv4, so use a name " <>
            "or an IPv4 address"
        else
          case SsrfProtection.check_reverse_upstream_literal(host,
                 allowlist: SsrfProtection.allowlist()
               ) do
            :ok -> nil
            {:error, reason} -> "host " <> refusal(reason)
          end
        end

      {:error, message} ->
        message
    end
  end

  @doc false
  # Why the SSRF guard refused a host, as the end of a sentence.
  def refusal(reason) when reason in [:loopback_address, :private_ip] do
    "is refused: a loopback or private address must first be allowed in the " <>
      "installation's allowed upstream addresses (#{SsrfAllowlist.where_to_allow()})"
  end

  def refusal(reason) when reason in [:link_local, :metadata_service],
    do: "is refused: a link-local or cloud metadata address is never allowed"

  def refusal(:reserved_upstream_name),
    do:
      "is refused: a plugin of this installation claims the name, and only its own calls reach it"

  def refusal(:dns_resolution_failed), do: "could not be looked up"

  def refusal(reason),
    do:
      "is refused (#{reason |> inspect() |> String.trim_leading(":") |> String.replace("_", " ")})"

  @doc """
  Whether git takes `name` as a branch: names of letters, digits, `.`, `_`
  and `-` between single slashes, none starting with `.` or ending in
  `.lock`, the whole not starting with `-` and not ending in `.`. A
  narrower rule than `git check-ref-format`, which also takes characters a
  file name on another system may not.
  """
  @spec branch_name?(String.t()) :: boolean()
  def branch_name?(name) when is_binary(name) do
    segments = String.split(name, "/")

    Regex.match?(~r{\A[A-Za-z0-9._/-]+\z}, name) and
      not String.starts_with?(name, "-") and
      not String.ends_with?(name, ".") and
      not String.contains?(name, "..") and
      Enum.all?(segments, fn segment ->
        segment != "" and not String.starts_with?(segment, ".") and
          not String.ends_with?(segment, ".lock")
      end)
  end

  def branch_name?(_name), do: false

  @doc """
  The branches of the connection's repository, sorted, by `git ls-remote
  --heads`; the check behind **Test connection**. `known_hosts` is the
  host key taken on this run when none was stored, else nil.
  """
  @spec branches(connection(), keyword()) ::
          {:ok, %{branches: [String.t()], known_hosts: String.t() | nil}}
          | {:error, String.t()}
  def branches(connection, opts \\ []) do
    with {:ok, output, known_hosts} <-
           run(connection, ["ls-remote", "--heads", connection.repository], opts) do
      branches =
        for line <- String.split(output, "\n", trim: true),
            [_sha, "refs/heads/" <> branch] <- [String.split(line, "\t", parts: 2)] do
          branch
        end

      {:ok, %{branches: Enum.sort(branches), known_hosts: known_hosts}}
    end
  end

  @doc """
  Runs `git` with `args` for the connection. Answers the program's standard
  output, with the host key taken on this run when none was stored (else
  nil), or a message saying why it failed: git's own, or the deadline.

  Options:

    * `:timeout_ms` — the deadline (default #{@default_timeout_ms})
    * `:cd` — the directory to run in (default the run's own directory)
  """
  @spec run(connection(), [String.t()], keyword()) ::
          {:ok, binary(), String.t() | nil} | {:error, String.t()}
  def run(connection, args, opts \\ []) do
    with nil <- repository_error(connection.repository),
         {:ok, credential} <- credential(connection),
         {:ok, pin} <- pin(connection.repository) do
      in_work_dir(fn dir ->
        known_hosts_path = Path.join(dir, "known_hosts")
        stored_hosts = blank_to_nil(Map.get(connection, :known_hosts))
        files = %{dir: dir, known_hosts: known_hosts_path, stored_hosts: stored_hosts}

        with :ok <- write_private(known_hosts_path, stored_hosts || ""),
             {:ok, env} <- env(connection, credential, files, pin) do
          case cmd(git_args(connection, pin) ++ args, env, Keyword.put_new(opts, :cd, dir)) do
            {output, 0} ->
              {:ok, output, taken_hosts(stored_hosts, known_hosts_path)}

            {output, status} ->
              message = failure_message(output, status)

              Logger.warning(
                "git #{hd(args)} against #{connection.repository} failed: #{message}"
              )

              {:error, message}
          end
        else
          {:error, reason} = error when is_binary(reason) ->
            error

          {:error, reason} ->
            Logger.error("Could not prepare a git run: #{inspect(reason)}")
            {:error, "could not prepare the run (#{inspect(reason)})"}
        end
      end)
    else
      message when is_binary(message) -> {:error, "The repository #{message}."}
      {:error, _message} = error -> error
    end
  end

  # The address git is to connect to: the host's, once the SSRF guard has
  # checked every address it resolves to. Nil for a path, which tests reach.
  defp pin(repository) do
    case endpoint(repository) do
      :local ->
        {:ok, nil}

      {:ok, %{host: host, port: port}} ->
        case SsrfProtection.resolve_reverse_upstream(host, port,
               allowlist: SsrfProtection.allowlist()
             ) do
          {:ok, [ip | _]} when is_tuple(ip) ->
            {:ok, %{host: host, port: port, ip: to_string(:inet.ntoa(ip))}}

          {:ok, _none} ->
            Logger.warning("Git repository host #{host} has no IPv4 address")
            {:error, "The repository's host has no IPv4 address."}

          {:error, reason} ->
            Logger.warning("Git repository host #{host} refused: #{inspect(reason)}")
            {:error, "The repository's host #{refusal(reason)}."}
        end

      {:error, message} ->
        {:error, "The repository #{message}."}
    end
  end

  defp credential(%{auth: :none}), do: {:ok, nil}

  defp credential(%{credential_encrypted: encrypted}) when is_binary(encrypted) do
    case Vault.safe_decrypt(encrypted) do
      {:ok, credential} ->
        {:ok, credential}

      {:error, reason} ->
        Logger.error("Could not decrypt a git connection's credential: #{inspect(reason)}")
        {:error, "The stored credential cannot be read; enter it again."}
    end
  end

  defp credential(%{auth: :ssh_key}), do: {:error, "No SSH key is stored."}
  defp credential(%{auth: :token}), do: {:error, "No token is stored."}

  # A token reaches git through a helper that prints the environment's
  # values: `-c credential.helper=` empties the list a configuration may
  # have set, and the second adds the one.
  defp git_args(connection, pin), do: credential_args(connection) ++ pin_args(pin)

  defp credential_args(%{auth: :token}) do
    [
      "-c",
      "credential.helper=",
      "-c",
      "credential.helper=!f() { test \"$1\" = get || exit 0; " <>
        "echo username=\"$ALTERNERA_GIT_USERNAME\"; echo password=\"$ALTERNERA_GIT_TOKEN\"; }; f"
    ]
  end

  defp credential_args(_connection), do: []

  # Over http(s) the checked address stands in for the name's lookup, and a
  # redirect may not lead past the check. Over ssh the command carries it.
  defp pin_args(nil), do: []

  defp pin_args(%{host: host, port: port, ip: ip}) do
    ["-c", "http.followRedirects=false", "-c", "http.curloptResolve=#{host}:#{port}:#{ip}"]
  end

  defp env(connection, credential, files, pin) do
    %{dir: dir} = files

    base = [
      {"HOME", dir},
      {"GIT_CONFIG_NOSYSTEM", "1"},
      {"GIT_CONFIG_GLOBAL", "/dev/null"},
      {"GIT_TERMINAL_PROMPT", "0"},
      {"GIT_ALLOW_PROTOCOL", Enum.join(allowed_protocols(), ":")},
      {"SSH_AUTH_SOCK", false},
      {"SSH_ASKPASS", false},
      {"GIT_ASKPASS", false},
      {"GIT_HTTP_LOW_SPEED_LIMIT", "1000"},
      {"GIT_HTTP_LOW_SPEED_TIME", "20"}
    ]

    case connection.auth do
      :ssh_key ->
        key_path = Path.join(dir, "id")

        with :ok <- write_private(key_path, ssh_key(credential)) do
          {:ok, [{"GIT_SSH_COMMAND", ssh_command(key_path, files, pin)} | base]}
        end

      :token ->
        {:ok,
         [
           {"ALTERNERA_GIT_USERNAME", blank_to_nil(Map.get(connection, :username)) || "git"},
           {"ALTERNERA_GIT_TOKEN", String.trim(credential)} | base
         ]}

      :none ->
        {:ok, [{"GIT_SSH_COMMAND", ssh_command(nil, files, pin)} | base]}
    end
  end

  defp ssh_command(key_path, files, pin) do
    checking = if files.stored_hosts, do: "yes", else: "accept-new"

    Enum.join(
      ["ssh", "-F", "/dev/null", "-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes"] ++
        ["-o", "ConnectTimeout=15", "-o", "ServerAliveInterval=10"] ++
        ["-o", "ServerAliveCountMax=3", "-o", "LogLevel=ERROR"] ++
        ["-o", "StrictHostKeyChecking=#{checking}"] ++
        ["-o", "UserKnownHostsFile=#{shell_quote(files.known_hosts)}"] ++
        ssh_pin(pin) ++
        if(key_path, do: ["-i", shell_quote(key_path)], else: []),
      " "
    )
  end

  # The checked address is dialed; the host keys stay under the name, as
  # ssh writes them for a port other than 22 (`[host]:port`).
  defp ssh_pin(nil), do: []

  defp ssh_pin(%{host: host, port: port, ip: ip}) do
    alias_name = if port == 22, do: host, else: "[#{host}]:#{port}"

    ["-o", "HostName=#{ip}", "-o", shell_quote("HostKeyAlias=#{alias_name}")]
  end

  defp shell_quote(path), do: "'" <> String.replace(path, "'", "'\\''") <> "'"

  # `ssh` refuses a key whose last line has no line feed, and a key pasted
  # from another system may carry carriage returns.
  defp ssh_key(credential) do
    credential |> String.replace("\r\n", "\n") |> String.trim() |> Kernel.<>("\n")
  end

  defp taken_hosts(nil, path) do
    case File.read(path) do
      {:ok, hosts} ->
        blank_to_nil(hosts)

      {:error, reason} ->
        Logger.error("Could not read the host keys a git run took: #{inspect(reason)}")
        nil
    end
  end

  defp taken_hosts(_stored, _path), do: nil

  defp failure_message(_output, :timeout), do: "git did not finish in time and was stopped."

  defp failure_message(output, status) do
    case output |> String.trim() |> truncate() do
      "" -> "git exited with status #{status}."
      text -> text
    end
  end

  defp truncate(text) when byte_size(text) <= @message_max_bytes, do: text

  defp truncate(text),
    do: String.slice(binary_part(text, 0, @message_max_bytes), 0..-2//1) <> "…"

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(text) do
    if String.trim(text) == "", do: nil, else: text
  end

  defp in_work_dir(fun) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "alternera-git-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      )

    case File.mkdir(dir) do
      :ok ->
        try do
          File.chmod!(dir, 0o700)
          fun.(dir)
        after
          remove(dir)
        end

      {:error, reason} ->
        Logger.error("Could not make a working directory for git at #{dir}: #{inspect(reason)}")
        {:error, "could not make a working directory (#{inspect(reason)})"}
    end
  end

  defp remove(dir) do
    case File.rm_rf(dir) do
      {:ok, _paths} ->
        :ok

      {:error, reason, path} ->
        Logger.error("Could not remove git's working directory #{path}: #{inspect(reason)}")
    end
  end

  # Made empty with mode 0600 before anything secret is written to it.
  defp write_private(path, content) do
    with :ok <- File.write(path, ""),
         :ok <- File.chmod(path, 0o600) do
      File.write(path, content)
    end
  end

  # `System.cmd/3` waits for as long as the program runs; `ssh` to a host
  # that answers nothing waits a long time.
  defp cmd(args, env, opts) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    executable = System.find_executable("git")

    if executable do
      port =
        Port.open(
          {:spawn_executable, executable},
          [
            :binary,
            :exit_status,
            :hide,
            :stderr_to_stdout,
            {:args, args},
            {:cd, Keyword.fetch!(opts, :cd)},
            {:env, Enum.map(env, &port_env/1)}
          ]
        )

      collect(port, [], System.monotonic_time(:millisecond) + timeout_ms, timeout_ms)
    else
      Logger.error("git is not installed on this machine")
      {"git is not installed on this machine.", 127}
    end
  end

  defp port_env({name, false}), do: {String.to_charlist(name), false}
  defp port_env({name, value}), do: {String.to_charlist(name), String.to_charlist(value)}

  defp collect(port, acc, deadline, timeout_ms) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, chunk}} ->
        collect(port, [acc | [chunk]], deadline, timeout_ms)

      {^port, {:exit_status, status}} ->
        {IO.iodata_to_binary(acc), status}
    after
      remaining ->
        kill(port)
        Logger.error("git did not finish within #{timeout_ms}ms; the process was killed")
        {IO.iodata_to_binary(acc), :timeout}
    end
  end

  # Closing the port only closes the program's stdin and stdout, so the
  # process is signalled first; `kill` goes through `/bin/sh`, where a slim
  # image has it as a builtin only.
  defp kill(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} ->
        System.cmd("/bin/sh", ["-c", "kill -KILL #{os_pid}"], stderr_to_stdout: true)

      nil ->
        :ok
    end

    Port.close(port)
  rescue
    # The port may have closed between the deadline and here.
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
