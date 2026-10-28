defmodule AlterneraProxyWeb.TestsEditorMaskingTest do
  @moduledoc """
  The test editor's sensitive-value treatment follows the tenant's configured
  mask list, not only `DataMasker`'s always-on built-in patterns.

  Which keys get that treatment is the point here: every call site used
  `sensitive_key?/1`, so `tenant_id` defaulted to nil and the tenant branch never
  ran. A tenant that had explicitly configured a key to be masked saw it masked
  in the exchange view and in the clear here — on the surface that outlives
  retention, since tests are not retention-managed.

  There are two treatments, and the tenant's list picks the stronger one:

    * a key the TENANT masks is shown as the mask token with no input at all, so
      its value is not in the page (`AlterneraProxyWeb.Components.MaskedValue`;
      the row's control reveals or overrides it, see
      `AlterneraProxyWeb.TestsEditorMaskedValuesTest`);
    * a key only the built-in patterns call sensitive is a password input with a
      visibility toggle: a style, which keeps the value in the page.

  These render the function components directly rather than mounting the editor.
  `SettingsCache` is a per-node ETS table owned by a GenServer that reads the
  database OUTSIDE the Ecto sandbox, so a settings write triggered anywhere in a
  full mount reloads the tenant as absent and wipes the entry this test just
  seeded — observed as the component rendering once with the mask list and again
  without it.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.SettingsCache
  alias AlterneraProxyWeb.TestsLive.Editor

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

  # The masked form of a row: the token in place of the input.
  defp masked?(html, id_prefix, header_name) do
    html
    |> Floki.parse_document!()
    |> Floki.find(~s([id="#{id_prefix}-#{header_name}-masked"][data-masked-value]))
    |> Enum.any?()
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

      assert masked?(html, "header-value", @configured)
      assert input_type(html, "header-value", @configured) == nil
      refute html =~ @headers[@configured]

      assert input_type(html, "header-value", @built_in) == "password"
      refute masked?(html, "header-value", @built_in)
      assert input_type(html, "header-value", @ordinary) == "text"
    end

    test "leaves that same key alone for a tenant that configured nothing" do
      html = render_request_headers(tenant_with_mask_list([]))

      # The pair that pins the behavior: identical header, opposite treatment,
      # decided only by the tenant's list.
      assert input_type(html, "header-value", @configured) == "text"
      refute masked?(html, "header-value", @configured)
      assert html =~ @headers[@configured]
      # Built-in patterns are unconditional and unaffected.
      assert input_type(html, "header-value", @built_in) == "password"
      assert input_type(html, "header-value", @ordinary) == "text"
    end

    test "matches the configured key case-insensitively" do
      html = render_request_headers(tenant_with_mask_list([String.upcase(@configured)]))

      assert masked?(html, "header-value", @configured)
      refute html =~ @headers[@configured]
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
      assert masked?(html, "response-header-value", "2")
      assert input_type(html, "response-header-value", "2") == nil
      refute html =~ @headers[@configured]

      assert input_type(html, "response-header-value", "1") == "password"
      assert input_type(html, "response-header-value", "0") == "text"
    end
  end
end
