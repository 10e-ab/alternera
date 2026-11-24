defmodule AlterneraProxy.Resource.AuthorizeTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Resource.Sample
  alias AlterneraProxy.Resource.Sample.Thing
  alias AlterneraProxy.Resource.Test
  alias AlterneraProxy.Resource.Test.Host

  setup context, do: Test.checkout(context)

  test "a package domain authorises every call by default" do
    assert Ash.Domain.Info.authorize(Sample) == :always
    assert Sample.__resource_package__().authorize == :always

    tenant = Test.create_tenant!()

    assert_raise Ash.Error.Forbidden.DomainRequiresAuthorization, fn ->
      Ash.read!(Thing, tenant: tenant, authorize?: false)
    end
  end

  test "the system actor passes the policies under :always" do
    tenant = Test.create_tenant!()
    actor = Host.actor([tenant])

    Thing
    |> Ash.Changeset.for_create(:create, %{code: "SYS", name: "x"}, tenant: tenant, actor: actor)
    |> Ash.create!()

    assert [%{code: "SYS"}] = Ash.read!(Thing, tenant: tenant, actor: %{system: true})
  end

  test "authorize: takes :always or :by_default" do
    assert_raise ArgumentError, ~r/authorize must be :always or :by_default/, fn ->
      Code.compile_string("""
      defmodule AlterneraProxy.Resource.AuthorizeTest.Bad do
        use AlterneraProxy.Resource.Domain, id: "bad_authorize", authorize: :when_requested
      end
      """)
    end
  end
end
