defmodule AlterneraWeb.Components.ReplayModalSimulatorOffTest do
  @moduledoc """
  Replay with the tenant's Simulator off, or a feature it needs: nothing of
  it is drawn or done, for events that are pushed without a control too, and
  what was on when the dialog opened is asked again.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import AlterneraWeb.ReplaySimulatorHost, except: [render: 1]
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest, except: [open: 2]

  alias Alternera.MaskingFixtures
  alias Alternera.SystemActor
  alias Alternera.Testing.SavedRequest
  alias AlterneraWeb.Components.ReplayModal
  alias AlterneraWeb.Components.ReplayPrepared
  alias AlterneraWeb.Components.ReplaySaved

  setup do
    for module <- [ReplayModal, ReplayPrepared, ReplaySaved],
        do: raise_module_level(module, :warning)

    :ok
  end

  defp ctx(tenant), do: %{tenant: tenant, user: MaskingFixtures.member(tenant, "tenant_admin")}

  defp opened(ctx, attrs \\ %{}),
    do: ctx |> host() |> open(%{"open_exchange" => exchange(ctx.tenant, attrs).id})

  defp saved(tenant), do: Ash.read!(SavedRequest, actor: SystemActor.new(), tenant: tenant.id)

  test "off, the dialog is as it was, on the recorded request" do
    view =
      Alternera.TestHelpers.create_tenant()
      |> ctx()
      |> opened(%{
        request_headers: %{"X-Key" => "[REDACTED]"},
        original_request: %{"method" => "PUT", "url" => "http://192.0.2.1/own", "headers" => %{}}
      })

    assert %{method: "POST", url: "http://192.0.2.10/orders?page=2", preview: nil} = modal(view)
    assert has_element?(view, "#replay-modal-send-placeholder")

    for id <- ~w(mode prepare preview redacted save swap preview-pill),
        do: refute(has_element?(view, "#replay-modal-#{id}"))
  end

  test "off, its events do nothing" do
    tenant = Alternera.TestHelpers.create_tenant()
    view = tenant |> ctx() |> opened()

    log =
      capture_log(fn ->
        forge(view, "set_request_mode", %{"mode" => "prepared"})
        forge(view, "open_save_request")
        forge(view, "save_request", %{"saved_request" => %{"name" => "Forged"}})
        forge(view, "save_changes")
        forge(view, "show_request")
        forge(view, "refresh_preview")
      end)

    assert log =~ "Ignoring Prepared by a pipeline"
    assert log =~ "Refused to save a request"
    assert %{request_mode: :as_recorded, save_form: nil, saved: nil, preview: nil} = modal(view)
    assert saved(tenant) == []
  end

  test "turned off while open: a prepared request is not sent unprepared" do
    tenant = simulating_tenant()
    view = tenant |> ctx() |> opened()
    view |> prepare_by(private_pipeline(tenant, [])) |> previewed()
    switch(tenant, :simulator, false)
    capture_log(fn -> forge(view, "send_replay") end)

    assert modal(view).response_error =~ "simulator is turned off"
    refute modal(view).sending
    assert modal(view).preview == nil
    assert has_element?(view, "#replay-modal-mode-reason", "simulator is turned off")
    refute has_element?(view, "#replay-modal-prepare")

    # Nor by a second send, after the first was refused.
    capture_log(fn -> forge(view, "send_replay") end)
    assert %{request_mode: :prepared, sending: false, response: nil} = modal(view)
    assert modal(view).response_error =~ "simulator is turned off"

    view |> element("#replay-modal-mode-as_recorded") |> render_click()
    assert modal(view).request_mode == :as_recorded
    refute has_element?(view, "#replay-modal-mode")
  end

  test "turned off, a dialog that was to prepare forgets it when closed" do
    tenant = simulating_tenant()
    view = tenant |> ctx() |> opened()
    view |> prepare_by(private_pipeline(tenant, [])) |> previewed()
    switch(tenant, :simulator, false)
    forge(view, "close_replay")

    assert %{open: false, request_mode: :as_recorded, preview: nil} = modal(view)
  end

  test "a saved request does not open, and one open is not sent" do
    tenant = simulating_tenant()
    request = saved_request(tenant)
    view = tenant |> ctx() |> host() |> open(%{"open_saved" => request.id})
    assert has_element?(view, "#replay-modal-form")
    switch(tenant, :simulator, false)

    capture_log(fn ->
      forge(view, "send_replay")
      assert modal(view).response_error =~ "simulator is turned off"
      refute modal(view).sending

      open(view, %{"open_saved" => request.id})
      assert modal(view).load_error =~ "simulator is turned off"
    end)

    assert [_kept] = saved(tenant)
  end

  test "without Pipelines there is no choice of how, and the rest stays" do
    tenant = simulating_tenant() |> switch(:pipelines, false)
    view = tenant |> ctx() |> opened()

    refute has_element?(view, "#replay-modal-mode")
    assert has_element?(view, "#replay-modal-preview")
    assert has_element?(view, "#replay-modal-save")

    capture_log(fn -> forge(view, "set_request_mode", %{"mode" => "prepared"}) end)
    assert modal(view).request_mode == :as_recorded
  end

  test "without Pipelines a saved request that is prepared is not sent as recorded" do
    tenant = simulating_tenant()
    pipeline = private_pipeline(tenant, [])
    request = saved_request(tenant, %{mode: :prepared, pipeline_id: pipeline.id})
    switch(tenant, :pipelines, false)
    view = tenant |> ctx() |> host() |> open(%{"open_saved" => request.id})

    assert %{request_mode: :prepared, preview_running: false} = modal(view)
    assert has_element?(view, "#replay-modal-preview-refused", "Pipelines are turned off")
    assert has_element?(view, "#replay-modal-mode-prepared[aria-checked=true][disabled]")
    assert has_element?(view, "#replay-modal-mode-reason", "Pipelines are turned off")
    refute has_element?(view, "#replay-modal-prepare")

    capture_log(fn ->
      for _send <- 1..2 do
        view |> form("#replay-modal-form") |> render_submit()
        assert modal(view).response_error =~ "Pipelines are turned off"
        refute modal(view).sending
      end
    end)

    view |> change(%{"body" => "edited"}, ["body"])
    view |> element("#replay-modal-save", "Save changes") |> render_click()
    pipeline_id = pipeline.id
    assert [%{mode: :prepared, pipeline_id: ^pipeline_id} = kept] = saved(tenant)
    assert {:ok, %{body: "edited"}} = SavedRequest.content(kept)

    view |> element("#replay-modal-mode-as_recorded") |> render_click()
    assert %{request_mode: :as_recorded, preview: %{status: :ok}} = modal(view)
    refute has_element?(view, "#replay-modal-mode")
  end

  test "Pipelines turned off while open, and on again" do
    tenant = simulating_tenant()
    pipeline = private_pipeline(tenant, [set_header("X-Order", "fresh")])
    view = tenant |> ctx() |> opened()
    view |> prepare_by(pipeline) |> previewed()
    switch(tenant, :pipelines, false)

    capture_log(fn -> forge(view, "send_replay") end)
    assert %{request_mode: :prepared, sending: false, preview: %{status: :refused}} = modal(view)
    assert modal(view).response_error =~ "Pipelines are turned off"
    assert modal(view).prepare_pipeline_id == pipeline.id

    switch(tenant, :pipelines, true)
    view |> forge("show_request") |> previewed()
    assert modal(view).preview.status == :ok
    assert has_element?(view, "#replay-modal-preview-headers", "fresh")
    assert has_element?(view, "#replay-modal-prepare")
  end

  test "without Tests nothing can be saved" do
    tenant = simulating_tenant() |> switch(:tests, false)
    view = tenant |> ctx() |> opened()

    refute has_element?(view, "#replay-modal-save")
    assert has_element?(view, "#replay-modal-mode")

    capture_log(fn ->
      forge(view, "save_request", %{"saved_request" => %{"name" => "Forged"}})
    end)

    assert saved(tenant) == []
  end
end
