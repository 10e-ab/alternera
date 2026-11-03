defmodule AlterneraProxy.JwtTestHelpers do
  @moduledoc """
  Keys, tokens and trusted issuers for the reverse door's JWT sign-in tests
  (`Proxy.JwtSignIn`).
  """

  alias AlterneraProxy.Accounts.ProxyUserJwtSubject
  alias AlterneraProxy.Accounts.TrustedIssuer

  @doc "A fresh P-256 signing key with `kid`."
  def signing_key(kid \\ "k1") do
    {:ec, "P-256"}
    |> JOSE.JWK.generate_key()
    |> JOSE.JWK.merge(%{"kid" => kid, "use" => "sig", "alg" => "ES256"})
  end

  @doc "The public half of `jwk`."
  def public(jwk), do: JOSE.JWK.to_public(jwk)

  @doc "A JSON Web Key Set document of the public halves of `jwks`."
  def jwks_document(jwks) do
    keys =
      Enum.map(jwks, fn jwk ->
        {_modules, map} = jwk |> JOSE.JWK.to_public() |> JOSE.JWK.to_map()
        map
      end)

    Jason.encode!(%{"keys" => keys})
  end

  @doc """
  A compact token signed with `jwk`. `claims` are merged over an `exp` an
  hour ahead; `header` over `alg` ES256 and the key's `kid`.
  """
  def token(jwk, claims, header \\ %{}) do
    {_modules, %{"kid" => kid}} = JOSE.JWK.to_map(jwk)
    claims = Map.merge(%{"exp" => System.system_time(:second) + 3600}, claims)
    header = Map.merge(%{"alg" => "ES256", "kid" => kid}, header)

    jwk
    |> JOSE.JWT.sign(header, claims)
    |> JOSE.JWS.compact()
    |> elem(1)
  end

  @doc "A trusted issuer of `tenant`, created by the system actor."
  def create_issuer!(tenant, attrs \\ %{}) do
    TrustedIssuer
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "idp",
          issuer: "https://idp-#{System.unique_integer([:positive])}.example.com/",
          jwks_url: "https://idp.example.com/.well-known/jwks.json",
          audiences: ["orders-api"]
        },
        attrs
      ),
      authorize?: false
    )
    |> Ash.create!(authorize?: false)
  end

  @doc "Maps `subject` of `issuer` to `user`."
  def map_subject!(user, issuer, subject) do
    ProxyUserJwtSubject
    |> Ash.Changeset.for_create(
      :create,
      %{
        proxy_user_id: user.id,
        trusted_issuer_id: issuer.id,
        tenant_id: user.tenant_id,
        subject: subject
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false)
  end
end
