defmodule AlterneraWeb.LiveUserAuth do
  @moduledoc """
  Helpers for authenticating users in LiveViews.

  Supports per-tab tenant selection via URL parameter `tenant_id`.
  When a `tenant_id` is present in the URL, that tenant is used for the tab
  instead of the user's default `current_tenant_id` from the database.

  Also loads persistent notifications for the current tenant and attaches hooks
  for acknowledging and refreshing notifications in real-time, and the
  assistant sidebar's hooks (`AlterneraWeb.Live.Hooks.AssistantHook`)
  and Save as test on a pipeline execution
  (`AlterneraWeb.Live.Hooks.SaveExecutionTestHook`).

  While the database is away (`SignInCopy.away?/0`) the user's tenant and
  memberships come from the copy in memory, and `current_user` carries the
  memberships, so that every check of a role made later on the page answers
  from them too, without a query and as the database would. Notifications are
  left out, and a user whose tenant is gone gets another for this page only.
  """

  import Phoenix.Component
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1]
  use AlterneraWeb, :verified_routes
  require Ash.Query
  require Logger

  alias Alternera.Accounts.{GuestLogins, Notification, UserTenantMembership}
  alias Alternera.Accounts.TenantCache
  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.Proxy.SignInCopy
  alias AlterneraWeb.AccessUnreadableError
  alias AlterneraWeb.Live.Hooks.AssistantHook
  alias AlterneraWeb.Live.Hooks.SaveExecutionTestHook
  alias AlterneraWeb.NotificationHelpers
  alias AlterneraWeb.OfflineGuard
  alias AshAuthentication.Phoenix.LiveSession

  # This is used for nested liveviews to fetch the current user.
  # To use, place the following at the top of that liveview:
  # on_mount {AlterneraWeb.LiveUserAuth, :current_user}
  def on_mount(:current_user, _params, session, socket) do
    {:cont, LiveSession.assign_new_resources(socket, session)}
  end

  def on_mount(:live_user_optional, _params, _session, socket) do
    if socket.assigns[:current_user] do
      {:cont, socket}
    else
      {:cont, assign(socket, :current_user, nil)}
    end
  end

  def on_mount(:live_user_required, params, _session, socket) do
    cond do
      is_nil(socket.assigns[:current_user]) ->
        {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/sign-in")}

      socket.assigns.current_user.must_change_password ->
        # Bootstrap/console-reset passwords must be replaced before anything
        # else is reachable (see the must_change_password attribute).
        {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/change-password")}

      true ->
        mount_required_user(params, socket)
    end
  end

  # For the forced password-change page itself: requires a signed-in user but
  # deliberately skips the must_change_password gate (it IS the gate's
  # destination) and the tenant/notification machinery.
  def on_mount(:live_password_change, _params, _session, socket) do
    if socket.assigns[:current_user] do
      {:cont, socket}
    else
      {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/sign-in")}
    end
  end

  def on_mount(:live_no_user, _params, _session, socket) do
    if socket.assigns[:current_user] do
      {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/")}
    else
      {:cont, assign(socket, :current_user, nil)}
    end
  end

  defp mount_required_user(params, socket) do
    user = load_user_with_tenant(socket.assigns.current_user)

    # ONE membership read per mount. Every tenant question below is answered
    # from this list: whether a `?tenant_id=` context is allowed, whether the
    # stored default is still a live membership, which tenant to re-home to
    # when it is not, and what the sidebar's switcher lists. Before this the
    # resolution path and the `:user_tenants` preload each ran their own read,
    # because the first runs before the assign exists.
    #
    # The list is deliberately UNCAPPED. The Free-tier "one tenant" limit is a
    # property of the switcher's LIST, not of access, and is applied once at
    # the `:user_tenants` assign (`licensed_tenants/1`). An access check that
    # only saw the capped list would deny a Free-tier user with more than one
    # membership every tenant but the first — which the capped loader this
    # replaces really did, on the `?tenant_id=` path.
    #
    # Note the asymmetry that leaves, deliberately: a Free-tier user holding a
    # second membership (a licence lapse leaves the rows behind — the create
    # action is gated) can now open it as a `?tenant_id=` tab context, but
    # still cannot make it their stored default. `TenantSwitchController` and
    # the MCP `switch_tenant` tool both gate the WRITE on `:multi_tenant`.
    # Reading a tenant you hold a live membership in is not the licensed
    # feature; managing more than one of them is.
    #
    # It is threaded as a plain argument rather than preloaded onto `user`,
    # for two reasons. It is the ENABLED-ONLY subset, so a struct carrying it
    # would claim a `tenant_memberships` load it does not have (a real load
    # includes disabled rows, which is why `tenant_membership_includes?/3`
    # still checks the flag per row). And `user` becomes `:current_user`: a
    # membership list cached there would outlive the mount, while the
    # `handle_params` tenant switches in ProxyMonitorLive, SearchLive,
    # TestsLive, SettingsLive, ImportLive and Pipelines all re-call
    # `resolve_tenant_from_params/2` per switch precisely so a mid-session
    # revocation lands.
    memberships = load_enabled_memberships(user)
    user = carry_memberships(user, memberships)

    # A guest (plan 072 phase 9) has a membership with the role `:guest`,
    # which every membership read leaves out (`Preparations.LeaveOutGuests`):
    # their pages are under `/guest`. Only a user with no member membership
    # is asked, so a member's mount reads nothing more.
    # A failed read lets nobody in: it is not taken for "a guest nowhere".
    case guest_pages?(user, memberships) do
      true ->
        {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/guest")}

      false ->
        mount_member(params, socket, user, memberships)

      # Not a redirect to sign-in, which sends a signed-in user back here.
      {:error, message} ->
        raise AccessUnreadableError, message <> " Try again in a moment."
    end
  end

  defp guest_pages?(%{is_super_admin: true}, _memberships), do: false
  defp guest_pages?(_user, [_ | _]), do: false

  # A guest does not sign in from the copy (`OfflineSignIn`); one whose session
  # is older is shown the notice of the guest pages.
  defp guest_pages?(user, []) do
    if SignInCopy.away?() do
      SignInCopy.guest_only?(user)
    else
      with {:ok, rows} <- GuestLogins.guest_memberships(user.id), do: rows != []
    end
  end

  # Only while the copy answers: with the database a check reads the row again,
  # which is how it sees what has changed since the mount.
  defp carry_memberships(user, memberships) do
    if SignInCopy.away?(),
      do: Ash.Resource.set_metadata(user, %{memberships: memberships, opened_offline: true}),
      else: user
  end

  defp mount_member(params, socket, user, memberships) do
    # Check for tenant_id in URL params for per-tab tenant support
    socket =
      case resolve_tenant_from_params(params, user, memberships) do
        {:ok, tenant} ->
          # Use URL-specified tenant for this tab
          socket
          |> assign(:current_user, %{
            user
            | current_tenant: tenant,
              current_tenant_id: tenant.id
          })
          |> assign(:current_tenant, tenant)
          |> assign(:current_tenant_id, tenant.id)
          |> assign(:tenant_from_url, true)

        {:error, :disabled} ->
          # Tenant was disabled — refuse the URL context and fall back to the
          # user's default tenant (which is itself disabled-checked below).
          Logger.warning(
            "User #{user.id} attempted to access disabled tenant #{params["tenant_id"]}"
          )

          socket
          |> ensure_user_has_tenant(user, memberships)
          |> assign(:tenant_from_url, false)

        {:error, :no_access} ->
          # User doesn't have access to requested tenant - fall back to default
          Logger.warning(
            "User #{user.id} attempted to access tenant #{params["tenant_id"]} without permission"
          )

          socket
          |> ensure_user_has_tenant(user, memberships)
          |> assign(:tenant_from_url, false)

        {:error, :not_found} ->
          # No tenant_id in URL or invalid - use user's default
          socket
          |> ensure_user_has_tenant(user, memberships)
          |> assign(:tenant_from_url, false)
      end

    # The user's STORED default tenant, as distinct from the tenant this tab is
    # looking at. The layout cannot read this off `@current_user`: the
    # `?tenant_id=` branch above rewrites `current_tenant_id` on the in-memory
    # struct, so there `@current_user.current_tenant_id` is the per-tab tenant
    # and the stored default is nowhere in the assigns. `user` is the freshly
    # loaded record, untouched by that rewrite; in the fallback branches
    # `ensure_user_has_tenant/3` may have re-homed the user in the database, so
    # those have to read the default back off the (updated) socket instead.
    socket =
      assign(
        socket,
        :default_tenant_id,
        if(socket.assigns[:tenant_from_url],
          do: user.current_tenant_id,
          else: socket.assigns.current_user.current_tenant_id
        )
      )

    # Load persistent notifications and subscribe to updates
    socket = load_and_subscribe_notifications(socket)

    # Kill this LiveView if the user is disabled while it is connected
    socket = subscribe_to_user_status(socket)

    # The switcher's list, from the memberships already read above — on the
    # disconnected render too. This used to be skipped there, on the grounds
    # that the component's `:not_loaded` fallback re-queries on its own and the
    # connected mount would repeat the read anyway; that stopped being true the
    # moment the tenant resolution above needed the same list. Assigning it
    # here REMOVES the fallback's query rather than adding one.
    #
    # `Layouts.app/1` is a function component, so it only sees `:user_tenants`
    # if the call site forwards it; the fallback stays as the safety net for a
    # call site that forgets the attr (which is what
    # `TenantSwitcherQueryCountTest` guards).
    socket =
      Phoenix.Component.assign_new(socket, :user_tenants, fn ->
        licensed_tenants(memberships)
      end)

    # The same uncapped list, for the page's own mount-time role checks:
    # `MaskingAccess`, `TestWriteAccess`, `PipelineWriteAccess` and
    # `TenantRole` answer from it instead of reading the membership row once
    # each (four reads per render on /monitor). It is a snapshot of THIS
    # mount, so only checks made while mounting may use it; event handlers and
    # `handle_params` tenant switches read again, for the same reason the
    # list is not cached on `:current_user` (see above). Between mounts,
    # `:access_changed` reloads the page whenever a membership changes.
    socket = assign(socket, :mount_memberships, memberships)

    # The assistant sidebar's page context and event hooks: a super admin
    # while the assistant is available, nothing for anyone else (spec 057).
    socket = AssistantHook.attach(socket)

    # Save as test on a pipeline execution, wherever one is drawn.
    socket = SaveExecutionTestHook.attach(socket)

    # The sidebar's environment picker: the tab's `?environment=`, checked
    # against the tenant's environments (licensed only).
    socket = AlterneraWeb.EnvironmentPicker.mount(socket, params)

    {:cont, socket}
  end

  @doc """
  Resolves tenant from URL params with access validation.

  Returns:
  - `{:ok, tenant}` if tenant_id is valid and user has access
  - `{:error, :no_access}` if tenant exists but user doesn't have access
  - `{:error, :disabled}` if the tenant exists but is disabled
  - `{:error, :not_found}` if no tenant_id in params or tenant doesn't exist

  A disabled tenant is refused for everyone, super admins included: a disabled
  tenant is not a context anyone works in. Re-enabling it stays reachable via
  the tenant admin page (`/tenants/:id`), which routes on its own `:id` param
  and never goes through here. The lookup is TTL-cached in
  `Alternera.Accounts.TenantCache`, which a tenant write invalidates on the
  writing node, so a disable takes effect on the next mount there; other nodes
  reconcile when the entry expires.
  """
  def resolve_tenant_from_params(params, user),
    do: resolve_tenant_from_params(params, user, nil)

  # `memberships` is an already-read enabled-membership list, or nil for
  # "read it if you need it". Only the mount has one to offer; every other
  # caller goes through the public arity above and pays for its own read,
  # which is what keeps a mid-session revocation visible to them.
  defp resolve_tenant_from_params(%{"tenant_id" => tenant_id}, user, memberships)
       when is_binary(tenant_id) and tenant_id != "" do
    case Ecto.UUID.cast(tenant_id) do
      {:ok, _uuid} ->
        if has_tenant_access?(user, tenant_id, memberships) do
          case get_tenant(tenant_id) do
            {:ok, %{disabled: true}} -> {:error, :disabled}
            {:ok, tenant} -> {:ok, tenant}
            _ -> {:error, :not_found}
          end
        else
          {:error, :no_access}
        end

      :error ->
        {:error, :not_found}
    end
  end

  defp resolve_tenant_from_params(_params, _user, _memberships), do: {:error, :not_found}

  @doc """
  Checks if user has access to a specific tenant.
  Super admins have access to all tenants (PRO only).
  """
  def has_tenant_access?(user, tenant_id), do: has_tenant_access?(user, tenant_id, nil)

  defp has_tenant_access?(user, tenant_id, memberships) do
    (user.is_super_admin and Alternera.Licensing.feature_enabled?(:super_admin_bypass)) ||
      tenant_membership_includes?(user, tenant_id, memberships)
  end

  # A DISABLED membership grants nothing: the JSON:API router, the MCP
  # session plug and `Checks.ActorTenantMembership` all honour the flag, and
  # the browser must agree — before this, disabling a membership revoked API
  # and MCP access while the user could still list, switch into and use the
  # tenant here. The preloaded `user.tenant_memberships` carries every row,
  # so the flag is checked per membership; `load_enabled_memberships/1`
  # filters it out at the query.
  defp tenant_membership_includes?(user, tenant_id, memberships) do
    memberships =
      cond do
        is_list(memberships) -> memberships
        is_list(user.tenant_memberships) -> user.tenant_memberships
        true -> load_enabled_memberships(user)
      end

    Enum.any?(memberships, fn membership ->
      not membership_disabled?(membership) and
        to_string(membership.tenant_id) == to_string(tenant_id)
    end)
  end

  defp membership_disabled?(%{disabled: true}), do: true
  defp membership_disabled?(_), do: false

  # The user's enabled memberships, UNCAPPED. Kept separate from
  # `licensed_tenants/1` because the two have different jobs: this one answers
  # "which tenants may this user work in", and the licence cap answers "how
  # many of them does this installation show". They used to be one function,
  # which is why the cap could not be reused by an access check.
  #
  # A read failure denies rather than raises: an unreadable membership is not
  # an enabled one. Since the mount now answers every tenant question from
  # this one list, that means a transient failure blanks the tab's tenant
  # context for that render — `default_tenant_revoked?/2` says "revoked" and
  # `claim_enabled_tenant/3` then finds nothing to re-home to, so re-homing
  # cannot rescue it the way it could when the two ran separate queries. The
  # next render recovers. Fail-closed is the right direction here; it is just
  # a blunter closure than before.
  defp load_enabled_memberships(current_user) do
    if SignInCopy.away?(),
      do: SignInCopy.memberships(current_user.id),
      else: read_enabled_memberships(current_user)
  end

  defp read_enabled_memberships(current_user) do
    query =
      UserTenantMembership
      |> Ash.Query.for_read(:enabled_for_user, %{user_id: current_user.id})
      # `user_id` and `view_unmasked` are for the role checks that answer from
      # this list (`:mount_memberships`), not for anything here.
      |> Ash.Query.select([:id, :user_id, :tenant_id, :role, :view_unmasked, :disabled])
      |> Ash.Query.load(
        tenant: Ash.Query.select(Alternera.Accounts.Tenant, [:id, :name, :disabled])
      )

    case Ash.read(query, actor: current_user) do
      {:ok, memberships} ->
        memberships

      {:error, error} ->
        Logger.error("Failed to load tenant memberships in on_mount: #{inspect(error)}")
        []
    end
  end

  # On the Free tier the switcher offers one tenant. This caps the LIST ONLY —
  # never an access check, never the re-homing choice. A Free-tier user can
  # hold more than one membership (a licence lapse leaves the rows behind), and
  # capping the check would lock them out of every tenant but the first.
  #
  # Nothing renders the capped list today: `Layouts.app/1` gates
  # `<.tenant_switcher>` on `:multi_tenant` too, so on the Free tier the
  # switcher is not drawn at all. The cap is kept so the assign keeps its
  # meaning independently of that gate rather than because a template reads
  # it — drop one and the other silently becomes load-bearing.
  defp licensed_tenants(memberships) do
    if Alternera.Licensing.feature_enabled?(:multi_tenant) do
      memberships
    else
      Enum.take(memberships, 1)
    end
  end

  # Notification loading and hooks

  # The tenant this mount is actually working in. Tenant resolution assigns
  # `:current_tenant_id` on every path — including the verdict "no tenant",
  # which it records as an explicit nil — and this reads only that assign. It
  # used to fall back to the user's stored default when the assign was absent,
  # and the path that re-homed a user with no usable membership left it absent:
  # a removed member kept loading, and could acknowledge, the notifications of
  # the tenant just refused. `authorize_acknowledge/2` is a permission check, so
  # anything short of a resolved tenant is no tenant.
  defp effective_tenant_id(socket), do: socket.assigns[:current_tenant_id]

  defp load_and_subscribe_notifications(socket) do
    tenant_id = effective_tenant_id(socket)

    socket = assign_notifications(socket, tenant_id)

    if connected?(socket) && (tenant_id || installation_scope?(socket)) do
      if tenant_id do
        Phoenix.PubSub.subscribe(Alternera.PubSub, "notifications:#{tenant_id}")
      end

      if installation_scope?(socket) or license_scope?(socket) do
        Phoenix.PubSub.subscribe(Alternera.PubSub, SystemNotifications.topic())
      end

      socket
      |> attach_hook(:notification_events, :handle_event, &handle_notification_event/3)
      |> attach_hook(:notification_info, :handle_info, &handle_notification_info/2)
    else
      socket
    end
  end

  # Installation-scoped notifications describe the node — a port leak, a dead
  # listener — not any tenant's traffic. Only super admins can act on them, so
  # only super admins are shown them; a tenant user would see internals they
  # cannot do anything about.
  defp installation_scope?(socket) do
    user = socket.assigns.current_user

    # The licence check is not optional. `is_super_admin` is a plain user
    # attribute, and on Free tier such a user is deliberately treated as an
    # ordinary tenant admin everywhere else (`has_tenant_access?/2`,
    # `Policies.SuperAdminCheck`, `AdminLive.mount/3`). Gating on the flag
    # alone would show them — and let them acknowledge — node-internal
    # conditions like a dead listener or a failing database, on an
    # installation where the admin panel that owns those is unreachable.
    user.is_super_admin == true and
      Alternera.Licensing.feature_enabled?(:super_admin_bypass)
  end

  # The one exception: the licence row. It is installation-scoped too, but
  # the person who has to act on it in Free mode is the seeded admin, who
  # has the attribute and not the bypass. They see and may acknowledge that
  # single category, and nothing else in the installation scope.
  defp license_scope?(socket) do
    Alternera.Licensing.manageable_by?(socket.assigns.current_user) and
      not installation_scope?(socket)
  end

  # `scope` names which list a broadcast actually changed, so an event on one
  # does not pay for a read of the other. A super admin sits on both topics,
  # and the tenant one fires on every ordinary certificate acknowledgement.
  # `:all` is the initial load, where neither list is in the socket yet.
  defp assign_notifications(socket, tenant_id, scope \\ :all) do
    tenant_notifications =
      if reload?(socket, scope, :tenant_notifications, scope != :installation) do
        if tenant_id, do: load_pending_notifications(tenant_id), else: []
      else
        socket.assigns[:tenant_notifications] || []
      end

    installation_notifications =
      if reload?(socket, scope, :installation_notifications, scope == :installation) do
        cond do
          installation_scope?(socket) -> load_installation_notifications()
          license_scope?(socket) -> load_installation_notifications(:license)
          true -> []
        end
      else
        socket.assigns[:installation_notifications] || []
      end

    socket
    |> assign(:tenant_notifications, tenant_notifications)
    |> assign(:installation_notifications, installation_notifications)
    |> assign(
      :persistent_notifications,
      order_notifications(
        installation_notifications ++
          drop_echoed(tenant_notifications, installation_notifications)
      )
    )
    |> assign(:notifications_revision, socket.assigns[:notifications_revision] || 0)
  end

  # Some conditions raise one row for the installation and one per tenant it
  # reaches (the roots Mozilla removed: `TrustStore`), so a tenant admin hears
  # of it too. A super admin would see both, saying the same thing. The
  # tenant's row is left out while an installation row of the same reference
  # carries the same metadata, i.e. names the same roots; one that differs
  # (a tenant that trusts fewer of them) still shows.
  defp drop_echoed(tenant_notifications, []), do: tenant_notifications

  defp drop_echoed(tenant_notifications, installation_notifications) do
    echoed =
      for %{reference_id: ref, metadata: meta} <- installation_notifications,
          is_binary(ref) and is_map(meta) and map_size(meta) > 0,
          into: MapSet.new(),
          do: {ref, meta}

    Enum.reject(tenant_notifications, &MapSet.member?(echoed, {&1.reference_id, &1.metadata}))
  end

  # Always load on `:all`, and always load a list the socket has never held —
  # skipping that would leave the banner permanently missing half its content
  # if the first event to arrive happened to be scoped to the other half.
  defp reload?(_socket, :all, _key, _scoped?), do: true

  defp reload?(socket, _scope, key, scoped?) do
    scoped? or not Map.has_key?(socket.assigns, key)
  end

  # A LiveComponent cannot subscribe to PubSub, and this hook halts the
  # message before the LiveView's own `handle_info` could forward it. So the
  # refresh is published as an assign instead: a parent LiveView passes this
  # revision to a notification-rendering component, which reloads when it
  # moves. See `AlterneraWeb.Admin.NotificationsTab`.
  defp bump_revision(socket) do
    assign(socket, :notifications_revision, (socket.assigns[:notifications_revision] || 0) + 1)
  end

  # Same ordering the tenant-scoped read applies, so a merged list does not
  # look arbitrary: worst first, then newest.
  #
  # Ranked, not sorted on the atom: term order is alphabetical, so
  # `:error < :info < :warning` and a descending sort would put warnings above
  # errors. The weights live on the resource so this and every Ash-side sort
  # share one table.
  defp order_notifications(notifications) do
    Enum.sort_by(
      notifications,
      &{Notification.severity_rank(&1.severity), &1.inserted_at},
      :desc
    )
  end

  # An already-connected LiveView never re-runs get_by_subject, so without
  # this a disabled user's mounted LiveViews would keep working until the
  # socket happens to reconnect. LogOutEverywhereOnDisable broadcasts on this
  # topic when an account is disabled.
  defp subscribe_to_user_status(socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(
        Alternera.PubSub,
        "user_status:#{socket.assigns.current_user.id}"
      )

      attach_hook(socket, :user_status, :handle_info, &handle_user_status_info/2)
    else
      socket
    end
  end

  defp handle_user_status_info(:user_disabled, socket) do
    {:halt, Phoenix.LiveView.redirect(socket, to: ~p"/sign-in")}
  end

  # Fired by a password change (own or console reset); this page may well be
  # the one the user changed it on, so say why they are back at sign-in.
  defp handle_user_status_info(:sessions_revoked, socket) do
    {:halt,
     socket
     |> Phoenix.LiveView.put_flash(:info, "Password changed — sign in with your new password")
     |> Phoenix.LiveView.redirect(to: ~p"/sign-in")}
  end

  # Fired when the user's membership, role, unmask permission or super-admin
  # status changes, or a tenant they belong to is disabled or changes what it
  # masks (`Changes.BroadcastAccessChanged`). What this page decided at mount
  # may no longer hold; reloading runs every check again.
  defp handle_user_status_info(:access_changed, socket) do
    {:halt,
     socket
     |> Phoenix.LiveView.put_flash(:info, "What you may see changed, so the page was reloaded")
     |> Phoenix.LiveView.redirect(to: ~p"/")}
  end

  defp handle_user_status_info(_message, socket), do: {:cont, socket}

  defp load_pending_notifications(tenant_id) do
    if SignInCopy.away?(), do: [], else: read_pending_notifications(tenant_id)
  end

  defp read_pending_notifications(tenant_id) do
    actor = Alternera.SystemActor.new()

    case Ash.read(
           Notification |> Ash.Query.for_read(:pending_for_tenant, %{tenant_id: tenant_id}),
           actor: actor,
           tenant: tenant_id
         ) do
      {:ok, notifications} ->
        notifications

      {:error, error} ->
        Logger.error("Failed to load notifications for tenant #{tenant_id}: #{inspect(error)}")
        []
    end
  end

  defp handle_notification_event(
         "acknowledge_notification",
         %{"id" => notification_id},
         socket
       ) do
    if SignInCopy.away?(),
      do: {:halt, NotificationHelpers.notify_error(socket, OfflineGuard.nothing_changed())},
      else: acknowledge(notification_id, socket)
  end

  defp handle_notification_event(_event, _params, socket) do
    {:cont, socket}
  end

  defp acknowledge(notification_id, socket) do
    user_id = socket.assigns.current_user.id
    actor = Alternera.SystemActor.new()

    # Untenanted fetch: the banner carries both tenant-scoped and
    # installation-scoped rows, and a tenant-scoped `Ash.get` can never see
    # the latter. The resource is `global? true`, so this reaches both.
    #
    # That makes the authorization check below LOAD-BEARING. The actor is the
    # system actor, which bypasses every Ash policy, and this hook is attached
    # for every authenticated user — so without it any tenant member could
    # acknowledge any other tenant's notification, or a super-admin-only
    # installation one, just by pushing this event with an arbitrary UUID.
    with {:ok, notification} <-
           Ash.get(Notification, notification_id, actor: actor, authorize?: false),
         :ok <- authorize_acknowledge(notification, socket) do
      acknowledge_notification(notification, user_id, actor, socket)
    else
      {:error, :unauthorized} ->
        Logger.warning(
          "User #{user_id} attempted to acknowledge notification #{notification_id} " <>
            "outside their scope"
        )

        {:halt, socket}

      {:error, error} ->
        Logger.error("Failed to find notification #{notification_id}: #{inspect(error)}")
        {:halt, socket}
    end
  end

  # A user may only silence what they can see: their current tenant's rows,
  # and — for a super admin — the installation-scoped ones. Mirrors exactly
  # what `assign_notifications/2` puts in the banner.
  defp authorize_acknowledge(%{tenant_id: nil, category: category}, socket) do
    cond do
      installation_scope?(socket) -> :ok
      category == :license and license_scope?(socket) -> :ok
      true -> {:error, :unauthorized}
    end
  end

  defp authorize_acknowledge(%{tenant_id: tenant_id}, socket) do
    current = effective_tenant_id(socket)

    if to_string(tenant_id) == to_string(current) do
      :ok
    else
      {:error, :unauthorized}
    end
  end

  defp acknowledge_notification(notification, user_id, actor, socket) do
    notification_id = notification.id

    case Ash.update(notification, %{acknowledged_by_id: user_id},
           action: :acknowledge,
           actor: actor,
           tenant: notification.tenant_id,
           authorize?: false
         ) do
      {:ok, _updated} ->
        # Remove from local list
        notifications =
          Enum.reject(socket.assigns.persistent_notifications, &(&1.id == notification_id))

        # Broadcast so other sessions seeing this row also update
        broadcast_notification_change(notification.tenant_id)

        {:halt, assign(socket, :persistent_notifications, notifications)}

      {:error, error} ->
        Logger.error("Failed to acknowledge notification #{notification_id}: #{inspect(error)}")

        {:halt, socket}
    end
  end

  # Installation rows are readable only through the system actor: the read
  # policy walks tenant memberships, and a row with no tenant has nothing to
  # walk. Gating on `is_super_admin` is what authorizes this — see
  # `installation_scope?/1`.
  defp load_installation_notifications(only_category \\ nil) do
    if SignInCopy.away?(), do: [], else: read_installation_notifications(only_category)
  end

  defp read_installation_notifications(only_category) do
    query =
      Notification
      |> Ash.Query.filter(is_nil(tenant_id) and acknowledged == false and is_nil(resolved_at))
      |> then(fn q ->
        if only_category, do: Ash.Query.filter(q, category == ^only_category), else: q
      end)
      |> Ash.Query.sort(severity_rank: :desc, inserted_at: :desc)

    case Ash.read(query, actor: Alternera.SystemActor.new(), authorize?: false) do
      {:ok, notifications} ->
        notifications

      {:error, error} ->
        Logger.error("Failed to load installation notifications: #{inspect(error)}")
        []
    end
  end

  defp broadcast_notification_change(tenant_id),
    do: SystemNotifications.broadcast_change(tenant_id)

  defp handle_notification_info({:notifications_updated, scope}, socket) do
    tenant_id = effective_tenant_id(socket)

    # What is shown stays while there is nowhere to read it again.
    if SignInCopy.away?(),
      do: {:halt, socket},
      else: {:halt, socket |> assign_notifications(tenant_id, scope) |> bump_revision()}
  end

  defp handle_notification_info(_msg, socket) do
    {:cont, socket}
  end

  # Tenant resolution helpers

  defp get_tenant(tenant_id) do
    if SignInCopy.away?(), do: copied_tenant(tenant_id), else: TenantCache.fetch(tenant_id)
  end

  defp copied_tenant(tenant_id) do
    case SignInCopy.tenant(tenant_id) do
      nil -> {:error, :not_found}
      tenant -> {:ok, tenant}
    end
  end

  # A get by primary key rather than `Ash.load(user, :current_tenant)`: the
  # load re-reads the user row first (`id, current_tenant_id`), a query per
  # render that only repeats what `:current_user` already holds. A tenant row
  # that is gone comes back as nil, the same "loaded and nil" the load gave.
  defp load_user_with_tenant(user) do
    # Only load if current_tenant relationship is not already loaded
    case user.current_tenant do
      %Ash.NotLoaded{} when is_nil(user.current_tenant_id) ->
        %{user | current_tenant: nil}

      %Ash.NotLoaded{} ->
        case read_tenant(user.current_tenant_id) do
          {:ok, tenant} ->
            %{user | current_tenant: tenant}

          {:error, error} ->
            # The user is handed back with `current_tenant` still
            # `%Ash.NotLoaded{}`, which `tenant_disabled?/1` reads as "not
            # disabled": a failed load is indistinguishable from an enabled
            # tenant. Deliberate, not an oversight — the alternative, treating
            # unknown as disabled, sends the user through
            # `claim_enabled_tenant/3`, and that PERSISTS the new choice via
            # `set_user_tenant/3`. A transient read failure would then move
            # users off their own default tenant for good. This log is the only
            # signal that a mount ran on an unknown tenant.
            Logger.error(
              "Failed to load current_tenant #{inspect(user.current_tenant_id)} for user #{user.id}: #{inspect(error)}"
            )

            user
        end

      _ ->
        user
    end
  end

  defp read_tenant(tenant_id) do
    if SignInCopy.away?() do
      {:ok, SignInCopy.tenant(tenant_id)}
    else
      Ash.get(Alternera.Accounts.Tenant, tenant_id,
        actor: Alternera.SystemActor.new(),
        not_found_error?: false
      )
    end
  end

  @doc false
  # Public only so the `%Ash.NotLoaded{}` branch below can be tested without
  # faking an Ash failure; treat it as private.
  #
  # `memberships` is the mount's single uncapped read (see
  # `mount_required_user/2`); `user` is the clean struct that gets assigned, so
  # the list is passed alongside rather than preloaded onto it. The
  # `tenant_unknown?/1` branch below short-circuits before it is consulted,
  # which is what lets that branch be tested without touching the database.
  def ensure_user_has_tenant(socket, user, memberships)
      when not is_nil(user.current_tenant_id) do
    # A user parked on a tenant that has since been disabled — or whose own
    # membership to it has been disabled or removed — is re-homed to an enabled
    # membership rather than left inside a tenant they no longer belong to.
    # This is the branch every RETURNING user takes: `current_tenant_id` is
    # persisted, so without the membership check a revoked membership kept full
    # session access to the tenant on every subsequent mount.
    cond do
      tenant_unknown?(user.current_tenant) ->
        # `load_user_with_tenant/1` could not read the tenant, so "is it
        # disabled?" has no answer — and answering "no" let a user parked on a
        # DISABLED tenant keep mounting into it. Re-homing is not the
        # alternative: `claim_enabled_tenant/3` PERSISTS a new default via
        # `set_user_tenant/3`, so a transient read failure would move the user
        # off their own tenant for good. This mount gets no tenant instead, as
        # an explicit nil rather than an absent assign: `effective_tenant_id/1`
        # keys its fallback on the assign being ABSENT, so only the nil makes
        # the refusal stick. nil is also the value the sidebar's tenant switcher
        # already guards for (`offer_default_action?`), where an absent assign
        # is merely the untested path. The next mount that reads the tenant
        # restores it untouched.
        Logger.error(
          "User #{user.id} default tenant #{user.current_tenant_id} could not be loaded — refusing tenant context for this mount"
        )

        refuse_tenant_context(socket, user)

      tenant_disabled?(user.current_tenant) ->
        Logger.info(
          "User #{user.id} default tenant #{user.current_tenant_id} is disabled — re-homing"
        )

        claim_enabled_tenant(socket, user, memberships)

      default_tenant_revoked?(user, memberships) ->
        Logger.info(
          "User #{user.id} membership to default tenant #{user.current_tenant_id} is revoked — re-homing"
        )

        claim_enabled_tenant(socket, user, memberships)

      true ->
        socket
        |> assign(:current_user, user)
        |> assign(:current_tenant, user.current_tenant)
        |> assign(:current_tenant_id, user.current_tenant_id)
    end
  end

  def ensure_user_has_tenant(socket, user, memberships),
    do: claim_enabled_tenant(socket, user, memberships)

  # Asks the one question this branch needs — "is there still an enabled
  # membership for the parked tenant?" — rather than going through
  # `has_tenant_access?/2`, whose membership list used to be capped to one row
  # on the Free tier and would re-home a user off a perfectly good second
  # membership. `memberships` is the mount's uncapped read and already excludes
  # disabled rows, so this is the same question the `:enabled_for_user_and_tenant`
  # read action asked, answered without a second round trip. A super admin with
  # the bypass keeps the tenant regardless; `set_current_tenant` refuses a
  # tenant the user has no membership row in, so this is never the only thing
  # standing between an admin and a tenant context.
  defp default_tenant_revoked?(user, memberships) do
    if user.is_super_admin and Alternera.Licensing.feature_enabled?(:super_admin_bypass) do
      false
    else
      not Enum.any?(memberships, fn membership ->
        to_string(membership.tenant_id) == to_string(user.current_tenant_id)
      end)
    end
  end

  # Picks the first membership whose tenant is enabled. When the user has none,
  # the mount gets no tenant: see `refuse_tenant_context/2`.
  #
  # This is the `:enabled_in_enabled_tenants` read action's question — enabled
  # membership, enabled tenant — asked of the mount's already-loaded list,
  # which carries the tenant's `disabled` flag for exactly this. Neither the
  # action nor this sorts, so "first" was and stays whichever row comes back
  # first; the choice is "any usable membership", not a particular one.
  defp claim_enabled_tenant(socket, user, memberships) do
    case Enum.find(memberships, &enabled_tenant?/1) do
      nil -> refuse_tenant_context(socket, user)
      membership -> set_user_tenant(socket, user, membership.tenant_id)
    end
  end

  # The verdict "no tenant", recorded where every reader looks. Pages take the
  # tab's tenant from `@current_user.current_tenant_id` as often as from
  # `:current_tenant_id`, and the persisted column still names the tenant just
  # refused (a disabled tenant, a removed or disabled membership): nothing
  # clears it when access goes. Returning the socket untouched used to leave
  # that stale id on the struct, and the monitor subscribed to the revoked
  # tenant's live traffic, the notification hooks loaded and acknowledged its
  # notifications, and Systems and Resources read its hosts and record
  # history, all for a user who no longer belonged to it. Only this mount's
  # in-memory struct is blanked; the column keeps its value, so a membership
  # that comes back restores the default on the next mount.
  defp refuse_tenant_context(socket, user) do
    socket
    |> assign(:current_user, %{user | current_tenant_id: nil, current_tenant: nil})
    |> assign(:current_tenant, nil)
    |> assign(:current_tenant_id, nil)
  end

  defp enabled_tenant?(%{tenant: %{disabled: false}}), do: true
  defp enabled_tenant?(_), do: false

  defp tenant_disabled?(%{disabled: disabled}), do: disabled == true
  defp tenant_disabled?(_), do: false

  # Distinct from "loaded and nil" (the tenant row is gone), which the
  # membership check in `default_tenant_revoked?/2` already catches.
  defp tenant_unknown?(%Ash.NotLoaded{}), do: true
  defp tenant_unknown?(_), do: false

  defp set_user_tenant(socket, user, tenant_id) do
    if SignInCopy.keeps_decisions?(),
      do: work_in(socket, user, SignInCopy.tenant(tenant_id)),
      else: save_user_tenant(socket, user, tenant_id)
  end

  # For this page only: there is nowhere to save the choice.
  defp work_in(socket, user, nil), do: refuse_tenant_context(socket, user)

  defp work_in(socket, user, tenant) do
    socket
    |> assign(:current_user, %{user | current_tenant: tenant, current_tenant_id: tenant.id})
    |> assign(:current_tenant, tenant)
    |> assign(:current_tenant_id, tenant.id)
  end

  defp save_user_tenant(socket, user, tenant_id) do
    case Ash.update(user, %{current_tenant_id: tenant_id},
           action: :set_current_tenant,
           actor: Alternera.SystemActor.new()
         ) do
      {:ok, updated_user} ->
        updated_user = load_user_with_tenant(updated_user)

        socket
        |> assign(:current_user, updated_user)
        |> assign(:current_tenant, updated_user.current_tenant)
        |> assign(:current_tenant_id, updated_user.current_tenant_id)

      {:error, error} ->
        # The mount completes tenant-less — the user's stored default is the
        # one being re-homed away from, so it must not survive on the struct —
        # and this log is the only trace a persistently failing re-home leaves
        # behind.
        Logger.error(
          "Failed to set current tenant #{tenant_id} for user #{user.id}: #{inspect(error)}"
        )

        refuse_tenant_context(socket, user)
    end
  end
end
