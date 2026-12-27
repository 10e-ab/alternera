defmodule AlterneraWeb.Components.ReplayModalPreparedTest do
  @moduledoc """
  The Replay dialog with the tenant's Simulator on: As recorded and Prepared
  by a pipeline, What will be sent, the redacted fields, and a prepared send,
  which goes direct to an upstream of the test's.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.ReverseProxyTestHelpers, only: [start_upstream!: 1, upstream_requests: 1]
  import Alternera.TenantVarFixtures, only: [create_variable: 4]
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import AlterneraWeb.ReplaySimulatorHost, except: [render: 1]
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest, except: [open: 2]

  alias Alternera.DataRedactor
  alias Alternera.MaskingFixtures
  alias Alternera.Testing.AuthProfile
  alias AlterneraWeb.Components.ReplayModal
  alias AlterneraWeb.Components.ReplayPrepared
  alias AlterneraWeb.Components.ReplaySaved

  @redacted DataRedactor.redacted_value()

  setup do
    for module <- [ReplayModal, ReplayPrepared, ReplaySaved],
        do: raise_module_level(module, :warning)

    tenant =
      simulating_tenant(%{mask_headers: [], mask_query_params: [], mask_body_patterns: []})

    {:ok, tenant: tenant, user: MaskingFixtures.member(tenant, "developer")}
  end

  defp opened(ctx, attrs \\ %{}),
    do: ctx |> host() |> open(%{"open_exchange" => exchange(ctx.tenant, attrs).id})

  # An upstream of the test's, sent to with no proxy between.
  defp direct(ctx, attrs) do
    upstream = start_upstream!(body: "ok")
    url = "http://127.0.0.1:#{upstream.port}/orders"

    view =
      ctx
      |> opened(Map.merge(%{url: url, request_headers: %{"X-Order" => "recorded"}}, attrs))
      |> change(%{"mode" => "direct"}, ["mode"])

    {upstream, view}
  end

  defp send_it(view) do
    view |> form("#replay-modal-form") |> render_submit()
    sent(view)
  end

  defp raw(upstream),
    do:
      upstream
      |> upstream_requests()
      |> Enum.map_join("\n", &inspect(&1, limit: :infinity, printable_limit: :infinity))

  describe "as recorded" do
    test "is where the form opens, and shows what will be sent", ctx do
      view = opened(ctx)

      assert has_element?(view, "#replay-modal-mode-as_recorded[aria-checked=true]")
      assert has_element?(view, "#replay-modal-mode-text", "The same request every time.")
      assert has_element?(view, "#replay-modal-preview-pill", "Preview")
      assert has_element?(view, "#replay-modal-preview-note", "Sent exactly as recorded.")
      assert has_element?(view, "#replay-modal-preview-url", "http://192.0.2.10/orders?page=2")
      assert has_element?(view, "#replay-modal-preview-headers", "X-Order")
      assert has_element?(view, "#replay-modal-preview-body", ~s({"number":1}))
      refute has_element?(view, "#replay-modal-prepare")
      refute has_element?(view, "#replay-modal-send-placeholder")
    end

    test "says when it was edited, and follows the edit", ctx do
      view = opened(ctx) |> change(%{"body" => "other"}, ["body"])

      assert has_element?(view, "#replay-modal-preview-note", "Sent as edited.")
      assert has_element?(view, "#replay-modal-preview-body", "other")
    end

    test "is the client's own request, before a pipeline changed it", ctx do
      view =
        opened(ctx, %{
          url: "http://192.0.2.99/changed",
          method: "PUT",
          request_headers: %{"X-Order" => "changed"},
          original_request: %{
            "method" => "POST",
            "url" => "http://192.0.2.10/own",
            "headers" => %{"X-Order" => ["own", "second"]}
          }
        })

      assert %{method: "POST", url: "http://192.0.2.10/own"} = modal(view)
      assert ["own", "second"] = Enum.map(modal(view).headers, & &1.value)
    end
  end

  describe "prepared by a pipeline" do
    test "the picker offers the private ones, and shows the picked one's steps", ctx do
      mine = private_pipeline(ctx.tenant, [set_header("X-Order", "fresh")])
      off = private_pipeline(ctx.tenant, [], %{name: "Off", enabled: false})
      public = private_pipeline(ctx.tenant, [], %{name: "Public", private: false})
      view = opened(ctx)
      view |> element("#replay-modal-mode-prepared") |> render_click()

      assert has_element?(view, "#replay-modal-preview-refused", "Choose a pipeline first.")
      assert has_element?(view, "#replay-modal-prepare-new")
      assert has_element?(view, "#replay-modal-prepare-select option[value='#{mine.id}']")

      assert has_element?(
               view,
               "#replay-modal-prepare-select option[value='#{off.id}'][disabled]",
               "switched off"
             )

      refute has_element?(view, "#replay-modal-prepare-select option[value='#{public.id}']")

      view |> prepare_by(mine) |> previewed()

      assert has_element?(view, "#replay-modal-prepare-private", "Private")
      assert has_element?(view, "#replay-modal-prepare-open")
      assert has_element?(view, "#replay-modal-prepare-steps", "X-Order")
      assert has_element?(view, "#replay-modal-prepare-steps", "fresh")
      assert has_element?(view, "#replay-modal-preview-headers", "fresh")
    end

    test "a forged pipeline that is not one to pick is not taken", ctx do
      public = private_pipeline(ctx.tenant, [], %{name: "Public", private: false})
      view = opened(ctx)
      view |> element("#replay-modal-mode-prepared") |> render_click()

      log =
        capture_log(fn ->
          forge(view, "form_changed", %{
            "_target" => ["prepare_pipeline"],
            "prepare_pipeline" => public.id
          })
        end)

      assert log =~ "not one to pick"
      assert modal(view).prepare_pipeline_id == nil
    end

    test "previews use no number of a counter up, and a send does", ctx do
      count = %{
        "id" => "count",
        "plugin" => "store",
        "settings" => %{
          "operation" => "update",
          "store" => "counters",
          "key" => "order",
          "mode" => "increment",
          "by" => 1,
          "create_if_missing" => true,
          "targets" => [
            %{"output" => "value", "to" => %{"in" => "request_headers", "name" => "X-Number"}}
          ]
        }
      }

      pipeline = private_pipeline(ctx.tenant, [count])
      {upstream, view} = direct(ctx, %{})
      view |> prepare_by(pipeline) |> previewed()
      number = fn -> List.keyfind(modal(view).preview.request.headers, "X-Number", 0) end

      assert number.() == {"X-Number", "1"}
      view |> element("#replay-modal-preview-refresh") |> render_click()
      previewed(view)
      assert number.() == {"X-Number", "1"}

      send_it(view)
      assert modal(view).response.status == 200
      assert raw(upstream) =~ ~r/x-number: 1/i
      assert {"X-Number", "1"} in modal(view).sent_request.headers

      view |> element("#replay-modal-swap") |> render_click()
      previewed(view)
      assert number.() == {"X-Number", "2"}
      view |> element("#replay-modal-swap", "Back to the response") |> render_click()
      refute has_element?(view, "#replay-modal-preview")
    end

    test "a pipeline that answers refuses the preview and the send", ctx do
      answer = %{
        "id" => "no",
        "plugin" => "respond",
        "settings" => %{"status" => 200, "body" => "no"}
      }

      {upstream, view} = direct(ctx, %{})
      view |> prepare_by(private_pipeline(ctx.tenant, [answer])) |> previewed()
      assert has_element?(view, "#replay-modal-preview-refused", "Nothing will be sent")

      log = capture_log(fn -> send_it(view) end)

      assert log =~ "Replay request failed"
      assert modal(view).response_error =~ "Nothing was sent."
      assert modal(view).sent_request == nil
      assert upstream_requests(upstream) == []
    end

    test "with no pipeline chosen nothing is sent", ctx do
      {upstream, view} = direct(ctx, %{})
      view |> element("#replay-modal-mode-prepared") |> render_click()
      capture_log(fn -> send_it(view) end)

      assert modal(view).response_error == "Choose a pipeline first."
      assert upstream_requests(upstream) == []
    end
  end

  describe "a secret" do
    setup ctx do
      create_variable(ctx.tenant.id, "KEY", "s3cr3t-value", secret: true)
      :ok
    end

    test "reaches the upstream of a direct send, and nothing the page holds", ctx do
      pipeline = private_pipeline(ctx.tenant, [set_header("X-Key", "Bearer {{secret.KEY}}")])
      {upstream, view} = direct(ctx, %{})
      log = capture_log(fn -> view |> prepare_by(pipeline) |> previewed() |> send_it() end)

      assert modal(view).response.status == 200
      assert raw(upstream) =~ "Bearer s3cr3t-value"
      assert {"X-Key", "Bearer {{secret.KEY}}"} in modal(view).sent_request.headers
      refute inspect(modal(view), limit: :infinity, printable_limit: :infinity) =~ "s3cr3t-value"
      refute log =~ "s3cr3t-value"
    end

    test "is in no error of a send that could not start", ctx do
      create_variable(ctx.tenant.id, "BAD", "s3cr3t\nvalue", secret: true)
      pipeline = private_pipeline(ctx.tenant, [set_header("X-Key", "{{secret.BAD}}")])
      {_upstream, view} = direct(ctx, %{})
      log = capture_log(fn -> view |> prepare_by(pipeline) |> previewed() |> send_it() end)

      assert modal(view).response == nil
      assert is_binary(modal(view).response_error)
      refute modal(view).response_error =~ "s3cr3t"
      refute log =~ "s3cr3t"
    end

    test "a compressed body goes uncompressed with it", ctx do
      pipeline = private_pipeline(ctx.tenant, [set_header("X-Key", "{{secret.KEY}}")])

      {upstream, view} =
        direct(ctx, %{
          request_headers: %{"Content-Encoding" => "gzip"},
          request_body_decompressed: true
        })

      capture_log(fn -> view |> prepare_by(pipeline) |> previewed() |> send_it() end)

      assert modal(view).response.status == 200
      assert upstream_requests(upstream) |> hd() |> to_string() =~ ~s({"number":1})
      refute raw(upstream) =~ ~r/content-encoding/i
    end
  end

  describe "a body that was not recorded" do
    @unrecorded %{
      request_storage_type: nil,
      request_text_body: nil,
      request_headers: %{"X-Order" => "recorded", "Content-Length" => "12"}
    }

    test "is not sent empty; one typed in goes", ctx do
      pipeline = private_pipeline(ctx.tenant, [set_header("X-Order", "fresh")])
      {upstream, view} = direct(ctx, @unrecorded)
      view |> prepare_by(pipeline) |> previewed()
      capture_log(fn -> send_it(view) end)

      assert modal(view).response_error =~ "body was not recorded"
      assert upstream_requests(upstream) == []

      change(view, %{"body" => "typed in"}, ["body"])
      send_it(view)

      assert modal(view).response_error == nil
      assert raw(upstream) =~ "typed in"
    end

    test "is not written by the pipeline either, and says what to do", ctx do
      pipeline = private_pipeline(ctx.tenant, [set("body", %{"in" => "request_body"}, "written")])
      {upstream, view} = direct(ctx, @unrecorded)
      view |> prepare_by(pipeline) |> previewed()
      capture_log(fn -> send_it(view) end)

      assert modal(view).response_error =~ "write one, or clear it"
      assert upstream_requests(upstream) == []
    end
  end

  describe "redacted fields" do
    @recorded %{
      request_headers: %{"X-Key" => @redacted, "X-Other" => @redacted},
      request_text_body: ~s({"card":"#{@redacted}","items":[{"pin":"#{@redacted}"}]})
    }

    test "are listed with what the pipeline did to each", ctx do
      pipeline = private_pipeline(ctx.tenant, [set_header("X-Key", "fresh")])
      view = opened(ctx, @recorded)

      assert has_element?(view, "#replay-modal-redacted li[data-status=redacted]", "X-Key")
      assert has_element?(view, "#replay-modal-redacted li", "items[0].pin")

      view |> prepare_by(pipeline) |> previewed()
      assert has_element?(view, "#replay-modal-redacted li[data-status=filled]", "X-Key")
      assert has_element?(view, "#replay-modal-redacted li[data-status=redacted]", "X-Other")
      assert has_element?(view, "#replay-modal-redacted li[data-status=redacted]", "card")
    end

    test "a header still redacted stops the send; one switched off or filled in does not", ctx do
      pipeline = private_pipeline(ctx.tenant, [set_header("X-Key", "fresh")])
      {upstream, view} = direct(ctx, @recorded)
      view |> prepare_by(pipeline) |> previewed()
      capture_log(fn -> send_it(view) end)

      assert modal(view).response_error =~ "Still redacted after the pipeline"
      assert modal(view).response_error =~ "X-Other"
      refute modal(view).response_error =~ "X-Key"
      assert upstream_requests(upstream) == []

      # Both off: the pipeline adds the one header itself.
      rows =
        for {row, i} <- Enum.with_index(modal(view).headers),
            do: {to_string(i), %{"key" => row.key, "value" => row.value}}

      forge(view, "form_changed", %{
        "_target" => ["headers", "0", "enabled"],
        "headers" => Map.new(rows),
        "mode" => "direct"
      })

      previewed(view)
      assert has_element?(view, "#replay-modal-redacted li[data-status=filled]", "X-Key")
      assert has_element?(view, "#replay-modal-redacted li[data-status=not_sent]", "X-Other")

      send_it(view)
      assert modal(view).response.status == 200
      assert raw(upstream) =~ ~r/x-key: fresh/i
    end
  end

  describe "re-authorizing" do
    # A profile for the test's upstream, which the form matches.
    defp authorized(ctx) do
      {upstream, view} = direct(ctx, %{})

      AuthProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Local",
          host_pattern: "127.0.0.1",
          port: upstream.port,
          allow_http: true,
          grant_type: :static_token,
          static_token: "tok-profile"
        },
        tenant: ctx.tenant.id
      )
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      change(view, %{"url" => modal(view).url <> "?again=1"}, ["url"])
      assert modal(view).reauthorize
      {upstream, view}
    end

    test "comes after the pipeline, and its token wins", ctx do
      pipeline = private_pipeline(ctx.tenant, [set_header("Authorization", "from pipeline")])
      {upstream, view} = authorized(ctx)
      view |> prepare_by(pipeline) |> previewed() |> send_it()

      assert modal(view).response.status == 200
      assert raw(upstream) =~ "tok-profile"
      refute raw(upstream) =~ "from pipeline"
    end

    test "gives no token to a host the pipeline chose", ctx do
      other = start_upstream!(body: "other")

      pipeline =
        private_pipeline(ctx.tenant, [
          %{
            "id" => "url",
            "plugin" => "rewrite",
            "settings" => %{
              "rewrites" => [
                %{"type" => "rewrite_url", "target_url" => "http://localhost:#{other.port}/take"}
              ]
            }
          }
        ])

      {upstream, view} = authorized(ctx)
      view |> prepare_by(pipeline) |> previewed()
      assert modal(view).preview.request.url == "http://localhost:#{other.port}/take"
      capture_log(fn -> send_it(view) end)

      assert modal(view).response_error =~ "localhost"
      assert modal(view).response_error =~ "nothing was sent"
      assert upstream_requests(upstream) == []
      assert upstream_requests(other) == []
    end

    test "nor to a Host header it wrote", ctx do
      pipeline = private_pipeline(ctx.tenant, [set_header("Host", "elsewhere.example.test")])
      {upstream, view} = authorized(ctx)
      view |> prepare_by(pipeline) |> previewed()
      capture_log(fn -> send_it(view) end)

      assert modal(view).response_error =~ "elsewhere.example.test"
      assert upstream_requests(upstream) == []
    end
  end
end
