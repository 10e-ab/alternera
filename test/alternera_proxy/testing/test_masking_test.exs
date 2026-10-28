defmodule AlterneraProxy.Testing.TestMaskingTest do
  @moduledoc """
  What `AlterneraProxy.Testing.TestMasking` masks of a test, in every shape
  a test's conditions and assertions are stored in, and what it restores on
  a write by a caller who read the test masked.

  `AlterneraProxy.Testing.TestMaskingRoundTripTest` covers the response
  headers, the response body and a header condition through the resource;
  this covers the rest of the fields and the shapes.
  """

  # async: false — writes the tenant's settings into SettingsCache, which is global state.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestMasking

  @mask DataMasker.mask_value()
  @bearer "Bearer abc123"
  @card ~s("card": "4111")
  # The body patterns keep the key and replace the value.
  @masked_card ~s("card": "#{DataMasker.mask_value()}")

  setup do
    tenant =
      create_tenant(%{
        mask_headers: ["authorization"],
        mask_query_params: ["token"],
        mask_body_patterns: [~s("card":\\s*"[^"]*")]
      })

    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    editor = create_user(%{})
    create_membership(editor, tenant, "test_admin")

    %{tenant: tenant, scope: tenant.id, editor: editor}
  end

  defp header_assertion(value, id) do
    %{
      "id" => id,
      "type" => "request_header",
      "operator" => "equals",
      "header_name" => "Authorization",
      "value" => value
    }
  end

  defp grouped(assertions, nested) do
    %{
      "combinator" => "and",
      "not" => false,
      "enabled" => true,
      "assertions" => assertions,
      "groups" => [
        %{"combinator" => "or", "assertions" => nested, "groups" => []}
      ]
    }
  end

  describe "mask/2" do
    test "masks the request side of a test", %{scope: scope} do
      masked =
        TestMasking.mask(
          %{
            request_headers: %{"Authorization" => @bearer, "Accept" => "*/*"},
            query_params: %{"token" => "tok-1", "page" => "2"},
            request_text_body: "{#{@card}}",
            target_url: "https://a.test/pay?token=tok-1&page=2"
          },
          scope
        )

      assert masked.request_headers == %{"Authorization" => @mask, "Accept" => "*/*"}
      assert masked.query_params == %{"token" => @mask, "page" => "2"}
      assert masked.request_text_body == "{#{@masked_card}}"
      assert masked.target_url == "https://a.test/pay?token=#{@mask}&page=2"
    end

    test "finds the assertions of the editor's group structure", %{scope: scope} do
      assertions =
        [header_assertion(@bearer, "a-1")]
        |> grouped([header_assertion(@bearer, "a-2")])
        |> Map.put("request", %{"assertions" => [header_assertion(@bearer, "a-3")]})

      masked = TestMasking.mask(%{assertions: assertions}, scope).assertions

      assert [%{"value" => @mask}] = masked["assertions"]
      assert [%{"assertions" => [%{"value" => @mask}]}] = masked["groups"]
      assert [%{"value" => @mask}] = masked["request"]["assertions"]
      assert masked["combinator"] == "and"
    end

    test "masks a response header assertion and leaves an unmasked header alone", %{scope: scope} do
      assertions = [
        %{"type" => "response_header", "header_name" => "authorization", "value" => @bearer},
        %{"type" => "response_header", "header_name" => "content-type", "value" => "text/plain"}
      ]

      assert [%{"value" => @mask}, %{"value" => "text/plain"}] =
               TestMasking.mask(%{assertions: assertions}, scope).assertions
    end

    test "masks the text a body entry compares against", %{scope: scope} do
      masked =
        TestMasking.mask(
          %{
            assertions: [
              %{"type" => "response_body", "operator" => "equals", "value" => "{#{@card}}"}
            ],
            conditions: %{
              "0" => %{"type" => "request_body", "operator" => "contains", "value" => @card},
              "1" => %{"type" => "url", "pattern" => "https://a.test/p?token=tok-1"}
            }
          },
          scope
        )

      assert [%{"value" => "{" <> @masked_card <> "}"}] = masked.assertions
      assert masked.conditions["0"]["value"] == @masked_card
      assert masked.conditions["1"]["pattern"] == "https://a.test/p?token=#{@mask}"
    end

    test "leaves the schema of a json_schema assertion alone", %{scope: scope} do
      assertion = %{
        "type" => "response_body",
        "operator" => "json_schema",
        "schema" => %{"type" => "object", "properties" => %{"card" => %{"type" => "string"}}}
      }

      assert TestMasking.mask(%{assertions: [assertion]}, scope).assertions == [assertion]
    end

    test "masks the snapshot of the source exchange", %{scope: scope} do
      snapshot = %{
        "method" => "GET",
        "url" => "https://a.test/pay?token=tok-1",
        "request_headers" => %{"Authorization" => @bearer},
        "response_headers" => %{"content-type" => "application/json"},
        "query_params" => %{"token" => "tok-1"},
        "response_text_body" => "{#{@card}}"
      }

      masked = TestMasking.mask(%{source_exchange_snapshot: snapshot}, scope)

      assert masked.source_exchange_snapshot == %{
               "method" => "GET",
               "url" => "https://a.test/pay?token=#{@mask}",
               "request_headers" => %{"Authorization" => @mask},
               "response_headers" => %{"content-type" => "application/json"},
               "query_params" => %{"token" => @mask},
               "response_text_body" => "{#{@masked_card}}"
             }
    end

    test "is the identity under :unmasked" do
      test = %{request_headers: %{"Authorization" => @bearer}, target_url: "https://a/?token=1"}
      assert TestMasking.mask(test, :unmasked) == test
    end
  end

  describe "mask_changes/2" do
    test "masks a version's changes, which name the fields as strings", %{scope: scope} do
      changes = %{
        "name" => "kept",
        "response_headers" => %{"Authorization" => @bearer},
        "response_text_body" => "{#{@card}}",
        "conditions" => %{
          "0" => %{"type" => "header", "field" => "authorization", "value" => @bearer}
        }
      }

      assert TestMasking.mask_changes(changes, scope) == %{
               "name" => "kept",
               "response_headers" => %{"Authorization" => @mask},
               "response_text_body" => "{#{@masked_card}}",
               "conditions" => %{
                 "0" => %{"type" => "header", "field" => "authorization", "value" => @mask}
               }
             }

      assert TestMasking.mask_changes(changes, :unmasked) == changes
    end
  end

  describe "restore/4 through the resource" do
    setup ctx do
      record =
        Test
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          name: "restore",
          type: :probe,
          status_code: 200,
          target_url: "https://a.test/pay?token=tok-1",
          request_headers: %{"Authorization" => @bearer},
          query_params: %{"token" => "tok-1"},
          request_text_body: "{#{@card}}",
          assertions:
            [header_assertion(@bearer, "a-1")]
            |> grouped([header_assertion("Bearer nested", "a-2")])
        })
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      %{record: record}
    end

    defp write(record, params, ctx, opts \\ []) do
      record
      |> Ash.Changeset.for_update(
        :update,
        params,
        [actor: ctx.editor, tenant: ctx.tenant.id] ++ opts
      )
      |> Ash.update(actor: ctx.editor, tenant: ctx.tenant.id)
    end

    test "the masked form of the request side keeps what is stored", ctx do
      masked = TestMasking.mask(ctx.record, ctx.scope)

      assert {:ok, updated} =
               write(
                 ctx.record,
                 %{
                   name: "renamed",
                   target_url: masked.target_url,
                   request_headers: masked.request_headers,
                   query_params: masked.query_params,
                   request_text_body: masked.request_text_body,
                   assertions: masked.assertions
                 },
                 ctx
               )

      assert updated.name == "renamed"
      assert updated.target_url == ctx.record.target_url
      assert updated.request_headers == ctx.record.request_headers
      assert updated.query_params == ctx.record.query_params
      assert updated.request_text_body == ctx.record.request_text_body
      assert updated.assertions == ctx.record.assertions
    end

    test "a query param is restored by its exact name", ctx do
      assert {:error, %Ash.Error.Invalid{errors: errors}} =
               write(ctx.record, %{query_params: %{"Token" => @mask}}, ctx)

      assert [%{field: :query_params, vars: vars}] = errors
      assert vars[:masked_write] == :no_stored_value
      assert vars[:key] == "Token"
    end

    test "a URL edited around its masked query string is refused", ctx do
      assert {:error, %Ash.Error.Invalid{errors: errors}} =
               write(ctx.record, %{target_url: "https://b.test/pay?token=#{@mask}"}, ctx)

      assert [%{field: :target_url, vars: vars}] = errors
      assert vars[:masked_write] == :text_edited
    end

    test "a masked assertion in a group is restored from the stored group", ctx do
      incoming =
        [header_assertion("Bearer replaced", "a-1")]
        |> grouped([header_assertion(@mask, "a-2")])

      assert {:ok, updated} = write(ctx.record, %{assertions: incoming}, ctx)

      assert [%{"value" => "Bearer replaced"}] = updated.assertions["assertions"]
      # Two assertions on the same header: the one with the same id.
      assert [%{"assertions" => [%{"value" => "Bearer nested"}]}] = updated.assertions["groups"]
    end

    test "the stored values may be named by the code that builds the write", ctx do
      source = %{request_headers: %{"authorization" => "Bearer from-the-source"}}

      assert {:ok, updated} =
               write(ctx.record, %{request_headers: %{"Authorization" => @mask}}, ctx,
                 context: %{masked_write_source: source}
               )

      assert updated.request_headers == %{"Authorization" => "Bearer from-the-source"}
    end

    test "a create restores the token from the source it is given", ctx do
      source = %{
        response_headers: %{"Authorization" => @bearer},
        response_text_body: "{#{@card}}"
      }

      assert {:ok, created} =
               Test
               |> Ash.Changeset.for_create(
                 :create,
                 %{
                   tenant_id: ctx.tenant.id,
                   name: "from a seed",
                   type: :mock,
                   status_code: 200,
                   response_headers: %{"Authorization" => @mask},
                   response_text_body: "{#{@masked_card}}"
                 },
                 actor: ctx.editor,
                 tenant: ctx.tenant.id,
                 context: %{masked_write_source: source}
               )
               |> Ash.create(actor: ctx.editor, tenant: ctx.tenant.id)

      assert created.response_headers == %{"Authorization" => @bearer}
      assert created.response_text_body == "{#{@card}}"
    end
  end
end
