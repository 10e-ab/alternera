defmodule ReactiveProxyWeb.Components.ReplayModalAccessTest do
  @moduledoc """
  Replaying an exchange takes the tenant admin or test admin role: a replay
  sends recorded credentials, runs the tenant's pipelines, mocks and spies,
  and can create or delete tests with the `REACTIVE-PROXY-TEST-*` headers.
  A `log_viewer` is refused when the modal opens and on any send they push
  anyway. A test admin gets the form, with re-authorization on by default
  when a profile matches, and a recorded control header starts unchecked.

  Nothing here leaves the machine. The profile holds a static token that has
  expired, so a replay that re-authorizes stops at the token with "expired".
  One that does not re-authorize reaches `ReplayExecutor` in direct mode,
  which refuses the documentation address the exchange was recorded for
  before it dials anything.
  """

  # async: false — the module-level Logger override below is process-global.
  use ReactiveProxyWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Accounts.UserTenantMembership
  alias ReactiveProxy.Testing.AuthProfile
  alias ReactiveProxy.Testing.AuthTokenCache

  # TEST-NET-1 (RFC 5737): a direct replay to it is refused without a lookup.
  @host "192.0.2.10"
  @not_sent "Destination not permitted"
  @denied "You don't have permission to replay a request"
  @async_timeout 5_000

  defmodule HostLive do
    @moduledoc false
    use ReactiveProxyWeb, :live_view

    @impl true
    def mount(
          _params,
          %{"tenant_id" => tenant_id, "user" => user, "exchange_id" => exchange_id},
          socket
        ) do
      {:ok, assign(socket, tenant_id: tenant_id, user: user, exchange_id: exchange_id)}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <.live_component
        module={ReactiveProxyWeb.Components.ReplayModal}
        id="replay-modal"
        open_exchange={@exchange_id}
        tenant_id={@tenant_id}
        current_user={@user}
      />
      """
    end
  end

  setup do
    # The test env runs at `level: :none`.
    Logger.put_module_level(ReactiveProxyWeb.TestWriteAccess, :warning)
    on_exit(fn -> Logger.delete_module_level(ReactiveProxyWeb.TestWriteAccess) end)

    tenant = create_tenant()

    profile =
      AuthProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Profile #{System.unique_integer([:positive])}",
          host_pattern: @host,
          # the exchange below is recorded over plain http
          allow_http: true,
          grant_type: :static_token,
          static_token: "expired-tok",
          static_token_expires_at: DateTime.add(DateTime.utc_now(), -60, :second)
        },
        tenant: tenant.id
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    exchange =
      ReactiveProxy.Proxy.HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "http://#{@host}/orders/7",
        status_code: 200,
        request_headers: %{"host" => @host, "authorization" => "Bearer recorded"},
        response_headers: %{"content-type" => "application/json"},
        response_time_us: 50_000,
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, tenant: tenant, profile: profile, exchange: exchange}
  end

  defp member(tenant, role) do
    user = create_user(%{name: "Replay #{role}"})
    membership = create_membership(user, tenant, role)
    {user, membership}
  end

  defp mount(ctx, user) do
    {:ok, view, _html} =
      live_isolated(build_conn(), HostLive,
        session: %{
          "tenant_id" => ctx.tenant.id,
          "user" => user,
          "exchange_id" => ctx.exchange.id
        }
      )

    view
  end

  defp open_modal(ctx, user) do
    view = mount(ctx, user)

    # Direct mode, through the form as it is drawn: a control that is there
    # and checked rides along, one that is not drawn does not.
    view |> form("#replay-modal-form", %{"mode" => "direct"}) |> render_change()
    view
  end

  defp modal(view) do
    {cid_to_component, _id_to_cid, _uuids} = :sys.get_state(view.pid).components

    Enum.find_value(cid_to_component, fn
      {_cid, {_module, "replay-modal", assigns, _private, _prints}} -> assigns
      _other -> nil
    end)
  end

  # Presses Send on the form as it is drawn and waits for the answer.
  defp send_replay(view) do
    view |> form("#replay-modal-form") |> render_submit()
    render_async(view, @async_timeout)
    modal(view)
  end

  # Whether a token was asked for: a failed fetch is remembered.
  defp token_asked_for?(ctx),
    do: AuthTokenCache.status(ctx.tenant.id, ctx.profile.id, nil).last_result != nil

  describe "a log viewer" do
    test "is refused when the modal opens, and it is logged", ctx do
      {viewer, _membership} = member(ctx.tenant, "log_viewer")

      {view, log} = with_log(fn -> mount(ctx, viewer) end)

      refute has_element?(view, "#replay-modal-form")
      assert modal(view).load_error == @denied
      assert modal(view).exchange_record == nil
      assert log =~ "ReplayModal replay refused for user \"#{viewer.id}\""
      assert log =~ ctx.tenant.id
    end

    test "is refused a send pushed without the form, and it is logged", ctx do
      {viewer, _membership} = member(ctx.tenant, "log_viewer")
      view = mount(ctx, viewer)

      log =
        capture_log(fn ->
          view
          |> with_target("#replay-modal")
          |> render_submit("send_replay", %{"mode" => "direct"})
        end)

      refused = modal(view)
      assert refused.replay_summary == nil
      assert refused.load_error == @denied
      refute token_asked_for?(ctx)
      assert log =~ "ReplayModal replay refused for user \"#{viewer.id}\""
    end
  end

  describe "a test admin" do
    test "gets header-name suggestions, the test-id header among them", ctx do
      {test_admin, _membership} = member(ctx.tenant, "test_admin")
      view = open_modal(ctx, test_admin)

      assert has_element?(
               view,
               "#replay-modal-header-names option[value='reactive-proxy-test-id']"
             )

      assert has_element?(view, "input[name^='headers['][list='replay-modal-header-names']")
      refute has_element?(view, "input[name^='params['][list]")
    end

    test "gets the form and the re-authorize control, on by default", ctx do
      {test_admin, _membership} = member(ctx.tenant, "test_admin")
      view = open_modal(ctx, test_admin)

      assert has_element?(view, "#replay-reauthorize[checked]")
      assert modal(view).reauthorize

      sent = send_replay(view)

      # The token was asked for, and the replay stopped there.
      assert sent.response_error =~ "expired"
      assert token_asked_for?(ctx)
    end

    test "sends as recorded once re-authorization is switched off", ctx do
      {test_admin, _membership} = member(ctx.tenant, "test_admin")
      view = open_modal(ctx, test_admin)

      view
      |> with_target("#replay-modal")
      |> render_change("form_changed", %{
        "mode" => "direct",
        "reauthorize" => "false",
        "_target" => ["reauthorize"]
      })

      refute has_element?(view, "#replay-reauthorize[checked]")

      sent = send_replay(view)

      assert sent.replay_summary != nil
      assert sent.response_error == @not_sent
      refute token_asked_for?(ctx)
    end

    test "who lost the role while the modal was open is refused, and the form goes", ctx do
      {test_admin, membership} = member(ctx.tenant, "test_admin")
      view = open_modal(ctx, test_admin)
      assert has_element?(view, "#replay-reauthorize[checked]")

      membership
      |> Ash.Changeset.for_update(:update, %{role: "log_viewer"})
      |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      assert UserTenantMembership
             |> Ash.get!(membership.id, authorize?: false, tenant: ctx.tenant.id)
             |> Map.fetch!(:role)
             |> to_string() == "log_viewer"

      log = capture_log(fn -> view |> form("#replay-modal-form") |> render_submit() end)

      refused = modal(view)
      assert refused.load_error == @denied
      assert refused.replay_summary == nil
      assert log =~ "refused for user \"#{test_admin.id}\""
      refute has_element?(view, "#replay-modal-form")
      refute token_asked_for?(ctx)

      # Nothing of the exchange is kept once the form goes.
      assert refused.exchange_record == nil
      assert refused.headers == []
      assert refused.url == ""
    end

    test "gets recorded control headers unchecked and the test id checked", ctx do
      {test_admin, _membership} = member(ctx.tenant, "test_admin")

      exchange =
        ReactiveProxy.Proxy.HttpExchange
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          method: "GET",
          url: "http://#{@host}/orders/8",
          status_code: 200,
          request_headers: %{
            "REACTIVE-PROXY-TEST-ID" => "cart-42",
            "REACTIVE-PROXY-TEST-CREATE" => "true",
            "REACTIVE-PROXY-TEST-UPDATE" => "true",
            "REACTIVE-PROXY-TEST-DELETE" => "true",
            "REACTIVE-PROXY-SCENARIO-EXECUTION-ID" => "scenario-1",
            "REACTIVE-PROXY-REQUEST-TEST-ID" => "probe-1"
          },
          response_headers: %{},
          response_time_us: 50_000,
          client_ip: "127.0.0.1",
          requested_at: DateTime.utc_now()
        })
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      view = mount(%{ctx | exchange: exchange}, test_admin)

      enabled = Map.new(modal(view).headers, &{&1.key, &1.enabled})

      assert enabled == %{
               "REACTIVE-PROXY-TEST-ID" => true,
               "REACTIVE-PROXY-TEST-CREATE" => false,
               "REACTIVE-PROXY-TEST-UPDATE" => false,
               "REACTIVE-PROXY-TEST-DELETE" => false,
               "REACTIVE-PROXY-SCENARIO-EXECUTION-ID" => false,
               "REACTIVE-PROXY-REQUEST-TEST-ID" => true
             }
    end
  end
end
