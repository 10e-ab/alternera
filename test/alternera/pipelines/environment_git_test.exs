defmodule Alternera.Pipelines.EnvironmentGitTest do
  @moduledoc """
  A release made live in an environment is written to the git branch of
  the environment after it (`Pipelines.EnvironmentGit`, `Git.write_branch/5`),
  against a bare repository on disk: what the commit holds and who it
  names, a write that changes nothing, files of others on the branch, an
  environment with no branch after it, and a failure.

  async: false — the licence is overridden for the whole node.
  """
  use Alternera.DataCase, async: false

  import Alternera.TestHelpers

  alias Alternera.Licensing
  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.Pipelines.EnvironmentGit
  alias Alternera.Pipelines.EnvironmentReleases
  alias Alternera.Pipelines.EnvironmentSettings
  alias Alternera.Pipelines.Git
  alias Alternera.Pipelines.GitConnections
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineReleaseActivation
  alias Alternera.Pipelines.Releases
  alias Alternera.SettingsCache
  alias Alternera.Testing.Environment

  @moduletag :tmp_dir

  @git_env [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]

  setup %{tmp_dir: dir} do
    Licensing.put_test_override(
      :features,
      Map.merge(Map.new(Licensing.configured_features()), %{environments: true})
    )

    on_exit(fn ->
      Licensing.delete_test_override(:features)
      EnvironmentSettings.clear()
    end)

    tenant = create_tenant()
    user = create_user(%{name: "Ann Example"})
    create_membership(user, tenant, "tenant_admin")
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    bare = Path.join(dir, "releases.git")
    git!(dir, ["init", "-q", "--bare", "--initial-branch=main", bare])

    {:ok, _} =
      GitConnections.put(tenant.id, %{"repository" => "file://" <> bare, "auth" => "none"},
        actor: user
      )

    ctx = %{tenant: tenant, user: user}
    pipeline = create!(ctx, "Orders")

    Map.merge(ctx, %{
      dir: dir,
      bare: bare,
      pipeline: pipeline,
      qa: environment!(ctx, %{name: "QA"}),
      prod: environment!(ctx, %{name: "Prod", git_branch: "release/prod"})
    })
  end

  defp environment!(ctx, attrs) do
    Environment
    |> Ash.Changeset.for_create(:create, Map.put_new(attrs, :source, :releases),
      tenant: ctx.tenant.id
    )
    |> Ash.create!(authorize?: false)
  end

  defp create!(ctx, name) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: ctx.tenant.id,
        name: name,
        host_pattern: "git.example.com",
        priority: 100,
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.create!(tenant: ctx.tenant.id)
  end

  defp ready!(ctx, opts \\ []) do
    {:ok, release} = Releases.create(ctx.tenant.id, ctx.user, opts)
    release
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", args, cd: dir, env: @git_env, stderr_to_stdout: true)
    output
  end

  defp stored(ctx, activation) do
    PipelineReleaseActivation
    |> Ash.get!(activation.id, tenant: ctx.tenant.id, authorize?: false)
  end

  defp show(ctx, rev), do: git!(ctx.dir, ["--git-dir", ctx.bare, "show", rev])

  test "an activation writes the release to the next environment's branch", ctx do
    release = ready!(ctx)

    assert {:ok, activation} =
             EnvironmentReleases.activate(ctx.tenant.id, release.id, ctx.qa.id, ctx.user)

    assert %{git_state: :written, git_branch: "release/prod", git_commit: commit} =
             stored(ctx, activation)

    assert git!(ctx.dir, ["--git-dir", ctx.bare, "rev-parse", "release/prod"]) =~ commit

    tree = git!(ctx.dir, ["--git-dir", ctx.bare, "ls-tree", "-r", "--name-only", commit])
    assert tree =~ "release.yaml"
    assert tree =~ "pipelines/"

    header = show(ctx, "#{commit}:release.yaml")
    assert header =~ "environment: QA"
    assert header =~ "promoted_by: Ann Example"
    refute header =~ "@test.com"

    log = git!(ctx.dir, ["--git-dir", ctx.bare, "log", "-1", "--format=%an <%ae>%n%s", commit])
    assert log =~ "Ann Example <release@alternera.invalid>"
    assert log =~ "from QA"
    # A release without a name leaves no gap in the title.
    refute log =~ "  "

    # The same release again changes nothing on the branch: no commit.
    assert {:ok, again} =
             EnvironmentReleases.activate(ctx.tenant.id, release.id, ctx.qa.id, ctx.user)

    assert %{git_state: :written, git_commit: ^commit} = stored(ctx, again)
  end

  test "files of others on the branch stay; a new release is a new commit", ctx do
    {:ok, _} = EnvironmentReleases.activate(ctx.tenant.id, ready!(ctx).id, ctx.qa.id, ctx.user)

    # Someone adds a README to the branch.
    work = Path.join(ctx.dir, "work")
    git!(ctx.dir, ["clone", "-q", "--branch", "release/prod", ctx.bare, work])
    File.write!(Path.join(work, "README.md"), "Prod releases\n")
    git!(work, ["add", "README.md"])

    git!(work, [
      "-c",
      "user.name=Ops",
      "-c",
      "user.email=ops@example.com",
      "commit",
      "-qm",
      "Readme"
    ])

    git!(work, ["push", "-q", "origin", "HEAD:release/prod"])

    create!(ctx, "Invoices")

    assert {:ok, activation} =
             EnvironmentReleases.activate(ctx.tenant.id, ready!(ctx).id, ctx.qa.id, ctx.user)

    assert %{git_state: :written, git_commit: commit} = stored(ctx, activation)
    tree = git!(ctx.dir, ["--git-dir", ctx.bare, "ls-tree", "-r", "--name-only", commit])
    assert tree =~ "README.md"
    assert tree =~ "pipelines/Invoices.yaml"
    assert git!(ctx.dir, ["--git-dir", ctx.bare, "rev-list", "--count", commit]) =~ "3"
  end

  test "a branch's .gitignore does not leave a release file out", ctx do
    work = Path.join(ctx.dir, "ignoring")
    git!(ctx.dir, ["init", "-q", "--initial-branch=release/prod", work])
    File.write!(Path.join(work, ".gitignore"), "pipelines/\n*.yaml\n")
    git!(work, ["add", ".gitignore"])

    git!(work, [
      "-c",
      "user.name=Ops",
      "-c",
      "user.email=ops@example.com",
      "commit",
      "-qm",
      "Ignore"
    ])

    git!(work, ["push", "-q", ctx.bare, "HEAD:refs/heads/release/prod"])

    {:ok, activation} =
      EnvironmentReleases.activate(ctx.tenant.id, ready!(ctx).id, ctx.qa.id, ctx.user)

    assert %{git_state: :written, git_commit: commit} = stored(ctx, activation)
    tree = git!(ctx.dir, ["--git-dir", ctx.bare, "ls-tree", "-r", "--name-only", commit])
    assert tree =~ "release.yaml"
    assert tree =~ "pipelines/Orders.yaml"
    assert tree =~ ".gitignore"
  end

  test "a write left writing is enqueued again; none after the licence lapses", ctx do
    {:ok, activation} =
      EnvironmentReleases.activate(ctx.tenant.id, ready!(ctx).id, ctx.qa.id, ctx.user)

    # As a node that stopped mid-job leaves it, an hour ago.
    Alternera.Repo.query!(
      "UPDATE pipeline_release_activations SET git_state = 'writing', git_commit = NULL, " <>
        "activated_at = now() - interval '1 hour' WHERE id = $1",
      [Ecto.UUID.dump!(activation.id)]
    )

    # Oban runs jobs inline in tests: the write is done again at once.
    assert {:ok, 1} = EnvironmentGit.recover(ctx.tenant.id)
    assert %{git_state: :written} = stored(ctx, activation)
    assert {:ok, 0} = EnvironmentGit.recover(ctx.tenant.id)

    Licensing.put_test_override(
      :features,
      Map.merge(Map.new(Licensing.configured_features()), %{environments: false})
    )

    assert :ok = EnvironmentGit.write(ctx.tenant.id, ctx.qa.id, activation.id)
    assert %{git_state: nil} = stored(ctx, activation)
  end

  test "nothing is written when the environment after has no branch", ctx do
    release = ready!(ctx)

    # Prod is last: the default environment comes after it.
    assert {:ok, activation} =
             EnvironmentReleases.activate(ctx.tenant.id, release.id, ctx.prod.id, ctx.user)

    assert %{git_state: nil, git_branch: nil} = stored(ctx, activation)
    assert {:ok, nil} = EnvironmentGit.target(ctx.tenant.id, ctx.prod.id)
  end

  test "a failed write is recorded with why", ctx do
    {:ok, _} =
      GitConnections.put(
        ctx.tenant.id,
        %{"repository" => "file://" <> Path.join(ctx.dir, "missing.git")},
        actor: ctx.user
      )

    assert {:ok, activation} =
             EnvironmentReleases.activate(ctx.tenant.id, ready!(ctx).id, ctx.qa.id, ctx.user)

    assert %{git_state: :failed, git_branch: "release/prod", git_error: error} =
             stored(ctx, activation)

    assert error =~ "missing.git"
  end

  test "a write tells the pages and leaves the pipeline caches be", ctx do
    {:ok, activation} =
      EnvironmentReleases.activate(ctx.tenant.id, ready!(ctx).id, ctx.qa.id, ctx.user)

    Phoenix.PubSub.subscribe(Alternera.PubSub, "pipelines:changes")
    Phoenix.PubSub.subscribe(Alternera.PubSub, "pipelines:#{ctx.tenant.id}")

    assert :ok = EnvironmentGit.write(ctx.tenant.id, ctx.qa.id, activation.id)
    tenant_id = ctx.tenant.id
    assert_receive {:pipelines_released, ^tenant_id}
    refute_received {:pipeline_changed, ^tenant_id, _node}
  end

  test "a push the branch refuses is not tried again", ctx do
    # The repository refuses every push, as a protected branch does.
    hook = Path.join([ctx.bare, "hooks", "pre-receive"])
    File.write!(hook, "#!/bin/sh\necho protected >&2\nexit 1\n")
    File.chmod!(hook, 0o755)

    {:ok, activation} =
      EnvironmentReleases.activate(ctx.tenant.id, ready!(ctx).id, ctx.qa.id, ctx.user)

    assert {:cancel, message} = EnvironmentGit.write(ctx.tenant.id, ctx.qa.id, activation.id)
    assert message =~ "protected"
    assert %{git_state: :failed, git_error: ^message} = stored(ctx, activation)
  end

  test "an activation with nothing to write resolves the failure notice", ctx do
    {:ok, _} =
      GitConnections.put(
        ctx.tenant.id,
        %{"repository" => "file://" <> Path.join(ctx.dir, "missing.git")},
        actor: ctx.user
      )

    release = ready!(ctx)
    {:ok, _} = EnvironmentReleases.activate(ctx.tenant.id, release.id, ctx.qa.id, ctx.user)
    reference = EnvironmentGit.notice_reference(:next, ctx.qa.id)
    assert SystemNotifications.fetch_active(reference, tenant_id: ctx.tenant.id)

    # Prod gives up its branch: QA has nothing to write any more.
    ctx.prod
    |> Ash.Changeset.for_update(:update, %{git_branch: nil}, tenant: ctx.tenant.id)
    |> Ash.update!(authorize?: false)

    {:ok, activation} =
      EnvironmentReleases.activate(ctx.tenant.id, release.id, ctx.qa.id, ctx.user)

    assert %{git_state: nil} = stored(ctx, activation)
    refute SystemNotifications.fetch_active(reference, tenant_id: ctx.tenant.id)
  end

  test "a name git would refuse commits as Alternera", ctx do
    {:ok, connection} = GitConnections.get(ctx.tenant.id, actor: ctx.user)

    assert {:ok, %{commit: commit}} =
             Git.write_branch(connection, "release/prod", [{"release.yaml", "a: 1\n"}], %{
               message: "Release",
               author: "<>"
             })

    log = git!(ctx.dir, ["--git-dir", ctx.bare, "log", "-1", "--format=%an", commit])
    assert log =~ "Alternera"
  end
end
