defmodule AlterneraProxy.Plugin.Provisional.ResponseCache do
  @moduledoc """
  Provisional: added for the Response cache step, and a change to it needs a
  changelog line but no new major (`docs/USER_PLUGINS_DESIGN.md`).

  A step that caches the response of the rest of the exchange through the
  proxy's own response cache, the one a cache container around Upstream is.
  The lookup, the single flight, the hit's answer and the fill at the step's
  Close are the proxy's (`Pipelines.Runner`); the step says what to look up
  with. Its request phase answers `look_up/1` of its `t:config/0`, which
  `init/1` builds, and the proxy carries it out.

  A plugin is such a step when it exports `cache_settings/1`: the proxy
  reads the step's cache from it (its key and store, for the key's
  warnings, a Store step's invalidate and the preview's Clear), and treats
  the step as a response cache wherever the pipeline has one.
  """

  @typedoc """
  What `init/1` builds and the request phase hands back in `look_up/1`.
  The proxy fills `id`, `path`, `version` (the pipeline's cache version)
  and `dry_run?` when it prepares the pipeline, from the step's place and
  the run; a plugin leaves them as `new_config/1` sets them. `key` is a
  template (`default_key/0` when the step has none), `skip_lookup_when` and
  `store_when` are conditions as stored, and `limits` keeps the keys the
  proxy knows (`max_entries`, `max_value_bytes`, `max_bytes`,
  `max_body_bytes`, `spill_threshold_bytes`).
  """
  @type config :: %{
          type: :cache,
          id: String.t() | nil,
          path: String.t() | nil,
          disabled: false,
          waits?: false,
          key: String.t(),
          ttl: non_neg_integer() | nil,
          store: String.t() | nil,
          skip_lookup_when: [map()],
          store_when: [map()] | nil,
          wait_ms: non_neg_integer() | nil,
          limits: %{String.t() => pos_integer()},
          version: String.t(),
          dry_run?: boolean(),
          body_phase: nil,
          on_miss: String.t(),
          response: %{
            statuses: [100..599],
            cache_authorized: boolean(),
            allow_set_cookie: boolean(),
            status_header: boolean()
          }
        }

  @typedoc "The request phase's result: the proxy looks the request up."
  @type result :: {:look_up_response, config()}

  @doc """
  The step's cache as a cache container's settings (string keys, as
  stored: `"key"`, `"store"`, `"ttl"`…), from the step's stored `settings`.
  """
  @callback cache_settings(settings :: map()) :: map()

  @default_key "${method} ${scheme} ${host} ${port} ${path}?${query}"

  @doc """
  The key a response cache uses without one of its own: the request's
  method, scheme, host, port, path and query.
  """
  @spec default_key() :: String.t()
  def default_key, do: @default_key

  @doc """
  A config with what the proxy fills left at its placeholder: `fields`
  merged over the defaults (`key` `default_key/0`, no ttl, store, wait or
  limits, `on_miss` `"run"`, and response rules that keep none of
  authorized requests, Set-Cookie or the status header).
  """
  @spec new_config(map()) :: config()
  def new_config(fields) when is_map(fields) do
    Map.merge(
      %{
        type: :cache,
        id: nil,
        path: nil,
        disabled: false,
        waits?: false,
        key: @default_key,
        ttl: nil,
        store: nil,
        skip_lookup_when: [],
        store_when: nil,
        wait_ms: nil,
        limits: %{},
        version: "0",
        dry_run?: false,
        body_phase: nil,
        on_miss: "run",
        response: %{
          statuses: [],
          cache_authorized: false,
          allow_set_cookie: false,
          status_header: false
        }
      },
      fields
    )
  end

  @doc "The request phase's answer: look the request up with `config`."
  @spec look_up(config()) :: result()
  def look_up(%{type: :cache} = config), do: {:look_up_response, config}
end
