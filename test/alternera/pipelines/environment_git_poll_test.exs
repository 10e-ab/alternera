defmodule Alternera.Pipelines.EnvironmentGitPollTest do
  @moduledoc """
  A release on the branch of an environment that runs here is imported as
  ready (`Pipelines.EnvironmentGitPoll`, step 5d): written by one tenant
  through `EnvironmentGit`, as the installation before would, and read by
  another, as the installation that runs the environment. Against a bare
  repository on disk: the import, a commit already settled, activation on
  arrival, release control off, a commit written here, a commit that
  changes nothing of the release, and a branch that cannot be read. And
  step 5e: edits made here that an import saves over, and a hotfix made
  live here written back to the branch.

  async: false — the licence is overridden for the whole node.
  """
  use Alternera.DataCase, async: false

  import Alternera.TestHelpers

  alias Alternera.Licensing
  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.Pipelines.EnvironmentGit
  alias Alternera.Pipelines.EnvironmentGitPoll
  alias Alternera.Pipelines.EnvironmentReleases
  alias Alternera.Pipelines.EnvironmentSettings
  alias Alternera.Pipelines.GitConnections
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineRelease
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

    bare = Path.join(dir, "releases.git")
    git!(dir, ["init", "-q", "--bare", "--initial-branch=main", bare])

    # The installation that writes: QA here, Prod elsewhere.
    writer = tenant!(bare, "Wanda Writer")
    create!(writer, "Orders")
    qa = environment!(writer, %{name: "QA"})
    remote = environment!(writer, %{name: "Prod", location: :remote, git_branch: "release/prod"})

    # The installation that runs Prod.
    reader = tenant!(bare, "Rita Reader")
    prod = environment!(reader, %{name: "Prod", git_branch: "release/prod"})

    %{
      dir: dir,
      bare: bare,
      writer: Map.merge(writer, %{qa: qa, remote: remote}),
      reader: Map.put(reader, :prod, prod)
    }
  end

  defp tenant!(bare, name) do
    tenant = create_tenant()
    user = create_user(%{name: name})
    create_membership(user, tenant, "tenant_admin")
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    {:ok, tenant} = Releases.turn_on(tenant, user)

    {:ok, _} =
      GitConnections.put(tenant.id, %{"repository" => "file://" <> bare, "auth" => "none"},
        actor: user
      )

    %{tenant: tenant, user: user}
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
        host_pattern: "poll.example.com",
        priority: 100,
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.create!(tenant: ctx.tenant.id)
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", args, cd: dir, env: @git_env, stderr_to_stdout: true)
    output
  end

  # The writer makes a new release live in QA: it lands on release/prod.
  defp write!(ctx, opts \\ []) do
    {:ok, release} = Releases.create(ctx.writer.tenant.id, ctx.writer.user, opts)

    {:ok, _activation} =
      EnvironmentReleases.activate(
        ctx.writer.tenant.id,
        release.id,
        ctx.writer.qa.id,
        ctx.writer.user
      )

    String.trim(git!(ctx.dir, ["--git-dir", ctx.bare, "rev-parse", "release/prod"]))
  end

  # The releases that came from git (turning release control on makes one
  # of its own).
  defp releases(ctx) do
    PipelineRelease
    |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)
    |> Enum.filter(& &1.imported_from)
  end

  defp read_row(ctx) do
    %{rows: rows} =
      Alternera.Repo.query!(
        "SELECT commit, state, release_id::text, error, branch, replaced " <>
          "FROM environment_git_reads WHERE environment_id = $1",
        [Ecto.UUID.dump!(ctx.prod.id)]
      )

    case rows do
      [[commit, state, release_id, error, branch, replaced]] ->
        %{
          commit: commit,
          state: state,
          release_id: release_id,
          error: error,
          branch: branch,
          replaced: replaced
        }

      [] ->
        nil
    end
  end

  defp activations(ctx) do
    PipelineReleaseActivation |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)
  end

  defp notice?(ctx) do
    reference = EnvironmentGitPoll.notice_reference(ctx.prod.id)
    SystemNotifications.fetch_active(reference, tenant_id: ctx.tenant.id) != nil
  end

  test "a new release on the branch is imported as ready, once", ctx do
    commit = write!(ctx)

    assert :ok = EnvironmentGitPoll.read(ctx.reader.tenant.id)
    assert [release] = releases(ctx.reader)
    assert release.activated_at == nil
    assert release.imported_from["source"]["environment"] == "QA"
    assert release.imported_from["source"]["promoted_by"] == "Wanda Writer"
    assert %{commit: ^commit, state: "imported", error: nil} = read_row(ctx.reader)
    assert read_row(ctx.reader).release_id == release.id
    assert activations(ctx.reader) == []

    # The same commit again: nothing new.
    assert :ok = EnvironmentGitPoll.read(ctx.reader.tenant.id)
    assert [_one] = releases(ctx.reader)
  end

  # Saves the reader's Orders: an edit made on the installation that runs
  # Prod.
  # A priority other than its own, so the save always changes it and
  # takes a new revision.
  defp edit!(ctx) do
    orders =
      Pipeline
      |> Ash.read!(tenant: ctx.tenant.id, authorize?: false)
      |> Enum.find(&(&1.name == "Orders"))

    orders
    |> Ash.Changeset.for_update(
      :update,
      %{priority: rem(orders.priority, 999) + 1},
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.update!()
  end

  defp edited?(ctx, pipeline) do
    {:ok, baselines} = EnvironmentReleases.branch_baselines(ctx.tenant.id)
    pipeline.revision > baselines[ctx.prod.id][pipeline.id]
  end

  defp head(ctx, branch),
    do: String.trim(git!(ctx.dir, ["--git-dir", ctx.bare, "rev-parse", branch]))

  test "an import over edits made here names them", ctx do
    commit = write!(ctx)
    EnvironmentGitPoll.read(ctx.reader.tenant.id)

    assert [%{imported_from: %{"git" => git}}] = releases(ctx.reader)
    assert git == %{"branch" => "release/prod", "commit" => commit}
    assert %{replaced: []} = read_row(ctx.reader)

    edited = edit!(ctx.reader)
    assert edited?(ctx.reader, edited)

    write!(ctx, version: "2.0.0")
    EnvironmentGitPoll.read(ctx.reader.tenant.id)

    assert %{state: "imported", replaced: ["Orders"]} = read_row(ctx.reader)
    assert notice?(ctx.reader)

    reference = EnvironmentGitPoll.notice_reference(ctx.reader.prod.id)

    assert SystemNotifications.fetch_active(reference, tenant_id: ctx.reader.tenant.id).message =~
             "saved over edits made here to Orders"

    # The branch holds it again: no longer edited here.
    [orders] = Ash.read!(Pipeline, tenant: ctx.reader.tenant.id, authorize?: false)
    refute edited?(ctx.reader, orders)

    # A commit that brings nothing new keeps the replaced edits named.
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

    EnvironmentGitPoll.read(ctx.reader.tenant.id)
    assert %{state: "skipped", replaced: ["Orders"]} = read_row(ctx.reader)
    assert notice?(ctx.reader)
  end

  test "a release of one pipeline leaves the others' edits marked", ctx do
    invoices = create!(ctx.writer, "Invoices")
    write!(ctx)
    EnvironmentGitPoll.read(ctx.reader.tenant.id)

    # QA promotes Orders alone; Prod's edit to Invoices stays an edit.
    orders =
      Enum.find(
        Ash.read!(Pipeline, tenant: ctx.writer.tenant.id, authorize?: false),
        &(&1.name == "Orders")
      )

    edit!(ctx.writer)
    write!(ctx, pipeline_ids: [orders.id])

    reader_invoices =
      Pipeline
      |> Ash.read!(tenant: ctx.reader.tenant.id, authorize?: false)
      |> Enum.find(&(&1.name == "Invoices"))
      |> Ash.Changeset.for_update(:update, %{priority: 3},
        tenant: ctx.reader.tenant.id,
        actor: ctx.reader.user
      )
      |> Ash.update!()

    EnvironmentGitPoll.read(ctx.reader.tenant.id)
    assert %{state: "imported", replaced: []} = read_row(ctx.reader)
    assert edited?(ctx.reader, reader_invoices)
    assert invoices.name == "Invoices"
  end

  test "a hotfix made live here goes back to the branch, and its commit is skipped", ctx do
    write!(ctx)
    EnvironmentGitPoll.read(ctx.reader.tenant.id)
    [imported] = releases(ctx.reader)

    # The imported release made live in Prod does not go back.
    {:ok, activation} =
      EnvironmentReleases.activate(
        ctx.reader.tenant.id,
        imported.id,
        ctx.reader.prod.id,
        ctx.reader.user
      )

    assert %{write_back_state: nil} = stored(ctx.reader, activation)

    edited = edit!(ctx.reader)
    {:ok, hotfix} = Releases.create(ctx.reader.tenant.id, ctx.reader.user, version: "1.0.1")

    {:ok, activation} =
      EnvironmentReleases.activate(
        ctx.reader.tenant.id,
        hotfix.id,
        ctx.reader.prod.id,
        ctx.reader.user
      )

    assert %{
             write_back_state: :written,
             write_back_branch: "release/prod",
             write_back_commit: commit,
             git_state: nil
           } = stored(ctx.reader, activation)

    assert head(ctx, "release/prod") == commit

    header = git!(ctx.dir, ["--git-dir", ctx.bare, "show", "#{commit}:release.yaml"])
    assert header =~ "environment: Prod"
    assert header =~ "promoted_by: Rita Reader"
    assert header =~ "1.0.1"

    # On the branch now: no longer edited here, and the poll skips it.
    refute edited?(ctx.reader, edited)
    EnvironmentGitPoll.read(ctx.reader.tenant.id)
    assert %{commit: ^commit, state: "skipped"} = read_row(ctx.reader)
    assert [_imported] = releases(ctx.reader)
  end

  test "a write back waits while the branch holds a release not read here", ctx do
    commit = write!(ctx)
    {:ok, hotfix} = Releases.create(ctx.reader.tenant.id, ctx.reader.user, version: "0.9.1")

    {:ok, activation} =
      EnvironmentReleases.activate(
        ctx.reader.tenant.id,
        hotfix.id,
        ctx.reader.prod.id,
        ctx.reader.user
      )

    assert %{write_back_state: :failed, write_back_error: error} = stored(ctx.reader, activation)
    assert error =~ "not yet read here"
    assert head(ctx, "release/prod") == commit

    reference = EnvironmentGit.notice_reference(:back, ctx.reader.prod.id)
    assert SystemNotifications.fetch_active(reference, tenant_id: ctx.reader.tenant.id)

    # Read here, the release on the branch may be written over.
    EnvironmentGitPoll.read(ctx.reader.tenant.id)
    assert %{state: "imported"} = read_row(ctx.reader)

    assert :ok =
             EnvironmentGit.write_back(ctx.reader.tenant.id, ctx.reader.prod.id, activation.id)

    assert %{write_back_state: :written, write_back_commit: written} =
             stored(ctx.reader, activation)

    assert head(ctx, "release/prod") == written
    refute SystemNotifications.fetch_active(reference, tenant_id: ctx.reader.tenant.id)
  end

  defp column(ctx, environment) do
    {:ok, columns} = EnvironmentReleases.overview(ctx.tenant.id)
    Enum.find(columns, &(&1.key == environment.id))
  end

  defp remote_row(ctx) do
    %{rows: rows} =
      Alternera.Repo.query!(
        "SELECT commit, state, release_id::text, release_info FROM environment_git_reads " <>
          "WHERE environment_id = $1",
        [Ecto.UUID.dump!(ctx.remote.id)]
      )

    case rows do
      [[commit, state, release_id, info]] ->
        %{commit: commit, state: state, release_id: release_id, release_info: info}

      [] ->
        nil
    end
  end

  test "a remote environment's column shows what was written to its branch", ctx do
    {:ok, release} = Releases.create(ctx.writer.tenant.id, ctx.writer.user, version: "1.0.0")

    {:ok, _} =
      EnvironmentReleases.activate(
        ctx.writer.tenant.id,
        release.id,
        ctx.writer.qa.id,
        ctx.writer.user
      )

    prod = column(ctx.writer, ctx.writer.remote)
    assert prod.release.id == release.id
    assert prod.elsewhere == nil
    assert prod.baseline == nil
    assert prod.items == release.selection

    commit = head(ctx, "release/prod")
    EnvironmentGitPoll.read(ctx.writer.tenant.id)

    assert %{commit: ^commit, state: "seen", release_id: release_id, release_info: nil} =
             remote_row(ctx.writer)

    assert release_id == release.id
    assert column(ctx.writer, ctx.writer.remote).release.id == release.id
  end

  test "a hotfix on a remote branch is made elsewhere until it is taken in", ctx do
    write!(ctx)
    EnvironmentGitPoll.read(ctx.reader.tenant.id)

    edit!(ctx.reader)
    {:ok, hotfix} = Releases.create(ctx.reader.tenant.id, ctx.reader.user, version: "1.0.1")

    {:ok, _} =
      EnvironmentReleases.activate(
        ctx.reader.tenant.id,
        hotfix.id,
        ctx.reader.prod.id,
        ctx.reader.user
      )

    commit = head(ctx, "release/prod")
    EnvironmentGitPoll.read(ctx.writer.tenant.id)

    assert %{state: "seen", release_id: nil, release_info: info} = remote_row(ctx.writer)
    assert info["version"] == "1.0.1"
    assert EnvironmentGitPoll.release_origin(info) == "made live in Prod by Rita Reader"

    prod = column(ctx.writer, ctx.writer.remote)
    assert prod.release == nil
    assert prod.elsewhere["version"] == "1.0.1"

    reference = EnvironmentGitPoll.notice_reference(ctx.writer.remote.id)
    assert SystemNotifications.fetch_active(reference, tenant_id: ctx.writer.tenant.id)

    # QA's next release would write over it: refused, the hotfix stays.
    {:ok, next} = Releases.create(ctx.writer.tenant.id, ctx.writer.user, version: "1.1.0")

    {:ok, activation} =
      EnvironmentReleases.activate(
        ctx.writer.tenant.id,
        next.id,
        ctx.writer.qa.id,
        ctx.writer.user
      )

    assert %{git_state: :failed, git_error: error} = stored(ctx.writer, activation)
    assert error =~ "made on another installation"
    assert head(ctx, "release/prod") == commit

    # Not taken in over a commit other than the one shown, nor while
    # release control is off (it would make the pipelines live at once).
    assert {:error, moved} =
             EnvironmentGitPoll.take_in(
               ctx.writer.tenant.id,
               ctx.writer.remote.id,
               ctx.writer.user,
               "0000000"
             )

    assert moved =~ "release/prod has moved since it was read"

    {:ok, tenant} = Releases.turn_off(ctx.writer.tenant, ctx.writer.user)

    assert {:error, "Release control is off" <> _} =
             EnvironmentGitPoll.take_in(tenant.id, ctx.writer.remote.id, ctx.writer.user, commit)

    {:ok, _tenant} = Releases.turn_on(tenant, ctx.writer.user)

    # Taken in: a ready release of the writer's, known on the branch.
    assert {:ok, number} =
             EnvironmentGitPoll.take_in(
               ctx.writer.tenant.id,
               ctx.writer.remote.id,
               ctx.writer.user,
               commit
             )

    taken = Enum.find(releases(ctx.writer), &(&1.number == number))
    assert taken.imported_from["git"] == %{"branch" => "release/prod", "commit" => commit}
    assert taken.activated_at == nil
    refute SystemNotifications.fetch_active(reference, tenant_id: ctx.writer.tenant.id)

    # The refused write starts again on its own (Oban runs inline here) and
    # lands over the hotfix: the row and the column say so at once.
    assert %{git_state: :written, git_commit: written} = stored(ctx.writer, activation)
    assert head(ctx, "release/prod") == written

    assert %{state: "seen", commit: ^written, release_id: release_id} = remote_row(ctx.writer)
    assert release_id == next.id
    assert column(ctx.writer, ctx.writer.remote).release.id == next.id

    # The poll finds the commit seen already, and the hotfix is known.
    EnvironmentGitPoll.read(ctx.writer.tenant.id)
    assert %{commit: ^written, release_id: ^release_id} = remote_row(ctx.writer)
  end

  test "making a release live in a remote environment writes it to that branch", ctx do
    {:ok, release} = Releases.create(ctx.writer.tenant.id, ctx.writer.user, version: "2.0.0")

    {:ok, activation} =
      EnvironmentReleases.activate(
        ctx.writer.tenant.id,
        release.id,
        ctx.writer.remote.id,
        ctx.writer.user
      )

    assert %{
             write_back_state: :written,
             write_back_branch: "release/prod",
             write_back_commit: commit
           } =
             stored(ctx.writer, activation)

    assert head(ctx, "release/prod") == commit
    header = git!(ctx.dir, ["--git-dir", ctx.bare, "show", "#{commit}:release.yaml"])
    assert header =~ "promoted_by: Wanda Writer"
    refute header =~ "environment:"

    log = git!(ctx.dir, ["--git-dir", ctx.bare, "log", "-1", "--format=%B", commit])
    assert log =~ "Release 2.0.0 for Prod"
    assert log =~ "Sent to Prod by Wanda Writer."
    assert column(ctx.writer, ctx.writer.remote).release.id == release.id
  end

  defp stored(ctx, activation) do
    PipelineReleaseActivation
    |> Ash.get!(activation.id, tenant: ctx.tenant.id, authorize?: false)
  end

  test "an environment that activates on arrival makes the release live", ctx do
    ctx.reader.prod
    |> Ash.Changeset.for_update(:update, %{activate_on_arrival: true},
      tenant: ctx.reader.tenant.id
    )
    |> Ash.update!(authorize?: false)

    write!(ctx)
    EnvironmentGitPoll.read(ctx.reader.tenant.id)

    assert [release] = releases(ctx.reader)
    assert [%{release_id: release_id, environment_id: prod_id}] = activations(ctx.reader)
    assert release_id == release.id
    assert prod_id == ctx.reader.prod.id
    assert %{state: "imported", error: nil} = read_row(ctx.reader)
  end

  test "without release control the commit is held until it is on", ctx do
    {:ok, tenant} = Releases.turn_off(ctx.reader.tenant, ctx.reader.user)
    commit = write!(ctx)

    EnvironmentGitPoll.read(tenant.id)
    assert releases(ctx.reader) == []

    assert %{commit: ^commit, state: "held", error: "Release control is off" <> _} =
             read_row(ctx.reader)

    assert notice?(ctx.reader)

    {:ok, _tenant} = Releases.turn_on(tenant, ctx.reader.user)
    EnvironmentGitPoll.read(tenant.id)
    assert [_release] = releases(ctx.reader)
    assert %{commit: ^commit, state: "imported"} = read_row(ctx.reader)
    refute notice?(ctx.reader)
  end

  test "a commit written here is skipped", ctx do
    # The writer runs Prod as well: the release it wrote is here already.
    prod = environment!(ctx.writer, %{name: "Prod here", git_branch: "release/prod-here"})

    ctx.writer.qa
    |> Ash.Changeset.for_update(:update, %{git_branch: nil}, tenant: ctx.writer.tenant.id)
    |> Ash.update!(authorize?: false)

    writer = Map.put(ctx.writer, :prod, prod)
    {:ok, release} = Releases.create(writer.tenant.id, writer.user)

    # Prod here comes after the remote Prod: made live in the remote Prod,
    # the release is written to Prod here's branch.
    {:ok, _} =
      EnvironmentReleases.activate(writer.tenant.id, release.id, writer.remote.id, writer.user)

    commit = String.trim(git!(ctx.dir, ["--git-dir", ctx.bare, "rev-parse", "release/prod-here"]))

    EnvironmentGitPoll.read(writer.tenant.id)
    assert releases(writer) == []
    assert %{commit: ^commit, state: "skipped"} = read_row(writer)
  end

  test "a commit that changes nothing of the release is skipped", ctx do
    write!(ctx)
    EnvironmentGitPoll.read(ctx.reader.tenant.id)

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
    commit = String.trim(git!(work, ["rev-parse", "HEAD"]))

    EnvironmentGitPoll.read(ctx.reader.tenant.id)
    assert [_one] = releases(ctx.reader)
    assert %{commit: ^commit, state: "skipped"} = read_row(ctx.reader)
  end

  test "a branch that cannot be read raises the notice and records nothing", ctx do
    {:ok, _} =
      GitConnections.put(
        ctx.reader.tenant.id,
        %{"repository" => "file://" <> Path.join(ctx.dir, "missing.git")},
        actor: ctx.reader.user
      )

    EnvironmentGitPoll.read(ctx.reader.tenant.id)
    assert read_row(ctx.reader) == nil
    assert notice?(ctx.reader)
  end

  test "reads are due at each multiple of the interval in the minute" do
    assert EnvironmentGitPoll.slots(600, 15) == [600, 615, 630, 645]
    assert EnvironmentGitPoll.slots(600, 60) == [600]
    assert EnvironmentGitPoll.slots(600, 300) == [600]
    assert EnvironmentGitPoll.slots(660, 300) == []
    assert EnvironmentGitPoll.slots(600, 45) == [630]
  end

  test "an environment here that follows saves holds the import", ctx do
    sandbox = environment!(ctx.reader, %{name: "Sandbox", source: :saves})
    commit = write!(ctx)

    EnvironmentGitPoll.read(ctx.reader.tenant.id)
    assert releases(ctx.reader) == []

    assert %{commit: ^commit, state: "held", error: "Sandbox follows saves" <> _} =
             read_row(ctx.reader)

    Ash.destroy!(sandbox, authorize?: false)
    EnvironmentGitPoll.read(ctx.reader.tenant.id)
    assert [_release] = releases(ctx.reader)
    assert %{commit: ^commit, state: "imported"} = read_row(ctx.reader)
  end

  test "a failed commit is read again only when asked; another branch's row settles nothing",
       ctx do
    commit = write!(ctx)

    put_row = fn branch, state ->
      Alternera.Repo.query!(
        "INSERT INTO environment_git_reads (environment_id, tenant_id, branch, commit, state, " <>
          "error, read_at) VALUES ($1, $2, $3, $4, $5, 'Refused', now()) " <>
          "ON CONFLICT (environment_id) DO UPDATE SET branch = EXCLUDED.branch, " <>
          "state = EXCLUDED.state",
        [
          Ecto.UUID.dump!(ctx.reader.prod.id),
          Ecto.UUID.dump!(ctx.reader.tenant.id),
          branch,
          commit,
          state
        ]
      )
    end

    put_row.("release/prod", "failed")
    EnvironmentGitPoll.read(ctx.reader.tenant.id)
    assert releases(ctx.reader) == []
    assert %{state: "failed"} = read_row(ctx.reader)

    EnvironmentGitPoll.read(ctx.reader.tenant.id, ctx.reader.prod.id)
    assert [_release] = releases(ctx.reader)
    assert %{state: "imported", branch: "release/prod"} = read_row(ctx.reader)

    # Settled on another branch: this branch's commit is taken afresh, and
    # being the same release it is skipped, not imported twice.
    put_row.("release/old", "imported")
    EnvironmentGitPoll.read(ctx.reader.tenant.id)
    assert [_one] = releases(ctx.reader)
    assert %{state: "skipped", branch: "release/prod"} = read_row(ctx.reader)
  end

  test "nothing is read while the tenant has Pipelines off, and the branch is after", ctx do
    write!(ctx)
    tenant = ctx.reader.tenant
    {:ok, _} = Alternera.TenantFeatures.put(tenant, :pipelines, false, ctx.reader.user)
    assert :ok = EnvironmentGitPoll.read(tenant.id)
    assert releases(ctx.reader) == []
    assert read_row(ctx.reader) == nil

    {:ok, _} = Alternera.TenantFeatures.put(tenant, :pipelines, true, ctx.reader.user)
    assert :ok = EnvironmentGitPoll.read(tenant.id)
    assert [_release] = releases(ctx.reader)
  end
end
