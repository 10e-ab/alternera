defmodule AlterneraProxyWeb.Components.PipelineExecutionShownUrlTest do
  @moduledoc """
  An execution's URLs as the Pipelines views show them
  (`PipelineExecutionComponents.shown_url/2`): masked by the tenant's
  query-parameter list for every viewer, one who may see unmasked values
  too, since the stored URL reaches an admin unmasked.

  async: false — the masking reads the application-wide settings cache.
  """

  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxyWeb.Components.PipelineExecutionComponents

  setup do
    tenant = create_tenant(%{mask_query_params: ["token"]})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    {:ok, tenant: tenant}
  end

  test "masks a masked query parameter and keeps the rest", %{tenant: tenant} do
    execution = %{
      tenant_id: tenant.id,
      original_url: "https://api.example.test/a?page=2&token=tok-secret",
      transformed_url: "https://upstream.example.test/a?token=tok-secret"
    }

    original = PipelineExecutionComponents.shown_url(execution, :original_url)
    transformed = PipelineExecutionComponents.shown_url(execution, :transformed_url)

    refute original =~ "tok-secret"
    refute transformed =~ "tok-secret"
    assert original =~ "page=2"

    assert original =~ "token=#{URI.encode_www_form(DataMasker.mask_value())}" or
             original =~ "token=#{DataMasker.mask_value()}"
  end

  test "an execution without a tenant or a URL comes back as it is" do
    assert PipelineExecutionComponents.shown_url(
             %{original_url: nil, tenant_id: "t"},
             :original_url
           ) ==
             nil

    assert PipelineExecutionComponents.shown_url(
             %{original_url: "https://a/?token=x"},
             :original_url
           ) ==
             "https://a/?token=x"
  end
end
