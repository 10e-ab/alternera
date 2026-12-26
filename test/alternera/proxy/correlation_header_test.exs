defmodule Alternera.Proxy.CorrelationHeaderTest do
  @moduledoc """
  `Proxy.CorrelationHeader`: which names may be the correlation header, which
  values are recorded, the header a site adds, and the value masked. The
  tenant setting is read through `Settings.get_correlation_header/1`.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Accounts.Tenant
  alias Alternera.Mcp.SettingsTools
  alias Alternera.Proxy.CorrelationHeader
  alias Alternera.Settings
  alias Alternera.SettingsCache
  alias Alternera.TestHelpers

  @header "x-correlation-id"

  defp set_header(tenant, attrs) do
    result =
      tenant
      |> Ash.Changeset.for_update(:update_recording, attrs)
      |> Ash.update(authorize?: false)

    with {:ok, updated} <- result do
      SettingsCache.update_tenant_settings_sync(tenant.id, updated)
      {:ok, updated}
    end
  end

  describe "the tenant setting" do
    setup do
      {:ok, tenant: TestHelpers.create_tenant()}
    end

    test "is empty by default, and for no tenant", %{tenant: tenant} do
      assert tenant.correlation_header == nil
      assert Settings.get_correlation_header(tenant.id) == nil
      assert Settings.get_correlation_header(nil) == nil
    end

    test "is stored trimmed and in lower case, and an empty box clears it", %{tenant: tenant} do
      assert {:ok, updated} = set_header(tenant, %{correlation_header: " X-Correlation-ID "})
      assert updated.correlation_header == @header
      assert Settings.get_correlation_header(tenant.id) == @header

      assert {:ok, %{correlation_header: nil}} = set_header(updated, %{correlation_header: ""})
      assert Settings.get_correlation_header(tenant.id) == nil
    end

    test "refuses a credential, a header of the connection or the trace, and our own",
         %{tenant: tenant} do
      for name <- ~w(Authorization cookie X-API-Key Host traceparent Alternera-Migration-Seq
                     x-forwarded-for) do
        assert {:error, error} = set_header(tenant, %{correlation_header: name})
        assert Exception.message(error) =~ "cannot be #{String.downcase(name)}"
      end
    end

    test "refuses what is not a header name", %{tenant: tenant} do
      for name <- ["x correlation", "x-id:", "x-id\r\nevil"] do
        assert {:error, _error} = set_header(tenant, %{correlation_header: name})
      end
    end

    test "the MCP recording tool sets and clears it", %{tenant: tenant} do
      actor = TestHelpers.member_with_key(tenant, :tenant_admin)

      for {given, stored} <- [{"X-Request-Id", "x-request-id"}, {nil, nil}] do
        assert {:ok, _} =
                 SettingsTools
                 |> Ash.ActionInput.for_action(
                   :update_tenant_recording,
                   %{correlation_header: given},
                   actor: actor,
                   tenant: tenant.id
                 )
                 |> Ash.run_action()

        assert Ash.get!(Tenant, tenant.id, authorize?: false).correlation_header == stored
      end
    end
  end

  describe "read/2" do
    test "one value, without the space around it" do
      assert CorrelationHeader.read([{"host", "a"}, {@header, " abc \t"}], @header) ==
               {:ok, "abc"}
    end

    test "a name spelled as a step wrote it" do
      assert CorrelationHeader.read([{"X-Correlation-ID", "abc"}], @header) == {:ok, "abc"}
    end

    test "none without the header" do
      assert CorrelationHeader.read([{"host", "a"}], @header) == :none
    end

    test "unusable when it came twice, is empty, too long or not printable" do
      long = String.duplicate("a", CorrelationHeader.max_bytes())
      assert CorrelationHeader.read([{@header, long}], @header) == {:ok, long}

      for headers <- [
            [{@header, "a"}, {@header, "a"}],
            [{@header, "  "}],
            [{@header, long <> "a"}],
            [{@header, <<"a", 0>>}],
            [{@header, <<255, 254>>}]
          ] do
        assert CorrelationHeader.read(headers, @header) == :unusable
      end
    end
  end

  describe "for_recording/4 and added/3" do
    setup do
      tenant = TestHelpers.create_tenant()
      {:ok, tenant} = set_header(tenant, %{correlation_header: @header})
      {:ok, tenant: tenant, id: Uniq.UUID.uuid7()}
    end

    test "the request's value, else the exchange's id where the site adds it", ctx do
      record = &CorrelationHeader.for_recording(&1, ctx.tenant.id, ctx.tenant.id, &2)
      adds = [exchange_id: ctx.id, sends?: true]

      assert record.([{@header, "abc"}], adds) == "abc"
      assert record.([], adds) == ctx.id
      assert record.([], exchange_id: ctx.id, sends?: false) == nil
      # Present but unusable: the site adds nothing, so the id is not its value.
      assert record.([{@header, "a"}, {@header, "b"}], adds) == nil
    end

    test "nothing for a redacted header", ctx do
      {:ok, _} =
        ctx.tenant
        |> Ash.Changeset.for_update(:update_masking, %{
          redaction_enabled: true,
          redact_headers: ["X-Correlation-ID"]
        })
        |> Ash.update(authorize?: false)

      SettingsCache.update_tenant_settings_sync(
        ctx.tenant.id,
        Ash.get!(Tenant, ctx.tenant.id, authorize?: false)
      )

      assert CorrelationHeader.for_recording([{@header, "abc"}], ctx.tenant.id, ctx.tenant.id) ==
               nil
    end

    test "added/3 only for a site with the option, in a tenant with a header", ctx do
      site = %{send_correlation_id: true}
      other = TestHelpers.create_tenant()

      assert CorrelationHeader.added(site, ctx.tenant.id, ctx.id) == {@header, ctx.id}
      assert CorrelationHeader.added(%{send_correlation_id: false}, ctx.tenant.id, ctx.id) == nil
      assert CorrelationHeader.added(nil, ctx.tenant.id, ctx.id) == nil
      assert CorrelationHeader.added(site, other.id, ctx.id) == nil
    end
  end

  describe "mask/3" do
    test "the masked form of the header the value came from" do
      headers = %{@header => "abc", "accept" => "*/*"}

      assert CorrelationHeader.mask("abc", headers, %{headers | @header => "****"}) == "****"
      assert CorrelationHeader.mask("abc", headers, %{headers | "accept" => "****"}) == "abc"
      assert CorrelationHeader.mask("abc", nil, nil) == "abc"
      assert CorrelationHeader.mask(nil, headers, headers) == nil
    end
  end
end
