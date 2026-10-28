defmodule AlterneraProxy.Search.MaskedSearchTest do
  @moduledoc """
  A search cannot confirm a value the screen masks.

  Masking is display-only and the rows hold the real values, so an ungated
  ILIKE over the stored columns is an oracle: search for the hidden token,
  read it off the row count. `allow_filter_on_masked_data` (default off)
  gates that — every sensitive filter, on both the Ash path the results use
  and the Ecto path the timeline counts through, searches the stripped
  forms `MaskedSearch` builds. These tests run the real SQL.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]
  import AlterneraProxy.TestHelpers, only: [create_tenant: 1]
  import Ecto.Query

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Monitoring.SystemNotifications
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Repo
  alias AlterneraProxy.Search.MaskedSearch
  alias AlterneraProxy.Search.QueryBuilder
  alias AlterneraProxy.SettingsCache

  @secret_header "Bearer sekrit-token"
  @secret_param "tok-9f8e7d"
  @secret_body "hunter2"

  setup do
    tenant =
      create_tenant(%{
        mask_headers: ["authorization"],
        mask_query_params: ["token"],
        mask_body_patterns: [~s("password":\\s*"[^"]*")],
        allow_filter_on_masked_data: false
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    exchange =
      create_http_exchange(tenant, %{
        url: "https://example.com/x?Token=#{@secret_param}&q=visible-param",
        # Original casing on purpose: keys are stored as sent and masked
        # case-insensitively, so the strip must be too.
        request_headers: %{"Authorization" => @secret_header, "X-Plain" => "visible-header"},
        response_headers: %{"content-type" => "application/json"},
        # Trailers are displayed masked by the same header list.
        response_trailing_headers: %{"Authorization" => @secret_header, "grpc-status" => "0"},
        query_params: %{"Token" => @secret_param, "q" => "visible-param"},
        request_text_body: ~s({"password": "#{@secret_body}", "note": "visible-body"}),
        response_text_body: ~s({"ok": true})
      })

    %{tenant: tenant, exchange: exchange}
  end

  defp allow_filtering(tenant) do
    SettingsCache.update_tenant_settings_sync(
      tenant.id,
      %{tenant | allow_filter_on_masked_data: true}
    )
  end

  defp count(query, tenant) do
    query
    |> Ash.Query.new()
    |> Ash.Query.put_context(
      :unbounded_traffic_scan,
      "one sandboxed row; the filter is the subject"
    )
    |> Ash.count!(tenant: tenant.id, authorize?: false)
  end

  defp gated(tenant), do: QueryBuilder.gate_masked_search(HttpExchange, tenant.id)

  describe "simple filters (search page, monitor HTTP tab, MCP)" do
    test "masked header, param and body values do not match; visible ones do", %{tenant: t} do
      assert count(QueryBuilder.apply_headers_filter(gated(t), "sekrit"), t) == 0
      assert count(QueryBuilder.apply_headers_filter(gated(t), "visible-header"), t) == 1

      assert count(QueryBuilder.apply_query_params_filter(gated(t), @secret_param), t) == 0
      assert count(QueryBuilder.apply_query_params_filter(gated(t), "visible-param"), t) == 1

      assert count(QueryBuilder.apply_body_filter(gated(t), @secret_body), t) == 0
      assert count(QueryBuilder.apply_body_filter(gated(t), "visible-body"), t) == 1

      assert count(QueryBuilder.apply_all_filter(gated(t), "sekrit|#{@secret_body}"), t) == 0
      assert count(QueryBuilder.apply_all_filter(gated(t), "visible-body"), t) == 1
    end

    test "a masked header's name still matches — the screen shows it", %{tenant: t} do
      assert count(QueryBuilder.apply_headers_filter(gated(t), "authorization"), t) == 1
    end

    test "the all-fields box does not match a masked param value in the URL", %{tenant: t} do
      assert count(QueryBuilder.apply_all_filter(gated(t), @secret_param), t) == 0
      assert count(QueryBuilder.apply_all_filter(gated(t), "visible-param"), t) == 1
    end

    test "the switch restores matching on the stored values", %{tenant: t} do
      allow_filtering(t)

      assert count(QueryBuilder.apply_headers_filter(gated(t), "sekrit"), t) == 1
      assert count(QueryBuilder.apply_query_params_filter(gated(t), @secret_param), t) == 1
      assert count(QueryBuilder.apply_body_filter(gated(t), @secret_body), t) == 1
    end

    test "the gate fails closed: an ungated sensitive filter raises", %{tenant: _t} do
      assert_raise ArgumentError, ~r/gate_masked_search/, fn ->
        QueryBuilder.apply_headers_filter(HttpExchange, "sekrit")
      end

      assert_raise ArgumentError, fn -> QueryBuilder.apply_body_filter(HttpExchange, "x") end
      assert_raise ArgumentError, fn -> QueryBuilder.apply_all_filter(HttpExchange, "x") end

      # build_query/2 turns any raise into an error tuple: a failed search,
      # never a raw one.
      assert {:error, _} =
               QueryBuilder.build_query(HttpExchange, %{
                 "conditions" => [
                   %{"field" => "headers", "operator" => "contains", "value" => "sekrit"}
                 ]
               })
    end

    test "search_stored_values/1 is the explicit way to match stored values", %{tenant: t} do
      stored = QueryBuilder.search_stored_values(HttpExchange)
      assert count(QueryBuilder.apply_headers_filter(stored, "sekrit"), t) == 1
    end
  end

  describe "advanced (structured) conditions" do
    defp structured(tenant, field, operator, value) do
      {:ok, query} =
        QueryBuilder.build_query(gated(tenant), %{
          "conditions" => [%{"field" => field, "operator" => operator, "value" => value}]
        })

      query
    end

    test "value scans over headers, params and bodies are gated", %{tenant: t} do
      assert count(structured(t, "headers", "contains", "sekrit"), t) == 0
      assert count(structured(t, "headers", "contains", "visible-header"), t) == 1

      assert count(
               structured(t, "headers", "eq", %{
                 "key" => "Authorization",
                 "value" => @secret_header
               }),
               t
             ) == 0

      assert count(structured(t, "query_params", "contains", @secret_param), t) == 0

      assert count(
               structured(t, "query_params", "eq", %{"key" => "Token", "value" => @secret_param}),
               t
             ) == 0

      assert count(structured(t, "request_body", "contains", @secret_body), t) == 0
      assert count(structured(t, "request_body", "contains", "visible-body"), t) == 1
    end

    test "trailer value scans are gated by the header list", %{tenant: t} do
      assert count(structured(t, "trailers", "contains", "sekrit"), t) == 0
      assert count(structured(t, "trailers", "contains", "grpc-status"), t) == 1

      assert count(structured(t, "trailers", "eq", %{"key" => "", "value" => @secret_header}), t) ==
               0

      assert count(structured(t, "trailers", "eq", %{"key" => "Authorization", "value" => ""}), t) ==
               1
    end

    test "a masked key's presence is still searchable — the name is shown, only the value hidden",
         %{tenant: t} do
      assert count(structured(t, "headers", "eq", %{"key" => "Authorization", "value" => ""}), t) ==
               1
    end

    test "not_contains treats a masked value as absent, matching the screen", %{tenant: t} do
      assert count(structured(t, "headers", "not_contains", "sekrit"), t) == 1
    end

    test "not_eq on a masked key's value matches, as the screen cannot confirm it", %{tenant: t} do
      assert count(
               structured(t, "headers", "not_eq", %{
                 "key" => "authorization",
                 "value" => @secret_header
               }),
               t
             ) == 1

      assert count(
               structured(t, "query_params", "not_eq", %{
                 "key" => "token",
                 "value" => @secret_param
               }),
               t
             ) == 1
    end

    test "URL equality cannot confirm a masked param value", %{tenant: t, exchange: e} do
      assert count(structured(t, "url", "eq", e.url), t) == 0
      assert count(structured(t, "url", "not_eq", e.url), t) == 1

      allow_filtering(t)
      assert count(structured(t, "url", "eq", e.url), t) == 1
    end

    test "nor one whose param name is percent-encoded", %{tenant: t} do
      # `DataMasker.mask_url_query/2` decodes the name, so the screen masks
      # this value; the SQL side has to blank it by the encoded spelling too.
      url = "https://example.com/enc?tok%65n=#{@secret_param}"
      create_http_exchange(t, %{url: url, query_params: %{"token" => @secret_param}})

      assert count(structured(t, "url", "eq", url), t) == 0
      assert count(QueryBuilder.apply_all_filter(gated(t), @secret_param), t) == 0

      allow_filtering(t)
      assert count(structured(t, "url", "eq", url), t) == 1
    end

    test "nor one whose param name spells a space as +", %{tenant: t} do
      # `URI.decode_www_form/1` reads `+` as a space, so `tok+en` is the
      # masked name `tok en` on screen.
      SettingsCache.update_tenant_settings_sync(t.id, %{t | mask_query_params: ["tok en"]})
      url = "https://example.com/plus?tok+en=#{@secret_param}"
      create_http_exchange(t, %{url: url, query_params: %{"tok en" => @secret_param}})

      assert count(structured(t, "url", "eq", url), t) == 0

      allow_filtering(t)
      assert count(structured(t, "url", "eq", url), t) == 1
    end
  end

  describe "sub-expressions keep the gate" do
    # The builder evaluates an OR branch, a nested group, a NOT and each `|`
    # alternative on a query of its own. Each must carry the gate, or a
    # sensitive condition there raises and the whole search fails.
    defp built(tenant, structure) do
      {:ok, query} = QueryBuilder.build_query(gated(tenant), structure)
      query
    end

    defp cond(field, operator, value, extra \\ %{}),
      do: Map.merge(%{"field" => field, "operator" => operator, "value" => value}, extra)

    test "an OR branch", %{tenant: t} do
      structure = fn needle ->
        %{
          "combinator" => "or",
          "conditions" => [cond("method", "eq", "DELETE"), cond("headers", "contains", needle)]
        }
      end

      assert count(built(t, structure.("sekrit")), t) == 0
      assert count(built(t, structure.("visible-header")), t) == 1
    end

    test "a nested group", %{tenant: t} do
      structure = fn needle ->
        %{
          "conditions" => [],
          "groups" => [%{"conditions" => [cond("request_body", "contains", needle)]}]
        }
      end

      assert count(built(t, structure.(@secret_body)), t) == 0
      assert count(built(t, structure.("visible-body")), t) == 1
    end

    test "a negated group", %{tenant: t} do
      structure = fn needle ->
        %{"not" => true, "conditions" => [cond("query_params", "contains", needle)]}
      end

      # The masked value is absent, as on screen, so its negation matches.
      assert count(built(t, structure.(@secret_param)), t) == 1
      assert count(built(t, structure.("visible-param")), t) == 0
    end

    test "a bar alternative", %{tenant: t} do
      structure = fn value -> %{"conditions" => [cond("headers", "contains", value)]} end

      assert count(built(t, structure.("sekrit|nothing-here")), t) == 0
      assert count(built(t, structure.("nothing-here|visible-header")), t) == 1
    end
  end

  describe "the timeline's Ecto copies" do
    test "match the same forms", %{tenant: t} do
      cfg = MaskedSearch.config(t.id)
      {:ok, tenant_bin} = Ecto.UUID.dump(t.id)

      count = fn dyn ->
        Repo.one(
          from(e in "http_exchanges",
            where: e.tenant_id == ^tenant_bin,
            where: ^dyn,
            select: count()
          )
        )
      end

      headers = &MaskedSearch.ecto_json_ilike(cfg, :request_headers, :headers, &1)
      params = &MaskedSearch.ecto_json_ilike(cfg, :query_params, :query_params, &1)
      body = &MaskedSearch.ecto_body_ilike(cfg, :request_text_body, &1)

      assert count.(headers.("%sekrit%")) == 0
      assert count.(headers.("%authorization%")) == 1
      assert count.(headers.("%visible-header%")) == 1
      assert count.(params.("%#{@secret_param}%")) == 0
      assert count.(params.("%visible-param%")) == 1
      assert count.(body.("%#{@secret_body}%")) == 0
      assert count.(body.("%visible-body%")) == 1
    end
  end

  describe "the JSON:API search filters" do
    defp api_count(tenant, args) do
      HttpExchange
      |> Ash.Query.for_read(:search, Map.put(args, :tenant_id, tenant.id))
      |> Ash.read!(tenant: tenant.id, authorize?: false)
      |> length()
    end

    test "match the masked forms", %{tenant: t} do
      assert api_count(t, %{headers_contain: "sekrit"}) == 0
      assert api_count(t, %{headers_contain: "visible-header"}) == 1
      assert api_count(t, %{query_params_contain: @secret_param}) == 0
      assert api_count(t, %{body_contains: @secret_body}) == 0
      assert api_count(t, %{body_contains: "visible-body"}) == 1

      allow_filtering(t)
      assert api_count(t, %{headers_contain: "sekrit"}) == 1
    end
  end

  describe "mask_for_matching/2 (live rows)" do
    test "blanks masked keys and removes masked body spans", %{tenant: t} do
      row = %{
        request_headers: %{"Authorization" => @secret_header, "X-Plain" => "v"},
        query_params: %{"Token" => @secret_param},
        request_body_preview: ~s({"password": "#{@secret_body}", "n": 1}),
        payload_preview: ~s({"password": "#{@secret_body}"})
      }

      masked = MaskedSearch.mask_for_matching(row, MaskedSearch.config(t.id))

      assert masked.request_headers == %{"Authorization" => "", "X-Plain" => "v"}
      assert masked.query_params == %{"Token" => ""}
      refute masked.request_body_preview =~ @secret_body
      refute masked.payload_preview =~ @secret_body
      refute Map.has_key?(masked, :response_headers)
    end

    test "is the identity without a config", %{tenant: _t} do
      row = %{request_headers: %{"Authorization" => "x"}}
      assert MaskedSearch.mask_for_matching(row, nil) == row
    end
  end

  describe "config/1" do
    test "is nil when filtering is allowed or nothing is masked", %{tenant: t} do
      refute is_nil(MaskedSearch.config(t.id))

      allow_filtering(t)
      assert is_nil(MaskedSearch.config(t.id))

      bare = create_tenant(%{mask_headers: [], mask_query_params: [], mask_body_patterns: []})
      SettingsCache.update_tenant_settings_sync(bare.id, bare)
      assert is_nil(MaskedSearch.config(bare.id))

      assert is_nil(MaskedSearch.config(nil))
    end

    test "drops a pattern Postgres rejects instead of failing every body search", %{tenant: t} do
      # `a++` compiles as PCRE and is refused by Postgres ("quantifier operand
      # invalid"); the validation now refuses it at save time, this is the
      # shape of a pattern saved before it did.
      SettingsCache.update_tenant_settings_sync(
        t.id,
        %{t | mask_body_patterns: ["a++", ~s("password":\\s*"[^"]*")]}
      )

      assert %{body_patterns: [~s("password":\\s*"[^"]*")]} = MaskedSearch.config(t.id)
      assert count(QueryBuilder.apply_body_filter(gated(t), @secret_body), t) == 0
    end

    test "raises a tenant notification for a pattern the check would refuse, until the list is re-saved",
         %{tenant: t} do
      # `\b` is a word boundary for the screen and a backspace for Postgres:
      # refused at save today, still applied when saved before the check.
      good = ~s("password":\\s*"[^"]*")
      legacy = "\\bhunter\\d*"
      SettingsCache.update_tenant_settings_sync(t.id, %{t | mask_body_patterns: [legacy, good]})

      assert %{body_patterns: [^legacy, ^good]} = MaskedSearch.config(t.id)

      ref = MaskedSearch.pattern_notification_reference(t.id)
      opts = [tenant_id: t.id, category: :security]
      assert %{severity: :warning, message: message} = SystemNotifications.fetch_active(ref, opts)
      assert message =~ legacy
      assert message =~ "Data Masking Settings"

      # The validation only lets a good list through, so a save resolves it.
      # (A list the row already holds is not a change and saves nothing.)
      fixed = [good, ~s("token":\\s*"[^"]*")]
      assert {:ok, _} = Tenant.update(t, %{mask_body_patterns: fixed}, authorize?: false)
      assert is_nil(SystemNotifications.fetch_active(ref, opts))
    end

    test "names a pattern failing both checks by the reason the settings card shows",
         %{tenant: t} do
      # `a++` fails the syntax check and Postgres; the card's reason
      # (`pattern_problems/1`) is the syntax one, and so must the notification's.
      good = ~s("password":\\s*"[^"]*")
      SettingsCache.update_tenant_settings_sync(t.id, %{t | mask_body_patterns: ["a++", good]})
      [{"a++", card_reason}] = MaskedSearch.pattern_problems(["a++"])

      assert %{body_patterns: [^good]} = MaskedSearch.config(t.id)

      assert %{message: message} =
               SystemNotifications.fetch_active(
                 MaskedSearch.pattern_notification_reference(t.id),
                 tenant_id: t.id,
                 category: :security
               )

      assert message =~ "a++ — " <> card_reason
    end

    test "pattern_problems/1 names each pattern the validation would refuse", %{tenant: _t} do
      good = ~s("password":\\s*"[^"]*")

      assert [{"\\bx", _syntax}, {"a++", _postgres}] =
               MaskedSearch.pattern_problems([good, "\\bx", "a++"])

      assert MaskedSearch.pattern_problems([good]) == []
    end
  end
end
