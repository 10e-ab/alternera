defmodule AlterneraProxyWeb.AdminApiController do
  @moduledoc """
  What the JSON:API cannot do for the command-line client: create a tenant,
  create a user, and manage a tenant's members by email.

    * `POST /api/admin/tenants` — `name`, optionally `slug`.
    * `POST /api/admin/users` — `email`, `password`, optionally `name`.
    * `GET /api/admin/users` — every account the super admin may read: id,
      email, name, whether it is a super admin and whether it is disabled.
    * `POST /api/admin/api-keys` — `tenant` (id, slug or name), optionally
      `name` and `expires_in_days`: a key of the caller's own for a tenant
      they are a member of, with their role there (a super admin's, their
      membership's), answered once as `POST /api/auth/api-keys` answers it. How a script
      that holds the console's super admin key gets a key for a tenant
      without a password.
    * `GET /api/admin/api-keys` — the caller's own keys, without their
      secrets: id, name, role, tenant, expiry and whether each is disabled.
    * `GET /api/tenants/:tenant_id/members` — each member's email, role and
      whether the membership is disabled.
    * `PUT /api/tenants/:tenant_id/members/:email` — `role`: adds the user
      with that role, or sets the role of a member.
    * `DELETE /api/tenants/:tenant_id/members/:email` — removes the member.

  Every write runs as the caller (an API key's user), so the resources'
  policies decide as they do for the admin pages: a tenant or user needs a
  super admin, a member a tenant admin of that tenant. Two checks come
  first, because the actor is the key's user and not the key: a tenant or
  user needs a key with no tenant (a super admin's key for one tenant has
  their role there, nothing more), and a member's email is looked up only
  for a caller who may manage that tenant's members, so that nobody else
  learns whether an account exists. A user is named by
  email because a CLI script knows emails, not ids; the user must exist
  already (members never create accounts).
  """
  use AlterneraProxyWeb, :controller

  require Ash.Query
  require Logger

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.Accounts.EffectiveRole
  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Accounts.User
  alias AlterneraProxy.Accounts.UserTenantMembership
  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxyWeb.ApiKeyMint

  plug AlterneraProxyWeb.Plugs.AuthorizeTenant
       when action in [:list_members, :put_member, :delete_member]

  plug :require_installation_key
       when action in [:create_tenant, :create_user, :list_users, :create_api_key, :list_api_keys]

  plug :require_super_admin when action in [:list_users]
  plug :require_member_manager when action in [:put_member, :delete_member]

  @forbidden "You don't have permission to perform this action"

  @roles %{
    "tenant_admin" => :tenant_admin,
    "test_admin" => :test_admin,
    "log_viewer" => :log_viewer
  }

  def create_tenant(conn, %{"name" => name} = params) when is_binary(name) and name != "" do
    attrs = %{name: name} |> put_present(:slug, params["slug"])

    Tenant
    |> Ash.Changeset.for_create(:create, attrs, actor: actor(conn))
    |> Ash.create()
    |> case do
      {:ok, tenant} ->
        conn
        |> put_status(201)
        |> json(%{data: %{id: tenant.id, name: tenant.name, slug: tenant.slug}})

      {:error, error} ->
        refuse(conn, "create tenant #{inspect(name)}", error)
    end
  end

  def create_tenant(conn, _params), do: bad_request(conn, "name is required")

  # This route always names a tenant, so one installation key never makes
  # another; a key without a tenant comes from the console or a super
  # admin's password (`POST /api/auth/api-keys`). The new key's expiry is
  # its own: nothing bounds it by the caller's (see the API guide).
  def create_api_key(conn, params) do
    user = actor(conn)

    with {:ok, ref} <- named_tenant(params),
         {:ok, days} <- ApiKeyMint.expiry_days(params),
         {:ok, tenant_id} <- ApiKeyMint.resolve_tenant(user, ref),
         {:ok, role, tenant_id} <- ApiKeyMint.key_role(user, tenant_id),
         {:ok, key} <- ApiKeyMint.mint(user, role, tenant_id, days, params["name"]) do
      Logger.info("[AdminApi] minted a #{role} key in #{tenant_id} for user #{user.id}")
      conn |> put_status(201) |> json(ApiKeyMint.answer(user, key, role, tenant_id))
    else
      {:error, status, message} -> answer_error(conn, status, message, "mint a key")
    end
  end

  # The caller's own: a super admin reads every key, so the filter is here,
  # not left to the policies. The assistant's conversation keys are the
  # policies' to hide.
  def list_api_keys(conn, _params) do
    user = actor(conn)

    ApiKey
    |> Ash.Query.filter(user_id == ^user.id)
    |> Ash.Query.sort(:inserted_at)
    |> Ash.read(actor: user)
    |> case do
      {:ok, keys} ->
        json(conn, %{
          data:
            Enum.map(keys, fn k ->
              %{
                id: k.id,
                name: k.name,
                role: k.role,
                tenant_id: k.tenant_id,
                expires_at: k.expires_at,
                disabled: k.disabled
              }
            end)
        })

      {:error, error} ->
        refuse(conn, "list API keys", error)
    end
  end

  defp named_tenant(params) do
    case ApiKeyMint.tenant_param(params) do
      ref when is_binary(ref) and ref != "" -> {:ok, ref}
      _none -> {:error, 400, "name the tenant the key is for (tenant)"}
    end
  end

  def create_user(conn, %{"email" => email, "password" => password} = params)
      when is_binary(email) and is_binary(password) do
    # Trimmed as the member endpoints trim it, so they find the account.
    args = %{email: String.trim(email), password: password, password_confirmation: password}

    User
    |> Ash.Changeset.for_create(:register_with_password, args, actor: actor(conn))
    |> Ash.create()
    |> case do
      {:ok, user} ->
        user = name_user(user, params["name"], actor(conn))

        conn
        |> put_status(201)
        |> json(%{data: %{id: user.id, email: to_string(user.email), name: user.name}})

      {:error, error} ->
        Logger.warning("[AdminApi] create user refused: " <> ErrorMessage.loggable(error, args))

        conn |> put_status(status(error)) |> json(%{error: ErrorMessage.human(error)})
    end
  end

  def create_user(conn, _params), do: bad_request(conn, "email and password are required")

  # The read policies decide which accounts the super admin sees: all of them
  # with the licensed bypass, else those sharing a tenant with them.
  def list_users(conn, _params) do
    User
    |> Ash.Query.for_read(:read, %{}, actor: actor(conn))
    |> Ash.Query.sort(:email)
    |> Ash.read()
    |> case do
      {:ok, users} ->
        json(conn, %{
          data:
            Enum.map(users, fn u ->
              %{
                id: u.id,
                email: to_string(u.email),
                name: u.name,
                super_admin: u.is_super_admin,
                disabled: u.disabled
              }
            end)
        })

      {:error, error} ->
        refuse(conn, "list users", error)
    end
  end

  def list_members(conn, %{"tenant_id" => tenant_id}) do
    UserTenantMembership
    |> Ash.Query.for_read(:by_tenant, %{tenant_id: tenant_id}, actor: actor(conn))
    |> Ash.Query.load(:user)
    |> Ash.read()
    |> case do
      {:ok, memberships} ->
        json(conn, %{
          data:
            Enum.map(memberships, fn m ->
              %{email: to_string(m.user.email), role: m.role, disabled: m.disabled}
            end)
        })

      {:error, error} ->
        refuse(conn, "list members of #{tenant_id}", error)
    end
  end

  def put_member(conn, %{"tenant_id" => tenant_id, "email" => email} = params) do
    email = String.trim(email)

    with {:ok, role} <- role(params["role"]),
         {:ok, user} <- user_by_email(email) do
      case membership(user.id, tenant_id) do
        {:ok, nil} ->
          %{user_id: user.id, tenant_id: tenant_id, role: role}
          |> UserTenantMembership.create(actor: actor(conn))
          |> member_answer(conn, 201, email, "add member #{email} to #{tenant_id}")

        {:ok, existing} ->
          existing
          |> UserTenantMembership.update(%{role: role}, actor: actor(conn))
          |> member_answer(conn, 200, email, "set the role of #{email} in #{tenant_id}")

        {:error, error} ->
          refuse(conn, "read membership of #{email} in #{tenant_id}", error)
      end
    else
      {:error, status, message} ->
        answer_error(conn, status, message, "set a member of #{tenant_id}")
    end
  end

  def delete_member(conn, %{"tenant_id" => tenant_id, "email" => email}) do
    email = String.trim(email)

    case user_by_email(email) do
      {:ok, user} ->
        delete_membership(conn, user, tenant_id, email)

      {:error, status, message} ->
        answer_error(conn, status, message, "remove a member from #{tenant_id}")
    end
  end

  # As the Members tab: nobody removes themselves.
  defp delete_membership(conn, %User{id: id}, tenant_id, _email)
       when id == conn.assigns.current_user.id do
    answer_error(
      conn,
      403,
      "you cannot remove yourself from the tenant",
      "remove self from #{tenant_id}"
    )
  end

  defp delete_membership(conn, user, tenant_id, email) do
    case membership(user.id, tenant_id) do
      {:ok, nil} ->
        answer_error(
          conn,
          404,
          "#{email} is not a member of this tenant",
          "remove a non-member from #{tenant_id}"
        )

      {:ok, existing} ->
        case UserTenantMembership.destroy(existing, actor: actor(conn)) do
          :ok -> send_resp(conn, 204, "")
          {:error, error} -> refuse(conn, "remove member #{email} from #{tenant_id}", error)
        end

      {:error, error} ->
        refuse(conn, "read membership of #{email} in #{tenant_id}", error)
    end
  end

  defp member_answer({:ok, membership}, conn, status, email, _what) do
    conn
    |> put_status(status)
    |> json(%{data: %{email: email, role: membership.role, disabled: membership.disabled}})
  end

  defp member_answer({:error, error}, conn, _status, _email, what), do: refuse(conn, what, error)

  defp role(name) do
    case Map.fetch(@roles, name) do
      {:ok, role} -> {:ok, role}
      :error -> {:error, 400, "role must be one of #{Enum.join(Map.keys(@roles), ", ")}"}
    end
  end

  # Read without the caller's policies: a tenant admin adding a member may
  # not search users, and the email names one only. Not `:get_by_email`,
  # which hides a disabled user: one can still be removed from a tenant.
  defp user_by_email(email) do
    User
    |> Ash.Query.filter(email == ^email)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, %User{} = user} ->
        {:ok, user}

      {:ok, nil} ->
        Logger.warning("[AdminApi] no user with the email given")
        {:error, 404, "no user with that email"}

      {:error, error} ->
        Logger.error("[AdminApi] could not read a user by email: #{inspect(error)}")
        {:error, 500, "could not read the user"}
    end
  end

  defp membership(user_id, tenant_id) do
    case UserTenantMembership.by_user_and_tenant(user_id, tenant_id, authorize?: false) do
      {:ok, [membership | _]} -> {:ok, membership}
      {:ok, []} -> {:ok, nil}
      {:error, error} -> {:error, error}
    end
  end

  defp name_user(user, name, actor) when is_binary(name) and name != "" do
    case Ash.update(user, %{name: name}, actor: actor) do
      {:ok, user} ->
        user

      {:error, error} ->
        Logger.error("[AdminApi] could not name user #{user.id}: #{inspect(error)}")
        user
    end
  end

  defp name_user(user, _name, _actor), do: user

  defp actor(conn), do: conn.assigns[:current_user]

  # A key with a tenant acts in that tenant only, whatever its user may do
  # elsewhere; a session (no key) is left to the policies.
  defp require_installation_key(conn, _opts) do
    case api_key(actor(conn)) do
      %{tenant_id: tenant_id} when not is_nil(tenant_id) ->
        forbid(conn, "#{action_name(conn)} with a key for tenant #{tenant_id}")

      _session_or_installation_key ->
        conn
    end
  end

  # Listing accounts is the installation's business, as creating one is.
  defp require_super_admin(conn, _opts) do
    case actor(conn) do
      %User{is_super_admin: true} -> conn
      _other -> forbid(conn, "#{action_name(conn)} below super admin")
    end
  end

  defp require_member_manager(conn, _opts) do
    tenant_id = conn.path_params["tenant_id"]

    if EffectiveRole.one_of?(actor(conn), tenant_id, [:tenant_admin]) do
      conn
    else
      forbid(conn, "#{action_name(conn)} in #{tenant_id} below tenant admin")
    end
  end

  defp api_key(%{__metadata__: %{api_key: key}}), do: key
  defp api_key(_actor), do: nil

  defp forbid(conn, what) do
    Logger.warning("[AdminApi] refused #{what}")
    conn |> put_status(403) |> json(%{error: @forbidden}) |> halt()
  end

  defp put_present(map, _key, value) when value in [nil, ""], do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp bad_request(conn, message) do
    Logger.warning("[AdminApi] #{conn.method} #{conn.request_path} refused: #{message}")
    conn |> put_status(400) |> json(%{error: message})
  end

  # A refusal the controller decides itself, logged like one Ash gives.
  defp answer_error(conn, status, message, what) do
    # The message may name the email; the log line keeps to `what`.
    Logger.warning("[AdminApi] could not #{what} (HTTP #{status})")
    conn |> put_status(status) |> json(%{error: message})
  end

  defp refuse(conn, what, error) do
    Logger.warning("[AdminApi] could not #{what}: #{inspect(error)}")
    conn |> put_status(status(error)) |> json(%{error: ErrorMessage.human(error)})
  end

  defp status(%Ash.Error.Forbidden{}), do: 403
  defp status(%Ash.Error.Invalid{}), do: 422
  defp status(_error), do: 500
end
