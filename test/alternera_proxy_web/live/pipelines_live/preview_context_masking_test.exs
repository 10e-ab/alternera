defmodule AlterneraProxyWeb.PipelinesLive.PreviewContextMaskingTest do
  @moduledoc """
  The context the pipelines around one wrote, as the preview's Context rows
  show it and as the dry run takes it (`PreviewSetup`): a value under a
  masked name shows as the token for every viewer, and a row still holding
  the token runs with the recorded value, not the token and not nothing.

  async: false — the masking reads the application-wide settings cache.
  """
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxyWeb.PipelinesLive.PreviewSetup

  setup do
    tenant = create_tenant(%{mask_headers: ["client_secret"]})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    inputs = %{
      way_in: [
        %{steps: [%{context: %{"client_secret" => "cs-secret", "region" => "eu"}}]}
      ]
    }

    {:ok, tenant: tenant, inputs: inputs}
  end

  test "a masked context value shows as the token; the rest as recorded", ctx do
    shown = PreviewSetup.recorded_context(ctx.inputs, nil, ctx.tenant.id)

    assert shown["client_secret"] == DataMasker.mask_value()
    assert shown["region"] == "eu"
    refute inspect(shown) =~ "cs-secret"
  end

  test "a row left on the token runs with the recorded value; a typed one as typed", ctx do
    raw = PreviewSetup.raw_context(ctx.inputs, ctx.tenant.id)
    shown = PreviewSetup.recorded_context(ctx.inputs, nil, ctx.tenant.id)

    assert PreviewSetup.unmask_context(shown, raw) == %{
             "client_secret" => "cs-secret",
             "region" => "eu"
           }

    typed = Map.put(shown, "client_secret", "typed")
    assert PreviewSetup.unmask_context(typed, raw)["client_secret"] == "typed"
  end
end
