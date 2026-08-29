defmodule ReactiveProxyWeb.TestsEditorMaskingTest do
  @moduledoc """
  The test editor's sensitive-value treatment follows the tenant's configured
  mask list, not only `DataMasker`'s always-on built-in patterns.

  The editor renders a sensitive header as a password input with a reveal toggle
  rather than substituting `mask_value()` — you have to be able to see and edit
  the value, and saving a `**********` would write the mask into the test. Which
  keys get that treatment is the point here: every call site used
  `sensitive_key?/1`, so `tenant_id` defaulted to nil and the tenant branch never
  ran. A tenant that had explicitly configured a key to be masked saw it masked
  in the exchange view and in the clear here — on the surface that outlives
  retention, since tests are not retention-managed.

  These render the function components directly rather than mounting the editor.
  `SettingsCache` is a per-node ETS table owned by a GenServer that reads the
  database OUTSIDE the Ecto sandbox, so a settings write triggered anywhere in a
  full mount reloads the tenant as absent and wipes the entry this test just
  seeded — observed as the component rendering once with the mask list and again
  without it.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.SettingsCache
  alias ReactiveProxyWeb.TestsLive.Editor

  # `X-Customer-Ref` is chosen so it matches NO built-in pattern. Those patterns
  # are substring matches, so an obvious-looking name like `X-Custom-Token` is
  # already treated as sensitive via "token" and would prove nothing about the
  # tenant's list.
  @configured "X-Customer-Ref"
  @built_in "Authorization"
  @ordinary "Accept"

  @headers %{
    @configured => "cust-tenant-configured",
    @built_in => "Bearer built-in-pattern",
    @ordinary => "application/json"
  }

  defp tenant_with_mask_list(mask_headers) do
    tenant =
      create_tenant(%{
        name: "Test Tenant #{System.unique_integer([:positive])}",
        mask_headers: mask_headers
      })

    # The cache is what `DataMasker` reads; the row alone is not enough.
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    tenant
  end

  defp input_type(html, id_prefix, header_name) do
    html
    |> Floki.parse_document!()
    |> Floki.attribute(~s(input[id="#{id_prefix}-#{header_name}"]), "type")
    |> List.first()
  end

  defp render_request_headers(tenant) do
    render_component(&Editor.probe_request_headers/1,
      test: %{type: :probe, request_headers: @headers},
      myself: nil,
      tenant_id: tenant.id
    )
  end

  describe "probe request headers" do
    test "masks a key the tenant configured" do
      html = render_request_headers(tenant_with_mask_list([String.downcase(@configured)]))

      assert input_type(html, "header-value", @configured) == "password"
      assert input_type(html, "header-value", @built_in) == "password"
      assert input_type(html, "header-value", @ordinary) == "text"
    end

    test "leaves that same key alone for a tenant that configured nothing" do
      html = render_request_headers(tenant_with_mask_list([]))

      # The pair that pins the behavior: identical header, opposite treatment,
      # decided only by the tenant's list.
      assert input_type(html, "header-value", @configured) == "text"
      # Built-in patterns are unconditional and unaffected.
      assert input_type(html, "header-value", @built_in) == "password"
      assert input_type(html, "header-value", @ordinary) == "text"
    end

    test "matches the configured key case-insensitively" do
      html = render_request_headers(tenant_with_mask_list([String.upcase(@configured)]))

      assert input_type(html, "header-value", @configured) == "password"
    end
  end

  describe "mock response headers" do
    test "honours the tenant's mask list too" do
      tenant = tenant_with_mask_list([String.downcase(@configured)])

      # This section renders the editor's normalized shape, keyed by index.
      normalized =
        @headers
        |> Enum.sort()
        |> Enum.with_index()
        |> Map.new(fn {{name, value}, index} ->
          {Integer.to_string(index),
           %{"name" => name, "value" => value, "enabled" => true, "auto_managed" => false}}
        end)

      html =
        render_component(&Editor.response_headers_section/1,
          test: %{type: :mock, response_headers: normalized},
          myself: nil,
          tenant_id: tenant.id
        )

      # Sorted: 0 = Accept, 1 = Authorization, 2 = X-Customer-Ref.
      assert input_type(html, "response-header-value", "2") == "password"
      assert input_type(html, "response-header-value", "1") == "password"
      assert input_type(html, "response-header-value", "0") == "text"
    end
  end
end
