defmodule Alternera.Assistant.Access do
  @moduledoc """
  Who may use the assistant in a tenant, and on which backends.

  Three layers decide it, and all must allow:

    * **The installation** (`installation_on?/0`): the `:assistant` licensing
      gate and the switch on Admin → Assistant.
    * **The tenant** (`may_use?/2`): its switch (with `:multi_user` only; the
      Free edition has the installation's alone), and its `users` rule
      (`Alternera.Assistant.TenantConfig`) against the user's enabled
      membership — `:everyone`, `:tenant_admins`, or `:chosen` (tenant
      admins and the members with `assistant_allowed`). A super admin always
      passes the rule, as they may work in a tenant without a membership; the
      tenant's switch still applies to them.
    * **A backend** (`source/3`): where the conversation's model comes from.
      An API backend the tenant switched on with its own key (and, for the
      OpenAI-compatible one, a model) is the tenant's (`:tenant`), with
      `:multi_user` only: without it the one user sets the backends on the
      installation's card, and a tenant's stored ones are ignored. Otherwise
      a backend usable on the installation (`Assistant.Backends.usable?/1`)
      is offered to a super admin, and to everyone else only while the
      installation shares it with tenants (`Backends.shared?/1`)
      (`:installation`). The coding agent CLI is only ever the
      installation's: it runs on the proxy's machine, signed in as whoever
      signed it in there.

  `offered?/2` is all three with at least one backend, and is what the
  layout asks on every render, so the membership read behind it is kept in
  `Alternera.RecordCache` for 30 seconds per user and
  tenant. A membership change or a tenant settings save drops the entries
  on this node at once (`forget/1`, `invalidate/0`). A LiveView mount
  hands over the memberships it read (`remember/3`), so a page costs no read
  of its own.

  The agent acts with the user's role in the tenant
  (`Alternera.Assistant.ConversationKey`), narrowed further by
  `Alternera.Assistant.ToolScope`; this module only decides whether it
  runs at all.
  """

  require Logger

  alias Alternera.Accounts.UserTenantMembership
  alias Alternera.Assistant.Availability
  alias Alternera.Assistant.Backends
  alias Alternera.Assistant.TenantConfig
  alias Alternera.Proxy.SignInCopy
  alias Alternera.RecordCache
  alias Alternera.SystemSettings

  @ttl_ms 30_000
  @tag :assistant_access

  @type source :: :tenant | :installation
  @type problem :: :not_allowed | :disabled | :not_found | :no_key | :no_model | :not_shared

  @doc "The licensing gate and the installation's switch."
  @spec installation_on?() :: boolean()
  def installation_on?, do: Availability.licensed?() and SystemSettings.assistant_enabled?()

  @doc """
  Whether the assistant is offered to `user` in `tenant_id` now: the
  installation on, the tenant's rule passed, and a backend to run on.
  """
  @spec offered?(map() | nil, String.t() | nil) :: boolean()
  def offered?(%{id: _} = user, tenant_id) when is_binary(tenant_id) do
    config = TenantConfig.get(tenant_id)

    # The membership read goes last: most users of an installation that
    # shares nothing have no backend to be offered.
    installation_on?() and usable_in(user, config) != [] and
      may_use_in(user, tenant_id, config)
  end

  def offered?(_user, _tenant_id), do: false

  @doc "The tenant's switch and its `users` rule, for `user`; see the moduledoc."
  @spec may_use?(map(), String.t() | nil) :: boolean()
  def may_use?(%{id: _} = user, tenant_id) when is_binary(tenant_id),
    do: may_use_in(user, tenant_id, TenantConfig.get(tenant_id))

  def may_use?(_user, _tenant_id), do: false

  @doc "The backends `user` may run a conversation on in `tenant_id`, in the UI's order."
  @spec usable(map(), String.t() | nil) :: [String.t()]
  def usable(user, tenant_id), do: usable_in(user, TenantConfig.get(tenant_id))

  @doc """
  The backends a member of `tenant_id` who is not a super admin may run on:
  the tenant's own, and the installation's it shares.
  """
  @spec member_backends(String.t() | nil) :: [String.t()]
  def member_backends(tenant_id), do: usable(%{is_super_admin: false}, tenant_id)

  @doc """
  Where `id` runs from for `user` in `tenant_id`: `:tenant` (the tenant's own
  key and settings), `:installation`, or nil when it is not offered to them.
  """
  @spec source(map(), String.t() | nil, String.t()) :: source() | nil
  def source(user, tenant_id, id), do: source_in(user, TenantConfig.get(tenant_id), id)

  @doc """
  The `t:Alternera.Assistant.Backends.source/0` whose settings `id`
  runs on for `user` in `tenant_id`: the tenant's own, else the
  installation's (also when it is not offered, so a label still reads).
  """
  @spec settings_source(map(), String.t() | nil, String.t()) :: Backends.source()
  def settings_source(user, tenant_id, id) do
    case source(user, tenant_id, id) do
      :tenant -> {:tenant, tenant_id}
      _installation_or_none -> :installation
    end
  end

  @doc """
  Why `id` is not offered to `user` in `tenant_id`, or nil: the tenant's
  own backend's problem when the tenant switched it on, else the
  installation's (`Backends.problem/1`), else `:not_shared`.
  """
  @spec problem(map(), String.t() | nil, String.t()) :: problem() | nil
  def problem(user, tenant_id, id) do
    config = TenantConfig.get(tenant_id)

    tenant_problem =
      tenant_backends?() and Backends.kind(id) == :api and tenant_problem_in(config, id)

    cond do
      source_in(user, config, id) != nil -> nil
      tenant_problem not in [false, :disabled] -> tenant_problem
      (problem = Backends.problem(id)) != nil -> problem
      true -> :not_shared
    end
  end

  @doc """
  What stops the tenant's own API backend `id` from running, or nil:
  `:disabled`, `:no_key`, `:no_model`.
  """
  @spec tenant_problem(String.t() | nil, String.t()) :: :disabled | :no_key | :no_model | nil
  def tenant_problem(tenant_id, id), do: tenant_problem_in(TenantConfig.get(tenant_id), id)

  @doc """
  Of `tenants` (`{id, name}` pairs), those that run API backend `id` on
  their own settings and key (`source/3` is `:tenant` there for everyone),
  so the installation's key and settings are not used in them. Empty
  without `:multi_user`, and for the coding agent.
  """
  @spec tenants_on_own_backend(String.t(), [{String.t(), String.t()}]) ::
          [{String.t(), String.t()}]
  def tenants_on_own_backend(id, tenants) do
    if tenant_backends?() and Backends.kind(id) == :api,
      do: Enum.filter(tenants, fn {tenant_id, _name} -> tenant_problem(tenant_id, id) == nil end),
      else: []
  end

  @doc """
  The backend a new conversation of `user` in `tenant_id` runs on: their
  choice (`assistant_backend`) when offered, else the tenant's default, else
  the installation's, else the first offered; nil when none is.
  """
  @spec for_user(map(), String.t() | nil) :: String.t() | nil
  def for_user(user, tenant_id) do
    config = TenantConfig.get(tenant_id)
    usable = usable_in(user, config)

    Enum.find(
      [
        Map.get(user, :assistant_backend),
        tenant_backends?() && config.default_backend,
        SystemSettings.assistant().default_backend
      ],
      &(&1 in usable)
    ) || List.first(usable)
  end

  # The functions above read the tenant's settings once and ask these.

  defp may_use_in(%{id: user_id} = user, tenant_id, config) do
    cond do
      # Without `:multi_user` the installation's switch is the only one:
      # the tenant's is not shown there.
      tenant_backends?() and not config.enabled -> false
      super_admin?(user) -> true
      true -> rule_allows?(config.users, standing(user_id, tenant_id))
    end
  end

  defp usable_in(user, config),
    do: Enum.filter(Backends.ids(), &(source_in(user, config, &1) != nil))

  defp source_in(user, config, id) do
    cond do
      tenant_backends?() and Backends.kind(id) == :api and tenant_problem_in(config, id) == nil ->
        :tenant

      Backends.usable?(id) and (super_admin?(user) or Backends.shared?(id)) ->
        :installation

      true ->
        nil
    end
  end

  defp tenant_problem_in(config, id) do
    backend = Map.get(config.backends, id) || %{}

    if backend["enabled"] == true, do: missing(id, config, backend), else: :disabled
  end

  defp missing("anthropic_api", config, _backend),
    do: if(config.anthropic_api_key_set?, do: nil, else: :no_key)

  defp missing("openai_api", config, backend) do
    cond do
      blank?(backend["model"]) -> :no_model
      # A server on an allowlisted address may take no key; one at the
      # provider's own default address always needs it.
      not config.openai_api_key_set? and blank?(backend["base_url"]) -> :no_key
      true -> nil
    end
  end

  @doc "Drops every cached membership standing on this node."
  @spec invalidate() :: :ok
  def invalidate, do: RecordCache.match_delete({@tag, :_, :_})

  @doc """
  Keeps `user`'s standing in `tenant_id` from memberships already read: a
  LiveView mount's enabled memberships (`:mount_memberships`), so the
  sidebar's check on that mount and the layout's on every render after it
  read no membership row of their own. Does nothing for anything else.
  """
  @spec remember(map() | nil, String.t() | nil, [struct()] | term()) :: :ok
  def remember(%{id: user_id}, tenant_id, memberships)
      when is_binary(tenant_id) and is_list(memberships) do
    standing =
      Enum.find_value(memberships, fn membership ->
        membership.user_id == user_id and membership.tenant_id == tenant_id and
          %{role: membership.role, assistant_allowed: membership.assistant_allowed}
      end)

    RecordCache.put({@tag, user_id, tenant_id}, standing, @ttl_ms)
    :ok
  end

  def remember(_user, _tenant_id, _memberships), do: :ok

  @doc "Drops the cached standings of one user on this node (their membership changed)."
  @spec forget(String.t()) :: :ok
  def forget(user_id), do: RecordCache.match_delete({@tag, user_id, :_})

  defp rule_allows?(_users, nil), do: false
  defp rule_allows?(_users, %{role: :tenant_admin}), do: true
  defp rule_allows?(:everyone, _standing), do: true
  defp rule_allows?(:chosen, %{assistant_allowed: allowed?}), do: allowed? == true
  defp rule_allows?(_users, _standing), do: false

  defp super_admin?(user), do: Map.get(user, :is_super_admin) == true

  # A tenant's own switch, backends and default backend count only with
  # `:multi_user`. Without it the one user is the super admin, whose one
  # Assistant card is the installation's.
  defp tenant_backends?, do: Alternera.Licensing.feature_enabled?(:multi_user)

  # The user's enabled membership in the tenant (`role`, `assistant_allowed`),
  # or nil; cached, see the moduledoc. A read error is logged, answers nil and
  # is not cached.
  defp standing(user_id, tenant_id) do
    key = {@tag, user_id, tenant_id}

    case RecordCache.get(key) do
      {:ok, standing} ->
        standing

      :miss ->
        if SignInCopy.away?(),
          do: copied_standing(user_id, tenant_id),
          else: read_standing(key, user_id, tenant_id)
    end
  end

  # A sidebar that is open when the database goes away stays, with what is
  # typed in it.
  defp copied_standing(user_id, tenant_id) do
    Enum.find_value(SignInCopy.memberships(user_id), fn membership ->
      membership.tenant_id == tenant_id and
        %{role: membership.role, assistant_allowed: membership.assistant_allowed}
    end)
  end

  defp read_standing(key, user_id, tenant_id) do
    UserTenantMembership
    |> Ash.Query.for_read(:enabled_for_user_and_tenant, %{
      user_id: user_id,
      tenant_id: tenant_id
    })
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, [membership | _]} ->
        RecordCache.put(
          key,
          %{role: membership.role, assistant_allowed: membership.assistant_allowed},
          @ttl_ms
        )

      {:ok, []} ->
        RecordCache.put(key, nil, @ttl_ms)

      {:error, error} ->
        Logger.error(
          "[Assistant] membership of user #{user_id} in tenant #{tenant_id} not read: #{inspect(error)}"
        )

        nil
    end
  end

  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_value), do: true
end
