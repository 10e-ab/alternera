defmodule AlterneraProxy.Licensing do
  @moduledoc """
  Central licensing module for AlterneraProxy plan checks.

  Everything below sits behind one switch, `config :alternera_proxy,
  :pro_edition` (`ALTERNERA_PROXY_PRO=true` in a release or in dev, `true` in
  test). It says whether this installation may hold a licence at all and
  licenses nothing by itself: `pro_edition?/0`. When it is off the
  installation is the Free edition: `pro?/0` is `false`, `license/0` is
  `nil` and `status/0` reports `:none` whatever the database holds,
  `install_key/1` is refused, `Licensing.Loader` never reads the store
  (it logs once at boot if a key is stored there), and the web layer hides
  the licence-key form, the admin panel's License tab and the gated
  sections of the user guide. An explicit `:features` override still
  applies, and the free features are on in both editions.

  In the licensable edition, whether an installation is licensed comes from
  two sources, either of which is enough:

  * A licence key, entered in the web UI (first-run setup, the tenant page's
    Configuration tab, or the admin panel's License tab) and stored in the
    database as the single `Accounts.InstallationSettings` row, behind
    `Licensing.Store`. `Licensing.Loader`, a supervisor child that starts
    right after the repos and PubSub, reads it at boot (retrying for a
    bounded time if the database is not ready yet), re-reads it every
    minute, and re-reads it at once when another node announces a change;
    `install_key/1` and `remove_key/0` change it at runtime, apply the change
    here and make that announcement. The periodic re-read is what carries a
    change to instances that share the database without being clustered.
    The verified `Licensing.License` sits in `persistent_term`; `pro?/0`
    consults it on every call, so a new key or an expiry mid-run is honoured
    live, while supervisors keep the boot snapshot
    (`feature_enabled_at_boot?/1`) and are never restarted by a licence
    change.
  * `config :alternera_proxy, :pro` — a compile-time boolean, `false` in
    `config.exs`, `true` in `dev.exs` and `test.exs` so development and the
    test suite exercise the licensed surfaces without a key. No environment
    variable sets it in a release, and none carries a key.

  A stored key that fails to parse or verify is logged once, raised as a
  system notification by `Workers.LicenseExpiryChecker`, and otherwise
  ignored: the installation runs in Free mode rather than refusing to start.
  A key offered through `install_key/1` that fails is never stored.
  """

  require Logger

  alias AlterneraProxy.Licensing.License
  alias AlterneraProxy.Licensing.Store
  alias Ash.Resource.Info

  # Test-only, compile-time gated. Lets a test scope a `:features` / `:pro`
  # override to its own process tree (process dictionary + `$callers`, so
  # LiveView and Task children inherit it) instead of mutating the global
  # application env — mutating the global env is what forces those modules to
  # `async: false`, and the serial tail of `mix test` is dominated by them.
  # Enabled by `config :alternera_proxy, :licensing_test_overrides, true` in
  # config/test.exs; everywhere else the lookup compiles down to `nil` and the
  # setters raise, so there is no runtime cost and no way to reach it in prod.
  @test_overrides Application.compile_env(:alternera_proxy, :licensing_test_overrides, false)

  @valid_features ~w(
    super_admin_bypass
    multi_user
    multi_tenant
    compiled_pipelines
    compiled_tests
    compiled_proxy_users
    protocol_bridging
    rate_limiting
    scheduled_probes
    scheduled_scenarios
    scheduled_pipeline_tests
    pipeline_triggers
    advanced_staleness
    test_staleness
    metrics
    variables
    reverse_proxy
    secure_ingress
    secure_relay
    version_history
    auth_profiles
    advanced_retention
    configuration_plugin
    masking_access
    collaborative_editing
    assistant
    client_auth
    synchronized_store
    persistent_store
    scheduled_trust_updates
    resources
  )a

  # Features enabled by default even on the free tier. They keep their flag —
  # the atom, every `feature_enabled?/1` call site, and the config override — so
  # they can be re-gated later by simply removing them from this list. Absent an
  # explicit `config :alternera_proxy, :features` override, they are always on
  # (their fallback is `true` instead of `pro?()`).
  #
  # `secure_ingress` (TLS + client-certificate auth on the proxy port) is free
  # deliberately: paywalling it would push unlicensed installs into sending
  # `Proxy-Authorization` passwords in cleartext. The companion relay that
  # rides the same TLS leg is licensed separately as `secure_relay` — that is
  # the fleet-scale capability, and it is gated where the relay is named (the
  # `rpsr/1` ALPN token, `Proxy.SecureIngress`), not on the transport.
  #
  # `assistant` is free so every installation can try the sidebar; it is still
  # super-admin only and needs a backend the operator sets up.
  @free_features ~w(
    test_staleness
    secure_ingress
    assistant
  )a

  # The 10:e AB licence signing key's public half, raw Ed25519 bytes. The
  # private half is not in this repository. In the test environment the key
  # can be swapped through config so the suite signs its own fixtures; that
  # path compiles to nothing anywhere else.
  @production_public_key Base.decode64!("YGRG5emheJc0pSk76x5JjoiSceg/fXq1sjTny3n4cuk=")

  @license_key {__MODULE__, :license}
  @boot_snapshot_key {__MODULE__, :boot_features}
  @pubsub_topic "licensing"

  @typedoc """
  What `status/0` reports.

  * `:none` — no key stored.
  * `:invalid` — a stored key did not verify; `reason` says why.
  * `:valid`, `:expiring`, `:grace`, `:expired` — `License.state/2` of the
    stored key on the current UTC date, with `days_left` signed.
  """
  @type status :: %{
          state: :none | :configured | :invalid | License.state(),
          license: License.t() | nil,
          reason: License.parse_error() | nil,
          days_left: integer() | nil,
          grace_days_left: non_neg_integer() | nil
        }

  @doc "PubSub topic on which `install_key/1` and `remove_key/0` announce a change."
  @spec pubsub_topic() :: String.t()
  def pubsub_topic, do: @pubsub_topic

  @doc """
  Whether this installation may hold a licence: `config :alternera_proxy,
  :pro_edition`, set by `ALTERNERA_PROXY_PRO=true` in a release. `false` is
  the Free edition, in which every other function here behaves as if no key
  existed. It never licenses anything on its own.
  """
  @spec pro_edition?() :: boolean()
  def pro_edition?, do: pro_edition_config()

  # The ONE place a feature gets a sentence: the generated `reference-licensing`
  # page of the user guide and the "Pro" badge read it. Prose says "gate" or
  # "licensing", never "Pro".
  @descriptions %{
    super_admin_bypass:
      "Lets a super admin act inside any tenant without holding a membership there.",
    multi_user: "More than one user account per installation, with per-tenant API keys.",
    multi_tenant: "More than one tenant per installation, each with its own members and traffic.",
    compiled_pipelines:
      "Compiles pipelines into native modules so matching runs without interpretation.",
    compiled_tests:
      "Compiles mocks and spies into native modules so matching runs without interpretation.",
    compiled_proxy_users:
      "Pins one proxy user to a compiled pipeline, mock or spy version other than the tenant's active one.",
    protocol_bridging:
      "Restricts which HTTP/1.1 and HTTP/2 bridges a tenant allows; bridging itself needs no licence.",
    rate_limiting:
      "Per-tenant recording rate limits: at a ceiling traffic is still proxied but no longer recorded.",
    scheduled_probes: "Runs a test on a schedule and records each execution as a probe.",
    scheduled_scenarios: "Runs a scenario on a schedule and records each execution.",
    scheduled_pipeline_tests:
      "Runs a pipeline's tests, or those of a group of pipelines, on a schedule and stores each run.",
    pipeline_triggers:
      "Runs a pipeline on its own, as a call recorded on the forward side: on a schedule (a cron expression, an interval, or continuously), or once for each message a source delivers.",
    advanced_staleness:
      "The automated staleness scan and tuning of the five staleness settings; on-demand checks need no licence.",
    test_staleness: "Flags tests whose recorded upstream behaviour has changed.",
    metrics: "The Metrics tab: request rates, latency, pools and instance health over time.",
    variables:
      "Named values, plain or secret, substituted into mocks, spies, auth profiles and pipeline steps at run time.",
    reverse_proxy:
      "Reverse proxy: the proxy answers for a public hostname in front of an upstream and records the requests that arrive for it.",
    secure_ingress: "TLS and client-certificate authentication on the forward-proxy port.",
    secure_relay:
      "The companion relay that carries clients to the proxy over a single TLS channel.",
    version_history:
      "Keeps every version of a pipeline and a test and lets an earlier one be restored.",
    auth_profiles:
      "Stored credentials the proxy attaches to upstream requests on the client's behalf.",
    advanced_retention:
      "Per-table retention periods, a daily or monthly partition interval and the cleanup cadence.",
    configuration_plugin:
      "The Configuration step's proxy settings: replacing the tenant's retry policy, read timeout, upstream protocol, spool threshold, recording, redaction and error answer detail for the requests the pipeline matches. The step and its settings for other plugins are in every edition.",
    masking_access:
      "Lets a member or an API key below the administrator role be granted the right to see masked values as recorded, and lets a tenant keep searches from matching the values it masks.",
    collaborative_editing:
      "Several users and agents editing one pipeline at the same time; without it, one editor and any number of watchers.",
    client_auth:
      "Client sign-in at reverse sites with API keys, tokens from trusted identity providers and client certificates, groups on proxy users, pipeline conditions that match the caller's groups, access blocks that say who may run a pipeline, and usage plans that limit how often each caller may call.",
    synchronized_store:
      "Synchronized pipeline stores: one value per key across the cluster's proxy instances, so a counter or a seen-list holds for the whole cluster.",
    persistent_store:
      "Persistent pipeline stores: entries kept in the database, shared by every proxy instance and kept through restarts.",
    scheduled_trust_updates:
      "Checks Mozilla's list of removed roots on a schedule, and flags or turns off a root it removed that the proxy still trusts.",
    resources:
      "Reference data that resource packages built into the proxy define, such as currencies, units of measure and VAT codes, with its records kept per tenant and read in the UI, over the API and MCP, and from pipelines.",
    assistant:
      "The assistant sidebar: a super admin chats with an AI agent, on the coding agent installed on the proxy's machine or on a model API, which works through the proxy's own tools."
  }

  @doc "Every licensable feature, in declaration order."
  @spec features() :: [atom()]
  def features, do: @valid_features

  @doc "The features enabled on the free tier (a subset of `features/0`)."
  @spec free_features() :: [atom()]
  def free_features, do: @free_features

  @doc "One sentence describing a feature, for the user guide."
  @spec description(atom()) :: String.t()
  def description(feature) when feature in @valid_features, do: Map.fetch!(@descriptions, feature)

  @doc """
  Parses and verifies `key` against the signing key without storing anything.
  The UI's "Verify" step, and the first half of `install_key/1`.
  """
  @spec verify(String.t()) :: {:ok, License.t()} | {:error, License.parse_error()}
  def verify(key) when is_binary(key), do: License.parse(key, public_key())

  @doc """
  Verifies `key`, stores it, applies it on this node and announces it to the
  others. A key that does not verify is refused before anything is written,
  so the stored key is always one that verified at the time it was saved.
  The Free edition refuses every key with `:free_edition`, since nothing
  would read it.
  """
  @spec install_key(String.t()) ::
          {:ok, License.t()}
          | {:error, License.parse_error() | :free_edition | {:store, term()}}
  def install_key(key) when is_binary(key) do
    key = String.trim(key)

    with true <- pro_edition?() || {:error, :free_edition},
         {:ok, license} <- verify(key),
         :ok <- store(Store.put_key(key)) do
      activate(key)
      broadcast_change()
      {:ok, license}
    end
  end

  @doc "Removes the stored key: this node drops to Free mode at once, the others on their next reload."
  @spec remove_key() :: :ok | {:error, {:store, term()}}
  def remove_key do
    with :ok <- store(Store.clear_key()) do
      activate(nil)
      broadcast_change()
      :ok
    end
  end

  @doc """
  Re-reads the stored key and applies it. `Licensing.Loader` calls this at
  boot, on a timer, and whenever another node announces a change. A store
  failure keeps whatever this node already holds, since a transient database
  error is no reason to drop licensed features; the error is returned so the
  loader can decide to retry. `Store` has already logged it. The Free
  edition does not read the store at all.
  """
  @spec reload() :: :ok | {:error, term()}
  def reload do
    if pro_edition?() do
      case Store.fetch_key() do
        {:ok, key} -> activate(key)
        {:error, reason} -> {:error, reason}
      end
    else
      :ok
    end
  end

  @doc """
  Whether the store holds a key, read once without applying it. The Free
  edition's loader uses it to say at boot that a stored key is being
  ignored; a store failure counts as no key (`Store` has logged it).
  """
  @spec key_stored?() :: boolean()
  def key_stored? do
    match?({:ok, key} when is_binary(key), Store.fetch_key())
  end

  @doc """
  Verifies `key` (or clears the licence for `nil`) and makes it this node's
  licence. Logs the outcome. Does not touch the store; `reload/0` and
  `install_key/1` call it after reading or writing, and tests call it to load
  a fixture key without a database.
  """
  @spec activate(String.t() | nil) :: :ok
  def activate(key) when is_nil(key) or is_binary(key) do
    result =
      case key && verify(key) do
        nil -> :none
        {:ok, license} -> {:ok, license}
        {:error, reason} -> {:invalid, reason}
      end

    # The loader re-reads every minute; only a change is worth a log line.
    previous = :persistent_term.get(@license_key, :none)
    if result != previous, do: log_change(previous, result)
    :persistent_term.put(@license_key, result)
  end

  @doc "True once the boot feature snapshot has been taken on this node."
  @spec boot_snapshot_taken?() :: boolean()
  def boot_snapshot_taken?, do: :persistent_term.get(@boot_snapshot_key, nil) != nil

  @doc """
  Whether `user` may enter or remove the installation's licence key.

  The key is installation state, so the rule is the same on every surface
  that offers the form: the user must carry the `is_super_admin` attribute.
  On a licensed installation that is a super admin; on a Free installation
  it is the single seeded admin, who is treated as an ordinary tenant admin
  everywhere else but is still the person who owns the installation. A
  tenant-admin membership on its own never qualifies, because a tenant role
  must not be able to switch every other tenant to Free mode.
  """
  @spec manageable_by?(map() | nil) :: boolean()
  def manageable_by?(%{is_super_admin: true}), do: true
  def manageable_by?(_user), do: false

  defp log_change(_previous, :none), do: Logger.info("License key removed; running in Free mode")

  defp log_change(_previous, {:invalid, reason}) do
    Logger.error("Stored license key rejected (#{describe_error(reason)}); running in Free mode")
  end

  defp log_change(_previous, {:ok, license}), do: log_loaded(license)

  defp store(:ok), do: :ok
  defp store({:error, reason}), do: {:error, {:store, reason}}

  defp broadcast_change do
    Phoenix.PubSub.broadcast(AlterneraProxy.PubSub, @pubsub_topic, {:license_changed, node()})
  end

  @doc """
  The verified licence, or `nil` when none is configured, it did not verify,
  or this is the Free edition.
  """
  @spec license() :: License.t() | nil
  def license do
    case pro_edition?() && :persistent_term.get(@license_key, :none) do
      {:ok, license} -> license
      _ -> nil
    end
  end

  @doc "The stored key's standing on the current UTC date, for the UI and the expiry worker."
  @spec status() :: status()
  def status, do: status(Date.utc_today())

  @spec status(Date.t()) :: status()
  def status(today) do
    # The Free edition reports no key whatever the store holds; `:configured`
    # is not reachable there either, since `pro?/0` ignores the flag.
    stored = if pro_edition?(), do: :persistent_term.get(@license_key, :none), else: :none

    case stored do
      :none ->
        # No key, but the `:pro` configuration may license everything anyway
        # (in the licensable edition only); the UI must not call that "Free mode".
        state = if pro_edition?() and pro_config(), do: :configured, else: :none
        %{state: state, license: nil, reason: nil, days_left: nil, grace_days_left: nil}

      {:invalid, reason} ->
        %{state: :invalid, license: nil, reason: reason, days_left: nil, grace_days_left: nil}

      {:ok, license} ->
        %{
          state: License.state(license, today),
          license: license,
          reason: nil,
          days_left: License.days_left(license, today),
          grace_days_left: License.grace_days_left(license, today)
        }
    end
  end

  @doc """
  Returns `true` if the current installation has a PRO license: the
  licensable edition (`pro_edition?/0`) with either the `:pro` flag or a
  verified, unexpired key that licenses every feature. A key restricted to a
  feature list does not make the installation PRO; it enables those features
  through `feature_enabled?/1`. The Free edition is never PRO.
  """
  @spec pro?() :: boolean()
  def pro? do
    pro_edition?() and (pro_config() or full_license_active?())
  end

  @doc "Human-readable form of a `status/0` reason, for logs and the admin panel."
  @spec describe_error(term()) :: String.t()
  def describe_error(:bad_prefix), do: "does not start with RPL1-"
  def describe_error(:bad_encoding), do: "is not valid base64url"
  def describe_error(:too_short), do: "is too short to hold a signature"

  def describe_error(:bad_signature),
    do: "signature does not match the AlterneraProxy signing key"

  def describe_error({:bad_payload, detail}), do: "payload is malformed: #{detail}"

  def describe_error(:free_edition),
    do: "cannot be installed: this is the Free edition (ALTERNERA_PROXY_PRO is not true)"

  def describe_error({:store, reason}),
    do: "could not be saved: #{AlterneraProxy.ErrorMessage.human(reason)}"

  def describe_error(other), do: inspect(other)

  # The stored licence while it still counts (valid, expiring or in grace),
  # else nil. One persistent_term read and one date comparison per call.
  defp active_license do
    case license() do
      nil -> nil
      license -> if License.active?(license, Date.utc_today()), do: license
    end
  end

  defp full_license_active? do
    case active_license() do
      nil -> false
      license -> License.full?(license)
    end
  end

  defp subset_license_grants?(feature) do
    case active_license() do
      nil -> false
      license -> License.grants?(license, feature)
    end
  end

  defp log_loaded(%License{} = license) do
    today = Date.utc_today()
    scope = if License.full?(license), do: "all features", else: Enum.join(license.features, ", ")

    case License.state(license, today) do
      :expired ->
        Logger.error(
          "License #{license.id} for #{license.name} expired on #{license.expires} and its " <>
            "#{License.grace_days()}-day grace period has passed; running in Free mode"
        )

      :grace ->
        Logger.warning(
          "License #{license.id} for #{license.name} expired on #{license.expires}; " <>
            "#{scope} stay licensed for #{License.grace_days_left(license, today)} more day(s)"
        )

      state ->
        Logger.info(
          "License #{license.id} for #{license.name} valid until #{license.expires} (#{scope})" <>
            if(state == :expiring, do: " — renew soon", else: "")
        )
    end
  end

  @doc """
  Check if a specific feature is enabled.

  Defaults to `pro?()`, except for `@free_features` which default to `true`
  (enabled on the free tier). Either default can be overridden individually via
  config for mid-tier or per-feature licensing.

      config :alternera_proxy, :features, %{compiled_pipelines: true}

  ⚠️ Do NOT call this from a supervisor `init/1` — supervisor inits re-run
  on every restart, so a licensing check there sits on the data plane's
  restart path (a future implementation that can raise or block would make
  the tree unstartable, and a runtime env flip silently changes the child
  set mid-run). Use `feature_enabled_at_boot?/1` in supervisors instead.
  """
  @spec feature_enabled?(atom()) :: boolean()
  def feature_enabled?(feature) when feature in @valid_features do
    # The guard inlines @valid_features as a literal list at compile time,
    # but the check itself runs at runtime. For dynamic/unknown atoms,
    # the fallback clause below provides a clear error.
    features = features_config()

    value =
      case features do
        map when is_map(map) -> Map.get(map, feature)
        list when is_list(list) -> Keyword.get(list, feature)
        _ -> nil
      end

    case value do
      nil -> feature in @free_features or pro?() or subset_license_grants?(feature)
      val -> val == true
    end
  end

  def feature_enabled?(feature) do
    raise ArgumentError,
          "Unknown feature: #{inspect(feature)}. Valid features: #{inspect(@valid_features)}"
  end

  @doc """
  Returns `true` when `value` differs from the declared default of `field` on
  the given Ash resource.

  License gates use this to let writes that move a field *back to* its
  free-tier default (nil / false / `:any` / …) through even when the feature is
  disabled — otherwise a downgraded install would be locked into licensed
  settings it can no longer change. Every install starts at the attribute
  defaults, so "attribute default" and "free-tier default" are the same value.

  Zero-arity function defaults (e.g. the config-backed per-table retention
  defaults) are evaluated so a write that equals the *current* default still
  counts as revert-to-default and stays allowed after a license lapse. This is
  no weaker than the literal-default case: a non-deterministic default simply
  never compares equal, so the gate keeps applying. Unknown fields and
  higher-arity defaults (which can't be evaluated without a changeset context)
  conservatively count as non-default, i.e. the gate applies.
  """
  @spec sets_non_default?(module(), atom(), term()) :: boolean()
  def sets_non_default?(resource, field, value) do
    case Info.attribute(resource, field) do
      %{default: default} when is_function(default, 0) -> value != default.()
      %{default: default} when not is_function(default) -> value != default
      _ -> true
    end
  end

  @doc """
  Snapshots `feature_enabled?/1` for every feature into `persistent_term`.
  Called once from `Licensing.Loader.init/1`.
  """
  @spec snapshot_features_at_boot() :: :ok
  def snapshot_features_at_boot do
    snapshot = Map.new(@valid_features, &{&1, feature_enabled?(&1)})
    :persistent_term.put(@boot_snapshot_key, snapshot)
  end

  @doc """
  Boot-time snapshot of `feature_enabled?/1`, for supervisor `init/1` paths:
  stable across supervisor restarts and guaranteed not to raise or block.
  Falls back to the live check when no snapshot exists (standalone/test
  starts). A feature the snapshot predates (its atom arrived with
  hot-reloaded code after boot) is evaluated live until `Licensing.Loader`'s
  next reload tick heals the snapshot, and is frozen from then on.
  """
  @spec feature_enabled_at_boot?(atom()) :: boolean()
  def feature_enabled_at_boot?(feature) when feature in @valid_features do
    case :persistent_term.get(@boot_snapshot_key, nil) do
      nil ->
        feature_enabled?(feature)

      snapshot ->
        case Map.fetch(snapshot, feature) do
          {:ok, enabled?} ->
            enabled?

          # The guard admits only @valid_features, so a missing key means the
          # snapshot predates this feature atom: code was hot-reloaded after
          # boot, the snapshot was not. Fall back to live evaluation and do
          # NOT write here — this runs on per-connection paths (alpn_offer/0,
          # once per TLS accept), where racing `:persistent_term.put/2` calls
          # would each cost a global GC scan and a log line. The Loader heals
          # the snapshot instead, from one process, within a reload interval.
          :error ->
            feature_enabled?(feature)
        end
    end
  end

  @doc """
  Adds to the boot snapshot any feature it predates (atoms that arrived with
  hot-reloaded code after boot), freezing each at its current live value.
  Called only from `Licensing.Loader`'s reload tick — the snapshot's single
  writer — because `:persistent_term.put/2` costs a global GC scan and must
  stay off the per-connection paths that read the snapshot. Until the tick
  runs, `feature_enabled_at_boot?/1` evaluates a missing feature live.
  """
  @spec heal_boot_snapshot() :: :ok
  def heal_boot_snapshot do
    with snapshot when is_map(snapshot) <- :persistent_term.get(@boot_snapshot_key, nil),
         [_ | _] = missing <- @valid_features -- Map.keys(snapshot) do
      healed = Enum.reduce(missing, snapshot, &Map.put(&2, &1, feature_enabled?(&1)))

      Logger.warning(
        "Boot feature snapshot predates #{inspect(missing)} (code hot-reloaded since boot); " <>
          "freezing them at their current live values"
      )

      :persistent_term.put(@boot_snapshot_key, healed)
    else
      _ -> :ok
    end
  end

  @doc """
  The effective `:features` configuration, honouring a test's process-scoped
  override. `AlterneraProxy.Features` reads through this so both flag surfaces
  agree.
  """
  @spec configured_features() :: map() | keyword()
  def configured_features, do: features_config()

  if @test_overrides do
    @features_pdict_key :alternera_proxy_features_override
    @pro_pdict_key :alternera_proxy_pro_override
    @pro_edition_pdict_key :alternera_proxy_pro_edition_override

    @doc """
    Test-only. Scopes a licensing override to the calling process and to every
    process that lists it in `$callers` (LiveView processes, `Task`s, Ash's
    async work). Use it from a test's `setup` instead of
    `Application.put_env(:alternera_proxy, :features | :pro, …)` so the module
    can stay `async: true`.

        Licensing.put_test_override(:features, %{reverse_proxy: true})
        Licensing.put_test_override(:pro, false)
        Licensing.put_test_override(:pro_edition, false)

    No teardown is needed: the override lives in the test process's dictionary
    and dies with it. Only compiled when
    `config :alternera_proxy, :licensing_test_overrides, true` (config/test.exs).
    """
    @spec put_test_override(:features | :pro | :pro_edition, map() | boolean()) :: :ok
    def put_test_override(:features, features) when is_map(features) or is_list(features) do
      Process.put(@features_pdict_key, features)
      :ok
    end

    def put_test_override(:pro, value) when is_boolean(value) do
      Process.put(@pro_pdict_key, value)
      :ok
    end

    def put_test_override(:pro_edition, value) when is_boolean(value) do
      Process.put(@pro_edition_pdict_key, value)
      :ok
    end

    @doc """
    Test-only. Drops an override placed by `put_test_override/2`, restoring the
    global application-env value for the calling process.
    """
    @spec delete_test_override(:features | :pro | :pro_edition) :: :ok
    def delete_test_override(:features), do: drop(@features_pdict_key)
    def delete_test_override(:pro), do: drop(@pro_pdict_key)
    def delete_test_override(:pro_edition), do: drop(@pro_edition_pdict_key)

    defp drop(key) do
      Process.delete(key)
      :ok
    end

    defp features_config do
      case test_override(@features_pdict_key) do
        {:ok, value} -> value
        nil -> Application.get_env(:alternera_proxy, :features, %{})
      end
    end

    defp pro_config do
      case test_override(@pro_pdict_key) do
        {:ok, value} -> value
        nil -> Application.get_env(:alternera_proxy, :pro, false)
      end
    end

    defp pro_edition_config do
      case test_override(@pro_edition_pdict_key) do
        {:ok, value} -> value
        nil -> Application.get_env(:alternera_proxy, :pro_edition, false)
      end
    end

    # Test-only: `config :alternera_proxy, :licensing_public_key` (raw bytes)
    # lets the suite verify keys signed with a throwaway pair.
    defp public_key do
      Application.get_env(:alternera_proxy, :licensing_public_key, @production_public_key)
    end

    # `nil` means "no override in this process tree" — distinct from an
    # override whose value is `false`, hence the `{:ok, value}` wrapper.
    defp test_override(key) do
      case Process.get(key, :__no_override__) do
        :__no_override__ -> caller_override(key, Process.get(:"$callers", []))
        value -> {:ok, value}
      end
    end

    defp caller_override(_key, []), do: nil

    defp caller_override(key, [pid | rest]) do
      with {:dictionary, dict} <- Process.info(pid, :dictionary),
           {^key, value} <- List.keyfind(dict, key, 0) do
        {:ok, value}
      else
        _ -> caller_override(key, rest)
      end
    end
  else
    @spec put_test_override(:features | :pro | :pro_edition, map() | boolean()) :: no_return()
    def put_test_override(_kind, _value) do
      raise "Licensing test overrides are only available when :licensing_test_overrides is set"
    end

    @spec delete_test_override(:features | :pro | :pro_edition) :: no_return()
    def delete_test_override(_kind) do
      raise "Licensing test overrides are only available when :licensing_test_overrides is set"
    end

    defp features_config, do: Application.get_env(:alternera_proxy, :features, %{})
    defp pro_config, do: Application.get_env(:alternera_proxy, :pro, false)
    defp pro_edition_config, do: Application.get_env(:alternera_proxy, :pro_edition, false)
    defp public_key, do: @production_public_key
  end
end
