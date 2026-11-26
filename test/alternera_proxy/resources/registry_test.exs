defmodule AlterneraProxy.Resources.RegistryTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.ResourceFixtures.OldSdk
  alias AlterneraProxy.ResourceFixtures.SameId
  alias AlterneraProxy.ResourceFixtures.Twice
  alias AlterneraProxy.Resources.Finance
  alias AlterneraProxy.Resources.Registry

  test "all/0 lists the configured package's resources as registry entries" do
    assert Registry.domains() == [Finance]

    names = Enum.map(Registry.all(), & &1.name)

    assert names == [
             "finance.currency",
             "finance.exchange_rate",
             "finance.unit_of_measure",
             "finance.vat_code"
           ]

    entry = Registry.get("finance.currency")

    assert %{
             package_id: "finance",
             resource_id: "currency",
             module: Finance.Currency,
             domain: Finance,
             label: "Currencies",
             list_fields: [:code, :name, :decimals],
             lookup_key: :code,
             expose: %{
               api: [:index, :get, :post, :patch, :delete],
               mcp: [:read, :create, :update]
             },
             screen: nil,
             cache: %{ttl_ms: 300_000},
             version_module: Finance.Currency.Version
           } = entry

    assert Registry.get("finance.vat_code").cache == %{ttl_ms: 60_000}
    assert Registry.get("finance.unit_of_measure").cache == nil

    assert Registry.get("finance.nope") == nil
  end

  test "check_configured! accepts the configured packages" do
    assert Registry.check_configured!([Finance]) == :ok
  end

  test "check_configured! refuses a module that is not a resource package" do
    assert_raise ArgumentError, ~r/not a resource package/, fn ->
      Registry.check_configured!([AlterneraProxy.Pipelines])
    end
  end

  test "check_configured! refuses a package written against another contract major" do
    assert_raise ArgumentError, ~r/written against resource contract 2/, fn ->
      Registry.check_configured!([Finance, OldSdk])
    end
  end

  test "check_configured! refuses a package id used twice" do
    assert_raise ArgumentError, ~r/reuse the package ids \["finance"\]/, fn ->
      Registry.check_configured!([Finance, SameId])
    end
  end

  test "check_configured! refuses a resource name used twice" do
    assert_raise ArgumentError, ~r/reuse the resource names \["twice.same"\]/, fn ->
      Registry.check_configured!([Twice])
    end
  end

  test "check_build! refuses a runtime list that differs from the build's" do
    assert Registry.check_build!([Finance]) == :ok

    assert_raise ArgumentError, ~r/differ from the ones this build was compiled with/, fn ->
      Registry.check_build!([])
    end
  end
end
