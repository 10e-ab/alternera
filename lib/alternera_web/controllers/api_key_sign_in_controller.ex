defmodule AlterneraWeb.ApiKeySignInController do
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
  asked to name a tenant. The answer, a `201`, holds the key once, as the
  API key page shows it once:

      {"data": {"api_key": "...", "expires_at": "...", "role": "tenant_admin",
                "tenant_id": "...", "email": "..."}}

  A wrong email or password answers 401 without saying which, a throttled
  attempt 429, an account whose password must be changed first 403.
  """
  use AlterneraWeb, :controller

  require Logger

  alias Alternera.Accounts.Errors.SignInThrottled
  alias Alternera.Accounts.User
  alias Alternera.TrustedProxies
  alias AlterneraWeb.ApiKeyMint

  def create(conn, params) do
    with {:ok, email, password} <- credentials(params),
         {:ok, days} <- ApiKeyMint.expiry_days(params),
         {:ok, user} <- sign_in(conn, email, password),
         :ok <- password_settled(user),
         {:ok, tenant_id} <- ApiKeyMint.resolve_tenant(user, ApiKeyMint.tenant_param(params)),
         {:ok, role, tenant_id} <- ApiKeyMint.key_role(user, tenant_id),
         {:ok, key} <- ApiKeyMint.mint(user, role, tenant_id, days, params["name"]) do
      Logger.info("[ApiKeySignIn] minted a #{role} key for user #{user.id}")
      conn |> put_status(201) |> json(ApiKeyMint.answer(user, key, role, tenant_id))
    else
      {:error, status, message} ->
        conn |> put_status(status) |> json(%{error: message})
    end
  end

  defp credentials(%{"email" => email, "password" => password})
       when is_binary(email) and email != "" and is_binary(password) and password != "",
       do: {:ok, email, password}

  defp credentials(_params), do: {:error, 400, "email and password are required"}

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
end
