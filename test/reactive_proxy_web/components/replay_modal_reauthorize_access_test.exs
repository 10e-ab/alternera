defmodule ReactiveProxyWeb.Components.ReplayModalReauthorizeAccessTest do
  @moduledoc """
  Re-authorizing a replay fetches a token with the stored credentials of the
  tenant's auth profile and sends it in a request whose URL the sender can
  edit, so it needs the tenant admin or test admin role. A `log_viewer` gets
  no control, their replay goes out as recorded, and a send that asks for
  re-authorization anyway is refused. A test admin gets the control, on by
  default when a profile matches.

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
  @denied "You don't have permission to re-authorize a replay. Nothing was sent: " <>
            "send again to replay the request without re-authorizing."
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

  defp open_modal(ctx, user) do
    {:ok, view, _html} =
      live_isolated(build_conn(), HostLive,
        session: %{
          "tenant_id" => ctx.tenant.id,
          "user" => user,
          "exchange_id" => ctx.exchange.id
        }
      )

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
    test "gets no re-authorize control, and the replay is sent without re-authorizing", ctx do
      {viewer, _membership} = member(ctx.tenant, "log_viewer")
      view = open_modal(ctx, viewer)

      assert has_element?(view, "#replay-auth-indicator")
      refute has_element?(view, "#replay-reauthorize")
      refute modal(view).reauthorize

      sent = send_replay(view)

      assert sent.replay_summary != nil
      assert sent.response_error == @not_sent
      refute token_asked_for?(ctx)
    end

    test "is refused a send that asks for re-authorization, and it is logged", ctx do
      {viewer, _membership} = member(ctx.tenant, "log_viewer")
      view = open_modal(ctx, viewer)

      log =
        capture_log(fn ->
          view
          |> with_target("#replay-modal")
          |> render_submit("send_replay", %{"reauthorize" => "true"})
        end)

      refused = modal(view)
      assert refused.replay_summary == nil
      assert refused.response_error == @denied
      refute token_asked_for?(ctx)

      assert log =~ "ReplayModal send_replay refused for user \"#{viewer.id}\""
      assert log =~ ctx.tenant.id

      # The send the form itself makes still goes out, as recorded.
      assert send_replay(view).response_error == @not_sent
      refute token_asked_for?(ctx)
    end

    test "is refused after switching the option on with a change event of their own", ctx do
      {viewer, _membership} = member(ctx.tenant, "log_viewer")
      view = open_modal(ctx, viewer)

      view
      |> with_target("#replay-modal")
      |> render_change("form_changed", %{
        "mode" => "direct",
        "reauthorize" => "true",
        "_target" => ["reauthorize"]
      })

      refute has_element?(view, "#replay-reauthorize")

      log = capture_log(fn -> view |> form("#replay-modal-form") |> render_submit() end)

      assert modal(view).response_error == @denied
      assert log =~ "refused for user \"#{viewer.id}\""
      refute token_asked_for?(ctx)
    end
  end

  describe "a test admin" do
    test "gets the control, on by default, and the replay is re-authorized", ctx do
      {test_admin, _membership} = member(ctx.tenant, "test_admin")
      view = open_modal(ctx, test_admin)

      assert has_element?(view, "#replay-reauthorize[checked]")
      assert modal(view).reauthorize

      sent = send_replay(view)

      # The token was asked for, and the replay stopped there.
      assert sent.response_error =~ "expired"
      assert token_asked_for?(ctx)
    end

    test "who lost the role while the modal was open is refused, and the control goes", ctx do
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

      assert modal(view).response_error == @denied
      assert log =~ "refused for user \"#{test_admin.id}\""
      refute has_element?(view, "#replay-reauthorize")
      refute token_asked_for?(ctx)

      assert send_replay(view).response_error == @not_sent
      refute token_asked_for?(ctx)
    end
  end
end
