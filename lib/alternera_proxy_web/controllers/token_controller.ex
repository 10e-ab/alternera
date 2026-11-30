defmodule AlterneraProxyWeb.TokenController do
  @moduledoc """
  A tenant's token endpoint (`POST /oauth/:tenant_id/token`): OAuth 2.0
  client credentials (RFC 6749 §4.4), minting the access tokens a reverse
  site that accepts `tenant_token` signs callers in with
  (`Proxy.AccessToken`).

  The body is `application/x-www-form-urlencoded` with
  `grant_type=client_credentials` and optionally `scope` and `resource`.
  The client authenticates with HTTP Basic (`client_id:client_secret`, each
  form-encoded, RFC 6749 §2.3.1) or with `client_id` and `client_secret` in
  the body, never both. Parameters in the query string are not read, so a
  secret there is never taken.

  The answer is RFC 6749 §5.1 JSON (`access_token`, `token_type: Bearer`,
  `expires_in`, `scope` when any) or a §5.2 error: 401 with
  `WWW-Authenticate` for `invalid_client`, 403 `access_denied` for a client
  outside its proxy user's allowed networks (`Proxy.CallerNetworks`; the
  address is the one `AlterneraProxyWeb.Plugs.ClientIp` resolved), 400 for
  the others, 429 for an address refused too often. Every answer carries `Cache-Control: no-store`.

  Unauthenticated and outside every pipeline, as the key set is, because a
  client calls it with no session. A failed client authentication counts
  against the address in `Proxy.AuthRateLimiter`, as a failed proxy
  sign-in does; each refusal is logged without the secret. A malformed
  tenant id is a 404.
  """

  use AlterneraProxyWeb, :controller

  require Logger

  alias AlterneraProxy.Proxy.AccessToken
  alias AlterneraProxy.Proxy.AuthRateLimiter

  def create(conn, %{"tenant_id" => tenant_id}) do
    with {:ok, tenant_id} <- tenant(tenant_id),
         :ok <- not_blocked(conn),
         {:ok, params} <- form(conn),
         :ok <- grant_type(params),
         {:ok, credentials} <- credentials(conn, params),
         {:ok, token} <-
           AccessToken.issue(tenant_id, Map.merge(params, credentials), conn.remote_ip) do
      body =
        %{access_token: token.access_token, token_type: "Bearer", expires_in: token.expires_in}
        |> then(&if(token.scope, do: Map.put(&1, :scope, token.scope), else: &1))

      conn
      |> no_store()
      |> json(body)
    else
      :not_found ->
        conn |> no_store() |> send_resp(404, "")

      :blocked ->
        Logger.warning(
          "[TokenController] token request from #{ip(conn)} refused: address blocked"
        )

        conn
        |> no_store()
        |> put_status(429)
        |> json(%{error: "invalid_request", error_description: "too many failed attempts"})

      {:error, code, description} ->
        refuse(conn, tenant_id, code, description)
    end
  end

  defp tenant(tenant_id) do
    case Ecto.UUID.cast(tenant_id) do
      {:ok, id} -> {:ok, id}
      :error -> :not_found
    end
  end

  defp not_blocked(conn),
    do: if(AuthRateLimiter.blocked?(conn.remote_ip), do: :blocked, else: :ok)

  defp form(conn) do
    content_type = conn |> get_req_header("content-type") |> List.first("")

    if String.starts_with?(String.downcase(content_type), "application/x-www-form-urlencoded") do
      {:ok, Map.take(conn.body_params, ~w(grant_type scope resource client_id client_secret))}
    else
      {:error, "invalid_request", "the body must be application/x-www-form-urlencoded"}
    end
  end

  defp grant_type(%{"grant_type" => "client_credentials"}), do: :ok

  defp grant_type(%{"grant_type" => grant_type}) when is_binary(grant_type),
    do: {:error, "unsupported_grant_type", "only client_credentials is supported"}

  defp grant_type(_params), do: {:error, "invalid_request", "grant_type is required"}

  # RFC 6749 §2.3: a client uses one way to authenticate per request.
  defp credentials(conn, params) do
    body = Map.take(params, ["client_id", "client_secret"])

    case {basic(conn), Map.has_key?(body, "client_secret")} do
      {{:ok, _basic}, true} ->
        {:error, "invalid_request", "use one way to authenticate the client"}

      {{:ok, basic}, false} ->
        if body["client_id"] in [nil, basic["client_id"]],
          do: {:ok, basic},
          else: {:error, "invalid_request", "client_id differs from the Basic credentials"}

      {:error, _} ->
        {:error, "invalid_client", "the Basic credentials are malformed"}

      {:none, _} ->
        {:ok, body}
    end
  end

  defp basic(conn) do
    case get_req_header(conn, "authorization") do
      [value | _] ->
        case String.split(value, " ", parts: 2) do
          [scheme, encoded] ->
            if String.downcase(scheme) == "basic", do: decode_basic(encoded), else: :none

          _ ->
            :none
        end

      [] ->
        :none
    end
  end

  defp decode_basic(encoded) do
    with {:ok, decoded} <- Base.decode64(String.trim(encoded)),
         [id, secret] <- String.split(decoded, ":", parts: 2) do
      {:ok,
       %{"client_id" => URI.decode_www_form(id), "client_secret" => URI.decode_www_form(secret)}}
    else
      _ -> :error
    end
  rescue
    ArgumentError -> :error
  end

  defp refuse(conn, tenant_id, code, description) do
    Logger.warning(
      "[TokenController] token request for tenant #{tenant_id} from #{ip(conn)} refused: " <>
        "#{code} (#{description})"
    )

    status = status(code)
    if code == "invalid_client", do: AuthRateLimiter.record_failure(conn.remote_ip)

    conn
    |> no_store()
    |> then(fn conn ->
      if status == 401,
        do: put_resp_header(conn, "www-authenticate", ~s(Basic realm="token")),
        else: conn
    end)
    |> put_status(status)
    |> json(%{error: code, error_description: description})
  end

  defp status("invalid_client"), do: 401
  defp status("access_denied"), do: 403
  defp status("server_error"), do: 500
  defp status(_code), do: 400

  defp no_store(conn) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("pragma", "no-cache")
  end

  defp ip(conn), do: conn.remote_ip |> :inet.ntoa() |> to_string()
end
