defmodule AlterneraProxy.Mcp.TrustedIssuerToolsTest do
  @moduledoc """
  The MCP tools for trusted issuers and a proxy user's JWT subjects. The
  tools run without authorization, so the `client_auth` licence is checked
  by the tools themselves.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers, only: [create_tenant: 1, create_proxy_user: 2]

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Mcp.AdminTools
  alias AlterneraProxy.TestHelpers

  setup do
    tenant = create_tenant(%{})
    set_licence(true)
    {:ok, tenant: tenant, actor: TestHelpers.member_with_key(tenant, :tenant_admin)}
  end

  defp set_licence(enabled?) do
    features = Map.new(Licensing.configured_features())
    Licensing.put_test_override(:features, Map.put(features, :client_auth, enabled?))
  end

  defp run(action, args, ctx) do
    AdminTools
    |> Ash.ActionInput.for_action(action, args, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  defp create_issuer(ctx, extra \\ %{}) do
    run(
      :create_trusted_issuer,
      Map.merge(
        %{
          name: "idp",
          issuer: "https://idp.example.com/",
          jwks_url: "https://idp.example.com/jwks",
          audiences: ["orders-api"]
        },
        extra
      ),
      ctx
    )
  end

  test "an issuer is created, listed, changed and deleted", ctx do
    assert {:ok, %{id: id, subject_claim: "sub", accept_unmapped_subjects: false}} =
             create_issuer(ctx, %{groups_claim: "groups"})

    assert {:ok, %{count: 1, trusted_issuers: [%{id: ^id}]}} =
             run(:list_trusted_issuers, %{}, ctx)

    assert {:ok, %{name: "renamed", groups_claim: "groups"}} =
             run(:update_trusted_issuer, %{trusted_issuer_id: id, name: "renamed"}, ctx)

    assert {:ok, %{subject_claim: "client_id", groups_claim: nil}} =
             run(
               :update_trusted_issuer,
               %{trusted_issuer_id: id, subject_claim: "client_id", groups_claim: ""},
               ctx
             )

    assert {:ok, %{deleted: true}} = run(:delete_trusted_issuer, %{trusted_issuer_id: id}, ctx)
    assert {:ok, %{count: 0}} = run(:list_trusted_issuers, %{}, ctx)
  end

  test "an introspection issuer is created with an auth profile and changed", ctx do
    profile =
      AlterneraProxy.Testing.AuthProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "introspector",
          host_pattern: "idp.example.com",
          grant_type: :oauth2_client_credentials,
          token_url: "https://idp.example.com/token",
          client_id: "gate",
          client_secret: "s3cret"
        },
        tenant: ctx.tenant.id
      )
      |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)

    assert {:error, error} = create_issuer(ctx, %{kind: :introspection, jwks_url: nil})
    assert inspect(error) =~ "introspection_url"

    assert {:ok,
            %{
              id: id,
              kind: :introspection,
              jwks_url: nil,
              introspection_url: "https://idp.example.com/introspect",
              introspection_cache_s: 30
            }} =
             create_issuer(ctx, %{
               kind: :introspection,
               jwks_url: nil,
               introspection_url: "https://idp.example.com/introspect",
               introspection_auth_profile_id: profile.id
             })

    assert {:ok, %{introspection_cache_s: 0, introspection_auth_profile_id: profile_id}} =
             run(:update_trusted_issuer, %{trusted_issuer_id: id, introspection_cache_s: 0}, ctx)

    assert profile_id == profile.id
  end

  test "a key set URL in the clear is refused", ctx do
    assert {:error, error} = create_issuer(ctx, %{jwks_url: "http://idp.example.com/jwks"})
    assert inspect(error) =~ "https"
  end

  test "a subject is mapped to a proxy user, listed and removed", ctx do
    {:ok, %{id: issuer_id}} = create_issuer(ctx)
    user = create_proxy_user(ctx.tenant, %{auth_methods: []})

    assert {:ok, %{id: subject_id, subject: "client-42"}} =
             run(
               :create_proxy_user_jwt_subject,
               %{proxy_user_id: user.id, trusted_issuer_id: issuer_id, subject: "client-42"},
               ctx
             )

    assert {:ok, %{count: 1}} = run(:list_proxy_user_jwt_subjects, %{proxy_user_id: user.id}, ctx)

    assert {:ok, %{deleted: true}} =
             run(:delete_proxy_user_jwt_subject, %{subject_id: subject_id}, ctx)
  end

  test "another tenant's issuer cannot be mapped", ctx do
    other = create_tenant(%{})
    other_ctx = %{tenant: other, actor: TestHelpers.member_with_key(other, :tenant_admin)}
    {:ok, %{id: foreign_id}} = create_issuer(other_ctx)
    user = create_proxy_user(ctx.tenant, %{auth_methods: []})

    assert {:error, _} =
             run(
               :create_proxy_user_jwt_subject,
               %{proxy_user_id: user.id, trusted_issuer_id: foreign_id, subject: "x"},
               ctx
             )
  end

  describe "without the client_auth licence" do
    setup ctx do
      {:ok, issuer} = create_issuer(ctx)
      set_licence(false)
      {:ok, issuer: issuer}
    end

    test "creating an issuer or a mapping, or changing what it trusts, is refused", ctx do
      assert {:error, error} = create_issuer(ctx, %{issuer: "https://other.example.com/"})
      assert inspect(error) =~ "client_auth"

      user = create_proxy_user(ctx.tenant, %{auth_methods: [:password]})

      assert {:error, error} =
               run(
                 :create_proxy_user_jwt_subject,
                 %{proxy_user_id: user.id, trusted_issuer_id: ctx.issuer.id, subject: "x"},
                 ctx
               )

      assert inspect(error) =~ "client_auth"

      assert {:error, error} =
               run(
                 :update_trusted_issuer,
                 %{trusted_issuer_id: ctx.issuer.id, audiences: ["other"]},
                 ctx
               )

      assert inspect(error) =~ "client_auth"
    end

    test "renaming, turning off and deleting stay free", ctx do
      assert {:ok, %{name: "old idp", active: false}} =
               run(
                 :update_trusted_issuer,
                 %{trusted_issuer_id: ctx.issuer.id, name: "old idp", active: false},
                 ctx
               )

      assert {:ok, %{deleted: true}} =
               run(:delete_trusted_issuer, %{trusted_issuer_id: ctx.issuer.id}, ctx)
    end
  end

  describe "caller assertion keys" do
    test "show the issuer and key set URL, and rotate without the licence", ctx do
      set_licence(false)
      tenant_id = ctx.tenant.id

      assert {:ok, %{issuer: issuer, key_set_url: url, signing_key: nil}} =
               run(:get_caller_assertion_keys, %{}, ctx)

      assert issuer =~ "/.well-known/alternera/#{tenant_id}"
      assert url == issuer <> "/jwks.json"

      assert {:ok, %{signing_key: %{kid: kid, algorithm: "ES256"}}} =
               run(:rotate_caller_signing_key, %{}, ctx)

      assert {:ok, %{signing_key: %{kid: ^kid}}} = run(:get_caller_assertion_keys, %{}, ctx)
    end
  end
end
