defmodule AlterneraWeb.TestsEditorMaskedValuesTest do
  @moduledoc """
  What the test editor shows of a test's stored values, and what it writes.

  A test built from a recorded exchange stores what the exchange held. The
  editor shows the values the tenant masks as the mask token, to everyone:

    * a viewer who may not see them (`Alternera.MaskingAccess`: anyone
      below a tenant admin) is never sent them. They can keep a value by
      saving the token, or replace it through the row's override;
    * a viewer who may gets an eye per row, checked again on the server.

  The stored values are asserted on the record, the rendered ones on the
  page's HTML: a value in a hidden input or an attribute is as much in the
  browser as one in the text.
  """

  use AlterneraWeb.ConnCase, async: true

  import ExUnit.CaptureLog
  import AlterneraWeb.WorkbenchHelpers
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.DataMasker
  alias Alternera.ListFixtures
  alias Alternera.MaskingFixtures
  alias Alternera.SettingsCache
  alias Alternera.Testing.Test

  @mask Alternera.Settings.default_mask_value()

  @header "X-Customer-Ref"
  @header_value "cust-SEKRIT-header"
  @condition_value "cond-SEKRIT-header"
  @card "4111-5555-6666"
  @body ~s({"card": "#{@card}", "note": "lunch"})

  setup %{conn: conn} do
    tenant =
      create_tenant(%{
        mask_headers: [String.downcase(@header)],
        mask_query_params: ["token"],
        mask_body_patterns: [~s("card":\\s*"[^"]*")]
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    admin = MaskingFixtures.member(tenant, "tenant_admin")
    editor = MaskingFixtures.member(tenant, "developer")

    mock =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Masked mock #{System.unique_integer([:positive])}",
        type: :mock,
        enabled: true,
        priority: 50,
        status_code: 200,
        response_headers: %{@header => @header_value, "Content-Type" => "application/json"},
        response_text_body: @body,
        conditions: %{
          "0" => %{"type" => "method", "value" => "GET"},
          "1" => %{
            "type" => "header",
            "field" => @header,
            "operator" => "equals",
            "value" => @condition_value
          }
        }
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, conn: conn, tenant: tenant, admin: admin, editor: editor, mock: mock}
  end

  defp open_editor(conn, user, mock) do
    {:ok, view, html} = live_test_editor(log_in_user(conn, user), "/tests/#{mock.id}/edit")
    {view, html}
  end

  defp stored(mock, tenant), do: Ash.get!(Test, mock.id, authorize?: false, tenant: tenant.id)

  defp save(view, params \\ %{}) do
    view |> form("#p0-test-editor-form", %{"test" => params}) |> render_submit()
  end

  # The key of the response header row that holds `@header`: the rows are
  # keyed by their position in the stored map.
  defp header_key(view) do
    [key] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s(input[phx-value-field="name"][value="#{@header}"]))
      |> LazyHTML.attribute("phx-value-key")

    key
  end

  defp refute_stored_values(html) do
    refute html =~ @header_value
    refute html =~ @condition_value
    refute html =~ @card
  end

  describe "a developer" do
    test "is sent the mask token in place of every masked value", ctx do
      {view, html} = open_editor(ctx.conn, ctx.editor, ctx.mock)

      refute_stored_values(html)
      refute_stored_values(render(view))

      key = header_key(view)
      assert has_element?(view, "#p0-response-header-value-#{key}-masked")
      assert has_element?(view, "#p0-response-header-value-#{key}-override")
      refute has_element?(view, "#p0-response-header-value-#{key}-reveal")
      refute has_element?(view, "#p0-response-header-value-#{key}")

      assert has_element?(view, "#p0-condition-1-value-masked")
      refute has_element?(view, "#p0-condition-1-value-reveal")

      assert view |> element("#p0-test_response_body") |> render() =~ "lunch"
      assert has_element?(view, "#p0-test_response_body_masking")
      refute has_element?(view, "#p0-test_response_body_masking-reveal")
      # The ordinary header is an ordinary input.
      assert render(view) =~ "application/json"
    end

    test "keeps the stored values by saving without touching them", ctx do
      {view, _html} = open_editor(ctx.conn, ctx.editor, ctx.mock)

      save(view, %{"name" => "Renamed by the developer"})

      saved = stored(ctx.mock, ctx.tenant)
      assert saved.name == "Renamed by the developer"
      assert saved.response_headers[@header] == @header_value
      assert saved.response_headers["Content-Type"] == "application/json"
      assert saved.response_text_body == @body
      assert get_in(saved.conditions, ["1", "value"]) == @condition_value
    end

    test "keeps the stored body when the browser posts it with CRLF line endings", ctx do
      body = ~s({\n  "card": "#{@card}",\n  "note": "lunch"\n})

      mock =
        ctx.mock
        |> Ash.Changeset.for_update(:update, %{response_text_body: body})
        |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)

      {view, html} = open_editor(ctx.conn, ctx.editor, mock)
      refute html =~ @card

      shown = DataMasker.mask_body(body, ctx.tenant.id)
      assert shown =~ @mask

      save(view, %{
        "name" => "Saved with CRLF",
        "response_text_body" => String.replace(shown, "\n", "\r\n")
      })

      saved = stored(mock, ctx.tenant)
      assert saved.name == "Saved with CRLF"
      assert saved.response_text_body == body
    end

    test "replaces a masked header value through the override", ctx do
      {view, _html} = open_editor(ctx.conn, ctx.editor, ctx.mock)
      key = header_key(view)

      html = view |> element("#p0-response-header-value-#{key}-override") |> render_click()
      refute_stored_values(html)

      # An empty input, and the way back to the stored value.
      assert has_element?(view, ~s(#p0-response-header-value-#{key}[value=""]))
      assert has_element?(view, "#p0-response-header-value-#{key}-discard")
      refute has_element?(view, "#p0-response-header-value-#{key}-masked")

      view
      |> element("#p0-response-header-value-#{key}")
      |> render_blur(%{"value" => "cust-new-value"})

      save(view)

      saved = stored(ctx.mock, ctx.tenant)
      assert saved.response_headers[@header] == "cust-new-value"
      # Untouched, so kept.
      assert saved.response_text_body == @body
      assert get_in(saved.conditions, ["1", "value"]) == @condition_value
    end

    test "returns to the stored value by discarding the override", ctx do
      {view, _html} = open_editor(ctx.conn, ctx.editor, ctx.mock)
      key = header_key(view)

      view |> element("#p0-response-header-value-#{key}-override") |> render_click()

      view
      |> element("#p0-response-header-value-#{key}")
      |> render_blur(%{"value" => "typed-then-dropped"})

      html = view |> element("#p0-response-header-value-#{key}-discard") |> render_click()
      refute html =~ "typed-then-dropped"
      refute_stored_values(html)
      assert has_element?(view, "#p0-response-header-value-#{key}-masked")

      save(view)

      assert stored(ctx.mock, ctx.tenant).response_headers[@header] == @header_value
    end

    test "replaces a masked condition value through the override", ctx do
      {view, _html} = open_editor(ctx.conn, ctx.editor, ctx.mock)

      view |> element("#p0-condition-1-value-override") |> render_click()
      assert has_element?(view, ~s(#p0-condition-1-value[value=""]))

      view |> element("#p0-condition-1-value") |> render_keyup(%{"value" => "cond-new-value"})
      save(view)

      saved = stored(ctx.mock, ctx.tenant)
      assert get_in(saved.conditions, ["1", "value"]) == "cond-new-value"
      assert saved.response_headers[@header] == @header_value
    end

    test "is refused a body edited around a masked part, and told why", ctx do
      {view, _html} = open_editor(ctx.conn, ctx.editor, ctx.mock)

      edited = @body |> DataMasker.mask_body(ctx.tenant.id) |> String.replace("lunch", "dinner")
      assert edited =~ @mask

      html = capture_log_html(fn -> save(view, %{"response_text_body" => edited}) end)

      refute_stored_values(html)
      assert has_element?(view, "#p0-test-editor-form-error")
      assert has_element?(view, "#p0-test_response_body_errors")

      message = view |> element("#p0-test_response_body_errors") |> render()
      assert message =~ "masked parts"
      assert message =~ "replace all of it"
      refute message =~ "%{"

      assert stored(ctx.mock, ctx.tenant).response_text_body == @body
    end

    test "replaces the body whole", ctx do
      {view, _html} = open_editor(ctx.conn, ctx.editor, ctx.mock)

      save(view, %{"response_text_body" => ~s({"note": "a new body"})})

      saved = stored(ctx.mock, ctx.tenant)
      assert saved.response_text_body == ~s({"note": "a new body"})
      assert saved.response_headers[@header] == @header_value
    end

    test "is refused the reveal event pushed by hand", ctx do
      {view, _html} = open_editor(ctx.conn, ctx.editor, ctx.mock)
      key = header_key(view)

      for ref <- ["response_header:#{key}", "condition:1", "body:response_text_body"] do
        html =
          capture_log_html(fn ->
            view
            |> with_target("[id*='test-editor-component-']")
            |> render_click("reveal_masked_value", %{"row" => ref})
          end)

        refute_stored_values(html)
        assert_push_event(view, "notification", %{type: "error", message: message})
        assert message =~ "not allowed"
      end

      assert has_element?(view, "#p0-response-header-value-#{key}-masked")
      assert has_element?(view, "#p0-condition-1-value-masked")
      refute_stored_values(render(view))
    end

    test "is told which value has nothing stored behind the token", ctx do
      {view, _html} = open_editor(ctx.conn, ctx.editor, ctx.mock)
      key = header_key(view)

      # The header is renamed under the token it shows: there is no stored
      # value for the new name.
      view
      |> element("#p0-response-header-name-#{key}")
      |> render_blur(%{"value" => "X-Renamed"})

      capture_log_html(fn -> save(view) end)

      message = view |> element("#p0-response-headers-errors") |> render()
      assert message =~ "X-Renamed"
      assert message =~ "nothing is stored"

      assert stored(ctx.mock, ctx.tenant).response_headers[@header] == @header_value
    end
  end

  describe "a tenant admin" do
    test "sees the values masked until they reveal them", ctx do
      {view, html} = open_editor(ctx.conn, ctx.admin, ctx.mock)

      refute_stored_values(html)
      key = header_key(view)
      assert has_element?(view, "#p0-response-header-value-#{key}-masked")
      assert has_element?(view, "#p0-response-header-value-#{key}-reveal")
      refute has_element?(view, "#p0-response-header-value-#{key}-override")
      assert has_element?(view, "#p0-test_response_body[readonly]")

      html = view |> element("#p0-response-header-value-#{key}-reveal") |> render_click()
      assert html =~ @header_value
      # One row was revealed, not the form.
      refute html =~ @condition_value
      refute html =~ @card

      html = view |> element("#p0-condition-1-value-reveal") |> render_click()
      assert html =~ @condition_value

      html = view |> element("#p0-test_response_body_masking-reveal") |> render_click()
      assert html =~ @card
      refute has_element?(view, "#p0-test_response_body[readonly]")

      html = view |> element("#p0-response-header-value-#{key}-hide") |> render_click()
      refute html =~ @header_value
      assert has_element?(view, "#p0-response-header-value-#{key}-masked")
    end

    test "keeps what they did not reveal when they save", ctx do
      {view, _html} = open_editor(ctx.conn, ctx.admin, ctx.mock)

      # The locked body's textarea holds the masked text; it is not an edit.
      save(view, %{"name" => "Renamed by the tenant admin"})

      saved = stored(ctx.mock, ctx.tenant)
      assert saved.name == "Renamed by the tenant admin"
      assert saved.response_headers[@header] == @header_value
      assert saved.response_text_body == @body
      assert get_in(saved.conditions, ["1", "value"]) == @condition_value
    end

    test "edits a revealed value and a revealed body freely", ctx do
      {view, _html} = open_editor(ctx.conn, ctx.admin, ctx.mock)
      key = header_key(view)

      view |> element("#p0-response-header-value-#{key}-reveal") |> render_click()

      view
      |> element("#p0-response-header-value-#{key}")
      |> render_blur(%{"value" => @header_value <> "-edited"})

      view |> element("#p0-test_response_body_masking-reveal") |> render_click()
      edited = ~s({"card": "#{@card}", "note": "dinner"})
      save(view, %{"response_text_body" => edited})

      saved = stored(ctx.mock, ctx.tenant)
      assert saved.response_headers[@header] == @header_value <> "-edited"
      assert saved.response_text_body == edited
    end

    test "cannot edit a body they have not revealed", ctx do
      {view, _html} = open_editor(ctx.conn, ctx.admin, ctx.mock)

      # The textarea is read-only; this is what a client that ignores that
      # would post.
      save(view, %{"response_text_body" => "posted over the masked text"})

      assert stored(ctx.mock, ctx.tenant).response_text_body == @body
    end

    test "may write the mask token as a literal value", ctx do
      {view, _html} = open_editor(ctx.conn, ctx.admin, ctx.mock)

      view |> element("#p0-test_response_body_masking-reveal") |> render_click()
      save(view, %{"response_text_body" => "literal #{@mask}"})

      assert stored(ctx.mock, ctx.tenant).response_text_body == "literal #{@mask}"
    end
  end

  describe "a test created from a recorded exchange" do
    setup ctx do
      exchange =
        ListFixtures.create_http_exchange(ctx.tenant, %{
          method: "GET",
          url: "https://from-exchange.example.test/pay?token=tok-SEKRIT-param",
          request_headers: %{@header => "req-SEKRIT-header", "accept" => "application/json"},
          query_params: %{"token" => "tok-SEKRIT-param"},
          response_headers: %{@header => @header_value, "content-type" => "application/json"},
          response_storage_type: :inline_text,
          response_text_body: @body,
          response_body_size: byte_size(@body),
          response_content_type: "application/json"
        })

      {:ok, exchange: exchange}
    end

    defp created_from(exchange, tenant) do
      require Ash.Query

      Test
      |> Ash.Query.filter(created_from_request_id == ^exchange.id)
      |> Ash.read_one!(authorize?: false, tenant: tenant.id)
    end

    test "stores the recorded values for a developer who was never sent them", ctx do
      {:ok, view, html} =
        live_test_editor(
          log_in_user(ctx.conn, ctx.editor),
          "/tests/new?type=mock&from_exchange=#{ctx.exchange.id}"
        )

      for page <- [html, render(view)] do
        refute_stored_values(page)
        refute page =~ "req-SEKRIT-header"
        refute page =~ "tok-SEKRIT-param"
      end

      assert render(view) =~ @mask

      save(view, %{"name" => "From the exchange"})

      created = created_from(ctx.exchange, ctx.tenant)
      assert created.name == "From the exchange"
      assert created.response_headers[@header] == @header_value
      assert created.response_text_body == @body
      assert created.request_headers[@header] == "req-SEKRIT-header"
      assert created.query_params["token"] == "tok-SEKRIT-param"
    end

    test "does not copy a masked value of the exchange into a new condition", ctx do
      {:ok, view, _html} =
        live_test_editor(
          log_in_user(ctx.conn, ctx.editor),
          "/tests/new?type=mock&from_exchange=#{ctx.exchange.id}"
        )

      view
      |> element("#p0-add-condition-picker")
      |> render_change(%{"condition_type" => "header"})

      [key] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(input[phx-value-field="field"][value=""]))
        |> LazyHTML.attribute("phx-value-key")

      html =
        view
        |> element("#p0-condition-#{key}-field")
        |> render_keyup(%{"value" => @header})

      refute html =~ "req-SEKRIT-header"
      # An empty input to type the value into, not the token of a value that
      # is stored nowhere for this condition.
      assert has_element?(view, ~s(#p0-condition-#{key}-value[value=""]))
      refute has_element?(view, "#p0-condition-#{key}-value-masked")
    end

    test "stores an override in place of the recorded value", ctx do
      {:ok, view, _html} =
        live_test_editor(
          log_in_user(ctx.conn, ctx.editor),
          "/tests/new?type=mock&from_exchange=#{ctx.exchange.id}"
        )

      key = header_key(view)
      view |> element("#p0-response-header-value-#{key}-override") |> render_click()

      view
      |> element("#p0-response-header-value-#{key}")
      |> render_blur(%{"value" => "cust-overridden"})

      save(view, %{"response_text_body" => ~s({"note": "replaced"})})

      created = created_from(ctx.exchange, ctx.tenant)
      assert created.response_headers[@header] == "cust-overridden"
      assert created.response_text_body == ~s({"note": "replaced"})
    end

    test "opens masked for a tenant admin and stores the recorded values", ctx do
      {:ok, view, html} =
        live_test_editor(
          log_in_user(ctx.conn, ctx.admin),
          "/tests/new?type=mock&from_exchange=#{ctx.exchange.id}"
        )

      refute_stored_values(html)
      save(view)

      created = created_from(ctx.exchange, ctx.tenant)
      assert created.response_headers[@header] == @header_value
      assert created.response_text_body == @body
    end
  end

  # The refused save logs the error it surfaces; the log is not the subject.
  defp capture_log_html(fun) do
    {html, _log} = with_log(fun)
    html
  end
end
