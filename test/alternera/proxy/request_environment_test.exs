defmodule Alternera.Proxy.RequestEnvironmentTest do
  @moduledoc """
  The environment a request runs in (`Proxy.RequestEnvironment`): a proxy
  user's `environment_id` over a reverse site's, the `environments` licence
  over both (the built-in Saved environment aside, which every tenant runs
  requests in), the cache and what drops it, and the writes that set it.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Licensing
  alias Alternera.Proxy.Interceptors.PipelineHook
  alias Alternera.Proxy.RequestEnvironment
  alias Alternera.ReverseProxyTestHelpers
  alias Alternera.TestHelpers
  alias Alternera.Testing.Environment

  setup do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user()
    TestHelpers.create_membership(admin, tenant, "tenant_admin")
    set_licence(true)

    {:ok, saved} = Environment.saved(tenant.id)

    {:ok,
     tenant: tenant,
     admin: admin,
     saved: saved,
     qa: environment(tenant, "QA"),
     prod: environment(tenant, "Prod")}
  end

  defp set_licence(enabled?) do
    features = Map.new(Licensing.configured_features())

    Licensing.put_test_override(
      :features,
      Map.merge(features, %{environments: enabled?, reverse_proxy: true, client_auth: true})
    )
  end

  defp environment(tenant, name) do
    Environment
    |> Ash.Changeset.for_create(:create, %{tenant_id: tenant.id, name: name})
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp site(tenant, attrs \\ %{}) do
    site =
      ReverseProxyTestHelpers.create_reverse_site!(tenant,
        hostname: "env-#{System.unique_integer([:positive])}.test",
        upstream_port: 9
      )

    if attrs == %{}, do: site, else: update!(site, tenant, attrs)
  end

  defp update!(record, tenant, attrs) do
    record
    |> Ash.Changeset.for_update(:update, attrs, tenant: tenant.id, authorize?: false)
    |> Ash.update!(authorize?: false, tenant: tenant.id)
  end

  # A site's policy reads the actor's current tenant.
  defp update_as(record, actor, tenant, attrs) do
    actor = Map.put(actor, :current_tenant_id, tenant.id)

    record
    |> Ash.Changeset.for_update(:update, attrs, actor: actor, tenant: tenant.id)
    |> Ash.update(actor: actor, authorize?: true, tenant: tenant.id)
  end

  describe "put/2 for a replay's choice" do
    test "the chosen environment wins over the site's; a chosen none is none", ctx do
      site = site(ctx.tenant, %{environment_id: ctx.prod.id})

      assert %{environment_id: qa} =
               RequestEnvironment.put(%{chosen_environment: %{id: ctx.qa.id}}, site.id)

      assert qa == ctx.qa.id

      none = RequestEnvironment.put(%{chosen_environment: %{id: nil}}, site.id)
      refute Map.has_key?(none, :environment_id)
      assert RequestEnvironment.forget(none) == none
    end

    test "without the licence the choice gives none, but for Saved", ctx do
      set_licence(false)
      auth_info = RequestEnvironment.put(%{chosen_environment: %{id: ctx.qa.id}}, nil)
      refute Map.has_key?(auth_info, :environment_id)

      assert %{environment_id: id} =
               RequestEnvironment.put(%{chosen_environment: %{id: ctx.saved.id}}, nil)

      assert id == ctx.saved.id
    end
  end

  describe "resolve/2" do
    test "the proxy user's environment wins over the site's", ctx do
      user = TestHelpers.create_proxy_user(ctx.tenant, %{environment_id: ctx.qa.id})
      site = site(ctx.tenant, %{environment_id: ctx.prod.id})

      assert RequestEnvironment.resolve(user.id, site.id) == ctx.qa.id
    end

    test "a proxy user without one takes the site's", ctx do
      user = TestHelpers.create_proxy_user(ctx.tenant)
      site = site(ctx.tenant, %{environment_id: ctx.prod.id})

      assert RequestEnvironment.resolve(user.id, site.id) == ctx.prod.id
      assert RequestEnvironment.resolve(nil, site.id) == ctx.prod.id
      assert RequestEnvironment.resolve(user.id, nil) == nil
    end

    test "nothing named gives none", ctx do
      assert RequestEnvironment.resolve(nil, nil) == nil
      assert RequestEnvironment.resolve(nil, site(ctx.tenant).id) == nil
    end

    test "without the licence a request runs in Saved alone", ctx do
      user = TestHelpers.create_proxy_user(ctx.tenant, %{environment_id: ctx.qa.id})
      saved_user = TestHelpers.create_proxy_user(ctx.tenant, %{environment_id: ctx.saved.id})
      site = site(ctx.tenant, %{environment_id: ctx.saved.id})
      set_licence(false)

      assert RequestEnvironment.resolve(user.id, nil) == nil
      assert RequestEnvironment.resolve(saved_user.id, nil) == ctx.saved.id
      # A user's choice the licence no longer covers gives way to the site's.
      assert RequestEnvironment.resolve(user.id, site.id) == ctx.saved.id
      assert RequestEnvironment.builtin?(ctx.saved.id)
      refute RequestEnvironment.builtin?(ctx.qa.id)
    end

    test "changing a proxy user's environment applies on the next request", ctx do
      user = TestHelpers.create_proxy_user(ctx.tenant, %{environment_id: ctx.qa.id})
      assert RequestEnvironment.resolve(user.id, nil) == ctx.qa.id

      update!(user, ctx.tenant, %{environment_id: ctx.prod.id})
      assert RequestEnvironment.resolve(user.id, nil) == ctx.prod.id
    end

    test "changing a site's environment applies on the next request", ctx do
      site = site(ctx.tenant, %{environment_id: ctx.qa.id})
      assert RequestEnvironment.resolve(nil, site.id) == ctx.qa.id

      update!(site, ctx.tenant, %{environment_id: nil})
      assert RequestEnvironment.resolve(nil, site.id) == nil
    end

    test "deleting an environment clears it from users and sites", ctx do
      user = TestHelpers.create_proxy_user(ctx.tenant, %{environment_id: ctx.qa.id})
      site = site(ctx.tenant, %{environment_id: ctx.qa.id})
      assert RequestEnvironment.resolve(user.id, site.id) == ctx.qa.id

      Ash.destroy!(ctx.qa, authorize?: false, tenant: ctx.tenant.id)

      assert RequestEnvironment.resolve(user.id, site.id) == nil

      assert Ash.get!(Alternera.Accounts.ProxyUser, user.id,
               authorize?: false,
               tenant: ctx.tenant.id
             ).environment_id == nil
    end
  end

  describe "setting it" do
    test "a tenant admin sets a proxy user's and a site's under the licence", ctx do
      user = TestHelpers.create_proxy_user(ctx.tenant)

      assert {:ok, %{environment_id: id}} =
               update_as(user, ctx.admin, ctx.tenant, %{environment_id: ctx.qa.id})

      assert id == ctx.qa.id

      assert {:ok, %{environment_id: ^id}} =
               update_as(site(ctx.tenant), ctx.admin, ctx.tenant, %{environment_id: id})
    end

    test "without the licence setting one is forbidden, clearing it is not", ctx do
      user = TestHelpers.create_proxy_user(ctx.tenant, %{environment_id: ctx.qa.id})
      site = site(ctx.tenant, %{environment_id: ctx.qa.id})
      set_licence(false)

      assert {:error, %Ash.Error.Forbidden{}} =
               update_as(user, ctx.admin, ctx.tenant, %{environment_id: ctx.prod.id})

      assert {:error, %Ash.Error.Forbidden{}} =
               update_as(site, ctx.admin, ctx.tenant, %{environment_id: ctx.prod.id})

      assert {:ok, %{environment_id: nil}} =
               update_as(user, ctx.admin, ctx.tenant, %{environment_id: nil})

      assert {:ok, %{environment_id: nil}} =
               update_as(site, ctx.admin, ctx.tenant, %{environment_id: nil})
    end

    test "without the licence Saved can be set", ctx do
      set_licence(false)
      saved_id = ctx.saved.id

      assert {:ok, %{environment_id: ^saved_id}} =
               update_as(TestHelpers.create_proxy_user(ctx.tenant), ctx.admin, ctx.tenant, %{
                 environment_id: saved_id
               })

      assert {:ok, %{environment_id: ^saved_id}} =
               update_as(site(ctx.tenant), ctx.admin, ctx.tenant, %{environment_id: saved_id})
    end

    test "another tenant's environment is refused", ctx do
      other = TestHelpers.create_tenant()
      theirs = environment(other, "Theirs")
      user = TestHelpers.create_proxy_user(ctx.tenant)

      assert {:error, %Ash.Error.Invalid{} = error} =
               update_as(user, ctx.admin, ctx.tenant, %{environment_id: theirs.id})

      assert Exception.message(error) =~ "same tenant"

      assert {:error, %Ash.Error.Invalid{}} =
               update_as(site(ctx.tenant), ctx.admin, ctx.tenant, %{environment_id: theirs.id})
    end

    test "a remote environment is refused: its requests are served elsewhere", ctx do
      remote =
        update!(ctx.prod, ctx.tenant, %{location: :remote, git_branch: "release/prod"})

      user = TestHelpers.create_proxy_user(ctx.tenant)

      assert {:error, %Ash.Error.Invalid{} = error} =
               update_as(user, ctx.admin, ctx.tenant, %{environment_id: remote.id})

      assert Exception.message(error) =~ "runs on another installation"

      assert {:error, %Ash.Error.Invalid{}} =
               update_as(site(ctx.tenant), ctx.admin, ctx.tenant, %{environment_id: remote.id})
    end

    test "an environment that sites or proxy users run in cannot turn remote", ctx do
      site(ctx.tenant, %{environment_id: ctx.qa.id})
      TestHelpers.create_proxy_user(ctx.tenant, %{environment_id: ctx.qa.id})
      TestHelpers.create_proxy_user(ctx.tenant, %{environment_id: ctx.qa.id})

      assert {:error, %Ash.Error.Invalid{} = error} =
               ctx.qa
               |> Ash.Changeset.for_update(
                 :update,
                 %{location: :remote, git_branch: "release/qa"},
                 tenant: ctx.tenant.id
               )
               |> Ash.update(authorize?: false)

      assert Exception.message(error) =~
               "it is the environment of 1 reverse site and 2 proxy users here"
    end

    test "compiling is for an environment that runs releases", ctx do
      assert {:error, %Ash.Error.Invalid{} = error} =
               ctx.qa
               |> Ash.Changeset.for_update(:update, %{source: :saves, compile_releases: true},
                 tenant: ctx.tenant.id
               )
               |> Ash.update(authorize?: false)

      assert Exception.message(error) =~ "runs what is saved"
    end
  end

  test "the exchange's execution rows carry its environment" do
    id = "0192f3a0-0000-7000-8000-0000000000cc"

    assert %{environment_id: raw} = PipelineHook.exchange_outcome(%{environment_id: id})
    assert raw == Ecto.UUID.dump!(id)
    assert %{environment_id: nil} = PipelineHook.exchange_outcome(%{})
  end
end
