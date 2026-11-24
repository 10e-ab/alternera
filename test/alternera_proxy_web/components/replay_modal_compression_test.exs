defmodule AlterneraProxyWeb.Components.ReplayModalCompressionTest do
  @moduledoc """
  Compressed request/response payload handling in the Replay modal:

    * `build_response_record/1` inflates a compressed replay response body per
      its content-encoding header so it renders as text (with the decompressed
      badge) instead of a hex dump; corrupt payloads fall back to the raw bytes;
    * `outgoing_wire_body/3` recompresses the (possibly edited) request body to
      match the outgoing content-encoding header, and refuses to send when the
      encoding can't be produced;
    * a recorded compressed request body is shown inflated and editable in the
      modal (`inflate_request_body/2`, exercised through mount), whether the
      recorder stored it inflated (`request_body_decompressed: true`) or as raw
      wire bytes.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxyWeb.Components.ReplayModal

  defmodule HostLive do
    @moduledoc false
    use AlterneraProxyWeb, :live_view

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
        module={AlterneraProxyWeb.Components.ReplayModal}
        id="replay-modal"
        open_exchange={@exchange_id}
        tenant_id={@tenant_id}
        current_user={@user}
      />
      """
    end
  end

  setup do
    tenant = create_tenant()
    user = create_user(%{name: "Replay Compression User", current_tenant_id: tenant.id})

    {:ok, tenant: tenant, user: user}
  end

  defp create_exchange(tenant, attrs) do
    defaults = %{
      tenant_id: tenant.id,
      method: "POST",
      url: "https://api.example.com/orders",
      status_code: 200,
      request_headers: %{"host" => "api.example.com"},
      response_headers: %{"content-type" => "application/json"},
      response_time_us: 50_000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    }

    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp mount_modal(tenant, user, exchange) do
    live_isolated(build_conn(), HostLive,
      session: %{"tenant_id" => tenant.id, "user" => user, "exchange_id" => exchange.id}
    )
  end

  describe "build_response_record/1 (response decompression)" do
    test "inflates a gzip response body into displayable text" do
      json = ~s({"orders":[1,2,3]})

      record =
        ReplayModal.build_response_record(%{
          body: :zlib.gzip(json),
          headers: [{"Content-Encoding", "gzip"}, {"content-type", "application/json"}]
        })

      assert record.response_text_body == json
      assert record.response_storage_type == :inline_text
      assert record.response_body_size == byte_size(json)
      assert record.response_body_decompressed
    end

    test "inflates a deflate response body" do
      json = ~s({"ok":true})
      {:ok, compressed} = AlterneraProxy.Compression.compress(json, "deflate")

      record =
        ReplayModal.build_response_record(%{
          body: compressed,
          headers: [{"content-encoding", "deflate"}]
        })

      assert record.response_text_body == json
      assert record.response_body_decompressed
    end

    test "corrupt compressed body falls back to the raw bytes" do
      body = <<0x1F, 0x8B, 1, 2, 3>>

      record =
        ReplayModal.build_response_record(%{
          body: body,
          headers: [{"content-encoding", "gzip"}]
        })

      assert record.response_binary_body == body
      assert record.response_storage_type == :inline_binary
      refute record.response_body_decompressed
    end

    test "no content-encoding leaves the body untouched" do
      json = ~s({"plain":true})

      record = ReplayModal.build_response_record(%{body: json, headers: []})

      assert record.response_text_body == json
      refute record.response_body_decompressed
    end
  end

  describe "outgoing_wire_body/3 (request recompression)" do
    test "body not in the decompressed domain passes through untouched" do
      assert {:ok, "raw-bytes"} =
               ReplayModal.outgoing_wire_body(
                 "raw-bytes",
                 [{"content-encoding", "gzip"}],
                 false
               )
    end

    test "recompresses to match the outgoing content-encoding header" do
      json = ~s({"edited":true})

      assert {:ok, wire} =
               ReplayModal.outgoing_wire_body(json, [{"Content-Encoding", "gzip"}], true)

      assert :zlib.gunzip(wire) == json
    end

    test "no content-encoding header sends the body uncompressed" do
      json = ~s({"edited":true})

      assert {:ok, ^json} =
               ReplayModal.outgoing_wire_body(json, [{"accept", "application/json"}], true)
    end

    test "empty body is never compressed" do
      assert {:ok, ""} = ReplayModal.outgoing_wire_body("", [{"content-encoding", "gzip"}], true)
    end

    test "unproducible encoding aborts the send with an error" do
      assert {:error, message} =
               ReplayModal.outgoing_wire_body("body", [{"content-encoding", "lzma"}], true)

      assert message =~ "lzma"
    end
  end

  describe "recorded compressed request body in the editor" do
    test "raw-wire gzip body is shown inflated and editable", %{tenant: tenant, user: user} do
      json = ~s({"item":"widget"})

      exchange =
        create_exchange(tenant, %{
          request_headers: %{"host" => "api.example.com", "Content-Encoding" => "gzip"},
          request_storage_type: :inline_binary,
          request_binary_body: :zlib.gzip(json),
          request_body_size: byte_size(:zlib.gzip(json)),
          request_body_decompressed: false
        })

      {:ok, view, _html} = mount_modal(tenant, user, exchange)

      assert view |> element("textarea[name=body]") |> render() =~ "widget"
      assert has_element?(view, "#replay-body-decompressed-note")
      # The body can be searched: a find box over the textarea.
      assert has_element?(
               view,
               "#replay-body-find[data-mode='textarea'][data-target-id='replay-body']"
             )

      assert has_element?(view, "textarea#replay-body[name=body]")
    end

    test "recorder-inflated body keeps the recompress note", %{tenant: tenant, user: user} do
      json = ~s({"item":"gadget"})

      exchange =
        create_exchange(tenant, %{
          request_headers: %{"host" => "api.example.com", "content-encoding" => "gzip"},
          request_storage_type: :inline_text,
          request_text_body: json,
          request_body_size: byte_size(json),
          request_body_decompressed: true
        })

      {:ok, view, _html} = mount_modal(tenant, user, exchange)

      assert view |> element("textarea[name=body]") |> render() =~ "gadget"
      assert has_element?(view, "#replay-body-decompressed-note")
    end

    test "uncompressed body shows no note", %{tenant: tenant, user: user} do
      exchange =
        create_exchange(tenant, %{
          request_storage_type: :inline_text,
          request_text_body: ~s({"plain":true}),
          request_body_size: 14
        })

      {:ok, view, _html} = mount_modal(tenant, user, exchange)

      refute has_element?(view, "#replay-body-decompressed-note")
    end
  end
end
