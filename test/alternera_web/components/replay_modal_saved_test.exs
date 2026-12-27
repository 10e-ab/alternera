defmodule AlterneraWeb.Components.ReplayModalSavedTest do
  @moduledoc """
  Save request in the Replay dialog, and a saved request opened again: what
  is kept, renamed and updated, and what a viewer who may not see masked
  values may not save.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.ReverseProxyTestHelpers, only: [start_upstream!: 1, upstream_requests: 1]
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import AlterneraWeb.ReplaySimulatorHost, except: [render: 1]
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest, except: [open: 2]

  alias Alternera.MaskingFixtures
  alias Alternera.SettingsCache
  alias Alternera.SystemActor
  alias Alternera.Testing.SavedRequest
  alias AlterneraWeb.Components.ReplayModal
  alias AlterneraWeb.Components.ReplayPrepared
  alias AlterneraWeb.Components.ReplaySaved

  @secret "Bearer saved-sekrit"

  setup do
    for module <- [ReplayModal, ReplayPrepared, ReplaySaved],
        do: raise_module_level(module, :warning)

    tenant = simulating_tenant(%{mask_headers: ["authorization"]})
    {:ok, tenant: tenant, user: MaskingFixtures.member(tenant, "tenant_admin")}
  end

  defp opened(ctx, attrs \\ %{}),
    do: ctx |> host() |> open(%{"open_exchange" => exchange(ctx.tenant, attrs).id})

  defp save_as(view, name) do
    view |> form("#replay-modal-save-form", saved_request: %{name: name}) |> render_submit()
    view
  end

  defp stored(tenant) do
    {:ok, saved} = Ash.read(SavedRequest, actor: SystemActor.new(), tenant: tenant.id)

    for request <- saved do
      {:ok, content} = SavedRequest.content(request)
      {request, content}
    end
  end

  test "Save request asks for a name and keeps the form as it is", ctx do
    exchange = exchange(ctx.tenant)
    view = ctx |> host() |> open(%{"open_exchange" => exchange.id})
    view |> change(%{"body" => "edited", "mode" => "direct"}, ["body"])

    refute has_element?(view, "#replay-modal-save-form")
    view |> element("#replay-modal-save", "Save request") |> render_click()
    save_as(view, "My order")

    refute has_element?(view, "#replay-modal-save-form")
    assert has_element?(view, "#replay-modal-saved-name", "My order")
    assert has_element?(view, "#replay-modal-save", "Save changes")

    assert [{saved, content}] = stored(ctx.tenant)
    assert %{name: "My order", method: "POST", send_mode: :direct, mode: :as_recorded} = saved
    assert saved.source_exchange_id == exchange.id
    assert content.url == "http://192.0.2.10/orders?page=2"
    assert content.body == "edited"
    assert %{name: "X-Order", value: "recorded", enabled: true} in content.headers
  end

  test "Save changes updates it, and Rename renames it", ctx do
    saved = saved_request(ctx.tenant, %{name: "Before"})
    view = ctx |> host() |> open(%{"open_saved" => saved.id})
    view |> change(%{"body" => "changed"}, ["body"])
    view |> element("#replay-modal-save") |> render_click()
    assert [{%{name: "Before"}, %{body: "changed"}}] = stored(ctx.tenant)

    view |> element("#replay-modal-rename") |> render_click()
    save_as(view, "After")
    assert has_element?(view, "#replay-modal-saved-name", "After")
    assert [{%{name: "After"}, _content}] = stored(ctx.tenant)
  end

  test "a name that is taken is said, and the form stays", ctx do
    saved_request(ctx.tenant, %{name: "Taken"})
    view = opened(ctx, %{request_headers: %{"X-Order" => "not-in-the-log"}})
    view |> element("#replay-modal-save") |> render_click()
    log = capture_log(fn -> save_as(view, "Taken") end)

    assert has_element?(view, "#replay-modal-save-error", "already used by another saved request")
    assert has_element?(view, "#replay-modal-save-form")
    assert log =~ "Failed to create a saved request"
    refute log =~ "not-in-the-log"
  end

  test "a body that was recorded in part is not saved", ctx do
    view = opened(ctx, %{request_is_truncated: true})

    capture_log(fn ->
      view
      |> element("#replay-modal-save")
      |> render_click()
      |> then(fn _ -> save_as(view, "Cut") end)
    end)

    assert has_element?(view, "#replay-modal-save-error", "Only the first part")
    assert stored(ctx.tenant) == []
  end

  test "a body that was not recorded is not saved as an empty one", ctx do
    view =
      opened(ctx, %{
        request_storage_type: nil,
        request_text_body: nil,
        request_headers: %{"Content-Length" => "12"}
      })

    capture_log(fn ->
      view
      |> element("#replay-modal-save")
      |> render_click()
      |> then(fn _ -> save_as(view, "No body") end)
    end)

    assert has_element?(view, "#replay-modal-save-error", "body was not recorded")
    assert stored(ctx.tenant) == []
  end

  test "Cancel closes the name's form, not the request's", ctx do
    view = opened(ctx)
    view |> element("#replay-modal-save") |> render_click()
    view |> element("#replay-modal-save-form-cancel") |> render_click()

    refute has_element?(view, "#replay-modal-save-form")
    assert has_element?(view, "#replay-modal-form")
  end

  test "a saved request opens with all it holds, and is sent again", ctx do
    upstream = start_upstream!(body: "ok")
    pipeline = private_pipeline(ctx.tenant, [set_header("X-Order", "fresh")])

    saved =
      saved_request(ctx.tenant, %{
        name: "Again",
        mode: :prepared,
        pipeline_id: pipeline.id,
        send_mode: :direct,
        record_exchange: false,
        content: %{
          url: "http://127.0.0.1:#{upstream.port}/again?a=1",
          headers: [
            %{name: "X-Order", value: "saved", enabled: true},
            %{name: "X-Off", value: "off", enabled: false}
          ],
          body: "body"
        }
      })

    view = ctx |> host() |> open(%{"open_saved" => saved.id}) |> previewed()

    assert %{request_mode: :prepared, mode: "direct", record_exchange: false, body: "body"} =
             modal(view)

    assert [%{enabled: true}, %{key: "X-Off", enabled: false}] = modal(view).headers

    assert has_element?(
             view,
             "#replay-modal-prepare-select option[value='#{pipeline.id}'][selected]"
           )

    for _send <- 1..2 do
      view |> form("#replay-modal-form") |> render_submit()
      sent(view)
      assert modal(view).response.status == 200
    end

    assert [one, two] = upstream_requests(upstream)
    assert inspect(one) =~ ~r/x-order: fresh/i
    assert inspect(two) =~ ~r/x-order: fresh/i
    refute inspect(one) =~ ~r/x-off/i
  end

  test "one whose pipeline was deleted says so, and is not sent until one is chosen", ctx do
    pipeline = private_pipeline(ctx.tenant, [])
    saved = saved_request(ctx.tenant, %{mode: :prepared, pipeline_id: pipeline.id})
    Ash.destroy!(pipeline, actor: SystemActor.new(), tenant: ctx.tenant.id)
    view = ctx |> host() |> open(%{"open_saved" => saved.id})

    assert has_element?(view, "#replay-modal-prepare-gone")

    capture_log(fn -> view |> form("#replay-modal-form") |> render_submit() end)
    assert modal(view).response_error == "Choose a pipeline first."
    refute modal(view).sending

    other = private_pipeline(ctx.tenant, [], %{name: "Other"})
    view |> forge("refresh_preview")
    view |> change(%{"prepare_pipeline" => other.id}, ["prepare_pipeline"]) |> previewed()
    refute has_element?(view, "#replay-modal-prepare-gone")
    assert modal(view).preview.status == :ok
  end

  test "one that is gone, or another tenant's, does not open", ctx do
    other = saved_request(simulating_tenant())

    for id <- [Ecto.UUID.generate(), other.id] do
      view = host(ctx)
      log = capture_log(fn -> open(view, %{"open_saved" => id}) end)
      assert log =~ "not readable"
      assert modal(view).load_error =~ "could not be read"
      refute has_element?(view, "#replay-modal-form")
    end
  end

  describe "a viewer who may not see masked values" do
    setup ctx do
      user = MaskingFixtures.member(ctx.tenant, "developer")

      saved =
        saved_request(ctx.tenant, %{
          content: %{
            url: "http://192.0.2.10/orders",
            headers: [%{name: "Authorization", value: @secret, enabled: true}],
            body: nil
          }
        })

      {:ok, user: user, saved: saved}
    end

    defp try_save(view) do
      log = capture_log(fn -> view |> element("#replay-modal-save") |> render_click() end)
      refute log =~ @secret
      view
    end

    test "sees them masked, and saves for the same host", ctx do
      view = ctx |> host() |> open(%{"open_saved" => ctx.saved.id})
      refute render(view) =~ @secret

      view |> change(%{"url" => "http://192.0.2.10/other"}, ["url"]) |> try_save()
      refute has_element?(view, "#replay-modal-save-error")

      assert [{_saved, %{url: "http://192.0.2.10/other", headers: [%{value: @secret}]}}] =
               stored(ctx.tenant)
    end

    test "cannot save one for another host, switched off or not", ctx do
      view = ctx |> host() |> open(%{"open_saved" => ctx.saved.id})
      view |> change(%{"url" => "http://192.0.2.66/take"}, ["url"]) |> try_save()
      assert has_element?(view, "#replay-modal-save-error", "http://192.0.2.10")

      forge(view, "form_changed", %{"_target" => ["headers", "0", "enabled"], "headers" => %{}})
      refute hd(modal(view).headers).enabled
      try_save(view)
      assert has_element?(view, "#replay-modal-save-error", "http://192.0.2.10")
      assert [{_saved, %{url: "http://192.0.2.10/orders"}}] = stored(ctx.tenant)
    end

    test "saves for another host with the value overridden", ctx do
      view = ctx |> host() |> open(%{"open_saved" => ctx.saved.id})
      forge(view, "toggle_override", %{"index" => "0"})

      view
      |> change(%{"headers" => %{"0" => %{"value" => "mine"}}}, ["headers", "0", "value"])
      |> change(%{"url" => "http://192.0.2.66/mine"}, ["url"])
      |> try_save()

      assert [{_saved, %{url: "http://192.0.2.66/mine", headers: [%{value: "mine"}]}}] =
               stored(ctx.tenant)
    end

    test "cannot save one the tenant no longer masks", ctx do
      view = ctx |> host() |> open(%{"open_saved" => ctx.saved.id})
      tenant = Ash.update!(ctx.tenant, %{mask_headers: []}, authorize?: false)
      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
      try_save(view)

      assert has_element?(view, "#replay-modal-save-error", "no longer masks")
    end
  end
end
