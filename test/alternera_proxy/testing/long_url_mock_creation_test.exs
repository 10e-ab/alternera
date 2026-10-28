defmodule AlterneraProxy.Testing.LongUrlMockCreationTest do
  @moduledoc """
  An OData URL made a generated mock name 281 characters, `tests.name` was
  `varchar(255)`, and Postgres rejected the whole INSERT with 22001 — auto-mock
  CREATE silently produced nothing for those calls.

  `name` is now `text` (migration 20260825190000): the name IS the mock's
  identity, and for these URLs the distinguishing part is the TAIL, so
  truncating would collapse siblings like `/TechnicalSpecNumericArray` and
  `/TechnicalSpecAlphaArray` onto one name.

  The three sibling columns with the same drift are capped in code instead —
  their meaning is in the prefix.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.AutoMockCreator
  alias AlterneraProxy.Testing.Test

  @long_url "https://orders-api-attachments.eu-central.example.test:443/main/erpapplications/projection/v1/TechnicalObjectReferenceAttachmentHandling.svc/TechnicalObjectReferenceSet(LuName='PartCatalog',KeyRef='PART_NO%3D100000002%5E',TechnicalSpecNo=100003)/TechnicalSpecNumericArray"

  setup do
    {:ok, tenant: create_tenant()}
  end

  defp create_exchange(tenant, attrs) do
    defaults = %{
      tenant_id: tenant.id,
      method: "GET",
      url: @long_url,
      status_code: 200,
      request_headers: %{"ALTERNERA-PROXY-TEST-ID" => "long-url"},
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"ok":true}),
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    }

    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  test "a mock is created from a URL longer than the old column limit", %{tenant: tenant} do
    assert String.length("GET " <> @long_url) > 255

    exchange = create_exchange(tenant, %{})

    assert {:ok, test} = AutoMockCreator.create_test(exchange.id, "long-url", tenant.id)

    # Whole, not truncated: the tail is what tells sibling endpoints apart.
    # (The default port is normalized away when the name is built.)
    assert test.name == "GET " <> String.replace(@long_url, ":443", "")
    assert String.length(test.name) > 255
    assert String.ends_with?(test.name, "/TechnicalSpecNumericArray")
  end

  test "sibling URLs that differ only at the end get distinct names", %{tenant: tenant} do
    alpha = String.replace(@long_url, "NumericArray", "AlphaArray")

    {:ok, numeric} =
      tenant
      |> create_exchange(%{})
      |> then(&AutoMockCreator.create_test(&1.id, "seq-1", tenant.id))

    {:ok, other} =
      tenant
      |> create_exchange(%{url: alpha})
      |> then(&AutoMockCreator.create_test(&1.id, "seq-2", tenant.id))

    refute numeric.name == other.name
  end

  test "over-long metadata copied from the exchange is capped, not fatal", %{tenant: tenant} do
    long_agent = "AHC/1.0 " <> String.duplicate("x", 400)
    long_type = "application/json;" <> String.duplicate("a=b;", 100)

    exchange =
      create_exchange(tenant, %{
        request_headers: %{"ALTERNERA-PROXY-TEST-ID" => "long-url", "User-Agent" => long_agent},
        request_content_type: long_type,
        response_content_type: long_type
      })

    assert {:ok, test} = AutoMockCreator.create_test(exchange.id, "long-meta", tenant.id)

    assert String.length(test.user_agent) == 255
    assert String.starts_with?(test.user_agent, "AHC/1.0 ")

    # The prefix is what these are read for, so a tail cut keeps them useful —
    # `build_per_test_body_rule/2` still routes on "application/json".
    assert String.length(test.response_content_type) == 255
    assert String.starts_with?(test.response_content_type, "application/json;")
  end

  test "the UI/MCP create-from-exchange path caps the same fields", %{tenant: tenant} do
    # `Test.create_from_exchange` copies the same three columns and is reached
    # from the monitor, Search and MCP — not just auto-mock.
    exchange =
      create_exchange(tenant, %{
        request_headers: %{
          "ALTERNERA-PROXY-TEST-ID" => "long-url",
          "user-agent" => String.duplicate("u", 400)
        },
        response_content_type: "application/json;" <> String.duplicate("a=b;", 100)
      })

    assert {:ok, test} =
             Test
             |> Ash.Changeset.for_create(
               :create_from_exchange,
               %{exchange_id: exchange.id, type: :mock},
               authorize?: false,
               tenant: tenant.id
             )
             |> Ash.create(authorize?: false, tenant: tenant.id)

    assert String.length(test.user_agent) == 255
    assert String.length(test.response_content_type) == 255
    assert String.length(test.name) > 255, "the long name must survive whole"
  end

  test "cap_metadata/1 leaves short values and non-strings alone" do
    assert Test.cap_metadata("application/json") == "application/json"
    assert Test.cap_metadata(nil) == nil
  end
end
