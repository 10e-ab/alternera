defmodule Alternera.Pipelines.GitConnectionTest do
  @moduledoc """
  A tenant's git connection (`GitConnection`, `GitConnections`) and the
  git fields of an environment: what a write refuses, the write-only
  credential, what a change drops, who may write, and Test connection.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Pipelines.GitConnection
  alias Alternera.Pipelines.GitConnections
  alias Alternera.Testing.Environment

  @moduletag :tmp_dir

  @ssh "git@git.example.com:team/releases.git"

  setup do
    tenant = create_tenant()
    admin = create_user()
    create_membership(admin, tenant, "tenant_admin")
    %{tenant: tenant, admin: admin}
  end

  defp put(ctx, params, user \\ nil),
    do: GitConnections.put(ctx.tenant.id, params, actor: user || ctx.admin)

  defp stored(ctx) do
    GitConnection
    |> Ash.read_one!(tenant: ctx.tenant.id, authorize?: false)
  end

  describe "a write" do
    test "keeps the key encrypted and never answers it", ctx do
      assert {:ok, connection} =
               put(ctx, %{"repository" => @ssh, "auth" => "ssh_key", "credential" => "KEY"})

      assert connection.has_credential
      assert connection.poll_interval_seconds == 60
      refute Map.get(connection, :credential) == "KEY"
      assert {:ok, "KEY"} = Alternera.Vault.safe_decrypt(stored(ctx).credential_encrypted)

      # A blank one keeps it; a removal box takes it, and then it is missing.
      assert {:ok, %{has_credential: true}} = put(ctx, %{"credential" => ""})

      assert {:error, error} = put(ctx, %{"clear_credential" => "true"})
      assert Exception.message(error) =~ "an SSH key is needed"
    end

    test "refuses a repository an installation must not reach, or the wrong credential", ctx do
      assert {:error, error} = put(ctx, %{"repository" => "-oProxyCommand=x", "auth" => "none"})
      assert Exception.message(error) =~ "must not start with '-'"

      # A token in the address would be logged, shown and visible to `ps`.
      for address <-
            ~w(https://ci:secret@git.example.com/a.git https://ghp_secret@git.example.com/a.git) do
        assert {:error, error} = put(ctx, %{"repository" => address, "auth" => "none"})
        assert Exception.message(error) =~ "must not hold a password or token"
      end

      assert {:ok, _} =
               put(ctx, %{"repository" => "ssh://git@git.example.com/a.git", "auth" => "none"})

      assert {:error, error} =
               put(ctx, %{
                 "repository" => "https://git.example.com/a.git",
                 "auth" => "ssh_key",
                 "credential" => "KEY"
               })

      assert Exception.message(error) =~ "SSH key needs an ssh repository"

      assert {:error, error} =
               put(ctx, %{"repository" => @ssh, "auth" => "token", "credential" => "T"})

      assert Exception.message(error) =~ "token needs an https repository"

      assert {:error, error} =
               put(ctx, %{"repository" => @ssh, "auth" => "none", "poll_interval_seconds" => 5})

      assert Exception.message(error) =~ "poll_interval_seconds"
    end

    test "a changed repository drops its host keys, a changed kind its credential", ctx do
      {:ok, _} =
        put(ctx, %{
          "repository" => @ssh,
          "auth" => "ssh_key",
          "credential" => "KEY",
          "known_hosts" => "git.example.com ssh-ed25519 AAAA"
        })

      {:ok, moved} = put(ctx, %{"repository" => "git@other.example.com:team/releases.git"})
      assert is_nil(moved.known_hosts)
      assert moved.has_credential

      assert {:error, error} =
               put(ctx, %{"repository" => "https://git.example.com/a.git", "auth" => "token"})

      assert Exception.message(error) =~ "a token is needed"

      {:ok, token} =
        put(ctx, %{
          "repository" => "https://git.example.com/a.git",
          "auth" => "token",
          "credential" => "T"
        })

      assert {:ok, "T"} = Alternera.Vault.safe_decrypt(stored(ctx).credential_encrypted)
      assert token.has_credential
    end

    test "a token's repository moved to another server drops the token", ctx do
      {:ok, _} =
        put(ctx, %{
          "repository" => "https://git.example.com/team/releases.git",
          "auth" => "token",
          "credential" => "T"
        })

      # Another repository on the same server keeps it.
      assert {:ok, %{has_credential: true}} =
               put(ctx, %{"repository" => "https://GIT.example.com/team/other.git"})

      # Another host or port needs the token again: git would send the
      # stored one to whichever server asks.
      for elsewhere <- ~w(https://attacker.example.com/x.git
                         https://git.example.com:8443/team/releases.git) do
        assert {:error, error} = put(ctx, %{"repository" => elsewhere})
        assert Exception.message(error) =~ "a token is needed"
        assert {:ok, "T"} = Alternera.Vault.safe_decrypt(stored(ctx).credential_encrypted)
      end

      assert {:ok, %{has_credential: true}} =
               put(ctx, %{
                 "repository" => "https://attacker.example.com/x.git",
                 "credential" => "NEW"
               })

      assert {:ok, "NEW"} = Alternera.Vault.safe_decrypt(stored(ctx).credential_encrypted)
    end

    test "only a tenant admin, and only with the licence; removing needs no licence", ctx do
      test_admin = create_user()
      create_membership(test_admin, ctx.tenant, "test_admin")

      assert {:error, %Ash.Error.Forbidden{}} =
               put(ctx, %{"repository" => @ssh, "auth" => "none"}, test_admin)

      assert {:ok, _} = put(ctx, %{"repository" => @ssh, "auth" => "none"})

      Alternera.Licensing.put_test_override(:features, %{environments: false})

      assert {:error, %Ash.Error.Forbidden{}} = put(ctx, %{"poll_interval_seconds" => "120"})
      assert :ok = GitConnections.remove(ctx.tenant.id, actor: ctx.admin)
      assert {:ok, nil} = GitConnections.get(ctx.tenant.id, actor: ctx.admin)
    end
  end

  test "a private address is refused on save", ctx do
    assert {:error, error} =
             put(ctx, %{"repository" => "git@10.1.2.3:team/a.git", "auth" => "none"})

    assert Exception.message(error) =~ "loopback or private address"
  end

  test "Test connection lists the branches", %{tmp_dir: dir} = ctx do
    bare = Path.join(dir, "releases.git")

    {_, 0} =
      System.cmd("git", ["init", "--bare", "--initial-branch=main", bare],
        env: [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]
      )

    assert {:error, "No git connection is set up."} =
             GitConnections.test(ctx.tenant.id, actor: ctx.admin)

    {:ok, _} = put(ctx, %{"repository" => "file://" <> bare, "auth" => "none"})
    assert {:ok, []} = GitConnections.test(ctx.tenant.id, actor: ctx.admin)

    # A member who may not write the connection may still test it.
    test_admin = create_user()
    create_membership(test_admin, ctx.tenant, "test_admin")
    assert {:ok, []} = GitConnections.test(ctx.tenant.id, actor: test_admin)
  end

  describe "an environment's git fields" do
    defp environment(ctx, attrs) do
      Environment
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(%{name: "E#{System.unique_integer([:positive])}"}, attrs),
        tenant: ctx.tenant.id,
        actor: ctx.admin
      )
      |> Ash.create()
    end

    test "a branch git takes, once per tenant", ctx do
      assert {:ok, %{git_branch: "release/qa", location: :local, activate_on_arrival: false}} =
               environment(ctx, %{git_branch: "release/qa"})

      assert {:error, error} = environment(ctx, %{git_branch: "release/qa"})
      assert Exception.message(error) =~ "git_branch: is the branch of another environment"

      assert {:error, error} = environment(ctx, %{git_branch: "a..b"})
      assert Exception.message(error) =~ "not a branch name git accepts"

      assert {:ok, %{git_branch: nil}} = environment(ctx, %{git_branch: "  "})
      assert {:ok, %{git_branch: nil}} = environment(ctx, %{})
    end

    test "a remote one needs a branch and takes releases; arrival needs a branch", ctx do
      assert {:error, error} = environment(ctx, %{location: :remote})
      assert Exception.message(error) =~ "is needed by a remote environment"

      assert {:error, error} =
               environment(ctx, %{location: :remote, git_branch: "prod", source: :saves})

      assert Exception.message(error) =~ "saves stay on this installation"

      assert {:error, error} = environment(ctx, %{activate_on_arrival: true})
      assert Exception.message(error) =~ "needs a git branch"

      assert {:ok, %{location: :remote, activate_on_arrival: true}} =
               environment(ctx, %{
                 location: :remote,
                 git_branch: "prod",
                 activate_on_arrival: true
               })
    end
  end
end
