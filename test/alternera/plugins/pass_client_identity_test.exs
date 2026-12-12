defmodule Alternera.Plugins.PassClientIdentityTest do
  @moduledoc """
  The Pass client identity step and the tenant key it signs with
  (`Proxy.ClientIdentityToken`): the assertion names the signed-in client,
  verifies against the published key set, replaces a header the client
  sent, is redacted, and survives a rotation until the old key leaves the
  set. An anonymous client fails the step or is skipped.

  async: false — the signing key cache is a named ETS table.
  """
  use Alternera.DataCase, async: false

  alias Alternera.Accounts.TokenSigningKey
  alias Alternera.Plugin.Location
  alias Alternera.Plugin.Test, as: PluginTest
  alias Alternera.Plugins.PassClientIdentity
  alias Alternera.Proxy.ClientIdentityToken

  setup do
    ClientIdentityToken.clear()
    on_exit(fn -> ClientIdentityToken.clear() end)
    tenant = Alternera.TestHelpers.create_tenant()
    {:ok, tenant_id: tenant.id}
  end

  defp opts(settings \\ %{}), do: Map.merge(%{"audience" => "orders-service"}, settings)

  # The step as the runner runs it (`call/3` through the kit), its writes
  # applied to the request: `{:cont, request, extras}` as a phase answers.
  defp run(request, settings, context) do
    step = PluginTest.step!(PassClientIdentity, settings)

    context =
      PluginTest.context(Map.merge(%{side: :request, exchange_request: request}, context))

    case PluginTest.run_step(step, :request, request, context) do
      {:cont, _request, extras} -> {:cont, written(request, extras.writes), extras}
      other -> other
    end
  end

  defp written(request, writes) do
    view = %{Location.empty_view() | request: request}

    Enum.reduce(writes, view, fn {location, value}, view ->
      {:ok, view} = Location.write(location, value, view)
      view
    end).request
  end

  defp request(auth_info, headers \\ %{"accept" => "application/json"}),
    do: %{method: "GET", path: "/orders", headers: headers, auth_info: auth_info}

  @client %{
    method: :api_key,
    client_id: "5b0c3a1e-4a3f-4c1d-9d59-2b7f6f0f1a11",
    groups: ["partners"],
    scopes: []
  }

  @unmapped %{
    method: :jwt,
    client_id: nil,
    subject: "svc-billing",
    token_iss: "https://idp.example.com/",
    groups: ["ops"],
    scopes: ["orders:read", "orders:write"]
  }

  # A Request step's call as `ForwardCall` signs it in: its client, and
  # the client it is made for, when one signed in.
  defp forward_call(client_id, on_behalf_of) do
    %{method: "pipeline", client_id: client_id, display_name: client_id}
    |> then(&if(on_behalf_of, do: Map.put(&1, :on_behalf_of, on_behalf_of), else: &1))
  end

  defp verify!(tenant_id, token) do
    {:ok, %{"keys" => keys}} = ClientIdentityToken.key_set(tenant_id)
    %JOSE.JWS{fields: %{"kid" => kid}} = JOSE.JWT.peek_protected(token)
    jwk = keys |> Enum.find(&(&1["kid"] == kid)) |> JOSE.JWK.from_map()
    assert {true, %JOSE.JWT{fields: claims}, _jws} = JOSE.JWT.verify_strict(jwk, ["ES256"], token)
    claims
  end

  describe "init/1" do
    test "leaves the audience to a Configuration step when empty and checks the rest" do
      # Required, but configurable: the runner fails the step
      # `not_configured` when it is still empty after the fill.
      assert {:ok, %{audience: nil}} = PassClientIdentity.init(%{})

      assert {:ok, %{audience: "a", lifetime: 60, header: "alternera-client", anonymous: :fail}} =
               PassClientIdentity.init(%{"audience" => " a "})

      assert {:ok, %{lifetime: 300, header: "x-client", anonymous: :skip}} =
               PassClientIdentity.init(%{
                 "audience" => "a",
                 "lifetime_seconds" => 300,
                 "header" => "X-Client",
                 "anonymous" => "skip"
               })

      # A string of digits is its number, as stored steps may hold it.
      assert {:ok, %{lifetime: 300}} =
               PassClientIdentity.init(%{"audience" => "a", "lifetime_seconds" => "300"})

      assert {:error, _} = PassClientIdentity.init(%{"audience" => "a", "lifetime_seconds" => 4})

      assert {:error, _} =
               PassClientIdentity.init(%{"audience" => "a", "lifetime_seconds" => 3601})

      for reserved <- ~w(Authorization Proxy-Authorization Connection TE Upgrade Forwarded
                         X-Forwarded-For) do
        assert {:error, [message]} =
                 PassClientIdentity.init(%{"audience" => "a", "header" => reserved})

        assert message =~ "needs for itself"
      end

      assert {:error, _} = PassClientIdentity.init(%{"audience" => "a", "header" => "bad header"})
      assert {:error, _} = PassClientIdentity.init(%{"audience" => "a", "anonymous" => "maybe"})
      assert {:error, [unknown]} = PassClientIdentity.init(%{"audience" => "a", "other" => 1})
      assert unknown =~ "other"
    end
  end

  describe "request/3" do
    test "a client's assertion verifies against the key set and names it", ctx do
      assert {:cont, request, extras} =
               run(request(@client), opts(), %{tenant_id: ctx.tenant_id})

      token = request.headers["alternera-client"]
      claims = verify!(ctx.tenant_id, token)

      assert claims["iss"] == ClientIdentityToken.issuer(ctx.tenant_id)
      assert claims["iss"] =~ "/.well-known/alternera/#{ctx.tenant_id}"
      assert claims["aud"] == "orders-service"
      assert claims["sub"] == @client.client_id
      assert claims["client_id"] == @client.client_id
      assert claims["auth_method"] == "api_key"
      assert claims["groups"] == ["partners"]
      assert claims["exp"] - claims["iat"] == 60
      refute Map.has_key?(claims, "scope")
      refute Map.has_key?(claims, "token_iss")

      assert extras.directives == %{redact_headers: ["alternera-client"]}
      assert extras.summary == %{client: @client.client_id, audience: "orders-service"}
    end

    test "a token client mapped to no one is named by its token's subject and scopes", ctx do
      assert {:cont, request, _extras} =
               run(request(@unmapped), opts(%{"lifetime_seconds" => 10}), %{
                 tenant_id: ctx.tenant_id
               })

      claims = verify!(ctx.tenant_id, request.headers["alternera-client"])

      assert claims["sub"] == "svc-billing"
      refute Map.has_key?(claims, "client_id")
      assert claims["token_iss"] == "https://idp.example.com/"
      assert claims["token_sub"] == "svc-billing"
      assert claims["scope"] == "orders:read orders:write"
      assert claims["auth_method"] == "jwt"
      assert claims["exp"] - claims["iat"] == 10
    end

    test "a client that signed in itself has no act", ctx do
      assert {:cont, request, _extras} =
               run(request(@client), opts(), %{tenant_id: ctx.tenant_id})

      refute Map.has_key?(verify!(ctx.tenant_id, request.headers["alternera-client"]), "act")
    end

    test "a call made for a client names it, with the call's client in act", ctx do
      call = forward_call("acting-user", ClientIdentityToken.on_behalf_of(@unmapped))

      assert {:cont, request, extras} =
               run(request(call), opts(), %{tenant_id: ctx.tenant_id})

      claims = verify!(ctx.tenant_id, request.headers["alternera-client"])

      assert claims["sub"] == "svc-billing"
      assert claims["auth_method"] == "jwt"
      assert claims["token_iss"] == "https://idp.example.com/"
      assert claims["groups"] == ["ops"]
      assert claims["scope"] == "orders:read orders:write"
      refute Map.has_key?(claims, "client_id")
      assert claims["act"] == %{"sub" => "acting-user"}
      assert extras.summary.client == "svc-billing"
    end

    test "a call made by a call nests the earlier actor inside act", ctx do
      first = forward_call("first-user", ClientIdentityToken.on_behalf_of(@client))
      second = forward_call("second-user", ClientIdentityToken.on_behalf_of(first))

      assert {:cont, request, _extras} =
               run(request(second), opts(), %{tenant_id: ctx.tenant_id})

      claims = verify!(ctx.tenant_id, request.headers["alternera-client"])

      assert claims["sub"] == @client.client_id
      assert claims["client_id"] == @client.client_id
      assert claims["auth_method"] == "api_key"
      assert claims["act"] == %{"sub" => "second-user", "act" => %{"sub" => "first-user"}}
    end

    test "a call made for an anonymous client is the pipeline's own", ctx do
      assert ClientIdentityToken.on_behalf_of(%{method: :reverse_site}) == nil
      assert ClientIdentityToken.on_behalf_of(%{method: :jwt, subject: nil}) == nil
      first = forward_call("first-user", nil)

      assert {:cont, request, _extras} =
               run(request(first), opts(), %{tenant_id: ctx.tenant_id})

      claims = verify!(ctx.tenant_id, request.headers["alternera-client"])
      assert claims["sub"] == "first-user"
      assert claims["auth_method"] == "pipeline"
      refute Map.has_key?(claims, "act")

      # A call that call makes acts for that pipeline's user.
      second = forward_call("second-user", ClientIdentityToken.on_behalf_of(first))

      assert {:cont, request, _extras} =
               run(request(second), opts(), %{tenant_id: ctx.tenant_id})

      claims = verify!(ctx.tenant_id, request.headers["alternera-client"])
      assert claims["sub"] == "first-user"
      assert claims["act"] == %{"sub" => "second-user"}
    end

    test "a header the client sent is replaced, in any case", ctx do
      headers = %{"Alternera-Client" => "forged", "accept" => "*/*"}

      assert {:cont, request, _extras} =
               run(request(@client, headers), opts(), %{
                 tenant_id: ctx.tenant_id
               })

      # One spelling is left, the client's, holding the step's assertion.
      assert [{"Alternera-Client", token}] =
               Enum.filter(request.headers, fn {key, _value} ->
                 String.downcase(key) == "alternera-client"
               end)

      assert token != "forged"
    end

    test "an anonymous client fails the step, or goes on without the header", ctx do
      context = %{tenant_id: ctx.tenant_id}
      headers = %{"alternera-client" => "forged"}

      assert {:error, "unauthenticated", _message, %{status: 401}} =
               run(request(nil, headers), opts(), context)

      assert {:cont, request, %{summary: %{client: :anonymous}}} =
               run(
                 request(%{method: :api_key}, headers),
                 opts(%{"anonymous" => "skip"}),
                 context
               )

      assert request.headers == %{}
    end

    test "a preview signs nothing and makes no key", ctx do
      assert {:cont, request, _extras} =
               run(request(@client), opts(), %{
                 tenant_id: ctx.tenant_id,
                 dry_run?: true
               })

      assert request.headers["alternera-client"] ==
               ~s{(client identity token for "orders-service")}

      assert {:ok, nil} = ClientIdentityToken.current_key(ctx.tenant_id)
    end
  end

  describe "the tenant's key" do
    test "is made once, on the first assertion, and is the tenant's own", ctx do
      other = Alternera.TestHelpers.create_tenant()
      assert {:ok, %{"keys" => []}} = ClientIdentityToken.key_set(ctx.tenant_id)

      claims = ClientIdentityToken.claims(@client, ctx.tenant_id, "a", 60)
      assert {:ok, first} = ClientIdentityToken.sign(ctx.tenant_id, claims)
      ClientIdentityToken.clear()
      assert {:ok, second} = ClientIdentityToken.sign(ctx.tenant_id, claims)

      assert kid(first) == kid(second)
      assert {:ok, %{"keys" => [public]}} = ClientIdentityToken.key_set(ctx.tenant_id)
      refute Map.has_key?(public, "d")
      assert %{"kty" => "EC", "crv" => "P-256", "alg" => "ES256", "use" => "sig"} = public

      assert {:ok, other_token} = ClientIdentityToken.sign(other.id, claims)
      refute kid(other_token) == kid(first)
      assert {:ok, %{"keys" => [other_public]}} = ClientIdentityToken.key_set(other.id)
      refute other_public["kid"] == public["kid"]
    end

    test "rotation signs with a new key and keeps the old one published for a day", ctx do
      claims = ClientIdentityToken.claims(@client, ctx.tenant_id, "a", 60)
      {:ok, before} = ClientIdentityToken.sign(ctx.tenant_id, claims)

      assert {:ok, %TokenSigningKey{kid: new_kid}} = ClientIdentityToken.rotate(ctx.tenant_id)
      {:ok, after_rotation} = ClientIdentityToken.sign(ctx.tenant_id, claims)

      assert kid(after_rotation) == new_kid
      refute kid(before) == new_kid
      assert verify!(ctx.tenant_id, before)["sub"] == @client.client_id
      assert {:ok, %{"keys" => [_new, _old]}} = ClientIdentityToken.key_set(ctx.tenant_id)

      long_ago = DateTime.add(DateTime.utc_now(), -ClientIdentityToken.retired_key_ttl_s() - 60)

      Alternera.Repo.query!(
        "UPDATE token_signing_keys SET retired_at = $1 WHERE retired_at IS NOT NULL",
        [long_ago]
      )

      ClientIdentityToken.forget(ctx.tenant_id)

      assert {:ok, %{"keys" => [%{"kid" => ^new_kid}]}} =
               ClientIdentityToken.key_set(ctx.tenant_id)
    end

    test "the key set is read once and cached until a key is made or rotated", ctx do
      assert {:ok, %{"keys" => []}} = ClientIdentityToken.key_set(ctx.tenant_id)

      claims = ClientIdentityToken.claims(@client, ctx.tenant_id, "a", 60)
      {:ok, _token} = ClientIdentityToken.sign(ctx.tenant_id, claims)
      assert {:ok, %{"keys" => [%{"kid" => kid}]}} = ClientIdentityToken.key_set(ctx.tenant_id)

      Alternera.Repo.query!("DELETE FROM token_signing_keys WHERE tenant_id = $1", [
        Ecto.UUID.dump!(ctx.tenant_id)
      ])

      assert {:ok, %{"keys" => [%{"kid" => ^kid}]}} = ClientIdentityToken.key_set(ctx.tenant_id)

      ClientIdentityToken.forget(ctx.tenant_id)
      assert {:ok, %{"keys" => []}} = ClientIdentityToken.key_set(ctx.tenant_id)
    end

    test "a full cache drops the empty sets before a tenant's own", ctx do
      claims = ClientIdentityToken.claims(@client, ctx.tenant_id, "a", 60)
      {:ok, _token} = ClientIdentityToken.sign(ctx.tenant_id, claims)
      assert {:ok, %{"keys" => [%{"kid" => kid}]}} = ClientIdentityToken.key_set(ctx.tenant_id)

      later = System.monotonic_time(:millisecond) + 60_000

      :ets.insert(
        :proxy_token_signing_keys,
        for(_ <- 1..10_000, do: {{:key_set, Ecto.UUID.generate()}, %{"keys" => []}, later})
      )

      # The next set cached makes room; the tenant's survives the read
      # below, which the database no longer answers.
      assert {:ok, %{"keys" => []}} = ClientIdentityToken.key_set(Ecto.UUID.generate())

      Alternera.Repo.query!("DELETE FROM token_signing_keys WHERE tenant_id = $1", [
        Ecto.UUID.dump!(ctx.tenant_id)
      ])

      assert {:ok, %{"keys" => [%{"kid" => ^kid}]}} = ClientIdentityToken.key_set(ctx.tenant_id)
      assert :ets.info(:proxy_token_signing_keys, :size) < 100
    end

    test "a tenant with no key rotates into its first", ctx do
      assert {:ok, %TokenSigningKey{retired_at: nil}} = ClientIdentityToken.rotate(ctx.tenant_id)
      assert {:ok, %TokenSigningKey{}} = ClientIdentityToken.current_key(ctx.tenant_id)
    end
  end

  defp kid(token) do
    %JOSE.JWS{fields: %{"kid" => kid}} = JOSE.JWT.peek_protected(token)
    kid
  end
end
