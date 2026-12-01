defmodule AlterneraProxy.TestHelpers do
  @moduledoc """
  Helper functions for creating test resources using Ash.
  """

  alias Ecto.Adapters.SQL.Sandbox

  # Defined before the @doc below, which interpolates it.
  @initial_interval 2

  @doc """
  Repeatedly evaluates an assertion function until it passes or times out.

  This is useful for testing asynchronous operations where you need to wait
  for a condition to become true, but don't want to use a fixed `Process.sleep`.

  The function succeeds as soon as the assertion passes, making tests faster
  than using a fixed sleep duration.

  The function must assert: only a raised `ExUnit.AssertionError` or
  `MatchError` is retried, and any return value, `false` included, counts as
  success. `fn -> count() == 1 end` passes at once whatever `count()` is;
  write `fn -> assert count() == 1 end`. A `false` return cannot be treated
  as failure because a passing `refute` returns `false`.
  `AlterneraProxy.Suite.AssertEventuallyBodiesTest` fails on a body that
  never asserts.

  ## Options

  - `timeout` - Maximum total time to wait in milliseconds (default: 3000)
  - `interval` - Ceiling for the retry interval in milliseconds (default: 100).
    Polling starts at #{@initial_interval}ms and doubles up to this value, so a
    condition that becomes true quickly is not charged a full interval.

  ## Examples

      # Wait for a database record to be updated
      assert_eventually(fn ->
        record = Repo.reload!(record)
        assert record.status == :processed
      end)

      # With custom timeout for slower operations
      assert_eventually(fn ->
        assert length(get_results()) == 5
      end, timeout: 500)

      # Can also return values
      result = assert_eventually(fn ->
        stats = get_stats()
        assert stats.count > 0
        stats
      end)

  """
  def assert_eventually(fun, opts \\ [])

  def assert_eventually(fun, opts) when is_function(fun, 0) do
    # The wait backs off exponentially: @initial_interval doubling up to
    # :interval (the CEILING, not a fixed step). Most awaited writes land in a
    # few ms, and a flat 100ms poll charged every one of them a full 100ms even
    # though the second poll always succeeded — measurably the largest fixed
    # cost in the suite.
    #
    # Backing off rather than polling flat-out is what matters here: a tight
    # 2ms loop monopolizes the shared sandbox DB connection, and async writers
    # (spawned inserts resolving the owner via $callers, e.g.
    # ConnectionRecorder) get their checkout dropped from the DBConnection
    # queue, so the awaited row never appears. With backoff there are only a
    # handful of fast polls before the interval reaches 100ms and leaves the
    # connection idle between attempts. 3s covers writer checkout + retries
    # under contention.
    timeout = Keyword.get(opts, :timeout, 3_000)
    max_interval = Keyword.get(opts, :interval, 100)
    do_assert_eventually(fun, timeout, min(@initial_interval, max_interval), max_interval, nil)
  end

  defp do_assert_eventually(_fun, timeout, _interval, _max_interval, last_error)
       when timeout <= 0 do
    message =
      case last_error do
        nil -> "assert_eventually timed out waiting for assertion to pass"
        error -> "assert_eventually timed out. Last failure: #{Exception.message(error)}"
      end

    raise ExUnit.AssertionError, message: message
  end

  defp do_assert_eventually(fun, timeout, interval, max_interval, _last_error) do
    fun.()
  rescue
    # MatchError is retried too: `assert pattern = value, "message"` compiles
    # to a bare `=` match (the custom-message form of assert/2 does NOT
    # rewrite the pattern the way assert/1 does), so a not-yet-true
    # condition raises MatchError — without this clause the very first
    # poll would fail the test instantly instead of polling until timeout.
    e in [ExUnit.AssertionError, MatchError] ->
      Process.sleep(interval)

      do_assert_eventually(
        fun,
        timeout - interval,
        min(interval * 2, max_interval),
        max_interval,
        e
      )
  end

  @doc """
  Create a test tenant.
  """
  def create_tenant(attrs \\ %{}) do
    default_attrs = %{
      name: "Tenant #{Ecto.UUID.generate()}",
      disabled: false
    }

    attrs = Map.merge(default_attrs, attrs)

    # Use Ash.create! directly with the Tenant resource
    AlterneraProxy.Accounts.Tenant
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false)
  end

  @doc """
  Create a test proxy user.
  """
  def create_proxy_user(tenant, attrs \\ %{}) do
    default_attrs = %{
      tenant_id: tenant.id,
      display_name: "Proxy User #{System.unique_integer([:positive])}",
      auth_methods: [:password],
      auth_match: :any,
      active: true
    }

    attrs = Map.merge(default_attrs, attrs)

    # Use Ash.create! directly with the ProxyUser resource
    AlterneraProxy.Accounts.ProxyUser
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  @doc """
  Create a test IP address for a proxy user.
  """
  def create_proxy_ip(proxy_user, tenant, ip_address, attrs \\ %{}) do
    default_attrs = %{
      proxy_user_id: proxy_user.id,
      tenant_id: tenant.id,
      ip_address: ip_address,
      description: "Test IP",
      active: true
    }

    attrs = Map.merge(default_attrs, attrs)

    # Use Ash.create! directly with the ProxyIpAddress resource
    AlterneraProxy.Accounts.ProxyIpAddress
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  @doc """
  Create a test user using the register_with_password action.
  """
  def create_user(attrs \\ %{}) do
    unique_id = System.unique_integer([:positive])

    default_attrs = %{
      email: "user#{unique_id}@test.com",
      password: "password123",
      password_confirmation: "password123"
    }

    attrs = Map.merge(default_attrs, attrs)

    user = register_user(attrs)
    update_attrs = drop_registration_fields(attrs)

    if map_size(update_attrs) > 0 do
      user
      |> maybe_update_admin_status(update_attrs)
      |> maybe_update_preferences(update_attrs)
      |> maybe_update_name(update_attrs)
      |> maybe_set_current_tenant(update_attrs)
    else
      user
    end
  end

  defp register_user(attrs) do
    AlterneraProxy.Accounts.User
    |> Ash.Changeset.for_create(:register_with_password, %{
      email: get_attr(attrs, :email),
      password: get_attr(attrs, :password),
      password_confirmation: get_attr(attrs, :password_confirmation)
    })
    |> Ash.create!(authorize?: false)
  end

  defp drop_registration_fields(attrs) do
    Map.drop(attrs, [
      :email,
      :password,
      :password_confirmation,
      "email",
      "password",
      "password_confirmation"
    ])
  end

  defp get_attr(attrs, key), do: attrs[key] || attrs[to_string(key)]

  defp maybe_update_admin_status(user, attrs) do
    if get_attr(attrs, :is_super_admin) do
      Ash.update!(
        user,
        %{
          is_super_admin: get_attr(attrs, :is_super_admin),
          disabled: get_attr(attrs, :disabled) || false
        },
        action: :update_admin_status,
        authorize?: false
      )
    else
      user
    end
  end

  defp maybe_update_preferences(user, attrs) do
    if get_attr(attrs, :timezone) || get_attr(attrs, :auto_pause_on_expand) do
      Ash.update!(
        user,
        %{
          timezone: get_attr(attrs, :timezone) || "UTC",
          auto_pause_on_expand: get_attr(attrs, :auto_pause_on_expand) || false
        },
        action: :update_preferences,
        authorize?: false
      )
    else
      user
    end
  end

  defp maybe_update_name(user, attrs) do
    if get_attr(attrs, :name) do
      Ash.update!(user, %{name: get_attr(attrs, :name)}, action: :update, authorize?: false)
    else
      user
    end
  end

  defp maybe_set_current_tenant(user, attrs) do
    tenant_id = get_attr(attrs, :current_tenant_id)

    if tenant_id do
      create_membership(user, %{id: tenant_id}, "tenant_admin")

      Ash.update!(
        user,
        %{current_tenant_id: tenant_id},
        action: :set_current_tenant,
        authorize?: false
      )
    else
      user
    end
  end

  @doc """
  Create a user-tenant membership.
  Valid roles: tenant_admin, test_admin, log_viewer
  """
  def create_membership(user, tenant, role \\ "tenant_admin") do
    AlterneraProxy.Accounts.UserTenantMembership
    |> Ash.Changeset.for_create(:create, %{
      user_id: user.id,
      tenant_id: tenant.id,
      role: role
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  @doc """
  `user` carrying an API key of `role`, the same shape a real request
  produces (`AlterneraProxy.Accounts.ApiKey.from_actor/1` reads it off
  `__metadata__`, and `AshAuthentication.Strategy.ApiKey` hangs it there for
  a request that authenticated with an actual key).

  Since `AlterneraProxy.Accounts.EffectiveRole` — and the policy checks built
  on it, `ApiKeyRole`/`ApiKeyInsufficientRole` — judge the LOWER of this
  role and `user`'s CURRENT membership role in whatever tenant the action
  names, `role` here is the key's own claim, not automatically the effective
  one: pair it with a `create_membership/3` of a different role, or a
  disabled one, to exercise a key that outranks or has outlived its user's
  standing. `member_with_key/3` does the common case — a key that matches a
  freshly created membership — in one call.

  A bare map (no `:id`, no real membership) used to be enough here, because
  the checks read only the key's stored role. Once they read the actor's
  CURRENT membership too, a bare map's `EffectiveRole.fetch/2` call falls
  through to "no id, no role" — every check answers `nil`, refusing
  everything regardless of the role passed in. `user` must be a real
  `AlterneraProxy.Accounts.User` (`create_user/1`) with a membership
  (`create_membership/3`) in the tenant the test cares about.
  """
  def with_api_key(user, role),
    do: %{user | __metadata__: Map.put(user.__metadata__ || %{}, :api_key, %{role: role})}

  @doc """
  A fresh member of `tenant` in `role`, carrying an API key of `key_role`
  (defaults to `role`, i.e. a key that exactly matches a real membership —
  the ordinary case). Pass a different `key_role` to test a key that
  outranks, or trails, its user's actual membership.
  """
  def member_with_key(tenant, role, key_role \\ nil) do
    user = create_user(%{})
    create_membership(user, tenant, to_string(role))
    with_api_key(user, key_role || role)
  end

  @doc """
  Create an API key for a user.
  """
  def create_api_key(user, tenant, attrs \\ %{}) do
    default_attrs = %{
      user_id: user.id,
      tenant_id: tenant.id,
      name: "Test API Key #{System.unique_integer([:positive])}",
      expires_at: DateTime.utc_now() |> DateTime.add(365, :day)
    }

    attrs = Map.merge(default_attrs, attrs)

    AlterneraProxy.Accounts.ApiKey
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  @doc """
  Updates a tenant and synchronously refreshes the SettingsCache.
  Use in tests that need immediate cache consistency.

  ## Example

      updated_tenant = update_tenant_and_sync(tenant, %{redaction_enabled: true})
  """
  def update_tenant_and_sync(tenant, attrs) do
    updated =
      tenant
      |> Ash.Changeset.for_update(:update, attrs)
      |> Ash.update!(authorize?: false)

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(updated.id, updated)
    updated
  end

  @doc """
  `spawn/1` for a process that runs proxy code on the test's behalf.

  A bare `spawn` starts with no `$callers`, so the test's private sandbox
  connection and its `ScopedEnv` / `Licensing` overrides do not reach it —
  a codec or dispatcher started that way reads settings with no connection
  and records nothing. This carries the caller's chain over, as `Task` does.
  """
  def spawn_in_tree(fun) when is_function(fun, 0) do
    callers = [self() | Process.get(:"$callers", [])]

    spawn(fn ->
      Process.put(:"$callers", callers)
      fun.()
    end)
  end

  @doc "`spawn_link/1` with the caller's `$callers`; see `spawn_in_tree/1`."
  def spawn_link_in_tree(fun) when is_function(fun, 0) do
    callers = [self() | Process.get(:"$callers", [])]

    spawn_link(fn ->
      Process.put(:"$callers", callers)
      fun.()
    end)
  end

  @doc """
  Takes shared ownership of the sandbox connections a test needs when it drives
  real proxy connections, and releases them on exit.

  For tests that exercise codecs, pools and listeners through plain
  `ExUnit.Case` rather than `AlterneraProxy.DataCase`. Two repos are involved:

    * `TrafficRepo` takes the recorder's writes. `ConnectionRecorder` writes
      from unlinked processes spawned deep inside the connection handlers —
      they can't be allowed individually, so without a shared owner every
      write raises `DBConnection.OwnershipError` and the row is logged as lost.

    * `Repo` takes the reads the request path performs on its way through:
      settings, pipeline compilation status. These run in whatever process
      the forwarder occupies.

  Owning only TrafficRepo left those Repo reads depending on an ambient shared
  owner belonging to some earlier test, and the two ways that can go are not
  equally survivable. No owner raises, which the request path rescues and
  shrugs off. An owner caught mid-teardown makes the checkout EXIT instead,
  killing the linked task that drives the connection and failing the test —
  a CI-only flake that does not reproduce locally, because it needs the
  previous test's teardown to overlap this test's first Repo read.

  Shared mode is global, so the default is for `async: false` tests only.
  DataCase tests have the equivalent via the `:use_traffic_repo` tag.

  `shared: false` takes private ownership instead, for an async test: only
  the test process and processes listing it in `$callers` (the forwarder a
  test runs in `Task.async`, and what that spawns) reach the connections. A
  write from a process outside that tree raises `DBConnection.OwnershipError`
  and is logged as lost, so a module converts only when every row it asserts
  on is written inside the tree — check by comparing its logged errors with
  the shared-mode run.
  """
  def checkout_proxy_repos!(opts \\ []) do
    shared? = Keyword.get(opts, :shared, true)

    Enum.each([AlterneraProxy.Repo, AlterneraProxy.TrafficRepo], fn repo ->
      owner = Sandbox.start_owner!(repo, shared: shared?)
      ExUnit.Callbacks.on_exit(fn -> Sandbox.stop_owner(owner) end)
    end)

    :ok
  end

  @doc """
  Log in a user for LiveView tests.
  """
  def log_in_user(conn, user) do
    # AshAuthentication stores the token in the session with key "user_token"
    # We need to generate a token for the user

    # Generate a token for the user
    {:ok, token, _claims} = AshAuthentication.Jwt.token_for_user(user)

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_session("user_token", token)
    |> Plug.Conn.assign(:current_user, user)
  end

  @doc """
  Turns a `AlterneraProxy.Features` runtime flag (`:probes_enabled`,
  `:scenarios_enabled`, `:observatory_enabled`, `:workbench_enabled`) on or
  off for the calling test's process tree, on top of whatever feature
  override it already has.
  Probes, Scenarios and the Workbench are off in config/test.exs, the
  Observatory is on.
  """
  @runtime_flags [:probes_enabled, :scenarios_enabled, :observatory_enabled, :workbench_enabled]

  def set_feature_flag(flag, enabled?) when flag in @runtime_flags and is_boolean(enabled?) do
    features = Map.new(AlterneraProxy.Licensing.configured_features())
    AlterneraProxy.Licensing.put_test_override(:features, Map.put(features, flag, enabled?))
  end

  @doc """
  Registers the calling test process under `name`, for an upstream plug
  that reports back to the test by that name.

  The previous test's process may still hold it: ExUnit's runner moves on
  when a test reports `:test_finished`, and the test process exits only
  after sending that, so a plain `Process.register/2` in `setup` fails now
  and then with "the name is already taken". This waits for that holder
  to exit first.
  """
  @spec register_gate!(atom(), timeout()) :: true
  def register_gate!(name, timeout \\ 5_000) when is_atom(name) do
    case Process.whereis(name) do
      nil ->
        :ok

      pid when pid == self() ->
        :ok

      pid ->
        ref = Process.monitor(pid)

        receive do
          {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
        after
          timeout -> raise "#{inspect(name)} is still held by #{inspect(pid)} after #{timeout} ms"
        end
    end

    if Process.whereis(name) == self(), do: true, else: Process.register(self(), name)
  end
end
