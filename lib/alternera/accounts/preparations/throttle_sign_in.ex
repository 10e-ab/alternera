defmodule Alternera.Accounts.Preparations.ThrottleSignIn do
  @moduledoc """
  Applies `Alternera.Accounts.SignInThrottle` to `:sign_in_with_password`.

  Runs after `Preparations.FreeModeAdminSignIn`, so the account it counts is
  the one the action will look up (`admin` has become the super admin's
  address by then), and before `AshAuthentication`'s `SignInPreparation`, so
  its `before_action` refuses a throttled attempt before the password hash
  is looked at. The outcome is
  recorded in an `after_transaction` hook, which sees the action's final
  result: the stock preparation reports a wrong password as an error from
  its `after_action` hook.

  The client address comes from the query context. A LiveView submit
  carries `:sign_in_client_ip`, which `AlterneraWeb.SignInLive` resolves
  from its socket. The form POST (`/auth/user/password/sign_in`) carries
  AshAuthentication's own `:ash_authentication_request` — its dispatcher
  replaces the conn's Ash context with it, so nothing set earlier in the
  router survives — holding the socket peer and `X-Forwarded-For`, which
  `Alternera.TrustedProxies.resolve/2` turns into the client by the
  same trusted-proxy rules as every other request. A caller with neither (a
  direct call of the action) is limited per account only.
  """
  use Ash.Resource.Preparation

  require Logger

  alias Alternera.Accounts.Errors.SignInThrottled
  alias Alternera.Accounts.SignInThrottle
  alias Alternera.TrustedProxies

  @impl true
  def prepare(query, _opts, _context) do
    config = SignInThrottle.config()

    if SignInThrottle.enabled?(config) do
      throttle(query, config)
    else
      query
    end
  end

  # The reservation is taken in a `before_action`, at execution, not here: a
  # read's preparations run whenever its query is built, and the sign-in
  # page builds the query without always running it, which left a
  # reservation nothing settled. The reference ties the two hooks together;
  # `finish/3` counts nothing for a reservation `begin/4` never granted.
  defp throttle(query, config) do
    ip = client_ip(query)
    identity = identity(query)
    reservation = make_ref()

    query
    |> Ash.Query.before_action(fn query ->
      # `begin/4`, not `check/3`: the attempt is counted as in flight in the
      # same step that lets it through, so a parallel burst cannot all pass
      # before the first password check has failed.
      case SignInThrottle.begin(reservation, ip, identity, config) do
        :ok ->
          query

        {:throttled, retry_after_ms} ->
          Logger.warning(
            "Sign-in attempt from #{format_ip(ip)} refused by the throttle " <>
              "(retry in #{retry_after_ms}ms)"
          )

          Ash.Query.add_error(query, SignInThrottled.exception(retry_after_ms: retry_after_ms))
      end
    end)
    |> Ash.Query.after_transaction(fn _query, result ->
      SignInThrottle.finish(reservation, outcome(result), config)
      result
    end)
  end

  defp outcome({:ok, [_user | _]}), do: :success
  defp outcome({:ok, _none}), do: :failure
  defp outcome({:error, _error}), do: :failure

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
