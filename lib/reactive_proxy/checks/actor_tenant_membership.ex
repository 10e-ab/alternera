defmodule ReactiveProxy.Checks.ActorTenantMembership do
  @moduledoc """
  Ash policy check that verifies the actor (User) has a membership in the
  tenant specified by the changeset's tenant_id attribute.

  Use this instead of `relates_to_actor_via([:tenant, :memberships, :user])`
  for create actions, where the record doesn't exist yet and Ash can't
  traverse relationships.

  ## Options

    * `:roles` - optional list of role atoms to require. Must be a subset of
      `#{inspect([:tenant_admin, :test_admin, :log_viewer])}`. Unknown roles
      raise the first time the policy is evaluated so typos surface loudly
      instead of silently denying every request. When omitted, any
      non-disabled membership matches.

  ## Scope

  Valid for **create** actions, where the changeset carries `tenant_id`,
  and for **generic** actions, whose action input carries the tenant.
  For `:read`/`:update`/`:destroy`, use the relationship-based
  `expr(exists(tenant.memberships, ...))` pattern instead — the record
  exists, so Ash can traverse `tenant.memberships`. Reusing this check on
  non-create actions raises `ArgumentError` rather than silently denying.
  """
  use Ash.Policy.SimpleCheck

  require Ash.Query
  require Logger

  # Mirrors UserTenantMembership's `attribute :role` constraints `one_of` set.
  @valid_roles [:tenant_admin, :test_admin, :log_viewer]

  @impl Ash.Policy.Check
  def describe(opts) do
    case Keyword.get(opts, :roles) do
      nil -> "actor has a membership in the target tenant"
      roles -> "actor has a #{inspect(roles)} membership in the target tenant"
    end
  end

  # NOTE: `Ash.Policy.SimpleCheck` does not expose an `init/1` callback in
  # this Ash version (verified against deps/ash/lib/ash/policy/{check,
  # simple_check}.ex), so option validation has to run in `match?/3`. The
  # cost is trivial — `Enum.reject` over a 2-element list against a
  # 3-element module attribute — and the validation raises on the first
  # request, well before any malformed config can cause harm.
  @impl Ash.Policy.SimpleCheck
  def match?(nil, _context, _opts), do: false

  # A generic action (`action :x, :map`) has no record and no changeset:
  # its tenant is the action input's.
  def match?(
        %ReactiveProxy.Accounts.User{id: user_id},
        %{action_input: %Ash.ActionInput{tenant: tenant_id}},
        opts
      ) do
    roles = validate_roles(Keyword.get(opts, :roles))

    if is_nil(tenant_id) or is_nil(user_id),
      do: false,
      else: membership_exists?(user_id, to_string(tenant_id), roles)
  end

  def match?(%ReactiveProxy.Accounts.User{id: user_id} = _actor, context, opts) do
    case Map.get(context, :changeset) do
      nil ->
        # Surface misuse loudly: this check requires a changeset
        # (i.e. a create action). Falling through to a silent `false`
        # would deny access without explanation if the check were ever
        # copied to a `:read` policy (which has `:query`, no `:changeset`).
        raise ArgumentError,
              "ActorTenantMembership only supports create actions (changeset-based). " <>
                "For :read/:update/:destroy, use expr(exists(tenant.memberships, ...))."

      changeset ->
        tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)
        roles = validate_roles(Keyword.get(opts, :roles))

        if is_nil(tenant_id) or is_nil(user_id) do
          false
        else
          membership_exists?(user_id, tenant_id, roles)
        end
    end
  end

  def match?(_actor, _context, _opts), do: false

  defp validate_roles(nil), do: nil

  defp validate_roles([]) do
    raise ArgumentError,
          "ActorTenantMembership: :roles cannot be an empty list — " <>
            "omit the option entirely to allow any membership, or list valid roles"
  end

  defp validate_roles(roles) when is_list(roles) do
    case Enum.reject(roles, &(&1 in @valid_roles)) do
      [] ->
        roles

      invalid ->
        raise ArgumentError,
              "ActorTenantMembership: unknown role(s) #{inspect(invalid)}; " <>
                "valid roles are #{inspect(@valid_roles)}"
    end
  end

  defp validate_roles(other) do
    raise ArgumentError,
          "ActorTenantMembership: :roles must be a list of atoms, got #{inspect(other)}"
  end

  defp membership_exists?(user_id, tenant_id, roles) do
    query =
      ReactiveProxy.Accounts.UserTenantMembership
      |> Ash.Query.filter(user_id == ^user_id and tenant_id == ^tenant_id and not disabled)

    query =
      if roles do
        Ash.Query.filter(query, role in ^roles)
      else
        query
      end

    case query |> Ash.Query.limit(1) |> Ash.read(authorize?: false) do
      {:ok, [_ | _]} ->
        true

      {:ok, []} ->
        false

      {:error, error} ->
        Logger.error(
          "ActorTenantMembership check failed for user #{user_id}/tenant #{tenant_id} " <>
            "(roles: #{inspect(roles)}): #{inspect(error)}"
        )

        false
    end
  end
end
