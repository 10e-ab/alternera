defmodule AlterneraProxyWeb.UserDocsResourcePagesTest do
  @moduledoc """
  A resource package's page of the user guide (`UserDocs.ResourcePages`):
  its written page, when the domain declares one, followed by a reference
  generated from its resources, gated by the resources licence.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.ResourceFixtures.Gadgets
  alias AlterneraProxy.Resources.Registry
  alias AlterneraProxyWeb.UserDocs
  alias AlterneraProxyWeb.UserDocs.ResourcePages

  test "the finance package's page is its written page with the reference after it" do
    assert {:ok, page} = UserDocs.fetch("resource-finance")
    assert page.title == "Finance resources"
    assert page.section == "Resource packages"
    assert page.licensed == :resources
    assert page.verified == "0.1.0"
    refute page.generated

    ids = Enum.map(page.toc, &elem(&1, 1))

    assert [
             "currencies",
             "exchange-rates",
             "example-rates",
             "updating-the-rates-every-day",
             "units-of-measure",
             "vat-codes",
             "finance-overview",
             "unit-converter",
             "conversions-over-the-api-and-mcp",
             "in-pipelines",
             "reference" | _
           ] =
             ids

    assert "currencies-1" in ids

    # Limits, references, the lookup key and the routes come from the definitions.
    assert page.html =~ "at most 4"
    assert page.html =~ "matching <code"
    assert page.html =~ "reference to Units of measure"
    assert page.html =~ "/api/json/tenants/{tenant}/resources/finance/currency</code>"
    assert page.html =~ "The unit this one is a multiple of"
    assert page.html =~ ~s(href="/api/json/swaggerui#/finance.currency")
    assert page.html =~ "for at most 300 seconds"
  end

  test "the reader's tenant fills the REST paths" do
    {:ok, page} = UserDocs.fetch("resource-finance")
    tenant_id = Ecto.UUID.generate()
    html = AlterneraProxyWeb.DocsLive.resolve_app_links(page.html, tenant_id, false)

    assert html =~ "/api/json/tenants/#{tenant_id}/resources/finance/currency</code>"
    refute html =~ "{tenant}"
  end

  test "a resource's screen links to the first heading of its label" do
    assert UserDocs.resource_path(Registry.get("finance.currency")) ==
             "/docs/resource-finance#currencies"

    assert UserDocs.resource_path(Registry.get("finance.vat_code")) ==
             "/docs/resource-finance#vat-codes"
  end

  test "a package without a written page gets the reference under generated front matter" do
    assert [page] = ResourcePages.pages([Gadgets])
    assert page.slug == "resource-gadgets"
    assert page.title == "Gadgets resources"
    assert page.section == "Resource packages"
    assert page.licensed == :resources
    assert page.generated
    assert Enum.map(page.toc, &elem(&1, 2)) == ["Reference", "Gadgets"]
  end
end
