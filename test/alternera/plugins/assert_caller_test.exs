defmodule Alternera.Plugins.AssertCallerTest do
  @moduledoc """
  The Assert caller step and the tenant key it signs with
  (`Proxy.CallerAssertion`): the assertion names the signed-in caller,
  verifies against the published key set, replaces a header the client
  sent, is redacted, and survives a rotation until the old key leaves the
  set. An anonymous caller fails the step or is skipped.

  async: false — the signing key cache is a named ETS table.
  """
  use Alternera.DataCase, async: false

  alias Alternera.Accounts.CallerSigningKey
  alias Alternera.Plugin.Location
  alias Alternera.Plugin.Test, as: PluginTest
  alias Alternera.Plugins.AssertCaller
  alias Alternera.Proxy.CallerAssertion

  setup do
    CallerAssertion.clear()
    on_exit(fn -> CallerAssertion.clear() end)
    tenant = Alternera.TestHelpers.create_tenant()
    {:ok, tenant_id: tenant.id}
  end

  defp opts(settings \\ %{}), do: Map.merge(%{"audience" => "orders-service"}, settings)

  # The step as the runner runs it (`call/3` through the kit), its writes
  # applied to the request: `{:cont, request, extras}` as a phase answers.
  defp run(request, settings, context) do
    step = PluginTest.step!(AssertCaller, settings)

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

  @proxy_user %{
    method: :api_key,
    proxy_user_id: "5b0c3a1e-4a3f-4c1d-9d59-2b7f6f0f1a11",
    groups: ["partners"],
    scopes: []
  }

  @unmapped %{
    method: :jwt,
    proxy_user_id: nil,
    subject: "svc-billing",
    token_iss: "https://idp.example.com/",
    groups: ["ops"],
    scopes: ["orders:read", "orders:write"]
  }

  # A Request step's call as `ForwardCall` signs it in: its proxy user, and
  # the caller it is made for, when one signed in.
  defp forward_call(proxy_user_id, on_behalf_of) do
    %{method: "pipeline", proxy_user_id: proxy_user_id, display_name: proxy_user_id}
    |> then(&if(on_behalf_of, do: Map.put(&1, :on_behalf_of, on_behalf_of), else: &1))
  end

  defp verify!(tenant_id, token) do
    {:ok, %{"keys" => keys}} = CallerAssertion.key_set(tenant_id)
    %JOSE.JWS{fields: %{"kid" => kid}} = JOSE.JWT.peek_protected(token)
    jwk = keys |> Enum.find(&(&1["kid"] == kid)) |> JOSE.JWK.from_map()
    assert {true, %JOSE.JWT{fields: claims}, _jws} = JOSE.JWT.verify_strict(jwk, ["ES256"], token)
    claims
  end

  describe "init/1" do
    test "leaves the audience to a Configuration step when empty and checks the rest" do
      # Required, but configurable: the runner fails the step
      # `not_configured` when it is still empty after the fill.
      assert {:ok, %{audience: nil}} = AssertCaller.init(%{})

      assert {:ok, %{audience: "a", lifetime: 60, header: "alternera-caller", anonymous: :fail}} =
               AssertCaller.init(%{"audience" => " a "})

      assert {:ok, %{lifetime: 300, header: "x-caller", anonymous: :skip}} =
               AssertCaller.init(%{
                 "audience" => "a",
                 "lifetime_seconds" => 300,
                 "header" => "X-Caller",
                 "anonymous" => "skip"
               })

      # A string of digits is its number, as stored steps may hold it.
      assert {:ok, %{lifetime: 300}} =
               AssertCaller.init(%{"audience" => "a", "lifetime_seconds" => "300"})

      assert {:error, _} = AssertCaller.init(%{"audience" => "a", "lifetime_seconds" => 4})
      assert {:error, _} = AssertCaller.init(%{"audience" => "a", "lifetime_seconds" => 3601})

      for reserved <- ~w(Authorization Proxy-Authorization Connection TE Upgrade Forwarded
                         X-Forwarded-For) do
        assert {:error, [message]} = AssertCaller.init(%{"audience" => "a", "header" => reserved})
        assert message =~ "needs for itself"
      end

      assert {:error, _} = AssertCaller.init(%{"audience" => "a", "header" => "bad header"})
      assert {:error, _} = AssertCaller.init(%{"audience" => "a", "anonymous" => "maybe"})
      assert {:error, [unknown]} = AssertCaller.init(%{"audience" => "a", "other" => 1})
      assert unknown =~ "other"
    end
  end

  describe "request/3" do
    test "a proxy user's assertion verifies against the key set and names it", ctx do
      assert {:cont, request, extras} =
               run(request(@proxy_user), opts(), %{tenant_id: ctx.tenant_id})

      token = request.headers["alternera-caller"]
      claims = verify!(ctx.tenant_id, token)

      assert claims["iss"] == CallerAssertion.issuer(ctx.tenant_id)
      assert claims["iss"] =~ "/.well-known/alternera/#{ctx.tenant_id}"
      assert claims["aud"] == "orders-service"
      assert claims["sub"] == @proxy_user.proxy_user_id
      assert claims["proxy_user_id"] == @proxy_user.proxy_user_id
      assert claims["auth_method"] == "api_key"
      assert claims["groups"] == ["partners"]
      assert claims["exp"] - claims["iat"] == 60
      refute Map.has_key?(claims, "scope")
      refute Map.has_key?(claims, "token_iss")

      assert extras.directives == %{redact_headers: ["alternera-caller"]}
      assert extras.summary == %{caller: @proxy_user.proxy_user_id, audience: "orders-service"}
    end

    test "a token caller mapped to no one is named by its token's subject and scopes", ctx do
      assert {:cont, request, _extras} =
               run(request(@unmapped), opts(%{"lifetime_seconds" => 10}), %{
                 tenant_id: ctx.tenant_id
               })

      claims = verify!(ctx.tenant_id, request.headers["alternera-caller"])

      assert claims["sub"] == "svc-billing"
      refute Map.has_key?(claims, "proxy_user_id")
      assert claims["token_iss"] == "https://idp.example.com/"
      assert claims["token_sub"] == "svc-billing"
      assert claims["scope"] == "orders:read orders:write"
      assert claims["auth_method"] == "jwt"
      assert claims["exp"] - claims["iat"] == 10
    end

    test "a caller that signed in itself has no act", ctx do
      assert {:cont, request, _extras} =
               run(request(@proxy_user), opts(), %{tenant_id: ctx.tenant_id})

      refute Map.has_key?(verify!(ctx.tenant_id, request.headers["alternera-caller"]), "act")
    end

    test "a call made for a caller names it, with the call's proxy user in act", ctx do
      call = forward_call("acting-user", CallerAssertion.on_behalf_of(@unmapped))

      assert {:cont, request, extras} =
               run(request(call), opts(), %{tenant_id: ctx.tenant_id})

      claims = verify!(ctx.tenant_id, request.headers["alternera-caller"])

      assert claims["sub"] == "svc-billing"
      assert claims["auth_method"] == "jwt"
      assert claims["token_iss"] == "https://idp.example.com/"
      assert claims["groups"] == ["ops"]
      assert claims["scope"] == "orders:read orders:write"
      refute Map.has_key?(claims, "proxy_user_id")
      assert claims["act"] == %{"sub" => "acting-user"}
      assert extras.summary.caller == "svc-billing"
    end

    test "a call made by a call nests the earlier actor inside act", ctx do
      first = forward_call("first-user", CallerAssertion.on_behalf_of(@proxy_user))
      second = forward_call("second-user", CallerAssertion.on_behalf_of(first))

      assert {:cont, request, _extras} =
               run(request(second), opts(), %{tenant_id: ctx.tenant_id})

      claims = verify!(ctx.tenant_id, request.headers["alternera-caller"])

      assert claims["sub"] == @proxy_user.proxy_user_id
      assert claims["proxy_user_id"] == @proxy_user.proxy_user_id
      assert claims["auth_method"] == "api_key"
      assert claims["act"] == %{"sub" => "second-user", "act" => %{"sub" => "first-user"}}
    end

    test "a call made for an anonymous caller is the pipeline's own", ctx do
      assert CallerAssertion.on_behalf_of(%{method: :reverse_site}) == nil
      assert CallerAssertion.on_behalf_of(%{method: :jwt, subject: nil}) == nil
      first = forward_call("first-user", nil)

      assert {:cont, request, _extras} =
               run(request(first), opts(), %{tenant_id: ctx.tenant_id})

      claims = verify!(ctx.tenant_id, request.headers["alternera-caller"])
      assert claims["sub"] == "first-user"
      assert claims["auth_method"] == "pipeline"
      refute Map.has_key?(claims, "act")

      # A call that call makes acts for that pipeline's user.
      second = forward_call("second-user", CallerAssertion.on_behalf_of(first))

      assert {:cont, request, _extras} =
               run(request(second), opts(), %{tenant_id: ctx.tenant_id})

      claims = verify!(ctx.tenant_id, request.headers["alternera-caller"])
      assert claims["sub"] == "first-user"
      assert claims["act"] == %{"sub" => "second-user"}
    end

    test "a header the client sent is replaced, in any case", ctx do
      headers = %{"Alternera-Caller" => "forged", "accept" => "*/*"}

      assert {:cont, request, _extras} =
               run(request(@proxy_user, headers), opts(), %{
                 tenant_id: ctx.tenant_id
               })

      # One spelling is left, the client's, holding the step's assertion.
      assert [{"Alternera-Caller", token}] =
               Enum.filter(request.headers, fn {key, _value} ->
                 String.downcase(key) == "alternera-caller"
               end)

      assert token != "forged"
    end

    test "an anonymous caller fails the step, or goes on without the header", ctx do
      context = %{tenant_id: ctx.tenant_id}
      headers = %{"alternera-caller" => "forged"}

      assert {:error, "unauthenticated", _message, %{status: 401}} =
               run(request(nil, headers), opts(), context)

      assert {:cont, request, %{summary: %{caller: :anonymous}}} =
               run(
                 request(%{method: :api_key}, headers),
                 opts(%{"anonymous" => "skip"}),
                 context
               )

      assert request.headers == %{}
    end

    test "a preview signs nothing and makes no key", ctx do
      assert {:cont, request, _extras} =
               run(request(@proxy_user), opts(), %{
                 tenant_id: ctx.tenant_id,
                 dry_run?: true
               })

      assert request.headers["alternera-caller"] == ~s{(caller assertion for "orders-service")}
      assert {:ok, nil} = CallerAssertion.current_key(ctx.tenant_id)
    end
  end

  describe "the tenant's key" do
    test "is made once, on the first assertion, and is the tenant's own", ctx do
      other = Alternera.TestHelpers.create_tenant()
      assert {:ok, %{"keys" => []}} = CallerAssertion.key_set(ctx.tenant_id)

      claims = CallerAssertion.claims(@proxy_user, ctx.tenant_id, "a", 60)
      assert {:ok, first} = CallerAssertion.sign(ctx.tenant_id, claims)
      CallerAssertion.clear()
      assert {:ok, second} = CallerAssertion.sign(ctx.tenant_id, claims)

      assert kid(first) == kid(second)
      assert {:ok, %{"keys" => [public]}} = CallerAssertion.key_set(ctx.tenant_id)
      refute Map.has_key?(public, "d")
      assert %{"kty" => "EC", "crv" => "P-256", "alg" => "ES256", "use" => "sig"} = public

      assert {:ok, other_token} = CallerAssertion.sign(other.id, claims)
      refute kid(other_token) == kid(first)
      assert {:ok, %{"keys" => [other_public]}} = CallerAssertion.key_set(other.id)
      refute other_public["kid"] == public["kid"]
    end

    test "rotation signs with a new key and keeps the old one published for a day", ctx do
      claims = CallerAssertion.claims(@proxy_user, ctx.tenant_id, "a", 60)
      {:ok, before} = CallerAssertion.sign(ctx.tenant_id, claims)

      assert {:ok, %CallerSigningKey{kid: new_kid}} = CallerAssertion.rotate(ctx.tenant_id)
      {:ok, after_rotation} = CallerAssertion.sign(ctx.tenant_id, claims)

      assert kid(after_rotation) == new_kid
      refute kid(before) == new_kid
      assert verify!(ctx.tenant_id, before)["sub"] == @proxy_user.proxy_user_id
      assert {:ok, %{"keys" => [_new, _old]}} = CallerAssertion.key_set(ctx.tenant_id)

      long_ago = DateTime.add(DateTime.utc_now(), -CallerAssertion.retired_key_ttl_s() - 60)

      Alternera.Repo.query!(
        "UPDATE caller_signing_keys SET retired_at = $1 WHERE retired_at IS NOT NULL",
        [long_ago]
      )

      CallerAssertion.forget(ctx.tenant_id)
      assert {:ok, %{"keys" => [%{"kid" => ^new_kid}]}} = CallerAssertion.key_set(ctx.tenant_id)
    end

    test "the key set is read once and cached until a key is made or rotated", ctx do
      assert {:ok, %{"keys" => []}} = CallerAssertion.key_set(ctx.tenant_id)

      claims = CallerAssertion.claims(@proxy_user, ctx.tenant_id, "a", 60)
      {:ok, _token} = CallerAssertion.sign(ctx.tenant_id, claims)
      assert {:ok, %{"keys" => [%{"kid" => kid}]}} = CallerAssertion.key_set(ctx.tenant_id)

      Alternera.Repo.query!("DELETE FROM caller_signing_keys WHERE tenant_id = $1", [
        Ecto.UUID.dump!(ctx.tenant_id)
      ])

      assert {:ok, %{"keys" => [%{"kid" => ^kid}]}} = CallerAssertion.key_set(ctx.tenant_id)

      CallerAssertion.forget(ctx.tenant_id)
      assert {:ok, %{"keys" => []}} = CallerAssertion.key_set(ctx.tenant_id)
    end

    test "a full cache drops the empty sets before a tenant's own", ctx do
      claims = CallerAssertion.claims(@proxy_user, ctx.tenant_id, "a", 60)
      {:ok, _token} = CallerAssertion.sign(ctx.tenant_id, claims)
      assert {:ok, %{"keys" => [%{"kid" => kid}]}} = CallerAssertion.key_set(ctx.tenant_id)

      later = System.monotonic_time(:millisecond) + 60_000

      :ets.insert(
        :proxy_caller_signing_keys,
        for(_ <- 1..10_000, do: {{:key_set, Ecto.UUID.generate()}, %{"keys" => []}, later})
      )

      # The next set cached makes room; the tenant's survives the read
      # below, which the database no longer answers.
      assert {:ok, %{"keys" => []}} = CallerAssertion.key_set(Ecto.UUID.generate())

      Alternera.Repo.query!("DELETE FROM caller_signing_keys WHERE tenant_id = $1", [
        Ecto.UUID.dump!(ctx.tenant_id)
      ])

      assert {:ok, %{"keys" => [%{"kid" => ^kid}]}} = CallerAssertion.key_set(ctx.tenant_id)
      assert :ets.info(:proxy_caller_signing_keys, :size) < 100
    end

    test "a tenant with no key rotates into its first", ctx do
      assert {:ok, %CallerSigningKey{retired_at: nil}} = CallerAssertion.rotate(ctx.tenant_id)
      assert {:ok, %CallerSigningKey{}} = CallerAssertion.current_key(ctx.tenant_id)
    end
  end

  defp kid(token) do
    %JOSE.JWS{fields: %{"kid" => kid}} = JOSE.JWT.peek_protected(token)
    kid
  end
end
