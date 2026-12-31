defmodule AlterneraWeb.PipelinesLive.ReleasesTabTest do
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Intakes.Submissions
  alias Alternera.Intakes.Types
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.ApiDefinitions.Versions
  alias Alternera.Pipelines.EnvironmentCompiles
  alias Alternera.Pipelines.EnvironmentReleases
  alias Alternera.Pipelines.GitConnections
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Releases
  alias Alternera.Repo
  alias Alternera.SpecsFixtures
  alias Alternera.SystemActor
  alias Alternera.Testing.Environment

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Tab #{System.unique_integer([:positive])}",
          host_pattern: "releases-tab.example.com",
          priority: 100,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        tenant: tenant.id,
        actor: user
      )
      |> Ash.create!(tenant: tenant.id)

    %{conn: log_in_user(conn, user), tenant: tenant, user: user, pipeline: pipeline}
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/pipelines?pipelines_tab=releases")
    view
  end

  defp newest(ctx) do
    {:ok, [release | _older]} = Releases.list(ctx.tenant.id, ctx.user)
    release
  end

  # A request of someone else's, built with a save of the pipeline.
  defp built_for_someone!(ctx, tenant) do
    asker = SpecsFixtures.member(tenant, "log_viewer")

    {:ok, type} =
      Types.create(tenant.id, ctx.user, %{key: "request", name: "Request"}, [
        %{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}
      ])

    {:ok, request} = Submissions.start(tenant.id, asker, type.id, "Retry the orders", %{})
    {:ok, _} = Submissions.submit(request, asker, %{})
    {:ok, _} = Submissions.link(request, ctx.user, :pipeline, ctx.pipeline.id)

    move = fn to ->
      {:ok, now} = Submissions.get(tenant.id, ctx.user, request.id)
      {:ok, _} = Submissions.transition(now, ctx.user, to)
    end

    Enum.each([:approved, :in_progress], move)

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{priority: 5}, tenant: tenant.id, actor: ctx.user)
    |> Ash.update!(tenant: tenant.id)

    move.(:built)
    {asker, request}
  end

  test "the question before activating names a request nobody has confirmed", ctx do
    {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    {asker, request} = built_for_someone!(ctx, tenant)
    {:ok, release} = Releases.create(tenant.id, ctx.user)
    button = "#release-activate-#{release.id}"

    assert has_element?(open(ctx.conn), button <> ~s([data-confirm*="Retry the orders"]))

    {:ok, built} = Submissions.get(tenant.id, ctx.user, request.id)
    {:ok, _} = Submissions.confirm(built, asker)
    view = open(ctx.conn)
    assert has_element?(view, button)
    refute has_element?(view, button <> ~s([data-confirm*="Retry the orders"]))
  end

  test "turning control on, saving, creating and activating", ctx do
    view = open(ctx.conn)

    view |> element("#pipelines-releases-control") |> render_click()
    assert has_element?(view, ~s(#pipelines-releases-control[aria-checked="true"]))
    refute has_element?(view, "#pipelines-releases-row-#{ctx.pipeline.id}")

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{priority: 5}, tenant: ctx.tenant.id, actor: ctx.user)
    |> Ash.update!(tenant: ctx.tenant.id)

    view = open(ctx.conn)
    assert has_element?(view, "#pipelines-releases-row-#{ctx.pipeline.id}")

    view
    |> form("#pipelines-releases-form", %{name: "First"})
    |> render_submit(%{"pipeline_ids" => [ctx.pipeline.id]})

    # Ready: the pipeline is still not released.
    assert has_element?(view, "#pipelines-releases-row-#{ctx.pipeline.id}")
    ready = newest(ctx)
    assert ready.activated_at == nil
    assert has_element?(view, "#release-status-#{ready.id}", "Ready")

    view |> element("#release-activate-#{ready.id}") |> render_click()

    assert has_element?(view, "#release-status-#{ready.id}", "Active")
    refute has_element?(view, "#release-delete-#{ready.id}")
    refute has_element?(view, "#pipelines-releases-row-#{ctx.pipeline.id}")
    assert {:ok, []} = Releases.unreleased(ctx.tenant.id, ctx.user)
  end

  test "a switch turned elsewhere shows at once, and a stale click makes no second release",
       ctx do
    view = open(ctx.conn)
    assert has_element?(view, "#pipelines-releases-control[aria-checked=false]")

    # The API and the MCP tools switch it this way (`ReleaseApi.set_control`).
    tenant = Ash.get!(Alternera.Accounts.Tenant, ctx.tenant.id, authorize?: false)
    {:ok, _tenant} = Releases.turn_on(tenant, ctx.user)

    # The page passes the broadcast on to the tab with `send_update`, which
    # queues behind a call made at once: one render lets it through.
    render(view)
    assert has_element?(view, "#pipelines-releases-control[aria-checked=true]")
    assert {:ok, [_turned_on]} = Releases.list(ctx.tenant.id, ctx.user)

    # A click drawn before the change asks for what is already so.
    view |> element("#pipelines-releases-control") |> render_click(%{"on" => "true"})
    assert {:ok, [_turned_on]} = Releases.list(ctx.tenant.id, ctx.user)
    assert has_element?(view, "#pipelines-releases-control[aria-checked=true]")
  end

  test "a release activated elsewhere shows as live in an open tab", ctx do
    {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, name: "Later")
    view = open(ctx.conn)
    assert has_element?(view, "#release-status-#{ready.id}", "Ready")

    {:ok, _active} = Releases.activate(tenant, ready.id, ctx.user)

    # The tab hears of it through a broadcast and then a `send_update`, which
    # can land after the first render this test asks for.
    assert_eventually(fn ->
      assert has_element?(view, "#release-status-#{ready.id}", "Active")
    end)

    refute has_element?(view, "#release-activate-#{ready.id}")
  end

  test "a ready release is exported and deleted", ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, name: "Later")
    view = open(ctx.conn)

    view |> element("#release-export-#{ready.id}") |> render_click()
    assert_push_event(view, "download", %{filename: filename, content: content})
    assert filename == "release-#{ready.version}.yaml"
    assert Base.decode64!(content) =~ "pipeline_release"

    view |> element("#release-export-directory-#{ready.id}") |> render_click()
    assert_push_event(view, "download", %{filename: zip_name, content: zip})
    assert zip_name == "release-#{ready.version}.zip"
    {:ok, entries} = :zip.list_dir(Base.decode64!(zip))
    names = for {:zip_file, name, _, _, _, _} <- entries, do: to_string(name)
    assert "release-#{ready.version}/release.yaml" in names

    view |> element("#release-delete-#{ready.id}") |> render_click()
    refute has_element?(view, "#release-#{ready.id}")
  end

  test "a log viewer sees the release and cannot export it", ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, name: "Later")
    viewer = Alternera.MaskingFixtures.member(ctx.tenant, "log_viewer")
    view = open(log_in_user(build_conn(), viewer))

    assert has_element?(view, "#release-status-#{ready.id}")
    refute has_element?(view, "#release-export-#{ready.id}")
    refute has_element?(view, "#pipelines-export-link")

    view |> with_target("#pipelines-releases-tab") |> render_click("export", %{"id" => ready.id})
    refute_push_event(view, "download", %{}, 50)
  end

  describe "Make live in…" do
    setup ctx do
      on_exit(fn -> Alternera.Licensing.delete_test_override(:features) end)

      qa =
        Alternera.Testing.Environment
        |> Ash.Changeset.for_create(
          :create,
          %{name: "QA", source: :releases, compile_releases: true},
          tenant: ctx.tenant.id
        )
        |> Ash.create!(authorize?: false)

      %{qa: qa}
    end

    defp licence(enabled?) do
      Alternera.Licensing.put_test_override(
        :features,
        Map.merge(Map.new(Alternera.Licensing.configured_features()), %{
          environments: enabled?
        })
      )
    end

    test "makes a ready release live in an environment that takes releases", ctx do
      licence(true)
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, name: "Later")
      view = open(ctx.conn)

      view |> element("#release-make-live-#{ready.id}-#{ctx.qa.id}") |> render_click()

      assert {:ok, active} = EnvironmentReleases.active(ctx.tenant.id, ctx.qa.id)
      assert active.activation.release_id == ready.id
      # The default environment did not take it.
      assert {:ok, %{activated_at: nil}} = Releases.get(ctx.tenant.id, ready.id, ctx.user)
    end

    test "says so when the licence lapsed since the tab drew the buttons", ctx do
      licence(true)
      {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
      first = newest(ctx)
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, name: "Later")
      {:ok, _} = EnvironmentReleases.activate(ctx.tenant.id, first.id, ctx.qa.id, ctx.user)
      {:ok, _} = EnvironmentReleases.activate(ctx.tenant.id, ready.id, ctx.qa.id, ctx.user)
      {:ok, later} = Releases.create(ctx.tenant.id, ctx.user, name: "Latest")
      view = open(ctx.conn)

      licence(false)

      # The component's own flash never reaches the page; the toast does.
      view |> element("#release-make-live-#{later.id}-#{ctx.qa.id}") |> render_click()
      assert_push_event(view, "notification", %{type: "error", message: made_live})

      assert made_live ==
               "The release could not be made live in QA: named environments need the " <>
                 "environments licence"

      view |> element("#release-roll-back-#{first.id}-#{ctx.qa.id}") |> render_click()
      assert_push_event(view, "notification", %{type: "error", message: rolled_back})
      assert rolled_back =~ "QA could not go back to the release: named environments need"

      assert {:ok, active} = EnvironmentReleases.active(ctx.tenant.id, ctx.qa.id)
      assert active.activation.release_id == ready.id
    end

    test "is not offered without the licence", ctx do
      licence(false)
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, name: "Later")

      view = open(ctx.conn)
      refute has_element?(view, "#release-make-live-in-#{ready.id}")
      refute has_element?(view, "#pipelines-releases-environments")
      refute has_element?(view, "#release-promote-#{ready.id}")
    end

    test "the strip shows what each environment runs, Live last", ctx do
      licence(true)
      {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
      view = open(ctx.conn)

      assert view |> element("#release-environment-#{ctx.qa.id}") |> render() =~ "Follows Live"
      assert view |> element("#release-environment-default") |> render() =~ "Live"

      # The built-in Saved environment first, as every tenant has it.
      assert [_saved, _qa, _live] =
               view
               |> render()
               |> LazyHTML.from_fragment()
               |> LazyHTML.query("#pipelines-releases-environments > li")
               |> Enum.to_list()
    end

    test "the strip says how each environment runs its release, and what it shares", ctx do
      licence(true)
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, name: "Later")

      prod =
        Alternera.Testing.Environment
        |> Ash.Changeset.for_create(
          :create,
          %{name: "Prod", source: :releases, compile_releases: true},
          tenant: ctx.tenant.id
        )
        |> Ash.create!(authorize?: false)

      {:ok, _} = EnvironmentReleases.activate(ctx.tenant.id, ready.id, ctx.qa.id, ctx.user)
      view = open(ctx.conn)
      # Not compiled yet: nothing to say.
      refute has_element?(view, "#release-environment-compile-#{ctx.qa.id}")

      {:ok, version} =
        EnvironmentCompiles.compile(ctx.tenant.id, ctx.qa.id)

      {:ok, _} = EnvironmentReleases.activate(ctx.tenant.id, ready.id, prod.id, ctx.user)

      {:ok, ^version} =
        EnvironmentCompiles.compile(ctx.tenant.id, prod.id)

      view = open(ctx.conn)

      assert view |> element("#release-environment-compile-#{ctx.qa.id}") |> render() =~
               "Compiled v#{version}, shared with Prod"

      assert view |> element("#release-environment-compile-#{prod.id}") |> render() =~
               "shared with QA"

      refute has_element?(view, "#release-environment-compile-default")
    end

    @tag :tmp_dir
    test "the strip says where a release was written to git", %{tmp_dir: dir} = ctx do
      licence(true)
      bare = Path.join(dir, "releases.git")

      {_, 0} =
        System.cmd("git", ["init", "-q", "--bare", "--initial-branch=main", bare],
          env: [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]
        )

      {:ok, _} =
        GitConnections.put(
          ctx.tenant.id,
          %{"repository" => "file://" <> bare, "auth" => "none"},
          actor: SystemActor.new()
        )

      Alternera.Testing.Environment
      |> Ash.Changeset.for_create(
        :create,
        %{name: "Prod", source: :releases, git_branch: "release/prod"},
        tenant: ctx.tenant.id
      )
      |> Ash.create!(authorize?: false)

      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, name: "Later")
      {:ok, _} = EnvironmentReleases.activate(ctx.tenant.id, ready.id, ctx.qa.id, ctx.user)
      view = open(ctx.conn)

      assert view |> element("#release-environment-git-#{ctx.qa.id}") |> render() =~
               "Written to release/prod at"

      refute has_element?(view, "#release-environment-git-default")
    end

    test "the strip says what was last read from an environment's own branch", ctx do
      licence(true)

      prod =
        Alternera.Testing.Environment
        |> Ash.Changeset.for_create(
          :create,
          %{name: "Prod", source: :releases, git_branch: "release/prod"},
          tenant: ctx.tenant.id
        )
        |> Ash.create!(authorize?: false)

      read = fn environment, branch, state ->
        Alternera.Repo.query!(
          "INSERT INTO environment_git_reads (environment_id, tenant_id, branch, commit, state, " <>
            "error, read_at) VALUES ($1, $2, $3, 'abcdef0123456789', $4, 'Why', now())",
          [Ecto.UUID.dump!(environment.id), Ecto.UUID.dump!(ctx.tenant.id), branch, state]
        )
      end

      read.(prod, "release/prod", "held")
      # A row of a branch QA does not have (it has none) is not shown.
      read.(ctx.qa, "release/old", "failed")

      view = open(ctx.conn)
      held = element(view, "#release-environment-git-read-#{prod.id}")
      assert render(held) =~ "Held: abcdef0 waits on release/prod"
      assert render(held) =~ ~s(title="Why")
      refute has_element?(view, "#release-environment-read-again-#{prod.id}")
      refute has_element?(view, "#release-environment-git-read-#{ctx.qa.id}")

      Alternera.Repo.query!(
        "UPDATE environment_git_reads SET state = 'failed' WHERE environment_id = $1",
        [Ecto.UUID.dump!(prod.id)]
      )

      view = open(ctx.conn)
      assert view |> element("#release-environment-read-again-#{prod.id}") |> render_click()
    end

    test "a pipeline saved past what Prod's branch holds is edited here; the strip says what " <>
           "went back and what an import replaced",
         ctx do
      licence(true)
      {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)

      prod =
        Alternera.Testing.Environment
        |> Ash.Changeset.for_create(
          :create,
          %{name: "Prod", source: :releases, git_branch: "release/prod"},
          tenant: ctx.tenant.id
        )
        |> Ash.create!(authorize?: false)

      # A release as the poll imports it from Prod's branch, live in Prod.
      {:ok, imported} = Releases.create(ctx.tenant.id, ctx.user, name: "From QA")

      Repo.query!(
        "UPDATE pipeline_releases SET imported_from = $2 WHERE id = $1",
        [
          Ecto.UUID.dump!(imported.id),
          %{"git" => %{"branch" => "release/prod", "commit" => "abcdef0123456789"}}
        ]
      )

      {:ok, activation} =
        EnvironmentReleases.activate(ctx.tenant.id, imported.id, prod.id, ctx.user)

      Repo.query!(
        "INSERT INTO environment_git_reads (environment_id, tenant_id, branch, commit, state, " <>
          "release_id, replaced, read_at) VALUES ($1, $2, 'release/prod', 'abcdef0123456789', " <>
          "'imported', $3, $4, now())",
        [
          Ecto.UUID.dump!(prod.id),
          Ecto.UUID.dump!(ctx.tenant.id),
          Ecto.UUID.dump!(imported.id),
          [ctx.pipeline.name]
        ]
      )

      id = ctx.pipeline.id
      {:ok, view, _html} = live(ctx.conn, "/pipelines?pipelines_view=table")
      refute has_element?(view, "#pipeline-env-edited-#{id}-#{prod.id}")

      save_again(ctx, 9)
      {:ok, view, _html} = live(ctx.conn, "/pipelines?pipelines_view=table")
      assert view |> element("#pipeline-env-edited-#{id}-#{prod.id}") |> render() =~ "edited here"
      refute has_element?(view, "#pipeline-env-lags-#{id}-#{prod.id}")
      # QA has no branch of its own: plainly behind.
      refute has_element?(view, "#pipeline-env-edited-#{id}-#{ctx.qa.id}")

      Repo.query!(
        "UPDATE pipeline_release_activations SET write_back_state = 'failed', " <>
          "write_back_branch = 'release/prod', write_back_error = 'Refused' WHERE id = $1",
        [Ecto.UUID.dump!(activation.id)]
      )

      view = open(ctx.conn)

      assert view |> element("#release-environment-write-back-#{prod.id}") |> render() =~
               "Not written back to release/prod"

      assert view |> element("#release-environment-git-replaced-#{prod.id}") |> render() =~
               "Replaced edits made here to #{ctx.pipeline.name}"
    end

    test "a remote environment's box shows its branch, and a release made elsewhere can be " <>
           "imported",
         ctx do
      licence(true)
      {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)

      prod =
        Alternera.Testing.Environment
        |> Ash.Changeset.for_create(
          :create,
          %{name: "Prod", source: :releases, location: :remote, git_branch: "release/prod"},
          tenant: ctx.tenant.id
        )
        |> Ash.create!(authorize?: false)

      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, version: "3.0.0")
      view = open(ctx.conn)

      assert view |> element("#release-environment-#{prod.id}") |> render() =~
               "Nothing written to release/prod yet"

      # No git connection here: nothing would be written, and it says so.
      assert view |> element("#release-make-live-#{ready.id}-#{prod.id}") |> render() =~
               "No git connection is set up, so release 3.0.0 is not written to release/prod"

      Repo.query!(
        "INSERT INTO environment_git_reads (environment_id, tenant_id, branch, commit, state, " <>
          "release_info, read_at) VALUES ($1, $2, 'release/prod', 'abcdef0123456789', 'seen', " <>
          "$3, now())",
        [
          Ecto.UUID.dump!(prod.id),
          Ecto.UUID.dump!(ctx.tenant.id),
          %{"version" => "2.0.1", "source" => %{"environment" => "Prod", "promoted_by" => "Rita"}}
        ]
      )

      view = open(ctx.conn)
      box = view |> element("#release-environment-#{prod.id}") |> render()
      assert box =~ "On release/prod: not made here"

      assert view |> element("#release-environment-elsewhere-#{prod.id}") |> render() =~
               "Release 2.0.1 on release/prod, made live in Prod by Rita, was not made here"

      refute has_element?(view, "#release-environment-git-read-#{prod.id}")

      # No git connection here: the import says why it did not happen.
      view |> element("#release-environment-take-in-#{prod.id}") |> render_click()

      assert_push_event(view, "notification", %{
        type: "error",
        message: "The release was not imported: No git connection is set up."
      })
    end

    test "the list has a column per environment and promotes a pipeline", ctx do
      licence(true)
      {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)

      # The built-in Saved environment, first, follows saves.
      {:ok, dev} = Environment.saved(ctx.tenant.id)

      saved = save_again(ctx, 7)
      id = saved.id
      {:ok, view, _html} = live(ctx.conn, "/pipelines?pipelines_view=table")

      assert view |> element("#pipeline-env-#{id}-#{dev.id}") |> render() =~ "saved"
      assert view |> element("#pipeline-env-#{id}-#{ctx.qa.id}") |> render() =~ "r1"
      assert has_element?(view, "#pipeline-env-lags-#{id}-#{ctx.qa.id}")
      assert view |> element("#pipeline-env-#{id}-default") |> render() =~ "r1"
      # Live runs what QA runs: nothing to promote from QA.
      refute has_element?(view, "#pipeline-promote-#{id}-#{ctx.qa.id}")

      view |> element("#pipeline-promote-#{id}-#{dev.id}") |> render_click()

      assert view |> element("#pipeline-env-#{id}-#{ctx.qa.id}") |> render() =~ "r2"
      refute has_element?(view, "#pipeline-env-lags-#{id}-#{ctx.qa.id}")
      assert has_element?(view, "#pipeline-promote-#{id}-#{ctx.qa.id}")
    end

    test "the question before a pipeline is promoted to live names the request too", ctx do
      licence(true)
      {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.user)
      {:ok, dev} = Environment.saved(ctx.tenant.id)
      {asker, request} = built_for_someone!(ctx, tenant)
      id = ctx.pipeline.id
      {:ok, view, _html} = live(ctx.conn, "/pipelines?pipelines_view=table")
      named = ~s([data-confirm*="Retry the orders"])

      # Into QA it is only tried.
      assert has_element?(view, "#pipeline-promote-#{id}-#{dev.id}")
      refute has_element?(view, "#pipeline-promote-#{id}-#{dev.id}" <> named)
      view |> element("#pipeline-promote-#{id}-#{dev.id}") |> render_click()
      assert has_element?(view, "#pipeline-promote-#{id}-#{ctx.qa.id}" <> named)

      {:ok, built} = Submissions.get(tenant.id, ctx.user, request.id)
      {:ok, _} = Submissions.confirm(built, asker)
      {:ok, view, _html} = live(ctx.conn, "/pipelines?pipelines_view=table")
      assert has_element?(view, "#pipeline-promote-#{id}-#{ctx.qa.id}")
      refute has_element?(view, "#pipeline-promote-#{id}-#{ctx.qa.id}" <> named)
    end

    test "an open request says where to try it once an environment runs it", ctx do
      licence(true)
      {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.user)
      {asker, request} = built_for_someone!(ctx, tenant)

      # QA before Saved, which runs every save.
      Repo.query!("UPDATE environments SET position = -1 WHERE id = $1", [
        Ecto.UUID.dump!(ctx.qa.id)
      ])

      {:ok, release} = Releases.create(tenant.id, ctx.user)
      path = "/requests/#{request.id}?tab=request"
      {:ok, page, _html} = build_conn() |> log_in_user(asker) |> live(path)
      in_qa? = fn -> has_element?(page, "#request-step-confirm-text", "Try it in QA") end
      refute in_qa?.()

      {:ok, _} = EnvironmentReleases.activate(tenant.id, release.id, ctx.qa.id, ctx.user)
      assert_eventually(fn -> assert in_qa?.() end)

      # Promoted from Saved, right before Live here, it is named too.
      {:ok, dev} = Environment.saved(tenant.id)
      {:ok, view, _html} = live(ctx.conn, "/pipelines?pipelines_view=table")
      named = ~s([data-confirm*="Retry the orders"])

      for from <- [dev.id, ctx.qa.id] do
        assert has_element?(view, "#pipeline-promote-#{ctx.pipeline.id}-#{from}" <> named)
      end
    end

    test "an open list drops Promote when Releases is turned off", ctx do
      licence(true)
      {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.user)
      {:ok, dev} = Environment.saved(ctx.tenant.id)
      id = save_again(ctx, 7).id
      {:ok, view, _html} = live(ctx.conn, "/pipelines?pipelines_view=table")
      assert has_element?(view, "#pipeline-env-#{id}-#{ctx.qa.id}")
      assert has_element?(view, "#pipeline-promote-#{id}-#{dev.id}")

      {:ok, tenant} = Releases.turn_off(tenant, ctx.user)
      {:ok, _} = Alternera.TenantFeatures.put(tenant, :releases, false, ctx.user)
      send(view.pid, {AlterneraWeb.FeatureGate, :look_again})

      refute has_element?(view, "#pipeline-env-#{id}-#{ctx.qa.id}")
      refute has_element?(view, "#pipeline-promote-#{id}-#{dev.id}")
    end

    test "the list has no environment columns without the licence", ctx do
      licence(false)
      {:ok, view, _html} = live(ctx.conn, "/pipelines?pipelines_view=table")
      refute has_element?(view, "#pipeline-env-#{ctx.pipeline.id}-default")
    end

    test "Promote walks a release to QA, then Live; Roll back in… goes back", ctx do
      licence(true)
      {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.user)
      first = newest(ctx)
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, name: "Next")
      view = open(ctx.conn)

      assert view |> element("#release-promote-#{ready.id}") |> render() =~ "Promote to QA"
      view |> element("#release-promote-#{ready.id}") |> render_click()

      assert has_element?(view, "#release-live-in-#{ready.id}")
      assert view |> element("#release-promote-#{ready.id}") |> render() =~ "Promote to Live"
      view |> element("#release-promote-#{ready.id}") |> render_click()

      assert {:ok, %{activated_at: %DateTime{}}} = Releases.get(tenant.id, ready.id, ctx.user)
      refute has_element?(view, "#release-promote-#{ready.id}")

      # The first release, made live in QA before, can go back there.
      {:ok, _} = EnvironmentReleases.activate(tenant.id, first.id, ctx.qa.id, ctx.user)
      {:ok, _} = EnvironmentReleases.activate(tenant.id, ready.id, ctx.qa.id, ctx.user)
      view = open(ctx.conn)

      view |> element("#release-roll-back-#{first.id}-#{ctx.qa.id}") |> render_click()
      assert {:ok, active} = EnvironmentReleases.active(tenant.id, ctx.qa.id)
      assert active.activation.release_id == first.id
      refute has_element?(view, "#release-roll-back-in-#{first.id}")
    end
  end

  test "the list marks a pipeline saved since the release", ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)

    {:ok, view, _html} = live(ctx.conn, "/pipelines?pipelines_view=table")
    refute has_element?(view, "#pipeline-not-released-#{ctx.pipeline.id}")

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{priority: 5}, tenant: ctx.tenant.id, actor: ctx.user)
    |> Ash.update!(tenant: ctx.tenant.id)

    {:ok, view, _html} = live(ctx.conn, "/pipelines?pipelines_view=table")
    assert has_element?(view, "#pipeline-not-released-#{ctx.pipeline.id}")
  end

  test "a Call outside the chosen pipelines is named and can be added", ctx do
    caller =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: ctx.tenant.id,
          name: "Caller #{System.unique_integer([:positive])}",
          host_pattern: "releases-tab.example.com",
          priority: 90,
          before: [
            %{
              "id" => "call",
              "plugin" => "call",
              "settings" => %{"pipeline_id" => to_string(ctx.pipeline.id)}
            }
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        tenant: ctx.tenant.id,
        actor: ctx.user
      )
      |> Ash.create!(tenant: ctx.tenant.id)

    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)

    # Saved after control went on, so only the caller is unreleased.
    caller
    |> Ash.Changeset.for_update(:update, %{priority: 91}, tenant: ctx.tenant.id, actor: ctx.user)
    |> Ash.update!(tenant: ctx.tenant.id)

    view = open(ctx.conn)
    assert has_element?(view, "#pipelines-releases-calls-outside", ctx.pipeline.name)
    refute has_element?(view, "#pipelines-releases-row-#{ctx.pipeline.id}")

    view |> element("#pipelines-releases-add-calls") |> render_click()

    refute has_element?(view, "#pipelines-releases-calls-outside")
    assert has_element?(view, "#pipelines-releases-row-#{ctx.pipeline.id}")

    view
    |> form("#pipelines-releases-form")
    |> render_submit(%{"pipeline_ids" => [to_string(caller.id), to_string(ctx.pipeline.id)]})

    assert map_size(newest(ctx).selection) == 2
  end

  test "Activate offers the forms while a variable is missing", ctx do
    {:ok, tenant} = Releases.turn_on(ctx.tenant, ctx.user)

    ctx.pipeline
    |> Ash.Changeset.for_update(
      :update,
      %{
        before: [
          %{
            "id" => "set-header",
            "plugin" => "rewrite",
            "settings" => %{
              "rewrites" => [%{"type" => "headers", "set" => %{"X-Region" => "{{REGION}}"}}]
            }
          }
        ]
      },
      tenant: tenant.id,
      actor: ctx.user
    )
    |> Ash.update!(tenant: tenant.id)

    {:ok, ready} = Releases.create(tenant.id, ctx.user, pipeline_ids: [ctx.pipeline.id])
    view = open(ctx.conn)

    assert has_element?(view, "#release-needs-variables-#{ready.id}", "Needs 1 variable")
    refute has_element?(view, "#release-activate-#{ready.id}")

    view |> element("#release-variables-#{ready.id}") |> render_click()
    # Drawn below the list, so it brings itself into view as it opens.
    assert view
           |> element("#release-variables-panel-#{ready.id}")
           |> render() =~ "alternera:scroll-into-view"

    assert has_element?(view, "#release-variables-form-status-REGION", "Missing")
    assert has_element?(view, "#release-variables-activate[disabled]")

    view
    |> form("#release-variables-form", %{"variables" => %{"REGION" => %{"value" => "eu"}}})
    |> render_submit()

    refute has_element?(view, "#release-variables-activate[disabled]")
    view |> element("#release-variables-activate") |> render_click()

    assert has_element?(view, "#release-status-#{ready.id}", "Active")
  end

  defp save_again(ctx, priority) do
    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{priority: priority},
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.update!(tenant: ctx.tenant.id)
  end

  test "a release gets the version filled in, chosen or typed, and shows it", ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    {:ok, first} = Releases.create(ctx.tenant.id, ctx.user, version: "1.4.2", name: "First")
    save_again(ctx, 5)
    view = open(ctx.conn)

    assert has_element?(view, "#release-version-#{first.id}", "1.4.2")
    assert has_element?(view, "#pipelines-releases-version[value='1.5.0']")

    view |> element("#pipelines-releases-version-patch") |> render_click()
    assert has_element?(view, "#pipelines-releases-version[value='1.4.3']")
    view |> element("#pipelines-releases-version-major") |> render_click()
    assert has_element?(view, "#pipelines-releases-version[value='2.0.0']")

    view
    |> form("#pipelines-releases-form", %{version: "2.0.0", name: "Second"})
    |> render_submit(%{"pipeline_ids" => [ctx.pipeline.id]})

    second = newest(ctx)
    assert second.version == "2.0.0"
    assert has_element?(view, "#release-version-#{second.id}", "2.0.0")
    assert has_element?(view, "#pipelines-releases-add-to option", "Release 2.0.0: Second")
    # The form suggests the next one again.
    assert has_element?(view, "#pipelines-releases-version[value='2.1.0']")

    view
    |> form("#pipelines-releases-form", %{version: "2.0.0"})
    |> render_submit(%{"pipeline_ids" => [ctx.pipeline.id]})

    assert has_element?(
             view,
             "#pipelines-releases-version-errors",
             "version 2.0.0 is released already"
           )

    assert has_element?(view, "#pipelines-releases-version.alternera-input-error")
    refute has_element?(view, "#pipelines-releases-refusal")
    assert newest(ctx).id == second.id

    view
    |> form("#pipelines-releases-form", %{version: "2"})
    |> render_submit(%{"pipeline_ids" => [ctx.pipeline.id]})

    assert has_element?(view, "#pipelines-releases-version-errors", "is not a version")
    assert has_element?(view, "#pipelines-releases-version[value='2']")
  end

  defp shop!(ctx) do
    {:ok, definition} =
      ApiDefinition.create(
        %{
          tenant_id: ctx.tenant.id,
          name: "Shop",
          namespace: "shop",
          hosts: ["releases-tab.example.com"],
          base_path: "/v1",
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => "Shop", "version" => "1"},
            "paths" => %{}
          }
        },
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    definition
  end

  # Releases the definition as stored under `version` and makes it Active.
  defp activate_version!(ctx, definition, version) do
    {:ok, _release} = Versions.release(ctx.tenant.id, definition.id, version, actor: ctx.user)

    {:ok, definition} =
      Ash.get(ApiDefinition, definition.id, actor: ctx.user, tenant: ctx.tenant.id)

    {:ok, definition} =
      ApiDefinition.make_active(definition, version, actor: ctx.user, tenant: ctx.tenant.id)

    definition
  end

  # A step naming an API definition without a version of its own reads the
  # Active version, which a release refuses while there is none
  # (`ApiDefinitions.DraftLinks`).
  defp draft_linked_pipeline!(ctx, settings \\ %{"api_definition" => "Shop"}) do
    shop!(ctx)

    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: ctx.tenant.id,
        name: "Draft linked",
        host_pattern: "releases-tab.example.com",
        priority: 50,
        before: [%{"id" => "check", "plugin" => "validate_api", "settings" => settings}],
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.create!(tenant: ctx.tenant.id)
  end

  defp touch!(ctx, pipeline, priority) do
    pipeline
    |> Ash.Changeset.for_update(:update, %{priority: priority},
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.update!()
  end

  test "the switch for requiring released API definitions is gone", ctx do
    view = open(ctx.conn)
    refute has_element?(view, "#pipelines-releases-require-apis")
  end

  test "a draft link refusal is shown in full on create and on add", ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, pipeline_ids: [ctx.pipeline.id])
    draft = draft_linked_pipeline!(ctx)
    view = open(ctx.conn)

    view
    |> form("#pipelines-releases-form")
    |> render_submit(%{"pipeline_ids" => [to_string(draft.id)]})

    assert has_element?(view, "#pipelines-releases-refusal", "The release could not be created")

    assert has_element?(
             view,
             "#pipelines-releases-refusal",
             "Draft linked: step check: Shop has no Active version"
           )

    refute has_element?(view, "#pipelines-releases-version-errors")
    assert newest(ctx).id == ready.id

    view |> element("#pipelines-releases-add") |> render_click()

    assert has_element?(
             view,
             "#pipelines-releases-refusal",
             "The pipelines could not be added to the release"
           )

    assert has_element?(view, "#pipelines-releases-refusal", "Shop has no Active version")
    assert map_size(newest(ctx).selection) == 1
  end

  test "turning control on is not refused by a draft link", ctx do
    draft_linked_pipeline!(ctx)
    view = open(ctx.conn)

    view |> element("#pipelines-releases-control") |> render_click()

    refute has_element?(view, "#pipelines-releases-control-refusal")
    assert has_element?(view, ~s(#pipelines-releases-control[aria-checked="true"]))
  end

  test "draft links are listed before a release as a refusal", ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    draft_linked_pipeline!(ctx)
    view = open(ctx.conn)

    assert has_element?(view, "#pipelines-releases-draft-links", "A release of these is refused")

    assert has_element?(
             view,
             "#pipelines-releases-draft-links",
             "Draft linked: step check: Shop has no Active version"
           )

    assert has_element?(
             view,
             "#pipelines-releases-draft-links",
             "Release the API and make a version active, or leave the step's version empty"
           )

    view
    |> element("#pipelines-releases-form")
    |> render_change(%{"_target" => ["pipeline_ids"], "pipeline_ids" => []})

    refute has_element?(view, "#pipelines-releases-draft-links")
  end

  test "an outcome shows as a toast, and a refused activation says why", ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    draft_linked_pipeline!(ctx)
    shop = activate_version!(ctx, Enum.at(definitions(ctx), 0), "1.0.0")
    {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, [])

    # A ready release that recorded no version for Shop (as a release file
    # from elsewhere may): its activation is refused.
    Repo.query!("UPDATE pipeline_releases SET api_versions = '{}' WHERE id = $1", [
      Ecto.UUID.dump!(ready.id)
    ])

    view = open(ctx.conn)

    view |> element("#release-activate-#{ready.id}") |> render_click()

    # The component's own flash never reaches the page; the toast does.
    assert_push_event(view, "notification", %{type: "error", message: message})
    assert message =~ "The release could not be activated: A release uses released API versions"
    assert message =~ "Shop has no Active version"
    assert has_element?(view, "#release-status-#{ready.id}", "Ready")
    assert shop.active_version == "1.0.0"

    view |> element("#release-delete-#{ready.id}") |> render_click()
    assert_push_event(view, "notification", %{type: "success", message: "Release deleted"})
  end

  test "a step that says draft is listed; an Active version lifts the other refusal", ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)

    draft =
      draft_linked_pipeline!(ctx, %{
        "api_definition" => "Shop",
        "api_definition_version" => "draft"
      })

    activate_version!(ctx, Enum.at(definitions(ctx), 0), "1.0.0")
    view = open(ctx.conn)

    assert has_element?(
             view,
             "#pipelines-releases-draft-links",
             "Draft linked: step check: api_definition Shop reads the draft"
           )

    touch!(ctx, draft, 51)
    view = open(ctx.conn)
    assert has_element?(view, "#pipelines-releases-draft-links", "reads the draft")
  end

  test "the form lists the API versions a release would use beside what is live", ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    draft = draft_linked_pipeline!(ctx)
    shop = activate_version!(ctx, Enum.at(definitions(ctx), 0), "1.0.0")
    view = open(ctx.conn)

    refute has_element?(view, "#pipelines-releases-draft-links")

    assert has_element?(
             view,
             "#pipelines-releases-api-version-#{shop.id}",
             "Shop 1.0.0 (none live now)"
           )

    refute has_element?(view, "#pipelines-releases-api-drafts")

    view
    |> form("#pipelines-releases-form", %{version: "1.0.0"})
    |> render_submit(%{"pipeline_ids" => [to_string(draft.id), ctx.pipeline.id]})

    release = newest(ctx)
    assert release.api_versions == %{shop.id => "1.0.0"}
    view |> element("#release-activate-#{release.id}") |> render_click()

    # A draft change and a new Active version: the next release takes 1.1.0.
    {:ok, shop} =
      ApiDefinition.update(shop, %{base_path: "/v2"}, actor: ctx.user, tenant: ctx.tenant.id)

    shop = activate_version!(ctx, shop, "1.1.0")

    {:ok, _shop} =
      ApiDefinition.update(shop, %{base_path: "/v3"}, actor: ctx.user, tenant: ctx.tenant.id)

    touch!(ctx, draft, 51)
    view = open(ctx.conn)

    assert has_element?(
             view,
             "#pipelines-releases-api-version-#{shop.id}",
             "Shop 1.1.0 (live now: 1.0.0)"
           )

    assert has_element?(
             view,
             "#pipelines-releases-api-draft-#{shop.id}",
             "Shop: the draft has changes that are not in 1.1.0. This release will not include them."
           )

    assert has_element?(view, "#release-apis-#{release.id}", "APIs: Shop 1.0.0")
  end

  test "Roll back names the API versions it goes back to", ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    draft_linked_pipeline!(ctx)
    shop = activate_version!(ctx, Enum.at(definitions(ctx), 0), "1.0.0")
    {:ok, tenant} = Ash.get(Alternera.Accounts.Tenant, ctx.tenant.id, actor: ctx.user)
    {:ok, first} = Releases.create(ctx.tenant.id, ctx.user, [])
    {:ok, _first} = Releases.activate(tenant, first.id, ctx.user)

    {:ok, shop} =
      ApiDefinition.update(shop, %{base_path: "/v2"}, actor: ctx.user, tenant: ctx.tenant.id)

    activate_version!(ctx, shop, "1.1.0")
    touch!(ctx, ctx.pipeline, 7)
    {:ok, second} = Releases.create(ctx.tenant.id, ctx.user, [])
    {:ok, _second} = Releases.activate(tenant, second.id, ctx.user)

    view = open(ctx.conn)
    assert has_element?(view, "#release-apis-#{second.id}", "APIs: Shop 1.1.0")

    assert has_element?(
             view,
             "#release-roll-back-#{first.id}[data-confirm='Everyone goes back to release #{first.version} and its API versions: Shop 1.0.0. Roll back?']"
           )
  end

  defp definitions(ctx) do
    {:ok, definitions} =
      ApiDefinition.list_for_tenant(ctx.tenant.id, actor: ctx.user, tenant: ctx.tenant.id)

    definitions
  end

  test "release control is a tenant admin's: a developer's switch is off and refused", ctx do
    developer = Alternera.MaskingFixtures.member(ctx.tenant, "developer")
    view = open(log_in_user(build_conn(), developer))

    assert has_element?(view, "#pipelines-releases-control[disabled]")

    # Pushed by hand, past the disabled switch.
    render_hook(with_target(view, "#pipelines-releases-tab"), "toggle_control", %{"on" => "true"})

    assert has_element?(view, "#pipelines-releases-control-refusal")
    assert has_element?(view, "#pipelines-releases-control[aria-checked=false]")
    assert {:ok, []} = Releases.list(ctx.tenant.id, ctx.user)
  end
end
