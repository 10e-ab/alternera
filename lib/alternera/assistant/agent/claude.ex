defmodule Alternera.Assistant.Agent.Claude do
  @moduledoc """
  How one turn of the coding agent is spawned: the argument list, the
  environment, the working folder and the stdin line for the agent's CLI
  (`claude -p`, 2.1.302). The only module that knows the CLI; a later
  backend replaces this one (spec 057, D2).

  `Alternera.Assistant.Turn` runs what `spec/1` returns. The choices
  below were checked against the real CLI on 2026-10-18
  (`scripts/assistant_spike.sh`):

  * **The prompt goes in on stdin**, one `stream-json` user line read from
    a file the `sh` wrapper redirects (an Erlang port cannot close its
    child's stdin and keep reading stdout). It is never positional:
    `--tools`, `--add-dir` and `--allowedTools` take several values and
    would swallow it.
  * **`--permission-mode` is always passed**, because the machine's own
    settings may default to a mode that approves on its own: `manual`, or
    the mode the conversation picked (`modes/0`). What a mode does is the
    CLI's; the proxy names it and adds nothing. `bypassPermissions` and
    `dontAsk` are not offered.
  * **`--settings` lists `ToolScope.needs_card/0` as `ask` rules**
    (`settings/0`). Leaving a tool out of `--allowedTools` is enough in
    `manual` and `acceptEdits`, but in `auto` the CLI's own classifier runs
    it without asking (spike, 2.1.316: `delete_pipeline` ran with no
    card). An `ask` rule holds in every mode, so these tools reach the
    permission tool whichever mode the conversation is in.
  * **The proxy's tools are pre-allowed by name** (`--allowedTools`, see
    `allowed_tools/0`). In `manual` mode the CLI asks before MCP tools as
    well; the proxy's tools are gated by the conversation key's role, the
    tenant's `assistant_data_access` and `Alternera.Assistant.ToolScope`
    instead, which never offers the tools that would widen what the key may
    read or change who may do what (and `Validations.NotByAssistant`
    refuses those writes behind it). The deletes and the tenant settings
    updates are left out of the list, so the CLI asks the permission tool
    and the user answers a card; the permission tool itself is listed, as
    it must not need permission. Built-in tools (writes, commands) and the user's
    other MCP servers still ask, through the sidebar card.
  * **`--strict-mcp-config` and `--setting-sources project,local` unless
    the turn is a super admin's that reads no other admin's text**
    (`host_mcp_servers?`, `Folders.host_servers?/1`): the servers,
    settings, hooks, plugins and allow rules the proxy's OS account
    configured for the CLI act with that account's credentials, so a
    tenant's user on a shared backend gets the proxy's own server only and
    none of the account's user-scoped settings (the turn runs in the
    proxy's scratch folder, so project and local settings are the
    proxy's own), and
    `ConversationServer` denies a permission request for another server's
    tool from such a user without a card.
  * **The key never appears in the command line.** `--mcp-config` names a
    file in a 0700 folder, set to 0600 before the key is written (as the
    prompt file is) and removed when the turn ends, so another local user cannot read the conversation key from
    the process list. The key itself lives for the conversation, not the
    turn: a day, renewed while the conversation is used, and revoked when
    it is deleted, swept or moved to another tenant
    (`Alternera.Assistant.ConversationKey`).
  * **The server entry carries `"timeout"`**: the CLI aborts an HTTP MCP
    request after `max(timeout, MCP_TOOL_TIMEOUT, 60 s)`, so without it a
    permission card would be denied after a minute. 660 s sits above the
    600 s card (`Alternera.Assistant.Permissions`).
  * **The server is named `alternera`**, which replaces a user-scoped
    server of the same name: someone developing the proxy usually has one
    configured with their own key, and the conversation key must be the
    only way in.
  * **The environment is an allowlist.** Nothing of the proxy's own
    environment reaches the agent but what it needs to find its login and
    the network; in particular no `ANTHROPIC_API_KEY`,
    `ANTHROPIC_AUTH_TOKEN` or `CLAUDE_CODE_OAUTH_TOKEN`, which would switch
    the agent from the user's own sign-in to a key. The proxy variables
    (`HTTPS_PROXY` and friends) and the CA-file variables are kept so the
    agent reaches its provider through the same network path the machine
    uses; a proxy URL with credentials in it therefore reaches the agent,
    and any command the user approves in a card.
  * **stderr goes to a file** (`2>>`), so it never interleaves with the
    JSON on stdout; the turn reads its tail when the agent fails.
  """

  alias Alternera.Assistant.Attachments
  alias Alternera.Assistant.ToolScope

  @server "alternera"
  @permission_tool "mcp__#{@server}__assistant_permission"
  # Above the permission card's 600 s, below nothing else: the turn's own
  # ceiling is 30 min (`Alternera.Assistant.Turn`).
  @mcp_timeout_ms 660_000

  # What the agent keeps of the proxy's environment. Everything else is
  # unset in the child.
  @env_allowlist ~w(
    PATH HOME USER LOGNAME SHELL LANG TMPDIR
    XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME XDG_STATE_HOME XDG_RUNTIME_DIR
    CLAUDE_CONFIG_DIR
    HTTPS_PROXY HTTP_PROXY NO_PROXY https_proxy http_proxy no_proxy
    SSL_CERT_FILE SSL_CERT_DIR NODE_EXTRA_CA_CERTS
  )
  @env_allow_prefixes ["LC_"]

  @wrapper ~s(exec "$0" "$@" < "$ASSISTANT_STDIN" 2>> "$ASSISTANT_STDERR")

  @default_mode "manual"
  # The CLI's `--permission-mode` values a conversation may pick, in the
  # order the sidebar shows them.
  @modes [
    {"manual", "Ask"},
    {"acceptEdits", "Accept edits"},
    {"plan", "Plan"},
    {"auto", "Auto"}
  ]

  @type input :: %{
          required(:executable) => String.t(),
          required(:session_id) => String.t(),
          required(:resume?) => boolean(),
          required(:mcp_url) => String.t(),
          required(:key) => String.t(),
          required(:message) => String.t(),
          optional(:attachments) => [Attachments.t()],
          required(:cwd) => String.t(),
          required(:stdin_path) => String.t(),
          required(:stderr_path) => String.t(),
          optional(:working_dir) => String.t() | nil,
          optional(:extra_dirs) => [String.t()],
          optional(:host_mcp_servers?) => boolean(),
          optional(:system_prompt) => String.t() | nil,
          optional(:model) => String.t() | nil,
          optional(:permission_mode) => String.t() | nil
        }

  @type spec :: %{
          executable: String.t(),
          args: [String.t()],
          env: [{charlist(), charlist() | false}],
          cwd: String.t(),
          files: [{String.t(), iodata()}],
          stderr_path: String.t(),
          permission_mode: String.t()
        }

  @doc "The permission modes a conversation may pick, as `{value, label}` in order."
  @spec modes() :: [{String.t(), String.t()}]
  def modes, do: @modes

  @doc "The permission mode a turn runs in when the conversation picked none."
  @spec default_mode() :: String.t()
  def default_mode, do: @default_mode

  @doc "The permission tool's name as the agent sees it."
  @spec permission_tool() :: String.t()
  def permission_tool, do: @permission_tool

  @doc """
  Everything `Turn` needs to spawn one turn: `/bin/sh` runs `@wrapper`
  with the agent's executable and `args`, in `cwd`, with `env`, after
  writing `files` (the prompt line and the MCP config, readable by the
  proxy's OS user only, removed when the turn ends).
  """
  @spec spec(input()) :: spec()
  def spec(input) do
    %{
      executable: "/bin/sh",
      args: ["-c", @wrapper, input.executable | argv(input)],
      env: env(input),
      cwd: input.cwd,
      files: [
        {input.stdin_path, stdin_line(input.message, Map.get(input, :attachments, []))},
        {mcp_config_path(input), mcp_config(input.mcp_url, input.key)}
      ],
      stderr_path: input.stderr_path,
      permission_mode: permission_mode(input)
    }
  end

  @doc """
  Where a turn's `--mcp-config` file goes: beside its prompt file
  (`<turn>.json` → `<turn>.mcp.json`).
  """
  @spec mcp_config_path(input()) :: String.t()
  def mcp_config_path(input), do: Path.rootname(input.stdin_path) <> ".mcp.json"

  @doc "The agent's own arguments (after the executable)."
  @spec argv(input()) :: [String.t()]
  def argv(input) do
    session = if input.resume?, do: "--resume", else: "--session-id"

    [
      "-p",
      "--output-format",
      "stream-json",
      "--include-partial-messages",
      "--verbose",
      "--input-format",
      "stream-json",
      session,
      input.session_id
    ] ++
      model_args(input[:model]) ++
      [
        "--permission-mode",
        permission_mode(input),
        "--settings",
        settings(),
        "--permission-prompts",
        "host",
        "--permission-prompt-tool",
        @permission_tool,
        "--allowedTools",
        allowed_tools(),
        "--mcp-config",
        mcp_config_path(input)
      ] ++
      strict_mcp_args(input) ++
      tools_args(input) ++ system_prompt_args(input[:system_prompt])
  end

  # The MCP servers, settings, hooks, plugins and permission allow rules the
  # proxy's OS account configured for the agent act with that account's
  # credentials, outside every tenant: only a turn that says it is the
  # installation's own (`host_mcp_servers?: true`, `Folders.host_servers?/1`) loads
  # them. Every other turn gets the proxy's server and nothing else, and
  # no user-scoped settings: `--setting-sources project,local` reads only
  # the settings of its working directory, which for such a turn is always
  # `Paths.scratch_dir/0` (a turn with a folder loads them), a folder under the proxy's own assistant directory.
  defp strict_mcp_args(%{host_mcp_servers?: true}), do: []

  defp strict_mcp_args(_input),
    do: ["--strict-mcp-config", "--setting-sources", "project,local"]

  # The model the conversation picked in the sidebar; none leaves the
  # agent's own default. A session resumed under another model goes on
  # with it.
  defp model_args(model) when is_binary(model) and model != "", do: ["--model", model]
  defp model_args(_model), do: []

  # Anything but an offered mode runs as the default: the guard against a
  # value that reached the input some other way.
  defp permission_mode(input) do
    mode = input[:permission_mode]
    if List.keymember?(@modes, mode, 0), do: mode, else: @default_mode
  end

  @doc """
  The `--allowedTools` value: the permission tool and every proxy tool that
  runs without a card (`ToolScope.pre_approved/0`), comma-separated. A
  proxy tool left out (`ToolScope.needs_card/0`) goes through the
  permission tool, so the user answers a card first.
  """
  @spec allowed_tools() :: String.t()
  def allowed_tools do
    [@permission_tool | Enum.map(ToolScope.pre_approved(), &"mcp__#{@server}__#{&1}")]
    |> Enum.join(",")
  end

  @doc """
  The `--settings` JSON: an `ask` rule for every proxy tool that needs a card
  (`ToolScope.needs_card/0`) or may need one (`ToolScope.asks_by_argument/0`),
  which keeps the card in every permission mode.
  """
  @spec settings() :: String.t()
  def settings do
    tools = ToolScope.needs_card() ++ ToolScope.asks_by_argument()

    Jason.encode!(%{
      "permissions" => %{"ask" => Enum.map(tools, &"mcp__#{@server}__#{&1}")}
    })
  end

  @doc "The `--mcp-config` JSON naming the proxy's endpoint and the conversation key."
  @spec mcp_config(String.t(), String.t()) :: String.t()
  def mcp_config(url, key) do
    Jason.encode!(%{
      "mcpServers" => %{
        @server => %{
          "type" => "http",
          "url" => url,
          "headers" => %{"Authorization" => "Bearer " <> key},
          "timeout" => @mcp_timeout_ms
        }
      }
    })
  end

  @doc """
  The one stdin line carrying the user's message: its images and PDFs as
  the Messages API's blocks before the text (`Attachments.anthropic_content/2`);
  the text alone when there are none.
  """
  @spec stdin_line(String.t(), [Attachments.t()]) :: String.t()
  def stdin_line(message, attachments \\ []) do
    content = Attachments.anthropic_content(message, attachments)

    Jason.encode!(%{"type" => "user", "message" => %{"role" => "user", "content" => content}}) <>
      "\n"
  end

  @doc """
  The child's environment for `Port.open/2`: every variable of the proxy's
  own environment outside the allowlist is unset (`false`), and the turn's
  own variables are set.
  """
  @spec env(input(), %{String.t() => String.t()}) :: [{charlist(), charlist() | false}]
  def env(input, inherited \\ System.get_env()) do
    unset =
      for {name, _value} <- inherited, not allowed?(name), do: {String.to_charlist(name), false}

    set =
      for {name, value} <- [
            {"TERM", "dumb"},
            {"CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT", Integer.to_string(@mcp_timeout_ms)},
            {"CLAUDE_CODE_MCP_AUTO_BACKGROUND_MS", Integer.to_string(@mcp_timeout_ms)},
            {"ASSISTANT_STDIN", input.stdin_path},
            {"ASSISTANT_STDERR", input.stderr_path}
          ],
          do: {String.to_charlist(name), String.to_charlist(value)}

    unset ++ set
  end

  defp allowed?(name) do
    name in @env_allowlist or Enum.any?(@env_allow_prefixes, &String.starts_with?(name, &1))
  end

  @suggest_timeout_ms 60_000

  @doc """
  A one-shot run of the agent at `executable` for a suggested next message
  (`Completion.next_message/3`): `system` as its whole system prompt (a
  fixed text, on the command line), `prompt` as the question, `model` when
  the conversation picked one. The prompt carries the conversation, so it
  never goes on the command line, where `ps` would show it to any local
  user: it is written to a file in `dir` (made 0700, the file 0600, as a
  turn's prompt line is), read as the agent's stdin, and removed after the
  run. No tools, no MCP servers, no session saved, in the system's
  temporary folder so no project's instructions are read, with the
  environment a turn gets. `{:ok, text}` on exit status 0 within
  #{@suggest_timeout_ms} ms of the start, else `{:error, reason}`; a run
  past the time is killed.
  """
  @spec suggest(String.t() | nil, String.t(), String.t(), String.t(), String.t() | nil) ::
          {:ok, String.t()} | {:error, term()}
  def suggest(nil, _dir, _system, _prompt, _model), do: {:error, :no_agent}

  def suggest(executable, dir, system, prompt, model) do
    path = Path.join(dir, "#{System.unique_integer([:positive])}.txt")

    try do
      with :ok <- write_private(dir, path, prompt) do
        run_suggest(executable, path, suggest_argv(system, model))
      end
    after
      File.rm(path)
    end
  end

  defp run_suggest(executable, stdin_path, argv) do
    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: ["-c", ~s(exec "$0" "$@" < "$ASSISTANT_STDIN"), executable | argv],
        env: suggest_env(stdin_path),
        cd: System.tmp_dir!()
      ])

    collect(port, [], System.monotonic_time(:millisecond) + @suggest_timeout_ms)
  rescue
    error in ErlangError -> {:error, {:spawn, error}}
  end

  # The folder is made 0700 first, so no other local user can open a file
  # in it at any moment; the file is created fresh and set to 0600 before
  # the prompt is written.
  defp write_private(dir, path, content) do
    with :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(dir, 0o700),
         :ok <- File.write(path, "", [:exclusive]),
         :ok <- File.chmod(path, 0o600),
         :ok <- File.write(path, content) do
      :ok
    else
      {:error, reason} -> {:error, {:prompt_file, path, reason}}
    end
  end

  @doc "The agent's arguments for `suggest/5`; the prompt comes on stdin."
  @spec suggest_argv(String.t(), String.t() | nil) :: [String.t()]
  def suggest_argv(system, model) do
    [
      "-p",
      "--output-format",
      "text",
      "--tools",
      "",
      "--strict-mcp-config",
      "--no-session-persistence",
      "--system-prompt",
      system
    ] ++ model_args(model)
  end

  defp suggest_env(stdin_path) do
    for {name, _value} <- System.get_env(), not allowed?(name) do
      {String.to_charlist(name), false}
    end ++ [{~c"TERM", ~c"dumb"}, {~c"ASSISTANT_STDIN", String.to_charlist(stdin_path)}]
  end

  # One deadline for the whole run: output that keeps coming does not
  # extend it.
  defp collect(port, acc, deadline) do
    wait = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        collect(port, [acc | data], deadline)

      {^port, {:exit_status, 0}} ->
        {:ok, IO.iodata_to_binary(acc)}

      {^port, {:exit_status, status}} ->
        {:error, {:exit_status, status, acc |> IO.iodata_to_binary() |> String.slice(0, 500)}}
    after
      wait ->
        kill(port)
        {:error, :timeout}
    end
  end

  # The shell's builtin `kill`: a slim image has no `kill` program.
  defp kill(port) do
    with info when is_list(info) <- Port.info(port),
         pid when is_integer(pid) <- info[:os_pid] do
      System.cmd("/bin/sh", ["-c", "kill -9 #{pid}"], stderr_to_stdout: true)
    end

    Port.close(port)
  catch
    :error, :badarg -> :ok
  end

  # No folder: no built-in tools at all, only MCP (D3). A folder: the
  # built-in set, the folder as cwd and the extra folders as --add-dir;
  # every write and command still asks through the permission tool.
  defp tools_args(%{working_dir: dir} = input) when is_binary(dir) and dir != "" do
    ["--tools", "default"] ++
      Enum.flat_map(Map.get(input, :extra_dirs) || [], &["--add-dir", &1])
  end

  defp tools_args(_input), do: ["--tools", ""]

  defp system_prompt_args(nil), do: []
  defp system_prompt_args(""), do: []
  defp system_prompt_args(prompt), do: ["--append-system-prompt", prompt]
end
