defmodule Alternera.Plugins.ResponseCache do
  @moduledoc """
  Caches the response of the rest of the exchange: in Before, the step
  looks the request up in a store (`Pipelines.Store`); a hit answers at
  once with the stored response and skips to After below the step's Close
  (`Pipelines.Constructs.Close`), and a miss runs on through the Implementation and the
  After steps above the Close, where the Close keeps the response as it
  reached it.

      %{"id" => "catalog-cache", "plugin" => "response_cache",
        "settings" => %{"key" => "${method} ${path}", "ttl" => 60}}

  The settings are a response cache container's (`key`, `ttl`, `store`,
  `wait_ms`, `skip_lookup_when`, `store_when`, `limits`, `response`), all
  on the step; the Close takes only `of`. `on_miss`: `"run"` (the
  default) runs on, `"fail"` raises `cache_miss` (504) on a miss, and
  does not wait for a fill in flight. It stands in Before only, with its
  Close in After (`exchange_opener/0`).

  The step holds (`Plugin.CallAdapter`), on the host's response cache
  (`Plugin.Provisional.ResponseCache`): `call/3` looks the request up
  (`look_up/3`, the lookup and the single flight a cache around Upstream
  has), answers a hit below its Close, and holds a miss it fills; at the
  Close `leave/3` keeps the response by observing its body as it leaves
  (`keep/3`, a `Plugin.BodyObserver` of the host's), or gives the fill up
  (`give_up/1`), and writes `X-Cache-Status` with `response.status_header`.
  Its key reads the whole exchange, so its signature `reads_any`. A
  dry run reads entries but never writes one nor leads a flight
  (`previews: :enter`); a pipeline test reads and writes its own store.

  `cache_settings/1` gives the proxy its key and store. Its settings are
  checked against the flow with the proxy's cache vocabulary
  (`flow_errors/2`, `Plugin.Provisional.Checks`), and its editor is
  `Plugins.ResponseCache.Editor`.
  """

  use Alternera.Plugin,
    id: "response_cache",
    name: "Response cache",
    description:
      "Caches the response of the rest of the exchange: a hit answers here and skips to After below its Close; a miss runs on and its Close in After keeps the response. Before only.",
    docs: "../../../docs/response_cache.md",
    guide: "../../../docs/guide.md",
    recipes: "../../../docs/recipes.md",
    previews: :enter,
    settings: :cast

  @behaviour Alternera.Plugin.Provisional.Analysis
  @behaviour Alternera.Plugin.Provisional.Checks
  @behaviour Alternera.Plugin.Provisional.Editing
  @behaviour Alternera.Plugin.Provisional.ResponseCache

  alias Alternera.Plugin.Provisional.Checks
  alias Alternera.Plugin.Provisional.ResponseCache

  @default_statuses [200, 203, 204, 301, 404, 410]
  # The lower-case form written out (`Location.header/2`).
  @status_header %{in: :response_headers, name: "x-cache-status", lower: "x-cache-status"}
  # A bypass that says nothing at its Close: the cache does not apply.
  @quiet ~w(method unavailable test_run)
  @limit_keys ~w(max_entries max_value_bytes max_bytes max_body_bytes spill_threshold_bytes)
  @on_miss ~w(run fail)
  # The bounds the host checks a cache's `ttl` and `wait_ms` against
  # (`Checks.cache_settings_errors/1`), written here for the schema; a
  # limit has no upper bound but the largest whole number stored.
  @max_ttl_seconds 31_536_000
  @max_wait_ms 60_000
  @max_limit 9_223_372_036_854_775_807

  @doc "The keys a step's settings may hold."
  @spec setting_keys() :: [String.t()]
  def setting_keys, do: Enum.map(settings_schema(), & &1.key)

  @doc "What a miss does: run on, or fail `cache_miss`."
  @spec on_miss_values() :: [String.t()]
  def on_miss_values, do: @on_miss

  @doc "The statuses a response cache keeps unless its `response.statuses` says otherwise."
  @spec default_statuses() :: [100..599]
  def default_statuses, do: @default_statuses

  # A response cache container's settings, with the step's own `on_miss`;
  # none is a Configuration step's to fill (`configurable: false`).
  # The schema says their shapes; the bounds a container has too (the
  # key's grammar, `ttl`, `wait_ms`, the store name, the statuses) are the
  # host's (`Checks.cache_settings_errors/1`, which `settings_opts/1` runs),
  # so a step and a container say the same.
  @impl true
  def settings_schema do
    [
      %{
        key: "key",
        type: :string,
        required: false,
        configurable: false,
        label: "Key",
        description:
          "What the request is cached under, in the cache key's grammar; none is the method and the URL."
      },
      %{
        key: "ttl",
        type: :integer,
        range: {0, @max_ttl_seconds},
        required: false,
        configurable: false,
        label: "TTL (s)",
        description: "How long an entry is kept, in seconds; none keeps it the store's time."
      },
      %{
        key: "store",
        type: :string,
        required: false,
        configurable: false,
        label: "Store",
        description: "The store the entries are kept in; none is the cache's own."
      },
      %{
        key: "wait_ms",
        type: :integer,
        range: {0, @max_wait_ms},
        required: false,
        configurable: false,
        label: "Wait (ms)",
        description: "How long a miss waits for a fill of the same key already in flight."
      },
      %{
        key: "skip_lookup_when",
        type: :json,
        required: false,
        configurable: false,
        description: "Conditions on the request: when one holds, the cache is not looked in."
      },
      %{
        key: "store_when",
        type: :json,
        required: false,
        configurable: false,
        description:
          "Conditions on the response as it reaches the Close: a response is kept only when they hold."
      },
      %{
        key: "limits",
        type: :map,
        required: false,
        configurable: false,
        description: "The cache's bounds, each a whole number of 1 or more.",
        fields:
          Enum.map(
            @limit_keys,
            &%{
              key: &1,
              type: :integer,
              range: {1, @max_limit},
              required: false,
              description: "The #{&1} bound."
            }
          )
      },
      %{
        key: "response",
        type: :map,
        required: false,
        configurable: false,
        description: "Which responses are kept, and whether the Close writes X-Cache-Status.",
        fields: [
          %{
            key: "statuses",
            type: :json,
            required: false,
            description:
              "The statuses kept; none keeps #{Enum.map_join(@default_statuses, ", ", &to_string/1)}."
          },
          %{
            key: "cache_authorized",
            type: :boolean,
            required: false,
            description: "Keeps responses to requests with credentials."
          },
          %{
            key: "allow_set_cookie",
            type: :boolean,
            required: false,
            description: "Keeps responses that set a cookie."
          },
          %{
            key: "status_header",
            type: :boolean,
            required: false,
            description: "Writes X-Cache-Status (hit, miss or bypass) at the Close."
          }
        ]
      },
      %{
        key: "on_miss",
        type: :enum,
        values: @on_miss,
        default: "run",
        required: false,
        configurable: false,
        label: "On miss",
        description: "`run` runs on through the Implementation; `fail` raises cache_miss (504)."
      }
    ]
  end

  # The condition lists and `statuses` are `:json` in the schema: a list
  # of condition objects (keys by their type) or of whole numbers is no
  # item the schema can say; the flow's checks and the host's say what is
  # wrong with them.
  # The host's checks of a cache's own settings, checked as a container's,
  # so a bad bound is refused rather than dropped; the conditions are
  # checked against the flow on a save (`flow_errors/2`).
  @impl true
  def settings_opts(%{values: values}) do
    case Checks.cache_settings_errors(values) do
      [] -> {:ok, config(values, values["on_miss"])}
      errors -> {:error, errors}
    end
  end

  # The cache the host looks the request up in
  # (`Plugin.Provisional.ResponseCache.config/0`, the shape a cache
  # container has); the host names it by the step's place.
  defp config(settings, on_miss) do
    response = Map.get(settings, "response") || %{}

    ResponseCache.new_config(%{
      key: Map.get(settings, "key") || ResponseCache.default_key(),
      ttl: whole(Map.get(settings, "ttl")),
      store: Map.get(settings, "store"),
      skip_lookup_when: List.wrap(Map.get(settings, "skip_lookup_when")),
      store_when: Map.get(settings, "store_when"),
      wait_ms: whole(Map.get(settings, "wait_ms")),
      limits: limits(Map.get(settings, "limits")),
      on_miss: on_miss,
      response: %{
        statuses: rule(response, "statuses", @default_statuses),
        cache_authorized: rule(response, "cache_authorized", false) == true,
        allow_set_cookie: rule(response, "allow_set_cookie", false) == true,
        status_header: rule(response, "status_header", false) == true
      }
    })
  end

  defp rule(response, key, default) when is_map(response) do
    case Map.fetch(response, key) do
      {:ok, value} -> value
      :error -> Map.get(response, String.to_existing_atom(key), default)
    end
  end

  defp rule(_response, _key, default), do: default

  defp whole(value) when is_integer(value) and value >= 0, do: value
  defp whole(_value), do: nil

  defp limits(%{} = limits) do
    for {key, value} <- limits,
        key = to_string(key),
        key in @limit_keys,
        is_integer(value),
        into: %{},
        do: {key, value}
  end

  defp limits(_none), do: %{}

  # The key reads the request, the variables and the steps before it, in
  # the cache's own grammar: the whole exchange. `X-Cache-Status`, with
  # `response.status_header`, is written at the Close.
  @impl true
  def signature(settings, derived) do
    writes = if status_header?(settings), do: [%{location: @status_header, at: []}], else: []
    %{derived | reads_any: true, writes: derived.writes ++ writes}
  end

  defp status_header?(settings) when is_map(settings) do
    response = Map.get(settings, "response") || Map.get(settings, :response) || %{}
    rule(response, "status_header", false) == true
  end

  defp status_header?(_settings), do: false

  # A hit answers below the Close; a miss this exchange fills is held for
  # the Close; a miss or bypass that fills nothing is held too, so the
  # Close can say so, unless the cache does not apply at all.
  @impl true
  def call(inputs, opts, context) do
    case ResponseCache.look_up(opts, inputs, context) do
      {:hit, answer, info} ->
        {:respond, answer, [], %{cache: info}}

      {:miss, _reason, info} when opts.on_miss == "fail" ->
        {:error, "cache_miss", "no response is cached for #{Map.get(info, :key)}", %{status: 504}}

      {:fill, fill, info} ->
        {:hold, {:fill, fill, opts}, %{cache: info}}

      {_miss_or_bypass, reason, info} when reason in @quiet ->
        {:ok, [], %{cache: info}}

      # A dry run's miss says `dry_run` as the write it skipped.
      {_miss_or_bypass, reason, info} ->
        {:hold, {:bypass, opts, reason || Map.get(info, :skipped_write)}, %{cache: info}}
    end
  end

  # At the Close: a fill is kept by observing the body as it leaves, or
  # given up when the response rules or `store_when` refuse it. Anywhere
  # else (the exchange ended before the Close) a fill is given up.
  @impl true
  def leave({:fill, fill, opts}, {:response, status, headers}, context) do
    case ResponseCache.keep(fill, context.inputs, {status, headers}) do
      {:keep, observer, info} ->
        {:observe_body, observer, status_writes(opts, info.status), %{cache: info}}

      {:bypass, _reason, info} ->
        {:ok, status_writes(opts, "bypass"), %{cache: info}}
    end
  end

  def leave({:fill, fill, _opts}, _outcome, _context) do
    ResponseCache.give_up(fill)
    :ok
  end

  # Why nothing was stored is the lookup's reason (a preview's `dry_run`,
  # a method, credentials), which the Close says (`CacheOutcome`).
  def leave({:bypass, opts, reason}, {:response, _status, _headers}, _context) do
    cache =
      if reason, do: %{status: "bypass", reason: to_string(reason)}, else: %{status: "bypass"}

    {:ok, status_writes(opts, "bypass"), %{cache: cache}}
  end

  def leave(_held, _outcome, _context), do: :ok

  defp status_writes(%{response: %{status_header: true}}, status), do: [{@status_header, status}]
  defp status_writes(_opts, _status), do: []

  # Ranked first: a hit should neither wait for a turn nor be refused by an
  # open circuit.
  @impl Alternera.Plugin.Provisional.Analysis
  def exchange_opener,
    do: %{
      close_does: "keeps the response",
      refusal_status: nil,
      holds: "A hit skips to After below its Close.",
      lands: "Hits skip to here: the steps below it run on the stored response.",
      rank: 0
    }

  # The settings are a cache container's around Upstream, checked with
  # the same vocabulary: the key is resolved before the request body
  # arrives, `skip_lookup_when` reads the request and `store_when` the
  # response as it reaches the Close.
  @impl Alternera.Plugin.Provisional.Checks
  def flow_errors(step, _place) do
    settings = Map.get(step, "settings") || %{}

    on_error =
      if Map.get(step, "on_error", "fail") != "fail",
        do: [
          ~s(a Response cache step fails on a miss only with on_miss "fail"; it takes no other on_error)
        ],
        else: []

    reads_body =
      if Checks.cache_key_reads_body?(Map.get(settings, "key")),
        do: [
          "a Response cache step's key cannot read the body: it is looked up on the request head"
        ],
        else: []

    # A cache's own settings are `init/1`'s, which the save runs too.
    on_error ++
      reads_body ++
      conditions_errors(settings, "skip_lookup_when", :request) ++
      conditions_errors(settings, "store_when", :response)
  end

  defp conditions_errors(settings, key, side) do
    case Map.get(settings, key) do
      nil -> []
      list when is_list(list) -> Enum.map(Checks.condition_errors(list, side), &"#{key}, #{&1}")
      _other -> ["#{key} must be a list of conditions"]
    end
  end

  # Its settings are a cache container's, all of them on the step.
  @impl Alternera.Plugin.Provisional.ResponseCache
  def cache_settings(settings) when is_map(settings), do: Map.delete(settings, "on_miss")
  def cache_settings(_settings), do: %{}

  @impl true
  def editor, do: Alternera.Plugins.ResponseCache.Editor

  @impl Alternera.Plugin.Provisional.Editing
  def configuration_toggle?, do: true

  @impl true
  def describe(settings) do
    settings = settings || %{}

    ttl =
      case Map.get(settings, "ttl") do
        ttl when is_integer(ttl) -> ", kept #{ttl} s"
        _none -> ""
      end

    case Map.get(settings, "key") do
      key when is_binary(key) and key != "" -> "Response cache by #{key}#{ttl}"
      _default -> "Response cache#{ttl}"
    end
  end

  @impl true
  def raises(%{"on_miss" => "fail"}), do: [{"cache_miss", 504}]
  def raises(_settings), do: []
end
