defmodule Alternera.Proxy.IntrospectionSignInTest do
  @moduledoc """
  Sign-in at a reverse site with a trusted issuer of kind `:introspection`
  (`Proxy.JwtSignIn` asking `Proxy.IntrospectionCache`), apart from the
  codecs. The introspection endpoint is `StubInternalHttpClient`, so these
  tests see the call the proxy makes and how often it makes it; that the call
  crosses the local proxy is the `InternalHttpClient`'s own business.

  async: false — the HTTP stub and the answer cache are global.
  """
  use Alternera.DataCase, async: false

  import Alternera.JwtTestHelpers

  alias Alternera.Accounts.TrustedIssuer
  alias Alternera.Proxy.IntrospectionCache
  alias Alternera.Proxy.JwtSignIn
  alias Alternera.Proxy.ReverseSignIn
  alias Alternera.Test.StubInternalHttpClient, as: Stub
  alias Alternera.TestHelpers
  alias Alternera.Testing.AuthProfile

  setup do
    Stub.install()
    tenant = TestHelpers.create_tenant()

    site_id = Ecto.UUID.generate()
    profile = create_profile!(tenant)
    issuer = create_introspection_issuer!(tenant, profile)

    user =
      TestHelpers.create_client(tenant, %{
        auth_methods: [:jwt],
        groups: ["partners"],
        reverse_site_ids: [site_id]
      })

    map_subject!(user, issuer, "client-42")

    on_exit(fn -> JwtSignIn.clear() end)

    {:ok,
     tenant: tenant,
     profile: profile,
     issuer: issuer,
     user: user,
     reverse: %{
       site_id: site_id,
       sign_in: :required,
       sign_in_methods: [:jwt],
       api_key_header: nil,
       trusted_issuer_ids: [issuer.id]
     }}
  end

  defp create_profile!(tenant) do
    AuthProfile
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "introspector-#{System.unique_integer([:positive])}",
        host_pattern: "idp-#{System.unique_integer([:positive])}.example.com",
        grant_type: :oauth2_client_credentials,
        token_url: "https://idp.example.com/token",
        client_id: "gate:proxy",
        client_secret: "s3cret&more"
      },
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end

  defp create_introspection_issuer!(tenant, profile, attrs \\ %{}) do
    create_issuer!(
      tenant,
      Map.merge(
        %{
          kind: :introspection,
          jwks_url: nil,
          introspection_url: "https://idp.example.com/introspect",
          introspection_auth_profile_id: profile.id
        },
        attrs
      )
    )
  end

  defp answer(ctx, extra \\ %{}) do
    Map.merge(
      %{
        "active" => true,
        "iss" => ctx.issuer.issuer,
        "aud" => "orders-api",
        "sub" => "client-42",
        "exp" => System.system_time(:second) + 3600
      },
      extra
    )
  end

  # The endpoint answers `payload` for every token and tells the test each
  # time it is asked.
  defp endpoint(payload) do
    test_pid = self()

    Stub.stub(fn req ->
      send(test_pid, {:asked, req})
      Stub.json(payload)
    end)
  end

  defp bearer(token), do: [{"authorization", "Bearer " <> token}]

  defp check(ctx, headers, reverse \\ nil),
    do: ReverseSignIn.check(reverse || ctx.reverse, headers, ctx.tenant.id)

  describe "an opaque token" do
    test "the endpoint answers active for signs in as the mapped client", ctx do
      endpoint(answer(ctx, %{"scope" => "orders:read"}))

      assert {:signed_in, identity, ["authorization"]} = check(ctx, bearer("opaque-1"))
      assert identity.client_id == ctx.user.id
      assert identity.method == :jwt
      assert identity.trusted_issuer_id == ctx.issuer.id
      assert identity.scopes == ["orders:read"]

      assert_received {:asked, req}
      assert req.method == "POST"
      assert req.url == "https://idp.example.com/introspect"
      assert req.opts[:tenant_id] == ctx.tenant.id
      assert req.opts[:redact_credentials] == true

      assert Stub.form_params(req) == %{
               "token" => "opaque-1",
               "token_type_hint" => "access_token"
             }

      # RFC 7662 §2.1: id and secret each form-encoded before they are joined.
      assert Stub.header(req, "authorization") ==
               "Basic " <> Base.encode64("gate%3Aproxy:s3cret%26more")
    end

    test "an active answer is kept: the next request does not ask", ctx do
      endpoint(answer(ctx))

      assert {:signed_in, _, _} = check(ctx, bearer("opaque-1"))
      assert {:signed_in, _, _} = check(ctx, bearer("opaque-1"))
      assert_received {:asked, _}
      refute_received {:asked, _}

      # Another token is another question.
      assert {:signed_in, _, _} = check(ctx, bearer("opaque-2"))
      assert_received {:asked, _}
    end

    test "an issuer with cache time 0 is asked on every request", ctx do
      ctx.issuer
      |> Ash.Changeset.for_update(:update, %{introspection_cache_s: 0})
      |> Ash.update!(authorize?: false)

      endpoint(answer(ctx))

      assert {:signed_in, _, _} = check(ctx, bearer("opaque-1"))
      assert {:signed_in, _, _} = check(ctx, bearer("opaque-1"))
      assert_received {:asked, _}
      assert_received {:asked, _}
    end

    test "an active answer is not kept past the token's exp", ctx do
      endpoint(answer(ctx, %{"exp" => System.system_time(:second) - 1}))

      # Expired by the leeway's measure or not, an answer past its exp is
      # never kept.
      check(ctx, bearer("opaque-1"))
      check(ctx, bearer("opaque-1"))
      assert_received {:asked, _}
      assert_received {:asked, _}
    end

    test "an inactive answer fails, counted, and is kept for a while", ctx do
      endpoint(%{"active" => false})

      assert {:failed, detail} = check(ctx, bearer("revoked"))
      assert detail =~ "not active"
      assert {:failed, _} = check(ctx, bearer("revoked"))
      assert_received {:asked, _}
      refute_received {:asked, _}
    end

    test "an endpoint that cannot answer refuses, uncounted, and is asked again", ctx do
      test_pid = self()

      Stub.stub(fn _req ->
        send(test_pid, {:asked, nil})
        Stub.text(503, "down")
      end)

      assert {:refuse, detail} = check(ctx, bearer("opaque-1"))
      assert detail =~ "503"
      assert {:refuse, _} = check(ctx, bearer("opaque-1"))
      assert_received {:asked, _}
      assert_received {:asked, _}
    end

    test "an endpoint that keeps failing is not asked for every new token", ctx do
      test_pid = self()

      Stub.stub(fn _req ->
        send(test_pid, {:asked, nil})
        Stub.text(500, "down")
      end)

      for n <- 1..20, do: assert({:refuse, _} = check(ctx, bearer("random-#{n}")))

      # Five failures in a row open the breaker; the rest are refused unasked.
      asked = Stream.repeatedly(fn -> receive do: ({:asked, _} -> 1), after: (0 -> nil) end)
      assert asked |> Enum.take_while(& &1) |> length() == 5

      # An issuer write resets it.
      IntrospectionCache.forget(ctx.issuer.id)
      assert {:refuse, _} = check(ctx, bearer("random-after"))
      assert_received {:asked, _}
    end

    test "a 4xx or a body that is no answer does not open the breaker", ctx do
      test_pid = self()

      Stub.stub(fn req ->
        send(test_pid, {:asked, nil})

        if req.body =~ "junk",
          do: Stub.text(413, "too large"),
          else: Stub.json(%{"ok" => true})
      end)

      # What one client's tokens provoke: never the issuer's failure.
      for n <- 1..12, do: assert({:refuse, _} = check(ctx, bearer("junk-#{n}")))
      for n <- 1..6, do: assert({:refuse, _} = check(ctx, bearer("odd-#{n}")))

      asked = Stream.repeatedly(fn -> receive do: ({:asked, _} -> 1), after: (0 -> nil) end)
      assert asked |> Enum.take_while(& &1) |> length() == 18
    end

    test "calls in flight when the breaker opens leave it open", ctx do
      test_pid = self()

      Stub.stub(fn _req ->
        send(test_pid, {:asked, nil})
        Process.sleep(100)
        Stub.text(503, "down")
      end)

      # Twelve fail together: the fifth opens the breaker, the seven after
      # it end while it is open and must not close it.
      1..12
      |> Enum.map(fn n -> Task.async(fn -> check(ctx, bearer("together-#{n}")) end) end)
      |> Task.await_many(5_000)

      asked = Stream.repeatedly(fn -> receive do: ({:asked, _} -> 1), after: (0 -> nil) end)
      assert asked |> Enum.take_while(& &1) |> length() == 12

      assert {:refuse, detail} = check(ctx, bearer("after"))
      assert detail =~ "failed repeatedly"
      refute_received {:asked, _}
    end

    test "at most 20 calls to one issuer are in flight", ctx do
      test_pid = self()

      Stub.stub(fn _req ->
        send(test_pid, {:asked, nil})
        Process.sleep(300)
        Stub.json(answer(ctx))
      end)

      # The test build logs nothing (`config/test.exs`); this module is serial.
      previous_level = Logger.level()
      Logger.configure(level: :warning)
      on_exit(fn -> Logger.configure(level: previous_level) end)

      {results, log} =
        ExUnit.CaptureLog.with_log(fn ->
          1..30
          |> Enum.map(fn n -> Task.async(fn -> check(ctx, bearer("parallel-#{n}")) end) end)
          |> Task.await_many(5_000)
        end)

      assert Enum.count(results, &match?({:signed_in, _, _}, &1)) == 20
      assert Enum.count(results, &match?({:refuse, _}, &1)) == 10

      # Ten refusals, one line for this issuer.
      line = "issuer #{ctx.issuer.id}: 20 calls in flight"
      assert length(String.split(log, line)) == 2
    end

    test "an answer that is no RFC 7662 answer refuses, uncounted", ctx do
      Stub.stub(fn _req -> Stub.json(%{"ok" => true}) end)
      assert {:refuse, detail} = check(ctx, bearer("opaque-1"))
      assert detail =~ "no active member"

      Stub.stub(fn _req -> {:error, :econnrefused} end)
      assert {:refuse, _} = check(ctx, bearer("opaque-2"))
    end

    test "a kept answer is not served once the provider changes", ctx do
      endpoint(answer(ctx))
      assert {:signed_in, _, _} = check(ctx, bearer("opaque-1"))

      ctx.issuer
      |> Ash.Changeset.for_update(:update, %{name: "renamed"})
      |> Ash.update!(authorize?: false)

      endpoint(%{"active" => false})
      assert {:failed, _} = check(ctx, bearer("opaque-1"))
    end

    test "requests waiting on the same token share one call", ctx do
      test_pid = self()

      Stub.stub(fn _req ->
        send(test_pid, {:asked, nil})
        Process.sleep(200)
        Stub.json(answer(ctx))
      end)

      results =
        1..8
        |> Enum.map(fn _ -> Task.async(fn -> check(ctx, bearer("opaque-1")) end) end)
        |> Task.await_many(5_000)

      assert Enum.all?(results, &match?({:signed_in, _, _}, &1))
      assert_received {:asked, _}
      refute_received {:asked, _}
    end

    test "goes to the site's introspection issuers in turn until one answers active", ctx do
      other_profile = create_profile!(ctx.tenant)

      second =
        create_introspection_issuer!(ctx.tenant, other_profile, %{
          introspection_url: "https://other.example.com/introspect",
          accept_unmapped_subjects: true
        })

      test_pid = self()

      Stub.stub(fn req ->
        send(test_pid, {:asked, req.url})

        if req.url =~ "other",
          do: Stub.json(%{"active" => true, "aud" => "orders-api", "sub" => "svc-7"}),
          else: Stub.json(%{"active" => false})
      end)

      reverse = %{ctx.reverse | trusted_issuer_ids: [ctx.issuer.id, second.id]}

      assert {:signed_in, identity, _} = check(ctx, bearer("opaque-1"), reverse)
      assert identity.trusted_issuer_id == second.id
      assert identity.subject == "svc-7"
      assert identity.client_id == nil
      assert_received {:asked, "https://idp.example.com/introspect"}
      assert_received {:asked, "https://other.example.com/introspect"}
    end

    test "inactive at one issuer and unanswered at another refuses, uncounted", ctx do
      other_profile = create_profile!(ctx.tenant)

      second =
        create_introspection_issuer!(ctx.tenant, other_profile, %{
          introspection_url: "https://other.example.com/introspect"
        })

      Stub.stub(fn req ->
        if req.url =~ "other",
          do: Stub.text(500, "boom"),
          else: Stub.json(%{"active" => false})
      end)

      reverse = %{ctx.reverse | trusted_issuer_ids: [ctx.issuer.id, second.id]}
      assert {:refuse, _} = check(ctx, bearer("opaque-1"), reverse)
    end

    test "is not looked at by a site with no introspection issuer", ctx do
      jwt_issuer = create_issuer!(ctx.tenant)
      reverse = %{ctx.reverse | trusted_issuer_ids: [jwt_issuer.id]}

      assert {:refuse, "no credential" <> _} = check(ctx, bearer("opaque-1"), reverse)
      assert check(ctx, bearer("opaque-1"), %{reverse | sign_in: :optional}) == :anonymous
    end

    test "of a turned-off introspection issuer is not looked at", ctx do
      ctx.issuer
      |> Ash.Changeset.for_update(:update, %{active: false})
      |> Ash.update!(authorize?: false)

      assert {:refuse, "no credential" <> _} = check(ctx, bearer("opaque-1"))
    end
  end

  describe "the answer decides" do
    test "an answer naming another issuer is refused", ctx do
      endpoint(answer(ctx, %{"iss" => "https://elsewhere.example.com/"}))
      assert {:failed, detail} = check(ctx, bearer("opaque-1"))
      assert detail =~ "names issuer"
    end

    test "an answer without exp or iss signs in", ctx do
      endpoint(%{"active" => true, "aud" => ["orders-api"], "sub" => "client-42"})
      assert {:signed_in, identity, _} = check(ctx, bearer("opaque-1"))
      assert identity.client_id == ctx.user.id
    end

    test "an answer for another audience, without a subject, or of another token type is refused",
         ctx do
      for extra <- [
            %{"aud" => "billing"},
            %{"sub" => nil},
            %{"typ" => "Refresh"}
          ] do
        IntrospectionCache.clear()
        endpoint(answer(ctx) |> Map.merge(extra) |> Map.reject(fn {_k, v} -> is_nil(v) end))
        assert {:failed, _} = check(ctx, bearer("opaque-1")), inspect(extra)
      end
    end

    test "an active answer for an unmapped subject is refused unless the issuer accepts it",
         ctx do
      endpoint(answer(ctx, %{"sub" => "stranger"}))
      assert {:failed, detail} = check(ctx, bearer("opaque-1"))
      assert detail =~ "mapped to no client"
    end
  end

  describe "a JWT" do
    test "whose iss names an introspection issuer is asked about, not verified", ctx do
      # Signed by a key nobody trusts: only the endpoint's answer counts.
      token = token(signing_key(), %{"iss" => ctx.issuer.issuer, "sub" => "whoever"})
      endpoint(answer(ctx))

      assert {:signed_in, identity, _} = check(ctx, bearer(token))
      assert identity.subject == "client-42"
      assert_received {:asked, req}
      assert Stub.form_params(req)["token"] == token
    end

    test "the endpoint answers inactive for is refused, whatever its own claims say", ctx do
      token = token(signing_key(), %{"iss" => ctx.issuer.issuer, "sub" => "client-42"})
      endpoint(%{"active" => false})

      assert {:failed, _} = check(ctx, bearer(token))
    end
  end

  describe "a refused request's recording" do
    test "keeps no bearer token at a site with an introspection issuer", ctx do
      headers = [{"authorization", "Bearer opaque-1"}, {"accept", "*/*"}]
      assert ReverseSignIn.strip_credentials(ctx.reverse, headers) == [{"accept", "*/*"}]
    end

    test "keeps a token that is no JWT at a site that only verifies JWTs", ctx do
      jwt_issuer = create_issuer!(ctx.tenant)
      reverse = %{ctx.reverse | trusted_issuer_ids: [jwt_issuer.id]}
      headers = [{"authorization", "Bearer opaque-1"}]
      assert ReverseSignIn.strip_credentials(reverse, headers) == headers
    end
  end

  describe "the issuer" do
    test "of kind introspection needs an endpoint and an auth profile of its tenant", ctx do
      create = fn attrs ->
        TrustedIssuer
        |> Ash.Changeset.for_create(
          :create,
          Map.merge(
            %{
              tenant_id: ctx.tenant.id,
              name: "idp",
              issuer: "https://idp-#{System.unique_integer([:positive])}.example.com/",
              kind: :introspection,
              introspection_url: "https://idp.example.com/introspect",
              introspection_auth_profile_id: ctx.profile.id,
              audiences: ["orders-api"]
            },
            attrs
          ),
          authorize?: false
        )
        |> Ash.create(authorize?: false)
      end

      assert {:ok, %{jwks_url: nil}} = create.(%{})
      assert {:error, error} = create.(%{introspection_url: nil})
      assert Exception.message(error) =~ "introspection_url"
      assert {:error, error} = create.(%{introspection_auth_profile_id: nil})
      assert Exception.message(error) =~ "introspection_auth_profile_id"

      other_tenant = TestHelpers.create_tenant()
      foreign = create_profile!(other_tenant)
      assert {:error, error} = create.(%{introspection_auth_profile_id: foreign.id})
      assert Exception.message(error) =~ "no auth profile of this tenant"

      assert {:error, error} = create.(%{introspection_url: "http://idp.example.com/introspect"})
      assert Exception.message(error) =~ "introspection_url"
      assert {:ok, _} = create.(%{introspection_url: "http://127.0.0.1:8080/introspect"})

      assert {:error, _} = create.(%{introspection_cache_s: 301})
    end

    test "of kind jwt still needs its key set URL", ctx do
      assert_raise Ash.Error.Invalid, ~r/jwks_url/, fn ->
        create_issuer!(ctx.tenant, %{jwks_url: nil})
      end
    end
  end

  test "IntrospectionCache.parse_answer/1 reads RFC 7662 answers" do
    assert {:active, %{"sub" => "a"}} =
             IntrospectionCache.parse_answer(~s({"active":true,"sub":"a"}))

    assert IntrospectionCache.parse_answer(~s({"active":false})) == :inactive
    assert {:error, _} = IntrospectionCache.parse_answer(~s({"sub":"a"}))
    assert {:error, _} = IntrospectionCache.parse_answer(~s({"active":"true"}))
    assert {:error, _} = IntrospectionCache.parse_answer("<html>")
    assert {:error, _} = IntrospectionCache.parse_answer(~s([true]))
  end
end
