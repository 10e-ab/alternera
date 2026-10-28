defmodule AlterneraProxy.Accounts.Preparations.ThrottleSignIn do
  @moduledoc """
  Applies `AlterneraProxy.Accounts.SignInThrottle` to `:sign_in_with_password`.

  Runs after `Preparations.FreeModeAdminSignIn`, so the account it counts is
  the one the action will look up (`admin` has become the super admin's
  address by then), and before `AshAuthentication`'s `SignInPreparation`, so
  a throttled attempt never reaches the password hash. The outcome is
  recorded in an `after_transaction` hook, which sees the action's final
  result: the stock preparation reports a wrong password as an error from
  its `after_action` hook.

  The client address comes from the query context. A LiveView submit
  carries `:sign_in_client_ip`, which `AlterneraProxyWeb.SignInLive` resolves
  from its socket. The form POST (`/auth/user/password/sign_in`) carries
  AshAuthentication's own `:ash_authentication_request` — its dispatcher
  replaces the conn's Ash context with it, so nothing set earlier in the
  router survives — holding the socket peer and `X-Forwarded-For`, which
  `AlterneraProxy.TrustedProxies.resolve/2` turns into the client by the
  same trusted-proxy rules as every other request. A caller with neither (a
  direct call of the action) is limited per account only.
  """
  use Ash.Resource.Preparation

  require Logger

  alias AlterneraProxy.Accounts.Errors.SignInThrottled
  alias AlterneraProxy.Accounts.SignInThrottle
  alias AlterneraProxy.TrustedProxies

  @impl true
  def prepare(query, _opts, _context) do
    config = SignInThrottle.config()

    if SignInThrottle.enabled?(config) do
      throttle(query, config)
    else
      query
    end
  end

  defp throttle(query, config) do
    ip = client_ip(query)
    identity = identity(query)

    case SignInThrottle.check(ip, identity, config) do
      :ok ->
        Ash.Query.after_transaction(query, fn _query, result ->
          record(result, ip, identity, config)
          result
        end)

      {:throttled, retry_after_ms} ->
        Logger.warning(
          "Sign-in attempt from #{format_ip(ip)} refused by the throttle " <>
            "(retry in #{retry_after_ms}ms)"
        )

        Ash.Query.add_error(query, SignInThrottled.exception(retry_after_ms: retry_after_ms))
    end
  end

  defp record({:ok, [_user | _]}, _ip, identity, _config),
    do: SignInThrottle.record_success(identity)

  defp record({:ok, _none}, ip, identity, config),
    do: SignInThrottle.record_failure(ip, identity, config)

  defp record({:error, _error}, ip, identity, config),
    do: SignInThrottle.record_failure(ip, identity, config)

  defp client_ip(query) do
    case query.context do
      %{sign_in_client_ip: ip} when is_tuple(ip) ->
        ip

      %{ash_authentication_request: %{remote_ip: peer} = request} when is_binary(peer) ->
        case :inet.parse_address(String.to_charlist(peer)) do
          {:ok, peer} ->
            TrustedProxies.resolve(peer, Map.get(request, :x_forwarded_for, []))

          {:error, _reason} ->
            nil
        end

      _ ->
        nil
    end
  end

  defp identity(query) do
    case Ash.Query.get_argument(query, :email) do
      %Ash.CiString{} = value -> to_string(value)
      value when is_binary(value) -> value
      _other -> nil
    end
  end

  defp format_ip(nil), do: "an unknown address"
  defp format_ip(ip), do: ip |> :inet.ntoa() |> to_string()
end
