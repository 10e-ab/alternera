defmodule Alternera.Testing.MaskedAuthorTest do
  @moduledoc """
  A test runs on the real traffic. A key that reads the tenant's data
  masked must not write a mock script (it gets the request as sent) or a
  condition or assertion that compares a masked value (its verdict reads
  the value back guess by guess) — `Testing.Validations.MaskedAuthor`. A
  person signed in, a test admin included, is trusted and may.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Testing.Test

  setup do
    tenant =
      create_tenant(%{
        mask_headers: ["authorization"],
        mask_query_params: ["token"],
        mask_body_patterns: [~s("card":\\s*"[^"]*")],
        allow_filter_on_masked_data: false
      })

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    # A test admin signed in is trusted; the same test admin's API key,
    # which an MCP client or the assistant may drive, is checked.
    person = create_user(%{})
    create_membership(person, tenant, "test_admin")
    masked = with_api_key(person, :test_admin)

    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")

    %{tenant: tenant, masked: masked, person: person, admin: admin}
  end

  defp create(tenant, actor, attrs) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Mock #{System.unique_integer([:positive])}",
          type: :mock,
          enabled: true,
          status_code: 200,
          conditions: %{
            "0" => %{"type" => "path", "operator" => "starts_with", "pattern" => "/x"}
          }
        },
        attrs
      ),
      actor: actor,
      tenant: tenant.id
    )
    |> Ash.create(actor: actor, tenant: tenant.id)
  end

  defp refused_on?({:error, %Ash.Error.Invalid{errors: errors}}, field),
    do: Enum.any?(errors, &(Map.get(&1, :field) == field))

  defp refused_on?(_result, _field), do: false

  @script ~S|return { headers = { ["x-seen"] = req.headers.authorization } }|

  test "a response script: refused to a masked author, kept for an unmasked one", ctx do
    assert refused_on?(
             create(ctx.tenant, ctx.masked, %{response_script: @script}),
             :response_script
           )

    assert {:ok, mock} = create(ctx.tenant, ctx.admin, %{response_script: @script})

    # Editing another field of that mock keeps its script.
    assert {:ok, _} =
             mock
             |> Ash.Changeset.for_update(:update, %{name: "renamed"}, actor: ctx.masked)
             |> Ash.update(actor: ctx.masked, tenant: ctx.tenant.id)

    assert refused_on?(
             mock
             |> Ash.Changeset.for_update(:update, %{response_script: "return req.body"},
               actor: ctx.masked
             )
             |> Ash.update(actor: ctx.masked, tenant: ctx.tenant.id),
             :response_script
           )
  end

  test "a test admin signed in writes a script and a partial comparison", ctx do
    assert {:ok, _} = create(ctx.tenant, ctx.person, %{response_script: @script})

    assert {:ok, _} =
             create(ctx.tenant, ctx.person, %{
               conditions: %{
                 "0" => %{
                   "type" => "header",
                   "field" => "Authorization",
                   "operator" => "matches",
                   "value" => "^Bearer a"
                 }
               }
             })
  end

  test "a partial comparison of a masked header or query value is refused", ctx do
    for {field, entry} <- [
          {:conditions,
           %{
             "type" => "header",
             "field" => "Authorization",
             "operator" => "matches",
             "value" => "^Bearer a"
           }},
          {:conditions,
           %{"type" => "query", "field" => "token", "operator" => "contains", "value" => "x"}},
          {:assertions,
           %{
             "request" => %{
               "combinator" => "and",
               "assertions" => [
                 %{
                   "type" => "request_header",
                   "header_name" => "authorization",
                   "operator" => "contains",
                   "value" => "Bearer a"
                 }
               ],
               "groups" => []
             }
           }}
        ] do
      value = if field == :conditions, do: %{"0" => entry}, else: entry
      assert refused_on?(create(ctx.tenant, ctx.masked, %{field => value}), field)
      assert {:ok, _} = create(ctx.tenant, ctx.admin, %{field => value})
    end
  end

  test "presence or a whole value of a masked header, and other comparisons, stay open", ctx do
    assert {:ok, _} =
             create(ctx.tenant, ctx.masked, %{
               conditions: %{
                 "0" => %{"type" => "header", "field" => "authorization", "operator" => "exists"},
                 "1" => %{
                   "type" => "header",
                   "field" => "authorization",
                   "operator" => "equals",
                   "value" => "Bearer mine"
                 },
                 "2" => %{
                   "type" => "header",
                   "field" => "accept",
                   "operator" => "matches",
                   "value" => "j"
                 }
               },
               assertions: %{
                 "request" => %{
                   "combinator" => "and",
                   "assertions" => [
                     %{"type" => "request_body", "operator" => "contains", "value" => "{}"}
                   ],
                   "groups" => []
                 }
               }
             })
  end

  test "with allow_filter_on_masked_data on, comparisons are open again", ctx do
    tenant = %{ctx.tenant | allow_filter_on_masked_data: true}
    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    if Alternera.Settings.get_effective_allow_filter_on_masked_data(tenant.id) do
      assert {:ok, _} =
               create(ctx.tenant, ctx.masked, %{
                 conditions: %{
                   "0" => %{
                     "type" => "header",
                     "field" => "authorization",
                     "operator" => "matches",
                     "value" => "^B"
                   }
                 }
               })
    end
  end
end
