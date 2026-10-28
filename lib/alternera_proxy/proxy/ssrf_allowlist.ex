defmodule AlterneraProxy.Proxy.SsrfAllowlist do
  @moduledoc """
  The hosts the SSRF guard (`AlterneraProxy.Proxy.SsrfProtection`) lets
  through, from two sources:

    * the configured list, `config :alternera_proxy, :ssrf_connect_allowlist`,
      which `SSRF_CONNECT_ALLOWLIST` replaces at boot (`config/runtime.exs`);
    * the saved list, entered on Admin → System and stored on the
      `AlterneraProxy.Accounts.InstallationSettings` row
      (`AlterneraProxy.SystemSettings.put_ssrf_allowlist/1`).

  `effective/0` is their union, the saved list only while the `:multi_user`
  licensing gate is on. The gate is asked on every read rather than when
  the snapshot is taken, so a licence that lapses or comes back changes the
  answer at once, with nothing to refresh. A lapsed installation keeps its
  saved list in the database; it counts again when the gate does.

  Every dial reads the list, so the saved part is a `:persistent_term`
  snapshot, never a database read. `Loader` takes it at boot, re-reads it
  periodically, and re-reads it when another node announces a save on
  `pubsub_topic/0`; the node that saved updates its own snapshot before
  announcing. The configured part is read from the application environment
  on every call, so a test's `put_env` takes effect at once.

  The saved snapshot is global to the VM. A test that sets it with
  `put_saved/1` has to be `async: false` and erase it on exit
  (`clear_saved/0`); when no snapshot exists the saved list is empty, so
  nothing leaks into a test that never set one.
  """

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Proxy.SsrfProtection

  @saved_key {__MODULE__, :saved}
  @pubsub_topic "ssrf_allowlist"
  @max_entries 200
  @max_length 253

  @doc "The configured list: application env, read on every call."
  @spec configured() :: [String.t()]
  def configured, do: Application.get_env(:alternera_proxy, :ssrf_connect_allowlist, [])

  @doc """
  Where the configured list came from: `:env` when `SSRF_CONNECT_ALLOWLIST`
  is set (`config/runtime.exs` replaces the list with it), else `:config`.
  """
  @spec configured_source() :: :env | :config
  def configured_source,
    do: if(System.get_env("SSRF_CONNECT_ALLOWLIST"), do: :env, else: :config)

  @doc "The saved list as last snapshotted, whether or not the gate counts it."
  @spec saved() :: [String.t()]
  def saved, do: :persistent_term.get(@saved_key, [])

  @doc "Whether the saved list counts: the `:multi_user` licensing gate."
  @spec saved_counts?() :: boolean()
  def saved_counts?, do: Licensing.feature_enabled?(:multi_user)

  @doc "The hosts that skip the check: the configured list, then the saved one while it counts."
  @spec effective() :: [String.t()]
  def effective do
    if saved_counts?(), do: configured() ++ saved(), else: configured()
  end

  @doc """
  Replaces the saved snapshot. Rewriting a persistent term makes the VM
  scan every process, so an unchanged list is not written again.
  """
  @spec put_saved([String.t()]) :: :ok
  def put_saved(hosts) when is_list(hosts) do
    if :persistent_term.get(@saved_key, nil) != hosts,
      do: :persistent_term.put(@saved_key, hosts)

    :ok
  end

  @doc "Drops the saved snapshot; `saved/0` then answers `[]`."
  @spec clear_saved() :: :ok
  def clear_saved do
    :persistent_term.erase(@saved_key)
    :ok
  end

  @doc """
  Where an operator allows a host, for a message that tells them to:
  Admin → System while the saved list counts, and the environment variable
  in either case.
  """
  @spec where_to_allow() :: String.t()
  def where_to_allow do
    if saved_counts?(),
      do: "Admin → System, or SSRF_CONNECT_ALLOWLIST",
      else: "SSRF_CONNECT_ALLOWLIST"
  end

  @doc """
  The sentence a conformance runner's preflight appends when the fix is to
  allow `host`: empty without the gate, where the environment variable it
  already names is the only way.
  """
  @spec admin_hint(String.t()) :: String.t()
  def admin_hint(host) do
    if saved_counts?(),
      do:
        " Or add `#{host}` under Allowed upstream addresses on Admin → System, which " <>
          "applies without a restart.",
      else: ""
  end

  @doc "PubSub topic on which a save is announced to the other nodes."
  @spec pubsub_topic() :: String.t()
  def pubsub_topic, do: @pubsub_topic

  @doc "Tells every node's `Loader` to re-read the saved list."
  @spec broadcast_change() :: :ok | {:error, term()}
  def broadcast_change do
    Phoenix.PubSub.broadcast(
      AlterneraProxy.PubSub,
      @pubsub_topic,
      {:ssrf_allowlist_changed, node()}
    )
  end

  @doc """
  Normalises a submitted list, one entry per element or a single string
  separated by commas, whitespace or newlines: each entry trimmed and
  lowercased, blanks dropped, duplicates kept once in the order given.
  `{:error, errors}` lists `{entry, message}` for every entry
  `validate_entry/1` refuses.
  """
  @spec normalize([String.t()] | String.t()) ::
          {:ok, [String.t()]} | {:error, [{String.t(), String.t()}]}
  def normalize(input) when is_binary(input) or is_list(input) do
    hosts = entries(input)

    errors =
      Enum.flat_map(hosts, fn host ->
        case validate_entry(host) do
          :ok -> []
          {:error, message} -> [{host, message}]
        end
      end)

    cond do
      errors != [] -> {:error, errors}
      length(hosts) > @max_entries -> {:error, [{"", "at most #{@max_entries} hosts"}]}
      true -> {:ok, hosts}
    end
  end

  @doc """
  The entries of a submitted list as `normalize/1` reads them, valid or
  not: split on commas, whitespace and newlines when a string, each one
  trimmed and lowercased, blanks dropped, duplicates kept once in order.
  """
  @spec entries([String.t()] | String.t()) :: [String.t()]
  def entries(input) when is_binary(input),
    do: input |> String.split([",", "\n", "\r", " ", "\t"]) |> entries()

  def entries(input) when is_list(input) do
    input
    |> Enum.map(&(&1 |> to_string() |> String.trim() |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  @doc """
  Checks one normalised entry: a host name or an IP address, written the
  way a request names its host, since the guard compares the strings before
  any lookup. No scheme, port, path, brackets or whitespace. A link-local
  or metadata address is refused: on the forward door an allowed host is
  dialed without any check, so allowing one would open it.
  """
  @spec validate_entry(String.t()) :: :ok | {:error, String.t()}
  def validate_entry(entry) when is_binary(entry) do
    cond do
      entry == "" ->
        {:error, "is blank"}

      byte_size(entry) > @max_length ->
        {:error, "is longer than #{@max_length} characters"}

      String.contains?(entry, "://") ->
        {:error, "is a URL; write the host alone"}

      String.match?(entry, ~r/[\/?#@\s\x00-\x1F\x7F]/) ->
        {:error, "is not a host: write it without a path, user or spaces"}

      String.starts_with?(entry, "[") ->
        {:error, "is bracketed; write an IPv6 address without brackets"}

      true ->
        validate_host(entry)
    end
  end

  @doc """
  Whether `host` is an address no entry can allow: an IP literal, in any
  form the dial reads, that is link-local or a cloud metadata address.
  These are what `validate_entry/1` refuses as "never allowed". A name is
  never one here, whatever it resolves to.
  """
  @spec never_allowed?(String.t()) :: boolean()
  def never_allowed?(host) when is_binary(host) do
    match?({:ok, _ip}, :inet.parse_address(String.to_charlist(host))) and
      always_refused(host) != :ok
  end

  # Read the way the dial reads it, which accepts the short and numeric
  # forms (`127.1`, `2852039166`, `0xa9fea9fe`): a strict parse would let
  # those through as names, and the forward door dials an allowed name
  # without a check.
  defp validate_host(entry) do
    case :inet.parse_address(String.to_charlist(entry)) do
      {:ok, _ip} ->
        always_refused(entry)

      {:error, _not_an_address} ->
        cond do
          String.contains?(entry, ":") -> {:error, "has a port; write the host alone"}
          hostname?(entry) -> :ok
          true -> {:error, "is not a valid host name or IP address"}
        end
    end
  end

  # The reverse door's check for an allowlisted upstream refuses link-local
  # and metadata addresses whatever the list says; asking it with the entry
  # allowlisted answers exactly those.
  defp always_refused(entry) do
    case SsrfProtection.check_reverse_upstream_literal(entry, allowlist: [entry]) do
      :ok ->
        :ok

      {:error, _link_local_or_metadata} ->
        {:error, "is a link-local or cloud metadata address, which is never allowed"}
    end
  end

  # Labels of letters, digits, hyphens and underscores (container and
  # compose names use them), not starting or ending with a hyphen.
  defp hostname?(entry) do
    entry
    |> String.split(".")
    |> Enum.all?(&String.match?(&1, ~r/\A[a-z0-9_](?:[a-z0-9_-]{0,61}[a-z0-9_])?\z/))
  end
end
