defmodule AlterneraProxy.Plugins.ResponseCache do
  @moduledoc """
  Caches the response of the rest of the exchange: in Before, the step
  looks the request up in a store (`Pipelines.Store`); a hit answers at
  once with the stored response and skips to After below the step's Close
  (`Plugins.Close`), and a miss runs on through the Implementation and the
  After steps above the Close, where the Close keeps the response as it
  reached it.

      %{"id" => "catalog-cache", "plugin" => "response_cache",
        "settings" => %{"key" => "${method} ${path}", "ttl" => 60}}

  The settings are a response cache container's (`key`, `ttl`, `store`,
  `wait_ms`, `skip_lookup_when`, `store_when`, `limits`, `response`), all
  on the step; the Close takes only `of`. `on_miss`: `"run"` (the
  default) runs on, `"fail"` raises `cache_miss` (504) on a miss, and
  does not wait for a fill in flight. The runner does the lookup, the
  single flight and the store (`{:look_up_response, cache}`,
  `Pipelines.Runner`). A dry run reads entries but never writes one nor
  leads a flight; a pipeline test reads and writes its own store. It stands
  in Before only, with its Close in After (`exchange_opener/0`).

  It is a response cache step by `Plugin.Provisional.ResponseCache`: its
  request phase answers `look_up/1` of the config `init/1` builds, and
  `cache_settings/1` gives the proxy its key and store. Its settings are
  checked against the flow with the proxy's cache vocabulary
  (`flow_errors/2`, `Plugin.Provisional.Checks`), and its editor is
  `Plugins.ResponseCache.Editor`.
  """

  use AlterneraProxy.Plugin,
    id: "response_cache",
    name: "Response cache",
    description:
      "Caches the response of the rest of the exchange: a hit answers here and skips to After below its Close; a miss runs on and its Close in After keeps the response. Before only.",
    feature: nil,
    docs: "../../../docs/response_cache.md",
    guide: "../../../docs/guide.md",
    recipes: "../../../docs/recipes.md"

  @behaviour AlterneraProxy.Plugin.Provisional.Analysis
  @behaviour AlterneraProxy.Plugin.Provisional.Checks
  @behaviour AlterneraProxy.Plugin.Provisional.Editing
  @behaviour AlterneraProxy.Plugin.Provisional.ResponseCache

  alias AlterneraProxy.Plugin.Provisional.Checks
  alias AlterneraProxy.Plugin.Provisional.ResponseCache

  @default_statuses [200, 203, 204, 301, 404, 410]
  @setting_keys ~w(key ttl store wait_ms skip_lookup_when store_when limits response on_miss)
  @limit_keys ~w(max_entries max_value_bytes max_bytes max_body_bytes spill_threshold_bytes)
  @on_miss ~w(run fail)

  @doc "The keys a step's settings may hold."
  @spec setting_keys() :: [String.t()]
  def setting_keys, do: @setting_keys

  @doc "What a miss does: run on, or fail `cache_miss`."
  @spec on_miss_values() :: [String.t()]
  def on_miss_values, do: @on_miss

  @doc "The statuses a response cache keeps unless its `response.statuses` says otherwise."
  @spec default_statuses() :: [100..599]
  def default_statuses, do: @default_statuses

  # The shape is checked here; the key, the bounds, the store name and the
  # conditions as a container's are (`flow_errors/2`), on a save.
  @impl true
  def init(settings) when is_map(settings) or is_nil(settings) do
    settings = Map.new(settings || %{}, fn {key, value} -> {to_string(key), value} end)

    case Map.keys(settings) -- @setting_keys do
      [] ->
        case Map.get(settings, "on_miss", "run") do
          on_miss when on_miss in @on_miss -> {:ok, config(settings, on_miss)}
          _other -> {:error, ["on_miss is \"run\" or \"fail\""]}
        end

      unknown ->
        {:error, ["unknown setting(s): #{unknown |> Enum.sort() |> Enum.join(", ")}"]}
    end
  end

  def init(_settings), do: {:error, ["settings must be an object"]}

  # The shape the runner reads a response cache in (`Runner.Prepare`'s
  # `response_cache/3` builds a container's the same way); `id`, `path`,
  # `version` and `dry_run?` come from the step and the run when the
  # pipeline is prepared.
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

  @impl true
  def requirements(_opts), do: [:request]

  @impl true
  def sides, do: [:request]

  # The key reads the request head, the variables and the steps before it.
  @impl true
  def exchange?(_opts), do: true

  # `{:look_up_response, cache}`: the runner looks it up (`Pipelines.Runner`).
  @impl true
  def request(_request, opts, _context), do: ResponseCache.look_up(opts)

  # Ranked first: a hit should neither wait for a turn nor be refused by an
  # open circuit.
  @impl AlterneraProxy.Plugin.Provisional.Analysis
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
  @impl AlterneraProxy.Plugin.Provisional.Checks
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

    on_error ++
      reads_body ++
      Checks.cache_settings_errors(settings) ++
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
  @impl AlterneraProxy.Plugin.Provisional.ResponseCache
  def cache_settings(settings) when is_map(settings), do: Map.delete(settings, "on_miss")
  def cache_settings(_settings), do: %{}

  # It writes no part of the exchange: a hit answers, which is the
  # runner's, and the Close keeps what reached it.
  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def writes(_settings, _direction), do: []

  @impl AlterneraProxy.Plugin.Provisional.Analysis
  def secret_references?(_settings), do: false

  @impl true
  def editor, do: AlterneraProxy.Plugins.ResponseCache.Editor

  @impl AlterneraProxy.Plugin.Provisional.Editing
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
  def raises(%{"on_miss" => "fail"}), do: ["cache_miss"]
  def raises(_settings), do: []
end
