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
      host key is checked against it alone (`StrictHostKeyChecking=yes`,
      `GlobalKnownHostsFile=/dev/null`); with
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

  # What a git command may print, what it may write to one file, and the
  # memory `ls-remote` may take: the far end decides how much there is.
  @max_output_bytes 16 * 1024 * 1024
  @max_file_bytes 1024 * 1024 * 1024
  @ls_remote_memory_kb 1024 * 1024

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

      secret_in_address?(repository) ->
        "must not hold a password or token; give it as the credential instead"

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

  # `https://user:token@host/…`: the address is logged, shown and passed to
  # git as an argument, where the process list shows it. Over http(s) any
  # user part is refused, as a token alone is often given as the user (the
  # Username field takes the name); over ssh only one with a password.
  defp secret_in_address?(repository) do
    case URI.new(repository) do
      {:ok, %URI{scheme: scheme, userinfo: userinfo}} when is_binary(userinfo) ->
        String.contains?(repository, "://") and
          (String.downcase(to_string(scheme)) in ["http", "https"] or
             String.contains?(userinfo, ":"))

      _no_user_part ->
        false
    end
  end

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
    * `:max_output_bytes` — the most the program may print (default
      #{div(@max_output_bytes, 1024 * 1024)} MB), past which it is stopped
    * `:max_file_bytes` — the most it may write to one file, a fetched pack
      among them (default #{div(@max_file_bytes, 1024 * 1024)} MB)
  """
  @spec run(connection(), [String.t()], keyword()) ::
          {:ok, binary(), String.t() | nil} | {:error, String.t()}
  def run(connection, args, opts \\ []),
    do: session(connection, fn %{git: git} -> git.(args, opts) end)

  @typedoc """
  What `session/2` hands its function: the session's directory and `git`,
  which runs one command there (options as `run/3`'s, plus `:env`, more
  variables for that command) and answers `{:ok, output}` or `{:error,
  message}`.
  """
  @type session :: %{
          dir: String.t(),
          git: ([String.t()], keyword() -> {:ok, binary()} | {:error, String.t()})
        }

  @doc """
  Runs `fun` with a session (`t:session/0`): one working directory, one
  check of the repository's host and one credential for several git
  commands, each with its own deadline. `fun` answers `{:ok, value}`,
  `{:error, message}` or `{:refused, message}`; the session answers `{:ok,
  value, known_hosts}` (the host key taken when none was stored, else nil)
  or the error.
  """
  @spec session(
          connection(),
          (session() -> {:ok, term()} | {:error, String.t()} | {:refused, String.t()})
        ) ::
          {:ok, term(), String.t() | nil} | {:error, String.t()} | {:refused, String.t()}
  def session(connection, fun) do
    with nil <- repository_error(connection.repository),
         {:ok, credential} <- credential(connection),
         {:ok, pin} <- pin(connection.repository) do
      in_work_dir(fn dir ->
        known_hosts_path = Path.join(dir, "known_hosts")
        stored_hosts = blank_to_nil(Map.get(connection, :known_hosts))
        files = %{dir: dir, known_hosts: known_hosts_path, stored_hosts: stored_hosts}

        with :ok <- write_private(known_hosts_path, stored_hosts || ""),
             {:ok, env} <- env(connection, credential, files, pin) do
          git = fn args, opts -> command(connection, pin, env, dir, args, opts) end

          case fun.(%{dir: dir, git: git}) do
            {:ok, value} -> {:ok, value, taken_hosts(stored_hosts, known_hosts_path)}
            {:error, message} when is_binary(message) -> {:error, message}
            {:refused, message} when is_binary(message) -> {:refused, message}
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

  defp command(connection, pin, env, dir, args, opts) do
    {extra_env, opts} = Keyword.pop(opts, :env, [])

    case cmd(git_args(connection, pin) ++ args, env ++ extra_env, Keyword.put_new(opts, :cd, dir)) do
      {output, 0} ->
        {:ok, output}

      {output, status} ->
        message = output |> failure_message(status) |> unpin(pin)
        Logger.warning("git #{hd(args)} against #{connection.repository} failed: #{message}")
        {:error, message}
    end
  end

  # ssh names the address it dialed (`HostName`), not the host the
  # connection names: put the name back, so a message reads as the
  # repository is written.
  defp unpin(message, nil), do: message
  defp unpin(message, %{host: host, ip: ip}), do: String.replace(message, ip, host)

  @release_paths ~w(release.yaml pipelines schemas api_definitions files)
  @write_attempts 3

  @doc """
  Writes a release directory (`ExportImport.ReleaseDirectory.files/2`) to
  `branch` of the connection's repository as one commit and pushes it.

  The branch's newest commit is fetched alone (`--depth 1`); the release's
  paths (`release.yaml`, `pipelines/`, `schemas/`, `api_definitions/`,
  `files/`) are replaced by `files`, and anything else on the branch (a
  README, CI files) stays. A missing branch starts with this commit. When
  nothing changed no commit is made, and the branch's commit is answered.
  `commit` gives the message and the author's name; the address is
  `release@alternera.invalid`, never a person's.

  A push refused because the branch moved meanwhile is tried again on the
  new commit, #{@write_attempts} times in all. `only_on:` (a list of
  commits, nil for a branch that does not exist) writes only over one of
  them: a branch found at another commit, fetched or after a refused push,
  is `{:error, message}`, and nothing is written. `never_on:` (a list of
  commits) refuses to write over one of them (`{:refused, message}`). Answers `{:ok, %{commit: sha,
  changed: boolean, known_hosts: …}}`, `{:refused, message}` when the same
  write would fail the same way again (a branch name or path git cannot
  take, a push refused while the branch stood still: no right to push, a
  protected branch), or `{:error, message}` for a failure that may pass.
  """
  @spec write_branch(
          connection(),
          String.t(),
          [{String.t(), binary()}],
          %{message: String.t(), author: String.t()},
          keyword()
        ) ::
          {:ok, %{commit: String.t(), changed: boolean(), known_hosts: String.t() | nil}}
          | {:error, String.t()}
          | {:refused, String.t()}
  def write_branch(connection, branch, files, commit, opts \\ []) do
    cond do
      not branch_name?(branch) ->
        {:refused, "#{inspect(branch)} is not a branch name git accepts."}

      bad = Enum.find(files, &(not release_path?(elem(&1, 0)))) ->
        Logger.error("Refused to write #{inspect(elem(bad, 0))} to git: not a release path")
        {:refused, "The release holds a path outside the release directory."}

      true ->
        write = %{
          branch: branch,
          files: files,
          commit: commit,
          only_on: opts[:only_on],
          never_on: opts[:never_on] || []
        }

        case session(connection, &write_attempt(&1, connection, write, 1)) do
          {:ok, written, known_hosts} -> {:ok, Map.put(written, :known_hosts, known_hosts)}
          {:error, message} -> {:error, message}
          {:refused, message} -> {:refused, message}
        end
    end
  end

  @doc """
  The commit `branch` of the connection's repository points at, by `git
  ls-remote`: `{:ok, sha, known_hosts}`, `{:ok, nil, known_hosts}` when
  the branch does not exist, or `{:error, message}`.
  """
  @spec head(connection(), String.t()) ::
          {:ok, String.t() | nil, String.t() | nil} | {:error, String.t()}
  def head(connection, branch) do
    if branch_name?(branch),
      do:
        session(connection, &remote_head(&1.git, connection.repository, "refs/heads/" <> branch)),
      else: {:error, "#{inspect(branch)} is not a branch name git accepts."}
  end

  # A release read from a branch is held in memory to be imported: past
  # this it is refused rather than read.
  @read_limit_bytes 256 * 1024 * 1024

  @doc """
  The release directory on `branch` of the connection's repository: the
  branch's newest commit fetched alone (`--depth 1`) and its files under
  the release's paths (`release.yaml`, `pipelines/`, `schemas/`,
  `api_definitions/`, `files/`), the rest of the branch left out.

  Only regular files are read: a symbolic link or a submodule on the
  branch is refused, as is a release over #{div(@read_limit_bytes, 1024 * 1024)} MB. Answers
  `{:ok, %{commit: sha, files: [{path, bytes}], known_hosts: …}}`,
  `{:ok, %{commit: nil, files: [], …}}` when the branch does not exist,
  or `{:error, message}`.
  """
  @spec read_branch(connection(), String.t(), keyword()) ::
          {:ok,
           %{
             commit: String.t() | nil,
             files: [{String.t(), binary()}],
             known_hosts: String.t() | nil
           }}
          | {:error, String.t()}
  def read_branch(connection, branch, opts \\ []) do
    limit = Keyword.get(opts, :limit_bytes, @read_limit_bytes)

    if branch_name?(branch) do
      case session(connection, &read_attempt(&1, connection, "refs/heads/" <> branch, limit)) do
        {:ok, read, known_hosts} -> {:ok, Map.put(read, :known_hosts, known_hosts)}
        {:error, message} -> {:error, message}
      end
    else
      {:error, "#{inspect(branch)} is not a branch name git accepts."}
    end
  end

  defp read_attempt(%{dir: dir, git: git}, connection, ref, limit) do
    repo = Path.join(dir, "repo")

    with {:ok, _output} <- git.(["init", "-q", repo], []),
         {:ok, commit} when is_binary(commit) <- fetch_tip(git, repo, connection.repository, ref),
         {:ok, listing} <-
           git.(["ls-tree", "-r", "-l", "-z", "--full-tree", "HEAD", "--" | @release_paths],
             cd: repo
           ),
         {:ok, paths} <- release_blobs(listing, limit),
         :ok <- write_out(git, repo, paths),
         {:ok, files} <- read_files(repo, paths, limit) do
      {:ok, %{commit: commit, files: files}}
    else
      {:ok, nil} -> {:ok, %{commit: nil, files: []}}
      {:error, message} -> {:error, message}
    end
  end

  # Only the release's files, once their sizes are known: a small pack can
  # hold a branch of any size, one large file under thousands of names.
  defp write_out(_git, _repo, []), do: :ok

  defp write_out(git, repo, paths) do
    tops = paths |> Enum.map(&hd(Path.split(&1))) |> Enum.uniq()

    with {:ok, _output} <- git.(["checkout", "-q", "HEAD", "--" | tops], cd: repo), do: :ok
  end

  # `<mode> <type> <sha> <size>\t<path>` per entry, NUL-separated: a regular file
  # (100644, 100755) is read; a link (120000) or a submodule (160000) on
  # a release path is refused, as following one would read outside it.
  defp release_blobs(listing, limit) do
    listing
    |> String.split(<<0>>, trim: true)
    |> Enum.reduce_while({:ok, [], 0}, fn entry, {:ok, paths, size} ->
      case entry |> String.split("\t", parts: 2) |> parse_entry() do
        {:file, _path, bytes} when size + bytes > limit ->
          {:halt, too_large(limit)}

        {:file, path, bytes} ->
          {:cont, {:ok, [path | paths], size + bytes}}

        {:other, path} ->
          Logger.warning("A release on git holds #{inspect(path)}, which is not a plain file")
          {:halt, {:error, "The branch holds #{path}, which is not a plain file."}}
      end
    end)
    |> case do
      {:ok, paths, _size} -> {:ok, Enum.sort(paths)}
      error -> error
    end
  end

  defp parse_entry([head, path]) do
    case String.split(head) do
      [mode, "blob", _sha, size] when mode in ["100644", "100755"] ->
        {:file, path, String.to_integer(size)}

      _link_or_submodule ->
        {:other, path}
    end
  end

  defp too_large(limit) do
    Logger.warning("A release on git is over #{limit} bytes; not read")
    {:error, "The release is over #{div(limit, 1024 * 1024)} MB."}
  end

  defp read_files(repo, paths, limit) do
    paths
    |> Enum.reduce_while({:ok, [], 0}, fn path, {:ok, files, size} ->
      target = Path.join(repo, path)

      with {:ok, %File.Stat{type: :regular, size: bytes}} <- File.lstat(target),
           true <- size + bytes <= limit || :too_large,
           {:ok, data} <- File.read(target) do
        {:cont, {:ok, [{path, data} | files], size + bytes}}
      else
        :too_large ->
          {:halt, too_large(limit)}

        other ->
          Logger.error("Could not read #{path} of a release from git: #{inspect(other)}")
          {:halt, {:error, "could not read #{path} of the release"}}
      end
    end)
    |> case do
      {:ok, files, _size} -> {:ok, Enum.reverse(files)}
      error -> error
    end
  end

  defp release_path?(path) do
    case Path.safe_relative(path) do
      {:ok, ^path} -> hd(Path.split(path)) in @release_paths
      _unsafe -> false
    end
  end

  defp write_attempt(%{dir: dir, git: git} = session, connection, write, attempt) do
    %{branch: branch, files: files, commit: commit} = write
    repo = Path.join(dir, "repo-#{attempt}")
    ref = "refs/heads/" <> branch

    with {:ok, _output} <- git.(["init", "-q", repo], []),
         {:ok, base} <- fetch_tip(git, repo, connection.repository, ref),
         :ok <- expected_base(write, base),
         :ok <- place(repo, files),
         {:ok, tree} <- index(git, repo, base, files),
         {:ok, before} <- tree_of(git, repo, base) do
      if tree == before do
        {:ok, %{commit: base, changed: false}}
      else
        with {:ok, _output} <-
               git.(["commit", "-q", "-m", commit.message], cd: repo, env: identity(commit)),
             {:ok, sha} <- git.(["rev-parse", "HEAD"], cd: repo) do
          case git.(["push", "-q", connection.repository, "HEAD:" <> ref], cd: repo) do
            {:ok, _output} ->
              {:ok, %{commit: String.trim(sha), changed: true}}

            {:error, message} ->
              retry(session, connection, write, attempt, base, message)
          end
        end
      end
    end
  end

  # Tried again only when the branch moved since it was fetched. A branch
  # that stood still refused the push itself (no right to push, a protected
  # branch), which a later try would meet again: refused. A branch that
  # could not be read, or kept moving, may pass later.
  defp retry(session, connection, write, attempt, base, message) do
    case remote_head(session.git, connection.repository, "refs/heads/" <> write.branch) do
      {:ok, ^base} ->
        {:refused, message}

      {:ok, _moved} when attempt < @write_attempts ->
        Logger.info(
          "Branch #{write.branch} moved while a release was written to it; writing again"
        )

        write_attempt(session, connection, write, attempt + 1)

      _moving_or_unread ->
        {:error, message}
    end
  end

  defp expected_base(%{never_on: never_on, branch: branch} = write, base) do
    if base != nil and base in never_on do
      Logger.info("Branch #{branch} is at #{base}, a release made elsewhere; not written")

      {:refused,
       "#{branch} holds a release made on another installation (#{String.slice(base, 0, 7)}) " <>
         "that was not taken in here: import it first, or it would be lost to this one."}
    else
      only_on(write, base)
    end
  end

  defp only_on(%{only_on: nil}, _base), do: :ok

  defp only_on(%{only_on: commits, branch: branch}, base) do
    cond do
      base in commits ->
        :ok

      is_nil(base) ->
        Logger.info("Branch #{branch} is gone; not written")
        {:error, "#{branch} no longer exists."}

      true ->
        Logger.info("Branch #{branch} is at #{base}, not a commit it may be written over")
        {:error, "#{branch} holds a commit (#{String.slice(base, 0, 7)}) not yet read here."}
    end
  end

  # The branch's files as the index holds them, the release's paths taken
  # out and put in anew; answers the tree they make. Nothing else of the
  # branch is on disk, and `git status` would call it deleted.
  defp index(git, repo, base, files) do
    tops = files |> Enum.map(&hd(Path.split(elem(&1, 0)))) |> Enum.uniq()
    clear = ["rm", "-r", "-q", "--cached", "--ignore-unmatch", "--" | @release_paths]

    with {:ok, _output} <- if(base, do: git.(clear, cd: repo), else: {:ok, ""}),
         # `--force`: a `.gitignore` on the branch must not leave a release
         # file out.
         {:ok, _output} <-
           if(tops == [], do: {:ok, ""}, else: git.(["add", "--force", "--" | tops], cd: repo)),
         {:ok, tree} <- git.(["write-tree"], cd: repo) do
      {:ok, String.trim(tree)}
    end
  end

  defp tree_of(_git, _repo, nil), do: {:ok, nil}

  defp tree_of(git, repo, _base) do
    with {:ok, tree} <- git.(["rev-parse", "HEAD^{tree}"], cd: repo), do: {:ok, String.trim(tree)}
  end

  @doc false
  # The branch's newest commit fetched alone into `repo` and read into its
  # index, answered as the base; nil when the branch does not exist yet. No
  # file of it is written out: what a branch holds, and how large it is once
  # unpacked, is for whoever writes to it to say.
  def fetch_tip(git, repo, repository, ref) do
    with {:ok, head} when is_binary(head) <- remote_head(git, repository, ref),
         {:ok, _output} <-
           git.(["fetch", "-q", "--depth", "1", "--no-tags", repository, ref], cd: repo),
         {:ok, _output} <-
           git.(["update-ref", "--no-deref", "HEAD", "FETCH_HEAD^{commit}"], cd: repo),
         {:ok, _output} <- git.(["read-tree", "HEAD"], cd: repo),
         {:ok, sha} <- git.(["rev-parse", "HEAD"], cd: repo) do
      {:ok, String.trim(sha)}
    end
  end

  defp remote_head(git, repository, ref) do
    with {:ok, output} <- git.(["ls-remote", repository, ref], []) do
      {:ok,
       Enum.find_value(String.split(output, "\n", trim: true), fn line ->
         case String.split(line, "\t", parts: 2) do
           [sha, ^ref] -> sha
           _other -> nil
         end
       end)}
    end
  end

  defp place(repo, files) do
    Enum.each(@release_paths, &File.rm_rf!(Path.join(repo, &1)))

    Enum.reduce_while(files, :ok, fn {path, bytes}, :ok ->
      target = Path.join(repo, path)

      with :ok <- File.mkdir_p(Path.dirname(target)),
           :ok <- File.write(target, bytes) do
        {:cont, :ok}
      else
        {:error, reason} ->
          Logger.error("Could not write #{path} of a release for git: #{inspect(reason)}")
          {:halt, {:error, "could not write #{path} (#{inspect(reason)})"}}
      end
    end)
  rescue
    error in File.Error ->
      Logger.error("Could not clear a release's paths for git: #{Exception.message(error)}")
      {:error, "could not clear the release's files"}
  end

  # git refuses some names made of punctuation alone ("<>"): a name with
  # no letter or digit, or none, commits as Alternera.
  defp identity(%{author: author}) do
    name = if Regex.match?(~r/[\p{L}\p{N}]/u, author), do: String.trim(author), else: "Alternera"

    for role <- ~w(AUTHOR COMMITTER), field <- ~w(NAME EMAIL) do
      {"GIT_#{role}_#{field}", if(field == "NAME", do: name, else: "release@alternera.invalid")}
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
        ["-o", "GlobalKnownHostsFile=/dev/null"] ++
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

  defp failure_message(_output, {:too_much, bytes}),
    do: "git answered with more than #{bytes} bytes and was stopped."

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

  # The shell sets the limits and becomes git (`exec`), so the process id is
  # git's. `ulimit -f` counts blocks of 512 bytes. A limit the system does not
  # know (macOS has none on memory) is left out.
  @limited ~s(ulimit -f "$1" 2>/dev/null; [ "$2" = 0 ] || ulimit -v "$2" 2>/dev/null; ) <>
             ~s(shift 2; exec "$0" "$@")

  # `System.cmd/3` waits for as long as the program runs; `ssh` to a host
  # that answers nothing waits a long time.
  defp cmd(args, env, opts) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    executable = System.find_executable("git")

    if executable do
      port =
        Port.open(
          {:spawn_executable, "/bin/sh"},
          [
            :binary,
            :exit_status,
            :hide,
            :stderr_to_stdout,
            {:args, ["-c", @limited, executable] ++ limits(args, opts) ++ args},
            {:cd, Keyword.fetch!(opts, :cd)},
            {:env, Enum.map(env, &port_env/1)}
          ]
        )

      max = Keyword.get(opts, :max_output_bytes, @max_output_bytes)
      collect(port, {[], max, max}, System.monotonic_time(:millisecond) + timeout_ms, timeout_ms)
    else
      Logger.error("git is not installed on this machine")
      {"git is not installed on this machine.", 127}
    end
  end

  defp limits(args, opts) do
    blocks = opts |> Keyword.get(:max_file_bytes, @max_file_bytes) |> div(512)
    # git keeps every branch the far end names in memory before it prints
    # one. Its other commands start threads, each with address space of its
    # own, so the limit is for this one.
    memory_kb = if "ls-remote" in args, do: @ls_remote_memory_kb, else: 0
    [Integer.to_string(blocks), Integer.to_string(memory_kb)]
  end

  defp port_env({name, false}), do: {String.to_charlist(name), false}
  defp port_env({name, value}), do: {String.to_charlist(name), String.to_charlist(value)}

  defp collect(port, {acc, left, max}, deadline, timeout_ms) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, chunk}} when byte_size(chunk) > left ->
        kill(port)
        Logger.error("git printed more than #{max} bytes; the process was killed")
        {IO.iodata_to_binary(acc), {:too_much, max}}

      {^port, {:data, chunk}} ->
        collect(port, {[acc | [chunk]], left - byte_size(chunk), max}, deadline, timeout_ms)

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
