defmodule AlterneraProxy.Plugins.RequestAuthorizeTest do
  @moduledoc """
  A Request step with `authorize`: its call carries the token of the auth
  profile for its URL, is recorded with its credentials redacted, keeps the
  token out of the step's own records, and is made once more with a new
  token when the service answers 401.

  async: false — the forward side and the token endpoint are stubbed
  through the application env and a named stub, and the token cache is a
  named process.
  """
  use AlterneraProxy.DataCase, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Plugins.Request
  alias AlterneraProxy.Test.StubInternalHttpClient, as: Stub
  alias AlterneraProxy.Testing.AuthHostMatcher
  alias AlterneraProxy.Testing.AuthProfile
  alias AlterneraProxy.Testing.AuthTokenCache

  defmodule StubCall do
    @moduledoc false
    @behaviour AlterneraProxy.Proxy.ForwardCall

    # Answers each call with the next status the Agent holds (the last one
    # repeats), `{status, location}` for a redirect, or `{:renewed, status}`
    # for an answer the forward side already renewed an Authorize step's
    # token for, telling the test what it was asked.
    @impl true
    def request(call, _opts) do
      [test | _] = Process.get(:"$callers")
      send(test, {:called, call})

      answer =
        Agent.get_and_update(__MODULE__, fn
          [one] -> {one, [one]}
          [next | rest] -> {next, rest}
        end)

      {status, extra_headers, renewal} =
        case answer do
          {:renewed, status} -> {status, [], %{auth_renewal: :renewed}}
          {status, location} -> {status, [{"location", location}], %{}}
          status -> {status, [], %{}}
        end

      {:ok,
       Map.merge(
         %{
           status: status,
           headers: [{"content-type", "application/json"} | extra_headers],
           body: ~s({"PartNo":"P1"}),
           exchange_id: "call-#{status}"
         },
         renewal
       )}
    end
  end

  @user "0192f0c4-0000-7000-8000-000000000001"

  setup do
    previous = Application.get_env(:alternera_proxy, :forward_call)
    Application.put_env(:alternera_proxy, :forward_call, StubCall)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :forward_call, previous),
        else: Application.delete_env(:alternera_proxy, :forward_call)
    end)

    Stub.install()
    {:ok, tokens} = Agent.start_link(fn -> 0 end)

    Stub.stub(fn _req ->
      n = Agent.get_and_update(tokens, &{&1 + 1, &1 + 1})
      Stub.json(%{"access_token" => "tok-#{n}", "expires_in" => 3600})
    end)

    tenant = AlterneraProxy.TestHelpers.create_tenant()

    profile =
      AuthProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "ERP",
          host_pattern: "erp.example.test",
          grant_type: :oauth2_client_credentials,
          token_url: "https://erp.example.test/token",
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

  defp answers(statuses) do
    start_supervised!(%{
      id: StubCall,
      start: {Agent, :start_link, [fn -> statuses end, [name: StubCall]]}
    })
  end

  defp pipeline(tenant_id, url, extra \\ %{}) do
    step = %{
      "id" => "item",
      "plugin" => "request",
      "settings" =>
        Map.merge(
          %{
            "method" => "GET",
            "url" => url,
            "proxy_user_id" => @user,
            "authorize" => true,
            "targets" => []
          },
          extra
        )
    }

    %{id: "P", name: "P", tenant_id: tenant_id, priority: 100}
    |> Map.merge(
      Runner.prepare(%{flow: [step, %{"id" => "next", "plugin" => "continue"}]}, %{
        tenant_id: tenant_id,
        pipeline_id: "P",
        pipeline_name: "P"
      })
    )
  end

  defp request(tenant_id),
    do: %{
      id: "exch-1",
      method: "GET",
      host: "api.test",
      url: "http://api.test/parts/P1",
      path: "/parts/P1",
      headers: %{},
      tenant_id: tenant_id
    }

  defp authorization(call),
    do:
      Enum.find_value(call.headers, fn {k, v} ->
        if String.downcase(k) == "authorization", do: v
      end)

  test "authorize is true or false" do
    assert {:error, ["Request: authorize is true or false"]} =
             Request.init(%{
               "method" => "GET",
               "url" => "https://erp.example.test/x",
               "proxy_user_id" => @user,
               "authorize" => "yes"
             })
  end

  test "the call carries the profile's token and asks for its credentials redacted", %{
    tenant_id: tenant_id
  } do
    answers([200])
    p = pipeline(tenant_id, "https://erp.example.test/PartCatalogSet")

    {_request, applied, true} = Runner.cascade_step(p, request(tenant_id))

    assert_received {:called, call}
    assert authorization(call) == "Bearer tok-1"
    assert call.redact_credentials == true
    assert [%{id: "item", outcome: :applied} | _] = applied.step_outcomes
  end

  test "a 401 gets one more call with a new token", %{tenant_id: tenant_id} do
    answers([401, 200])
    p = pipeline(tenant_id, "https://erp.example.test/PartCatalogSet")

    {_request, applied, true} = Runner.cascade_step(p, request(tenant_id))

    assert_received {:called, first}
    assert_received {:called, second}
    assert authorization(first) == "Bearer tok-1"
    assert authorization(second) == "Bearer tok-2"
    assert [%{id: "item", outcome: :applied} | _] = applied.step_outcomes
  end

  test "a second 401 fails the step with http_status", %{tenant_id: tenant_id} do
    answers([401])
    p = pipeline(tenant_id, "https://erp.example.test/PartCatalogSet")

    {_request, applied, _continue?} =
      with_log(fn -> Runner.cascade_step(p, request(tenant_id)) end) |> elem(0)

    assert_received {:called, _first}
    assert_received {:called, _second}
    refute_received {:called, _third}

    assert [%{id: "item", outcome: :failed, error_type: "http_status"} | _] =
             applied.step_outcomes
  end

  test "a 401 the forward side already renewed for is not renewed again", %{
    tenant_id: tenant_id
  } do
    answers([{:renewed, 401}])
    p = pipeline(tenant_id, "https://erp.example.test/PartCatalogSet")

    {_request, applied, _continue?} =
      with_log(fn -> Runner.cascade_step(p, request(tenant_id)) end) |> elem(0)

    assert_received {:called, _first}
    refute_received {:called, _second}

    assert [%{id: "item", outcome: :failed, error_type: "http_status"} | _] =
             applied.step_outcomes
  end

  describe "the token fetch is outbound time" do
    @fetch_ms 20
    @fetch_us @fetch_ms * 1000

    defp slow_tokens(answer) do
      {:ok, fetches} = Agent.start_link(fn -> 0 end)

      Stub.stub(fn _req ->
        Process.sleep(@fetch_ms)
        answer.(Agent.get_and_update(fetches, &{&1 + 1, &1 + 1}))
      end)
    end

    defp token(n), do: Stub.json(%{"access_token" => "tok-#{n}", "expires_in" => 3600})

    defp refused, do: {:ok, %{status: 401, headers: [], body: ~s({"error":"invalid_client"})}}

    defp outbound_us(tenant_id) do
      p = pipeline(tenant_id, "https://erp.example.test/PartCatalogSet")

      {{_request, applied, _continue?}, _log} =
        with_log(fn -> Runner.cascade_step(p, request(tenant_id)) end)

      [%{id: "item", summary: %{outbound_us: outbound_us}} | _] = applied.step_outcomes
      outbound_us
    end

    test "a fetched token counts, a cached one does not", %{tenant_id: tenant_id} do
      answers([200])
      slow_tokens(&token/1)

      assert outbound_us(tenant_id) >= @fetch_us
      assert outbound_us(tenant_id) < @fetch_us
    end

    test "a failed fetch counts", %{tenant_id: tenant_id} do
      answers([200])
      slow_tokens(fn _n -> refused() end)

      assert outbound_us(tenant_id) >= @fetch_us
    end

    test "a renewal's fetch counts", %{tenant_id: tenant_id} do
      answers([401, 200])
      slow_tokens(&token/1)

      assert outbound_us(tenant_id) >= 2 * @fetch_us
    end

    test "a renewal's failed fetch counts", %{tenant_id: tenant_id} do
      answers([401])

      slow_tokens(fn
        1 -> token(1)
        _renewal -> refused()
      end)

      assert outbound_us(tenant_id) >= 2 * @fetch_us
    end
  end

  test "a URL no profile applies to fails auth_failed and sends nothing", %{tenant_id: tenant_id} do
    answers([200])
    p = pipeline(tenant_id, "https://other.example.test/x")

    {_request, applied, _continue?} =
      with_log(fn -> Runner.cascade_step(p, request(tenant_id)) end) |> elem(0)

    refute_received {:called, _}

    assert [%{id: "item", outcome: :failed, error_type: "auth_failed"} | _] =
             applied.step_outcomes
  end

  describe "on the proxy's own token request" do
    # The exchange is the token fetch for `profile` (`auth_info.token_fetch`,
    # `Proxy.InternalAuth`): the fetch is in flight, so a call that needs its
    # token would wait for it while it waited for this pipeline.
    defp token_fetch_request(tenant_id, fetch),
      do: Map.put(request(tenant_id), :auth_info, %{method: "internal", token_fetch: fetch})

    test "a call that needs the profile being fetched fails at once and fetches nothing", %{
      tenant_id: tenant_id,
      profile: profile
    } do
      answers([200])
      Stub.stub(fn _req -> flunk("no token is fetched") end)
      p = pipeline(tenant_id, "https://erp.example.test/PartCatalogSet")
      fetch = %{profile_id: profile.id, environment_id: nil}

      {_request, applied, _continue?} =
        with_log(fn -> Runner.cascade_step(p, token_fetch_request(tenant_id, fetch)) end)
        |> elem(0)

      refute_received {:called, _}

      assert [%{id: "item", outcome: :failed, error_type: "auth_failed", error: error} | _] =
               applied.step_outcomes

      assert error =~ ~s(the exchange is auth profile "ERP"'s own token request)
    end

    test "the fetch of another environment's token is not this call's, which goes ahead", %{
      tenant_id: tenant_id,
      profile: profile
    } do
      answers([200])
      p = pipeline(tenant_id, "https://erp.example.test/PartCatalogSet")
      fetch = %{profile_id: profile.id, environment_id: Uniq.UUID.uuid7()}

      {_request, _applied, true} =
        Runner.cascade_step(p, token_fetch_request(tenant_id, fetch))

      assert_received {:called, call}
      assert authorization(call) == "Bearer tok-1"
    end

    test "another profile's fetch is not this call's either", %{tenant_id: tenant_id} do
      answers([200])
      p = pipeline(tenant_id, "https://erp.example.test/PartCatalogSet")
      fetch = %{profile_id: Uniq.UUID.uuid7(), environment_id: nil}

      {_request, _applied, true} =
        Runner.cascade_step(p, token_fetch_request(tenant_id, fetch))

      assert_received {:called, call}
      assert authorization(call) == "Bearer tok-1"
    end
  end

  test "without authorize no token is added", %{tenant_id: tenant_id} do
    answers([200])
    p = pipeline(tenant_id, "https://erp.example.test/PartCatalogSet", %{"authorize" => false})

    {_request, _applied, true} = Runner.cascade_step(p, request(tenant_id))

    assert_received {:called, call}
    assert authorization(call) == nil
    refute Map.get(call, :redact_credentials)
  end

  test "the renewed call gets the step's retry policy of its own", %{tenant_id: tenant_id} do
    answers([401, 503, 200])

    p =
      pipeline(tenant_id, "https://erp.example.test/PartCatalogSet", %{
        "retry" => %{"max_attempts" => 2, "on" => ["5xx"]}
      })

    {_request, applied, true} = Runner.cascade_step(p, request(tenant_id))

    assert_received {:called, first}
    assert_received {:called, second}
    assert_received {:called, third}
    assert authorization(first) == "Bearer tok-1"
    assert authorization(second) == "Bearer tok-2"
    assert authorization(third) == "Bearer tok-2"
    assert [%{id: "item", outcome: :applied} | _] = applied.step_outcomes
  end

  test "without the auth_profiles feature it says so and sends nothing", %{tenant_id: tenant_id} do
    answers([200])
    Licensing.put_test_override(:features, %{auth_profiles: false})
    on_exit(fn -> Licensing.delete_test_override(:features) end)

    p = pipeline(tenant_id, "https://erp.example.test/PartCatalogSet")

    {_request, applied, _continue?} =
      with_log(fn -> Runner.cascade_step(p, request(tenant_id)) end) |> elem(0)

    refute_received {:called, _}

    assert [%{id: "item", outcome: :failed, error_type: "auth_failed"} = outcome | _] =
             applied.step_outcomes

    assert outcome.error =~ "not licensed"
  end

  describe "AuthTokenCache.authorize/5 with renew" do
    test "drops the cached token only while it is the rejected one", %{
      tenant_id: tenant_id,
      profile: profile
    } do
      assert {:ok, %{"Authorization" => "Bearer tok-1"}} =
               AuthTokenCache.authorize(%{}, tenant_id, profile, nil)

      # Another call renewed already: the rejected token is not the cached one.
      assert {:ok, %{"Authorization" => "Bearer tok-1"}} =
               AuthTokenCache.authorize(%{}, tenant_id, profile, nil, renew: "Bearer tok-0")

      assert {:ok, %{"Authorization" => "Bearer tok-2"}} =
               AuthTokenCache.authorize(%{}, tenant_id, profile, nil, renew: "Bearer tok-1")
    end
  end

  test "a redirect to another origin is not followed, so the token stays home", %{
    tenant_id: tenant_id
  } do
    answers([{302, "https://elsewhere.example.test/steal"}])

    p =
      pipeline(tenant_id, "https://erp.example.test/PartCatalogSet", %{
        "follow_redirects" => true
      })

    {_request, applied, _continue?} =
      with_log(fn -> Runner.cascade_step(p, request(tenant_id)) end) |> elem(0)

    assert_received {:called, first}
    assert first.url =~ "erp.example.test"
    refute_received {:called, _}

    assert [%{id: "item", outcome: :failed, error_type: "http_status"} | _] =
             applied.step_outcomes
  end
end
