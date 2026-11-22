defmodule AlterneraProxyWeb.ApiKeySignInController do
  @moduledoc """
  Trades an email and password for a new API key: how the command-line
  client (`alternera login`) gets its first key from an install, with no
  browser.

  `POST /api/auth/api-keys` with `email`, `password` and optionally
  `tenant` (the key's tenant, by id, slug or name; `tenant_id` is read the
  same way), `name` (default `"alternera cli"`)
  and `expires_in_days` (default 90, at most 365). The sign-in is the web
  form's own (`User.sign_in_with_password`): the same throttle per client
  address and account (`Preparations.ThrottleSignIn`), Free mode's `admin`
  name, and disabled users refused.

  The key gets the user's role: with `tenant_id` the role of their
  membership there (a key of a tenant they do not belong to is refused);
  without, a super admin's key is a `super_admin` key, and anyone else is
  asked to name a tenant. The answer holds the key once, as the API key
  page shows it once:

      {"data": {"api_key": "...", "expires_at": "...", "role": "tenant_admin",
                "tenant_id": "...", "email": "..."}}

  A wrong email or password answers 401 without saying which, a throttled
  attempt 429, an account whose password must be changed first 403.
  """
  use AlterneraProxyWeb, :controller

  require Ash.Query
  require Logger

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.Accounts.EffectiveRole
  alias AlterneraProxy.Accounts.Errors.SignInThrottled
  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Accounts.User
  alias AlterneraProxy.TrustedProxies

  @default_days 90
  @max_days 365

  def create(conn, params) do
    with {:ok, email, password} <- credentials(params),
         {:ok, days} <- expiry_days(params),
         {:ok, user} <- sign_in(conn, email, password),
         :ok <- password_settled(user),
         {:ok, tenant_id} <- resolve_tenant(user, params["tenant"] || params["tenant_id"]),
         {:ok, role, tenant_id} <- key_role(user, tenant_id),
         {:ok, key} <- mint(user, role, tenant_id, days, params["name"]) do
      Logger.info("[ApiKeySignIn] minted a #{role} key for user #{user.id}")

      json(conn, %{
        data: %{
          api_key: key.__metadata__[:plaintext_api_key],
          expires_at: key.expires_at,
          role: role,
          tenant_id: tenant_id,
          email: to_string(user.email)
        }
      })
    else
      {:error, status, message} ->
        conn |> put_status(status) |> json(%{error: message})
    end
  end

  defp credentials(%{"email" => email, "password" => password})
       when is_binary(email) and email != "" and is_binary(password) and password != "",
       do: {:ok, email, password}

  defp credentials(_params), do: {:error, 400, "email and password are required"}

  defp expiry_days(params) do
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

  defp sign_in(conn, email, password) do
    forwarded = Plug.Conn.get_req_header(conn, "x-forwarded-for")
    client_ip = TrustedProxies.resolve(conn.remote_ip, forwarded)

    # The context first: the action's preparations, the throttle among
    # them, run in `for_read/3`. Marked as AshAuthentication's own
    # interaction, as its sign-in form is: there is no actor yet.
    User
    |> Ash.Query.set_context(%{
      sign_in_client_ip: client_ip,
      private: %{ash_authentication?: true}
    })
    |> Ash.Query.for_read(:sign_in_with_password, %{email: email, password: password})
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, %User{} = user} ->
        {:ok, user}

      {:ok, nil} ->
        Logger.warning("[ApiKeySignIn] refused a sign-in: wrong email or password")
        {:error, 401, "wrong email or password"}

      {:error, error} ->
        if throttled?(error) do
          Logger.warning("[ApiKeySignIn] refused a throttled sign-in")
          {:error, 429, "too many failed sign-ins; try again later"}
        else
          Logger.warning("[ApiKeySignIn] refused a sign-in: #{inspect(error.__struct__)}")
          {:error, 401, "wrong email or password"}
        end
    end
  end

  defp throttled?(%SignInThrottled{}), do: true
  defp throttled?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &throttled?/1)
  defp throttled?(_error), do: false

  defp password_settled(%{must_change_password: true} = user) do
    Logger.warning("[ApiKeySignIn] refused user #{user.id}: password must be changed first")
    {:error, 403, "the account's password must be changed first; sign in on the web"}
  end

  defp password_settled(_user), do: :ok

  # Read after the password is checked, so that a tenant's name is never
  # confirmed to someone who has not signed in. An id is taken as it is:
  # the role check below refuses one the user is not in. A name or slug
  # counts only the tenants the user has a role in, so neither a missing
  # tenant nor two of others' sharing the name tells them anything.
  defp resolve_tenant(_user, ref) when ref in [nil, ""], do: {:ok, nil}

  defp resolve_tenant(user, ref) when is_binary(ref) do
    case Ecto.UUID.cast(ref) do
      {:ok, id} ->
        {:ok, id}

      :error ->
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
            Logger.error("[ApiKeySignIn] could not read tenants: #{inspect(error)}")
            {:error, 500, "could not read the tenant"}
        end
    end
  end

  defp resolve_tenant(_user, _ref), do: {:error, 400, "tenant must be text"}

  defp has_role?(user, tenant_id) do
    case EffectiveRole.fetch(user, tenant_id) do
      {:ok, role} ->
        role != nil

      {:error, reason} ->
        Logger.error(
          "[ApiKeySignIn] could not read the role of user #{user.id} in #{tenant_id}: " <>
            inspect(reason)
        )

        false
    end
  end

  defp key_role(user, tenant_id) when tenant_id in [nil, ""] do
    case EffectiveRole.fetch(user, nil) do
      {:ok, :super_admin} -> {:ok, :super_admin, nil}
      _ -> {:error, 400, "name the tenant the key is for (tenant)"}
    end
  end

  defp key_role(user, tenant_id) when is_binary(tenant_id) do
    case EffectiveRole.fetch(user, tenant_id) do
      {:ok, role} when role in [:tenant_admin, :test_admin, :log_viewer] ->
        {:ok, role, tenant_id}

      # A super admin's key for one tenant acts there as its admin.
      {:ok, :super_admin} ->
        {:ok, :tenant_admin, tenant_id}

      {:ok, nil} ->
        Logger.warning("[ApiKeySignIn] user #{user.id} has no role in tenant #{tenant_id}")
        {:error, 403, "no tenant of yours has that name, slug or id"}

      {:error, reason} ->
        Logger.error(
          "[ApiKeySignIn] could not read the role of user #{user.id} in #{tenant_id}: " <>
            inspect(reason)
        )

        {:error, 500, "could not read your role in that tenant"}
    end
  end

  defp key_role(_user, _tenant_id), do: {:error, 400, "tenant_id must be text"}

  defp mint(user, role, tenant_id, days, name) do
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
        Logger.error("[ApiKeySignIn] could not mint a key for user #{user.id}: #{inspect(error)}")
        {:error, 422, AlterneraProxy.ErrorMessage.human(error)}
    end
  end
end
