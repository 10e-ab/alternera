defmodule AlterneraWeb.TokenKeysController do
  @moduledoc """
  Publishes a tenant's client-identity-token keys
  (`GET /.well-known/alternera/:tenant_id/jwks.json`): the JSON Web Key
  Set an upstream verifies an `Alternera-Client` assertion with
  (`Proxy.ClientIdentityToken.key_set/1`).

  Unauthenticated and outside every pipeline, as `/up` is, because an
  upstream fetches it with no session and its JWT library may send any
  `Accept`. It holds public keys only. A tenant that has never signed an
  assertion, and an id that names no tenant, both get an empty set, so the
  answer does not tell whether a tenant exists. A malformed id is a 404.
  Cached by the upstream for five minutes, which a retired key outlives
  (`ClientIdentityToken.retired_key_ttl_s/0`).
  """

  use AlterneraWeb, :controller

  alias Alternera.Proxy.ClientIdentityToken

  @max_age_s 300

  def show(conn, %{"tenant_id" => tenant_id}) do
    with {:ok, tenant_id} <- Ecto.UUID.cast(tenant_id),
         {:ok, key_set} <- ClientIdentityToken.key_set(tenant_id) do
      conn
      |> put_resp_header("cache-control", "public, max-age=#{@max_age_s}")
      |> put_resp_content_type("application/jwk-set+json")
      |> send_resp(200, Jason.encode!(key_set))
    else
      :error ->
        send_resp(conn, 404, "")

      {:error, _detail} ->
        # ClientIdentityToken.key_set/1 logged the failure.
        send_resp(conn, 503, "")
    end
  end
end
