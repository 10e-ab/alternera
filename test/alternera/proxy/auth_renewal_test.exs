defmodule Alternera.Proxy.AuthRenewalTest do
  @moduledoc """
  `Proxy.AuthRenewal`: the directive an Authorize step leaves, which 401
  is renewed for, and the renewal itself against a stubbed token endpoint.

  async: false — the token endpoint is stubbed globally
  (`StubInternalHttpClient`) and the token cache is a named process.
  """
  use Alternera.DataCase, async: false

  alias Alternera.Proxy.AuthRenewal
  alias Alternera.Test.StubInternalHttpClient, as: Stub
  alias Alternera.Testing.AuthHostMatcher
  alias Alternera.Testing.AuthProfile
  alias Alternera.Testing.AuthTokenCache

  @url "https://erp.example.test:443/"

  describe "directive/2 and renewable/3" do
    test "keeps the origin and a hash of the value, never the value" do
      directives = AuthRenewal.directive("https://erp.example.test/x?key=secret", "Bearer tok")

      assert %{authorization_renewal: %{url: @url, value_hash: hash}} = directives
      refute hash =~ "tok"
      refute inspect(directives) =~ "secret"
    end

    test "a 401 to the value the step wrote is renewed for" do
      directives = AuthRenewal.directive(@url, "Bearer tok")

      assert {:ok, %{url: @url}, "Bearer tok"} =
               AuthRenewal.renewable(directives, [{"Authorization", "Bearer tok"}], 401)

      assert {:ok, _entry, "Bearer tok"} =
               AuthRenewal.renewable(directives, %{"authorization" => "Bearer tok"}, 401)
    end

    test "another status, another value, or no directive is not" do
      directives = AuthRenewal.directive(@url, "Bearer tok")
      headers = [{"authorization", "Bearer tok"}]

      assert AuthRenewal.renewable(directives, headers, 403) == :none
      assert AuthRenewal.renewable(directives, [{"authorization", "Bearer other"}], 401) == :none
      assert AuthRenewal.renewable(directives, [], 401) == :none
      assert AuthRenewal.renewable(%{}, headers, 401) == :none
      assert AuthRenewal.entry(%{}, headers) == nil
      assert %{url: @url} = AuthRenewal.entry(directives, headers)
    end
  end

  describe "resent/2, not_resent/3 and unrenewable/3" do
    test "report the outcome once, as telemetry" do
      ref = Alternera.TelemetryHelpers.attach([:alternera, :auth, :renewal])
      entry = %{url: @url, value_hash: <<>>}

      ExUnit.CaptureLog.capture_log(fn ->
        AuthRenewal.resent("t-1", entry)
        AuthRenewal.not_resent("t-1", entry, "it could not go; the client gets the 401")
        AuthRenewal.unrenewable("t-1", entry, "its body went on as it arrived")
      end)

      Alternera.TelemetryHelpers.assert_event(ref, [:alternera, :auth, :renewal],
        metadata: %{tenant_id: "t-1", outcome: :renewed}
      )

      Alternera.TelemetryHelpers.assert_event(ref, [:alternera, :auth, :renewal],
        metadata: %{tenant_id: "t-1", outcome: :failed}
      )

      Alternera.TelemetryHelpers.assert_event(ref, [:alternera, :auth, :renewal],
        metadata: %{tenant_id: "t-1", outcome: :unrenewable}
      )
    end
  end

  describe "replace_in_block/2" do
    test "replaces the value and keeps the name's case" do
      block = "Host: a\r\nauthorization: Bearer old\r\nAccept: */*\r\n\r\n"

      assert {:ok, "Host: a\r\nauthorization: Bearer new\r\nAccept: */*\r\n\r\n"} =
               AuthRenewal.replace_in_block(block, "Bearer new")
    end

    test "drops a second Authorization line, as the header writer does" do
      block = "authorization: Bearer old\r\nHost: a\r\nAuthorization: Bearer older\r\n\r\n"

      assert {:ok, "authorization: Bearer new\r\nHost: a\r\n\r\n"} =
               AuthRenewal.replace_in_block(block, "Bearer new")
    end

    test "an obs-fold continuation goes with the line it continues" do
      block = "Authorization: Bearer old\r\n  folded\r\nHost: a\r\n\r\n"

      assert {:ok, "Authorization: Bearer new\r\nHost: a\r\n\r\n"} =
               AuthRenewal.replace_in_block(block, "Bearer new")
    end

    test "a block without the header says so" do
      assert AuthRenewal.replace_in_block("Host: a\r\n\r\n", "Bearer new") == :not_found
    end
  end

  describe "renew/4" do
    setup do
      Stub.install()
      tenant = Alternera.TestHelpers.create_tenant()

      profile =
        AuthProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "ERP",
            host_pattern: "erp.example.test",
            grant_type: :oauth2_client_credentials,
            token_url: "https://idp.example.test/token",
            client_id: "demo",
            client_secret: "s3cret"
          },
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id, authorize?: false)

      AuthHostMatcher.invalidate(tenant.id)

      on_exit(fn ->
        AuthTokenCache.invalidate_profile(profile.id)
        AuthHostMatcher.invalidate(tenant.id)
      end)

      {:ok, tenant_id: tenant.id, profile: profile}
    end

    test "drops the rejected token and writes a fresh one", %{
      tenant_id: tenant_id,
      profile: profile
    } do
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      Stub.stub(fn _req ->
        n = Agent.get_and_update(counter, &{&1 + 1, &1 + 1})
        Stub.json(%{"access_token" => "tok-#{n}", "expires_in" => 3600})
      end)

      {:ok, headers} = AuthTokenCache.authorize([{"Authorization", "x"}], tenant_id, profile, nil)
      assert headers == [{"Authorization", "Bearer tok-1"}]

      entry = %{url: @url, value_hash: :crypto.hash(:sha256, "Bearer tok-1")}

      assert {:ok, [{"Authorization", "Bearer tok-2"}], directive} =
               AuthRenewal.renew(tenant_id, entry, headers, [])

      assert %{authorization_renewal: %{value_hash: new_hash}} = directive
      assert new_hash == :crypto.hash(:sha256, "Bearer tok-2")
    end

    # G6: a 401 to a token the provider has just issued is the upstream's
    # verdict on the request; renewing for each one let a client drive one
    # token request per request.
    test "a token fetched moments ago is not renewed, and nothing is fetched", %{
      tenant_id: tenant_id,
      profile: profile
    } do
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      Stub.stub(fn _req ->
        n = Agent.get_and_update(counter, &{&1 + 1, &1 + 1})
        Stub.json(%{"access_token" => "tok-#{n}", "expires_in" => 3600})
      end)

      # The test build turns the cooldown off; this module is serial.
      previous = Application.get_env(:alternera, AuthTokenCache)
      Application.put_env(:alternera, AuthTokenCache, renew_cooldown_ms: 5_000)
      on_exit(fn -> Application.put_env(:alternera, AuthTokenCache, previous || []) end)

      {:ok, headers} = AuthTokenCache.authorize([{"Authorization", "x"}], tenant_id, profile, nil)
      entry = %{url: @url, value_hash: :crypto.hash(:sha256, "Bearer tok-1")}

      # The test build logs nothing (`config/test.exs`); this module is serial.
      previous_level = Logger.level()
      Logger.configure(level: :warning)
      on_exit(fn -> Logger.configure(level: previous_level) end)

      {results, log} =
        ExUnit.CaptureLog.with_log(fn ->
          for _ <- 1..20, do: AuthRenewal.renew(tenant_id, entry, headers, [])
        end)

      # Twenty refusals, one line: a client cannot fill the log with them,
      # and the door does not say each one again.
      assert length(String.split(log, "not renewing auth profile")) == 2
      refute log =~ "[AuthRenewal]"

      for result <- results do
        assert {:error, message} = result
        assert message =~ "fetched less than 5000 ms ago"
      end

      assert Agent.get(counter, & &1) == 1

      # The cached token stays in use.
      assert {:ok, [{"Authorization", "Bearer tok-1"}]} =
               AuthTokenCache.authorize([{"Authorization", "x"}], tenant_id, profile, nil)
    end

    test "a token endpoint that fails is an error, naming the profile", %{
      tenant_id: tenant_id
    } do
      Stub.stub(fn _req -> {:ok, %{status: 500, headers: [], body: "down"}} end)

      entry = %{url: @url, value_hash: :crypto.hash(:sha256, "Bearer stale")}

      assert {:error, message} =
               AuthRenewal.renew(tenant_id, entry, [{"authorization", "Bearer stale"}], [])

      assert message =~ ~s(auth profile "ERP")
      refute message =~ "s3cret"
    end

    test "a token with a line break is refused, never written into a head", %{
      tenant_id: tenant_id
    } do
      Stub.stub(fn _req ->
        Stub.json(%{"access_token" => "tok\r\nX-Evil: 1", "expires_in" => 3600})
      end)

      entry = %{url: @url, value_hash: :crypto.hash(:sha256, "Bearer stale")}

      {result, _log} =
        ExUnit.CaptureLog.with_log(fn ->
          AuthRenewal.renew(tenant_id, entry, [{"authorization", "Bearer stale"}], [])
        end)

      assert {:error, message} = result
      assert message =~ "line break"
    end

    test "no profile for the URL any more is an error", %{tenant_id: tenant_id} do
      entry = %{url: "https://other.example.test:443/", value_hash: <<>>}

      assert {:error, message} =
               AuthRenewal.renew(tenant_id, entry, [{"authorization", "Bearer x"}], [])

      assert message =~ "no enabled auth profile applies"
    end
  end
end
