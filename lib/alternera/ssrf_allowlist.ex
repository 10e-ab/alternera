defmodule Alternera.SsrfAllowlist do
  @moduledoc """
  The hosts the SSRF guard (`Alternera.SsrfProtection`) lets
  through, from two sources:

    * the configured list, `config :alternera, :ssrf_connect_allowlist`,
      which `SSRF_CONNECT_ALLOWLIST` replaces at boot (`config/runtime.exs`);
    * the saved list, entered on Admin → Allowed addresses and stored on the
      `Alternera.Accounts.InstallationSettings` row
      (`Alternera.SystemSettings.put_ssrf_allowlist/1`).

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
  on every call (through `Alternera.ScopedEnv`, so a test can also set it for
  its own process tree alone), so a test's `put_env` takes effect at once.

  ## Entries

  An entry is `host`, optionally with a port and a door:

      mule.internal              a reverse site's upstream, any port
      mule.internal:8081         a reverse site's upstream, that port only
      10.0.0.7:5432@forward      a forward target, that port only
      localhost@both             both doors, any port

  `[fd00::7]:8443` reads as an IPv6 address with a port, but admits no
  dial: the guard looks a host up as IPv4 (`SsrfProtection`) and fails one
  with no IPv4 address. Besides a site's upstream, the reverse door is a
  tenant's assistant base URL.

  The two doors ask different questions. A reverse site's upstream is typed
  once by a tenant admin; a forward target is chosen per request by any
  proxy user of any tenant. An entry therefore answers for the reverse door
  alone unless it says `@forward` or `@both`: one list used to answer for
  both, so allowing `127.0.0.1` for a site to front a local service let
  every proxy user `CONNECT` to every port of it. `allows?/4` is the one
  place an entry is matched against a dial.

  The saved snapshot is global to the VM. A test that sets it with
  `put_saved/1` has to be `async: false` and erase it on exit
  (`clear_saved/0`); when no snapshot exists the saved list is empty, so
  nothing leaks into a test that never set one.
  """

  alias Alternera.Licensing
  alias Alternera.SsrfProtection

  @saved_key {__MODULE__, :saved}
  @pubsub_topic "ssrf_allowlist"
  @max_entries 200
  @max_length 253

  @doc "The configured list: application env, read on every call."
  @spec configured() :: [String.t()]
  def configured, do: Alternera.ScopedEnv.get(:ssrf_connect_allowlist, [])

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

  @typedoc "The door a dial comes through: a client's target, or a reverse site's upstream."
  @type door :: :forward | :reverse

  @typedoc "An entry as `parse_entry/1` reads it; `port: nil` is any port."
  @type entry :: %{host: String.t(), port: :inet.port_number() | nil, doors: [door()]}

  @doc """
  Whether one of `entries` allows a dial of `host` on `port` through `door`.
  The host is compared as written, without case (the guard compares the
  strings before any lookup); `port: nil` asks about the host on any port,
  for a check made where the port is not known.
  """
  @spec allows?([String.t()], String.t(), :inet.port_number() | nil, door()) :: boolean()
  def allows?(entries, host, port, door) when is_binary(host) and door in [:forward, :reverse] do
    host = String.downcase(host)

    Enum.any?(entries, fn entry ->
      entry = String.downcase(entry)

      # Every entry begins with its host, or with `[` for a bracketed
      # address, so most are told apart without being parsed.
      (String.starts_with?(entry, host) or String.starts_with?(entry, "[")) and
        entry_allows?(parse_entry(entry), host, port, door)
    end)
  end

  defp entry_allows?({:ok, entry}, host, port, door) do
    entry.host == host and door in entry.doors and
      (entry.port == nil or port == nil or entry.port == port)
  end

  defp entry_allows?(:error, _host, _port, _door), do: false

  @doc """
  Reads an entry: `host`, `host:port` or `[ipv6]:port`, then optionally
  `@forward`, `@reverse` or `@both`. Without a door it is `@reverse`.
  `:error` for one that does not read that way; whether the host is one an
  entry may name is `validate_entry/1`'s question.
  """
  @spec parse_entry(String.t()) :: {:ok, entry()} | :error
  def parse_entry(entry) when is_binary(entry) do
    with {:ok, rest, doors} <- split_door(entry),
         {:ok, host, port} <- split_port(rest) do
      {:ok, %{host: host, port: port, doors: doors}}
    end
  end

  defp split_door(entry) do
    case String.split(entry, "@") do
      [rest] -> {:ok, rest, [:reverse]}
      [rest, "reverse"] -> {:ok, rest, [:reverse]}
      [rest, "forward"] -> {:ok, rest, [:forward]}
      [rest, "both"] -> {:ok, rest, [:forward, :reverse]}
      _other -> :error
    end
  end

  # An address is read whole first: an IPv6 address is all colons and has no
  # port unless it is bracketed.
  defp split_port("[" <> bracketed) do
    with [address, ":" <> port] <- String.split(bracketed, "]", parts: 2),
         {:ok, port} <- SsrfProtection.port_number(port) do
      {:ok, address, port}
    else
      _other -> :error
    end
  end

  defp split_port(rest) do
    with {:error, _not_an_address} <- :inet.parse_address(String.to_charlist(rest)),
         [_host, _port] = parts <- last_colon(rest) do
      host_and_port(parts)
    else
      {:ok, _address} -> {:ok, rest, nil}
      :no_colon -> {:ok, rest, nil}
    end
  end

  defp last_colon(rest) do
    case :binary.matches(rest, ":") do
      [] -> :no_colon
      matches -> rest |> String.split_at(matches |> List.last() |> elem(0)) |> Tuple.to_list()
    end
  end

  defp host_and_port([host, ":" <> port]) do
    case SsrfProtection.port_number(port) do
      {:ok, port} -> {:ok, host, port}
      {:error, :invalid_port} -> :error
    end
  end

  @doc """
  Whether `entry` adds nothing to `entries`: one of them names the same
  host, at least the same doors, and every port or the same one. For the
  hint that a typed entry is already allowed by the environment.
  """
  @spec covered_by?(String.t(), [String.t()]) :: boolean()
  def covered_by?(entry, entries) when is_binary(entry) and is_list(entries) do
    case parse_entry(String.downcase(entry)) do
      {:ok, wanted} -> Enum.any?(entries, &covers?(parse_entry(String.downcase(&1)), wanted))
      :error -> false
    end
  end

  defp covers?({:ok, has}, wanted) do
    has.host == wanted.host and wanted.doors -- has.doors == [] and
      (has.port == nil or has.port == wanted.port)
  end

  defp covers?(:error, _wanted), do: false

  @doc """
  What an operator should hear about a list when the node starts, as
  `{level, message}` pairs for the caller to log (`Loader`):

    * an entry `validate_entry/1` refuses, at `:error`. The configured list
      is never validated on its way in, and an entry that does not read
      (`localhost@bth`, `db.local:99999`) allows nothing, so it is named
      here and not left to be found one refused dial at a time;
    * the entries that name no door, at `:info`, in one line. They allow a
      reverse site's upstream only; a list written before entries had doors
      allowed forward targets with the same words.

  `source` says where the list came from, for the message.
  """
  @spec boot_notes([String.t()], String.t()) :: [{:error | :info, String.t()}]
  def boot_notes(entries, source) when is_list(entries) do
    entries = Enum.map(entries, &String.downcase(to_string(&1)))

    refused =
      for entry <- entries, {:error, message} <- [validate_entry(entry)] do
        {:error,
         "[SsrfAllowlist] #{source}: the entry #{inspect(entry)} #{message}; it allows nothing"}
      end

    doorless =
      for entry <- entries,
          validate_entry(entry) == :ok,
          not String.contains?(entry, "@"),
          do: entry

    refused ++ doorless_note(doorless, source)
  end

  defp doorless_note([], _source), do: []

  defp doorless_note(entries, source) do
    [
      {:info,
       "[SsrfAllowlist] #{source}: #{Enum.join(entries, ", ")} name no door and allow a " <>
         "reverse site's upstream only. Write host@both to allow a forward-proxy or CONNECT " <>
         "target as well, or host@reverse to say this is meant"}
    ]
  end

  @doc """
  Where an operator allows a host, for a message that tells them to:
  Admin → Allowed addresses while the saved list counts, and the environment variable
  in either case.
  """
  @spec where_to_allow() :: String.t()
  def where_to_allow do
    if saved_counts?(),
      do: "Admin → Allowed addresses, or SSRF_CONNECT_ALLOWLIST",
      else: "SSRF_CONNECT_ALLOWLIST"
  end

  @doc """
  The sentence a conformance runner's preflight appends when the fix is to
  add `entry` (a host with the door the suite reaches it through): empty
  without the gate, where the environment variable it already names is the
  only way.
  """
  @spec admin_hint(String.t()) :: String.t()
  def admin_hint(entry) do
    if saved_counts?(),
      do:
        " Or add `#{entry}` under Admin → Allowed addresses, which " <>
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
      Alternera.PubSub,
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
  Checks one normalised entry (see "Entries" in the module doc): its host is
  a host name or an IP address, written the way a request names its host,
  since the guard compares the strings before any lookup. No scheme, path,
  user or whitespace; an IPv6 address is bracketed only to carry a port. A
  link-local or metadata address is refused: no entry can allow one, at
  either door.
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

      String.match?(entry, ~r/[\/?#\s\x00-\x1F\x7F]/) ->
        {:error, "is not a host: write it without a path or spaces"}

      true ->
        validate_parsed(entry, parse_entry(entry))
    end
  end

  defp validate_parsed(entry, :error) do
    cond do
      String.contains?(entry, "@") ->
        {:error, "ends in a door that is not @forward, @reverse or @both"}

      String.starts_with?(entry, "[") ->
        {:error, "is bracketed without a port; write an IPv6 address without brackets"}

      true ->
        {:error, "has a port that is not a number from 1 to 65535"}
    end
  end

  defp validate_parsed(_entry, {:ok, %{host: host}}), do: validate_host(host)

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
        if hostname?(entry),
          do: :ok,
          else: {:error, "is not a valid host name or IP address"}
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
