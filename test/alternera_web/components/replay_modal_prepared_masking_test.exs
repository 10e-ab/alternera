defmodule AlterneraWeb.Components.ReplayModalPreparedMaskingTest do
  @moduledoc """
  Prepared by a pipeline in a tenant that masks values: a pipeline can copy a
  masked value to anywhere, so only someone who may see masked values may
  use it, asked on every preview and every send, whatever the page was drawn
  with and whatever event is pushed.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import AlterneraWeb.ReplaySimulatorHost, except: [render: 1]
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest, except: [open: 2]

  alias Alternera.MaskingFixtures
  alias AlterneraWeb.Components.ReplayModal
  alias AlterneraWeb.Components.ReplayPrepared
  alias AlterneraWeb.Components.ReplaySaved

  @secret "Bearer masked-sekrit"

  setup do
    for module <- [ReplayModal, ReplayPrepared, ReplaySaved],
        do: raise_module_level(module, :warning)

    tenant =
      simulating_tenant(%{
        mask_headers: ["authorization"],
        mask_query_params: ["token"],
        mask_body_patterns: [~s("card":\\s*"[^"]*")]
      })

    copy = %{
      "id" => "copy",
      "plugin" => "set",
      "settings" => %{
        "values" => [
          %{
            "to" => %{"in" => "request_headers", "name" => "X-Copy"},
            "from" => %{"in" => "request_headers", "name" => "Authorization"}
          }
        ]
      }
    }

    exchange =
      exchange(tenant, %{
        url: "http://192.0.2.10/orders?token=tok-1",
        request_headers: %{"Authorization" => @secret},
        request_text_body: ~s({"card":"4111-2222"})
      })

    {:ok, tenant: tenant, exchange: exchange, pipeline: private_pipeline(tenant, [copy])}
  end

  defp opened(ctx, role) do
    user = MaskingFixtures.member(ctx.tenant, role)

    view =
      %{tenant: ctx.tenant, user: user} |> host() |> open(%{"open_exchange" => ctx.exchange.id})

    {user, view}
  end

  defp held(view), do: inspect(modal(view).preview, limit: :infinity, printable_limit: :infinity)

  test "a member who may see them prepares, and the preview masks by name", ctx do
    {_user, view} = opened(ctx, "tenant_admin")
    view |> prepare_by(ctx.pipeline) |> previewed()

    preview = modal(view).preview
    assert {"Authorization", "**********"} in preview.request.headers
    refute preview.request.url =~ "tok-1"
    refute held(view) =~ "4111-2222"
  end

  test "as recorded, the preview holds no masked value either", ctx do
    {_user, view} = opened(ctx, "developer")

    refute held(view) =~ @secret
    refute held(view) =~ "tok-1"
    refute held(view) =~ "4111-2222"
    assert has_element?(view, "#replay-modal-preview-headers", "Authorization")
  end

  test "one who may not sees the option disabled and why; a forged event is refused", ctx do
    {_user, view} = opened(ctx, "developer")

    assert has_element?(view, "#replay-modal-mode-prepared[disabled]")
    assert has_element?(view, "#replay-modal-mode-reason", "may see masked values")

    log =
      capture_log(fn ->
        forge(view, "set_request_mode", %{"mode" => "prepared"})

        forge(view, "form_changed", %{
          "_target" => ["prepare_pipeline"],
          "prepare_pipeline" => ctx.pipeline.id
        })
      end)

    assert log =~ "Refused Prepared by a pipeline"
    assert modal(view).request_mode == :as_recorded
    assert modal(view).prepare_pipeline_id == nil
    refute held(view) =~ @secret
  end

  test "a saved prepared request opens for them, and is neither previewed nor sent", ctx do
    saved =
      saved_request(ctx.tenant, %{
        mode: :prepared,
        pipeline_id: ctx.pipeline.id,
        content: %{
          url: "http://192.0.2.10/orders",
          headers: [%{name: "Authorization", value: @secret, enabled: true}],
          body: nil
        }
      })

    user = MaskingFixtures.member(ctx.tenant, "developer")

    log =
      capture_log(fn ->
        view =
          %{tenant: ctx.tenant, user: user}
          |> host()
          |> open(%{"open_saved" => saved.id})
          |> previewed()

        assert has_element?(view, "#replay-modal-preview-refused", "may see masked values")
        forge(view, "send_replay")
        assert modal(view).response_error =~ "may see masked values"
        refute modal(view).sending
        refute render(view) =~ @secret
      end)

    assert log =~ "Refused a preview"
    assert log =~ "Refused Prepared by a pipeline"
  end

  test "the permission lost while open: the next preview and send are refused", ctx do
    {user, view} = opened(ctx, "tenant_admin")
    view |> prepare_by(ctx.pipeline) |> previewed()
    assert held(view) =~ @secret
    MaskingFixtures.set_role_unannounced(user, ctx.tenant, "developer")

    log =
      capture_log(fn ->
        view |> element("#replay-modal-preview-refresh") |> render_click()
        previewed(view)
        refute held(view) =~ @secret
        assert has_element?(view, "#replay-modal-preview-refused", "may see masked values")

        forge(view, "send_replay")
        assert modal(view).response_error =~ "may see masked values"
        refute modal(view).sending
      end)

    assert log =~ "Refused a preview"
  end

  test "the page finds it lost: the preview it showed goes", ctx do
    {user, view} = opened(ctx, "tenant_admin")
    view |> prepare_by(ctx.pipeline) |> previewed()
    assert held(view) =~ @secret
    MaskingFixtures.set_role_unannounced(user, ctx.tenant, "developer")

    capture_log(fn ->
      render_hook(view, "read_masking", %{})
      refute held(view) =~ @secret
      previewed(view)
      refute held(view) =~ @secret
    end)
  end
end
