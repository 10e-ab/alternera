defmodule AlterneraWeb.ApiKeyMint do
  @moduledoc """
  Makes an API key for a user, as `POST /api/auth/api-keys` (an email and
  password, `AlterneraWeb.ApiKeySignInController`) and
  `POST /api/admin/api-keys` (the caller's own installation key,
  `AlterneraWeb.AdminApiController`) both do: the tenant named by id,
  slug or name among the user's tenants (for a super admin, the ones they
  are a member of), the key given the user's role there (a super admin's,
  their membership's), and the plaintext answered once.

  Every function answers `{:error, status, message}` on a refusal, for the
  controller to send as it is.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.EffectiveRole
  alias Alternera.Accounts.Tenant
  alias Alternera.Accounts.UserTenantMembership

  @default_days 90
  @max_days 365

  @doc "The tenant a request names: `tenant`, or `tenant_id` read the same way."
  def tenant_param(params), do: params["tenant"] || params["tenant_id"]

  @doc "The answer's body, with the key's plaintext."
  def answer(user, key, role, tenant_id) do
    %{
      data: %{
        api_key: key.__metadata__[:plaintext_api_key],
        expires_at: key.expires_at,
        role: role,
        tenant_id: tenant_id,
        email: to_string(user.email)
      }
    }
  end

  def expiry_days(params) do
    case Map.get(params, "expires_in_days", @default_days) do
      days when is_integer(days) and days in 1..@max_days ->
        {:ok, days}

      text when is_binary(text) ->
        case Integer.parse(text) do
          {days, ""} when days in 1..@max_days -> {:ok, days}
          _ -> {:error, 400, "expires_in_days must be a whole number from 1 to #{@max_days}"}
        end

      _other ->
        {:error, 400, "expires_in_days must be a whole number from 1 to #{@max_days}"}
    end
  end

  # Called once the user is known (a checked password or key), so that a
  # tenant's name is never confirmed to someone who has not signed in. An id is taken as it is:
  # the role check below refuses one the user is not in. A name or slug
  # counts only the tenants the user has a role in, so neither a missing
  # tenant nor two of others' sharing the name tells them anything.
  def resolve_tenant(_user, ref) when ref in [nil, ""], do: {:ok, nil}

  def resolve_tenant(user, ref) when is_binary(ref) do
    # Only a 36-character text is an id: `Ecto.UUID.cast/1` also takes a
    # 16-character name or slug as a raw id.
    case byte_size(ref) == 36 && Ecto.UUID.cast(ref) do
      {:ok, id} ->
        {:ok, id}

      _name ->
        Tenant
        |> Ash.Query.filter(slug == ^ref or name == ^ref)
        |> Ash.read(authorize?: false)
        |> case do
          {:ok, tenants} ->
            tenants
            |> Enum.filter(&has_role?(user, &1.id))
            |> case do
              [tenant] ->
                {:ok, tenant.id}

              [] ->
                {:error, 403, "no tenant of yours has that name, slug or id"}

              _many ->
                {:error, 400, "more than one of your tenants has that name; give its slug or id"}
            end

          {:error, error} ->
            Logger.error("[ApiKeyMint] could not read tenants: #{inspect(error)}")
            {:error, 500, "could not read the tenant"}
        end
    end
  end

  def resolve_tenant(_user, _ref), do: {:error, 400, "tenant must be text"}

  defp has_role?(user, tenant_id) do
    case EffectiveRole.fetch(user, tenant_id) do
      # The bypass gives a super admin a role everywhere; their tenants are
      # the ones they are a member of, the only ones a key can be made for.
      {:ok, :super_admin} ->
        match?({:ok, role} when role != nil, membership_role(user, tenant_id))

      {:ok, role} ->
        role != nil

      {:error, reason} ->
        Logger.error(
          "[ApiKeyMint] could not read the role of user #{user.id} in #{tenant_id}: " <>
            inspect(reason)
        )

        false
    end
  end

  def key_role(user, tenant_id) when tenant_id in [nil, ""] do
    case EffectiveRole.fetch(user, nil) do
      {:ok, :super_admin} -> {:ok, :super_admin, nil}
      _ -> {:error, 400, "name the tenant the key is for (tenant)"}
    end
  end

  def key_role(user, tenant_id) when is_binary(tenant_id) do
    case EffectiveRole.fetch(user, tenant_id) do
      {:ok, role} when role in [:tenant_admin, :developer, :log_viewer] ->
        {:ok, role, tenant_id}

      # A super admin's key for one tenant has their membership's role
      # there, the most a key's own role may be (`ApiKey`'s role cap).
      {:ok, :super_admin} ->
        case membership_role(user, tenant_id) do
          {:ok, role} when role in [:tenant_admin, :developer, :log_viewer] ->
            {:ok, role, tenant_id}

          {:ok, nil} ->
            Logger.warning("[ApiKeyMint] super admin #{user.id} is no member of #{tenant_id}")
            {:error, 403, "no tenant of yours has that name, slug or id"}

          {:error, _reason} ->
            {:error, 500, "could not read your role in that tenant"}
        end

      {:ok, nil} ->
        Logger.warning("[ApiKeyMint] user #{user.id} has no role in tenant #{tenant_id}")
        {:error, 403, "no tenant of yours has that name, slug or id"}

      {:error, reason} ->
        Logger.error(
          "[ApiKeyMint] could not read the role of user #{user.id} in #{tenant_id}: " <>
            inspect(reason)
        )

        {:error, 500, "could not read your role in that tenant"}
    end
  end

  def key_role(_user, _tenant_id), do: {:error, 400, "tenant_id must be text"}

  # The enabled membership's role, as `ApiKey`'s role cap reads it.
  defp membership_role(user, tenant_id) do
    UserTenantMembership
    |> Ash.Query.for_read(:enabled_for_user_and_tenant, %{user_id: user.id, tenant_id: tenant_id})
    |> Ash.Query.limit(1)
    |> Ash.read(actor: Alternera.SystemActor.new())
    |> case do
      {:ok, [membership | _]} ->
        {:ok, membership.role}

      {:ok, []} ->
        {:ok, nil}

      {:error, error} ->
        Logger.error(
          "[ApiKeyMint] could not read the membership of user #{user.id} in #{tenant_id}: " <>
            inspect(error)
        )

        {:error, error}
    end
  end

  def mint(user, role, tenant_id, days, name) do
    expires_at = DateTime.add(DateTime.utc_now(), days * 86_400, :second)
    name = if is_binary(name) and name != "", do: name, else: "alternera cli"

    case ApiKey.create(
           %{
             name: name,
             role: role,
             tenant_id: tenant_id,
             default_tenant_id: tenant_id,
             expires_at: expires_at
           },
           actor: user
         ) do
      {:ok, key} ->
        {:ok, key}

      {:error, error} ->
        Logger.error("[ApiKeyMint] could not mint a key for user #{user.id}: #{inspect(error)}")
        {:error, 422, Alternera.ErrorMessage.human(error)}
    end
  end
end
