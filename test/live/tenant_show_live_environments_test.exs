defmodule AlterneraWeb.TenantShowLiveEnvironmentsTest do
  @moduledoc """
  Tests for the tenant admin's Environments page (`?tenants_tab=environments`,
  `AlterneraWeb.TenantShow.EnvironmentsTab`): the list in the tenant's
  order, create, edit, delete, Move up / Move down, and the page's absence
  while the `:environments` feature is unlicensed.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Licensing
  alias Alternera.Pipelines.GitConnections
  alias Alternera.TenantFeatures
  alias Alternera.Testing.Environment
  alias AlterneraWeb.TenantShow.EnvironmentsTab

  @page "?tenants_tab=environments"
  @git_page "?tenants_tab=git_repository"

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    user =
      create_user(%{
        email: "env-test-#{unique_id}@test.com",
        name: "Env Test User #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, user: user, tenant: tenant}
  end

  describe "the page" do
    test "is in the side navigation's Releases group, with Git repository after it", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}")

      assert has_element?(view, "[phx-value-tab='environments']")

      html = render(view)
      {var_at, _} = :binary.match(html, "phx-value-tab=\"variables\"")
      {env_at, _} = :binary.match(html, "phx-value-tab=\"environments\"")
      {git_at, _} = :binary.match(html, "phx-value-tab=\"git_repository\"")
      assert var_at < env_at and env_at < git_at
    end

    test "a new tenant lists its built-in Saved environment, which stays put", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, saved} = Environment.saved(tenant.id)
      {:ok, view, html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")

      assert has_element?(view, "#environments-tab")
      assert has_element?(view, "#new-environment")
      assert all_rows(html) == ["environment-#{saved.id}"]
      assert has_element?(view, "#environment-builtin-#{saved.id}", "built-in")
      assert has_element?(view, "#edit-environment-#{saved.id}")
      refute has_element?(view, "#delete-environment-#{saved.id}")
      assert has_element?(view, "#move-environment-up-#{saved.id}[disabled]")
      assert has_element?(view, "#move-environment-down-#{saved.id}[disabled]")
    end

    test "with Releases off its fields are gone, and a save keeps what they hold", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      qa =
        Environment
        |> Ash.Changeset.for_create(
          :create,
          %{name: "QA", source: :releases, git_branch: "qa"},
          tenant: tenant.id
        )
        |> Ash.create!(authorize?: false)

      {:ok, _} = TenantFeatures.put(tenant, :releases, false, user)
      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")
      refute has_element?(view, "[phx-value-tab='git_repository']")

      view |> element("#edit-environment-#{qa.id}") |> render_click()
      refute has_element?(view, "#environment_form_source")
      refute has_element?(view, "#environment-git")
      assert has_element?(view, "#environment-releases-kept")

      view
      |> form("#environment-form", %{"environment_form" => %{"name" => "Quality"}})
      |> render_submit()

      assert %{name: "Quality", source: :releases, git_branch: "qa"} =
               Ash.get!(Environment, qa.id, tenant: tenant.id, authorize?: false)
    end

    test "with Releases off a save of Saved keeps its git branch", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, saved} = Environment.saved(tenant.id)

      saved
      |> Ash.Changeset.for_update(:update, %{git_branch: "release/dev"}, tenant: tenant.id)
      |> Ash.update!(authorize?: false)

      {:ok, _} = TenantFeatures.put(tenant, :releases, false, user)
      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")
      view |> element("#edit-environment-#{saved.id}") |> render_click()

      view
      |> form("#environment-form", %{"environment_form" => %{"name" => "Dev"}})
      |> render_submit()

      assert {:ok, %{name: "Dev", source: :saves, location: :local, git_branch: "release/dev"}} =
               Environment.saved(tenant.id)
    end

    test "editing Saved keeps its source and place, and saves a new name", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, saved} = Environment.saved(tenant.id)
      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")

      view |> element("#edit-environment-#{saved.id}") |> render_click()
      assert has_element?(view, "#environment-builtin-note")
      refute has_element?(view, "#environment_form_source")
      refute has_element?(view, "#environment_form_location")

      view
      |> form("#environment-form", %{"environment_form" => %{"name" => "Dev"}})
      |> render_submit()

      assert {:ok, %{name: "Dev", builtin: true, source: :saves, location: :local}} =
               Environment.saved(tenant.id)
    end

    test "lists the environments in their order, with colour and description", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, prod} =
        create_environment(tenant, %{
          name: "Production",
          description: "Prod env",
          color: "#EF4444"
        })

      {:ok, dev} = create_environment(tenant, %{name: "Development"})

      {:ok, view, html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")

      # Saved first, then Production, created first, although D sorts first.
      {:ok, saved} = Environment.saved(tenant.id)

      assert all_rows(html) == [
               "environment-#{saved.id}",
               "environment-#{prod.id}",
               "environment-#{dev.id}"
             ]

      assert has_element?(view, "#environment-#{prod.id}", "Prod env")
      assert html =~ "#EF4444"
    end

    test "is absent while :environments is unlicensed", %{conn: conn, user: user, tenant: tenant} do
      Licensing.put_test_override(:features, %{environments: false})
      {:ok, _env} = create_environment(tenant, %{name: "Kept"})

      conn = log_in_user(conn, user)

      # The page's URL lands on the default entry.
      assert {:error, {:live_redirect, %{to: to}}} = live(conn, "/tenants/#{tenant.id}#{@page}")
      assert to =~ "tenants_tab=overview"

      {:ok, view, _html} = live(conn, to)

      refute has_element?(view, "[phx-value-tab='environments']")
      refute has_element?(view, "#environments-tab")
      # Variables stays under its own feature.
      assert has_element?(view, "[phx-value-tab='variables']")
    end
  end

  describe "creating" do
    test "New environment opens the dialog and saves", %{conn: conn, user: user, tenant: tenant} do
      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")

      view |> element("#new-environment") |> render_click()
      assert has_element?(view, "#environment-form")

      html =
        view
        |> form("#environment-form", %{
          "environment_form" => %{
            "name" => "Staging",
            "description" => "Staging environment",
            "color" => "#FFA500"
          }
        })
        |> render_submit()

      assert html =~ "Staging environment"
      assert [%Environment{name: "Staging", position: 2}] = environments(tenant)
    end

    test "a new environment goes last", %{conn: conn, user: user, tenant: tenant} do
      {:ok, _first} = create_environment(tenant, %{name: "Zulu"})

      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")

      view |> element("#new-environment") |> render_click()

      html =
        view
        |> form("#environment-form", %{"environment_form" => %{"name" => "Alpha"}})
        |> render_submit()

      assert Enum.map(environments(tenant), & &1.name) == ["Zulu", "Alpha"]
      assert length(rows_shown(html)) == 2
    end

    test "a blank name keeps the dialog open with an error", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")

      view |> element("#new-environment") |> render_click()

      view
      |> form("#environment-form", %{"environment_form" => %{"name" => ""}})
      |> render_submit()

      assert has_element?(view, "#environment-form")
      assert environments(tenant) == []
    end
  end

  describe "editing" do
    test "Edit opens the dialog filled and saves the change", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, env} = create_environment(tenant, %{name: "Old Name"})

      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")

      html = view |> element("#edit-environment-#{env.id}") |> render_click()
      assert html =~ "Edit Environment"
      assert html =~ "Old Name"

      html =
        view
        |> form("#environment-form", %{
          "environment_form" => %{"name" => "New Name", "description" => "Updated description"}
        })
        |> render_submit()

      assert html =~ "New Name"
      assert html =~ "Updated description"
      # The header's environment picker reads the environments again on the
      # tab's notice to the page, a message after the save's own render.
      html = render(view)
      assert view |> element("#environment-picker") |> render() =~ "New Name"
      refute html =~ "Old Name"
    end
  end

  test "Runs says which pipelines an environment's requests run", %{
    conn: conn,
    user: user,
    tenant: tenant
  } do
    {:ok, env} = create_environment(tenant, %{name: "Dev"})
    {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")

    assert has_element?(view, "#environment-source-#{env.id}", "Releases")

    view |> element("#edit-environment-#{env.id}") |> render_click()
    assert has_element?(view, "#environment_form_source option[value='releases'][selected]")

    view
    |> form("#environment-form", %{"environment_form" => %{"name" => "Dev", "source" => "saves"}})
    |> render_submit()

    assert has_element?(view, "#environment-source-#{env.id}", "What is saved")

    assert {:ok, %{source: :saves}} =
             Ash.get(Environment, env.id, authorize?: false, tenant: tenant.id)
  end

  describe "settings" do
    test "Edit shows the stored settings and saves new ones", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, env} =
        create_environment(tenant, %{name: "QA", settings: %{"retry_policy" => "safe"}})

      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")

      assert has_element?(view, "#environment-settings-summary-#{env.id}", "1 setting")

      view |> element("#edit-environment-#{env.id}") |> render_click()

      assert has_element?(
               view,
               "#environment-settings-retry-policy option[value='safe'][selected]"
             )

      view
      |> form("#environment-form", %{
        "environment_form" => %{"name" => "QA"},
        "environment-settings-error-detail" => "full",
        "environment-settings-redact-headers" => "x-a\nx-b"
      })
      |> render_submit()

      refute has_element?(view, "#environment-form")
      assert has_element?(view, "#environment-settings-summary-#{env.id}", "3 settings")

      assert {:ok, %{settings: settings}} =
               Ash.get(Environment, env.id, authorize?: false, tenant: tenant.id)

      assert settings == %{
               "retry_policy" => "safe",
               "error_detail" => "full",
               "redact_headers" => ["x-a", "x-b"]
             }
    end

    test "a field's change goes through the form and keeps the name typed", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, env} = create_environment(tenant, %{name: "QA"})
      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")
      view |> element("#edit-environment-#{env.id}") |> render_click()

      # A field with its own phx-change would send only itself, without the
      # form's other fields.
      refute has_element?(view, "#environment-settings-error-detail[phx-change]")

      view
      |> form("#environment-form", %{
        "environment_form" => %{"name" => "QA renamed"},
        "environment-settings-error-detail" => "full"
      })
      |> render_change(%{"_target" => ["environment-settings-error-detail"]})

      assert has_element?(
               view,
               "#environment-settings-error-detail option[value='full'][selected]"
             )

      assert has_element?(view, "#environment-form input[value='QA renamed']")
    end

    test "a value the parser refuses keeps the dialog open with the error", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, env} = create_environment(tenant, %{name: "QA"})
      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")

      assert has_element?(view, "#environment-settings-summary-#{env.id}", "Tenant's")
      view |> element("#edit-environment-#{env.id}") |> render_click()

      html =
        view
        |> form("#environment-form", %{
          "environment_form" => %{"name" => "QA"},
          "environment-settings-timeout-ms" => "5"
        })
        |> render_submit()

      assert has_element?(view, "#environment-form")
      assert html =~ "timeout_ms=5"
    end
  end

  describe "deleting" do
    test "Delete warns about the variables and removes the environment", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, env} = create_environment(tenant, %{name: "Doomed"})

      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")

      assert has_element?(
               view,
               "#delete-environment-#{env.id}[data-confirm*='All variables and stores of this environment will be deleted.']"
             )

      view |> element("#delete-environment-#{env.id}") |> render_click()

      refute has_element?(view, "#environment-#{env.id}")
      assert environments(tenant) == []
    end
  end

  describe "moving" do
    setup %{tenant: tenant} do
      envs =
        for name <- ["One", "Two", "Three"] do
          {:ok, env} = create_environment(tenant, %{name: name})
          env
        end

      {:ok, envs: envs}
    end

    test "the first cannot move up and the last cannot move down", %{
      conn: conn,
      user: user,
      tenant: tenant,
      envs: [one, two, three]
    } do
      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")

      assert has_element?(view, "#move-environment-up-#{one.id}[disabled]")
      refute has_element?(view, "#move-environment-down-#{one.id}[disabled]")
      refute has_element?(view, "#move-environment-up-#{two.id}[disabled]")
      refute has_element?(view, "#move-environment-down-#{two.id}[disabled]")
      refute has_element?(view, "#move-environment-up-#{three.id}[disabled]")
      assert has_element?(view, "#move-environment-down-#{three.id}[disabled]")
    end

    test "Move up swaps an environment with the one above", %{
      conn: conn,
      user: user,
      tenant: tenant,
      envs: [one, two, three]
    } do
      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")

      html = view |> element("#move-environment-up-#{three.id}") |> render_click()

      assert Enum.map(environments(tenant), & &1.name) == ["One", "Three", "Two"]

      assert rows_shown(html) == [
               "environment-#{one.id}",
               "environment-#{three.id}",
               "environment-#{two.id}"
             ]
    end

    test "Move down swaps an environment with the one below", %{
      conn: conn,
      user: user,
      tenant: tenant,
      envs: [one, two, three]
    } do
      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")

      html = view |> element("#move-environment-down-#{one.id}") |> render_click()

      assert Enum.map(environments(tenant), & &1.name) == ["Two", "One", "Three"]
      assert List.first(rows_shown(html)) == "environment-#{two.id}"
      assert has_element?(view, "#move-environment-up-#{two.id}[disabled]")
      refute has_element?(view, "#move-environment-up-#{one.id}[disabled]")
      _ = three
    end
  end

  describe "swapped/3" do
    test "swaps neighbours and refuses at the ends or for an unknown id" do
      assert EnvironmentsTab.swapped(~w(a b c), "b", "up") == {:ok, ~w(b a c)}
      assert EnvironmentsTab.swapped(~w(a b c), "b", "down") == {:ok, ~w(a c b)}
      assert EnvironmentsTab.swapped(~w(a b c), "a", "up") == :error
      assert EnvironmentsTab.swapped(~w(a b c), "c", "down") == :error
      assert EnvironmentsTab.swapped(~w(a b c), "x", "up") == :error
    end
  end

  # The tenant's environments but its built-in Saved one, which every
  # tenant has first.
  defp environments(tenant) do
    tenant.id
    |> Environment.by_tenant!(tenant: tenant.id, authorize?: false)
    |> Enum.reject(& &1.builtin)
  end

  describe "compile" do
    test "an environment that runs releases here can compile them", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, env} = create_environment(tenant, %{name: "QA"})
      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")
      refute has_element?(view, "#environment-source-#{env.id}", "compiled")

      view |> element("#edit-environment-#{env.id}") |> render_click()
      assert has_element?(view, "#environment_form_compile_releases")

      view
      |> form("#environment-form", %{"environment_form" => %{"compile_releases" => "true"}})
      |> render_submit()

      assert has_element?(view, "#environment-source-#{env.id}", "compiled")

      assert {:ok, %{compile_releases: true}} =
               Ash.get(Environment, env.id, authorize?: false, tenant: tenant.id)
    end

    test "the box is not offered where it does not apply, and is off there", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, env} = create_environment(tenant, %{name: "Prod", compile_releases: true})
      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")
      view |> element("#edit-environment-#{env.id}") |> render_click()

      view
      |> form("#environment-form", %{
        "environment_form" => %{"location" => "remote", "git_branch" => "release/prod"}
      })
      |> render_change()

      refute has_element?(view, "#environment_form_compile_releases")

      view
      |> form("#environment-form", %{
        "environment_form" => %{"location" => "remote", "git_branch" => "release/prod"}
      })
      |> render_submit()

      assert {:ok, %{location: :remote, compile_releases: false}} =
               Ash.get(Environment, env.id, authorize?: false, tenant: tenant.id)
    end
  end

  describe "git" do
    test "live on arrival is offered only where releases go live", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, saved} = Environment.saved(tenant.id)
      {:ok, env} = create_environment(tenant, %{name: "QA"})
      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")

      view |> element("#edit-environment-#{saved.id}") |> render_click()
      refute has_element?(view, "#environment_form_activate_on_arrival")

      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")
      view |> element("#edit-environment-#{env.id}") |> render_click()
      assert has_element?(view, "#environment_form_activate_on_arrival")

      view
      |> form("#environment-form", %{"environment_form" => %{"source" => "saves"}})
      |> render_change()

      refute has_element?(view, "#environment_form_activate_on_arrival")
    end

    test "an environment's branch, place and arrival are saved and shown", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, env} = create_environment(tenant, %{name: "Prod"})
      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")

      assert has_element?(view, "#environment-git-#{env.id}", "—")

      view |> element("#edit-environment-#{env.id}") |> render_click()

      html =
        view
        |> form("#environment-form", %{
          "environment_form" => %{
            "name" => "Prod",
            "git_branch" => "release/prod",
            "location" => "remote",
            "activate_on_arrival" => "true"
          }
        })
        |> render_submit()

      refute html =~ "environment-form"
      assert has_element?(view, "#environment-git-#{env.id}", "release/prod")
      assert has_element?(view, "#environment-git-#{env.id}", "remote")
      assert has_element?(view, "#environment-git-#{env.id}", "live on arrival")

      assert {:ok, %{git_branch: "release/prod", location: :remote, activate_on_arrival: true}} =
               Ash.get(Environment, env.id, authorize?: false, tenant: tenant.id)
    end

    test "a remote environment without a branch keeps the dialog open with the error", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")
      view |> element("#new-environment") |> render_click()

      html =
        view
        |> form("#environment-form", %{
          "environment_form" => %{"name" => "Prod", "location" => "remote"}
        })
        |> render_submit()

      assert html =~ "is needed by a remote environment"
      assert environments(tenant) == []
    end

    test "the Releases group holds Environments and Git repository", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@git_page}")

      assert has_element?(view, "#git-connection-form")
      refute has_element?(view, "#environments-tab")

      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@page}")
      refute has_element?(view, "#git-connection-form")
    end

    @tag :tmp_dir
    test "the repository is saved with its key unseen, tested and removed", %{
      conn: conn,
      user: user,
      tenant: tenant,
      tmp_dir: dir
    } do
      bare = Path.join(dir, "releases.git")

      {_, 0} =
        System.cmd("git", ["init", "--bare", "--initial-branch=main", bare],
          env: [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]
        )

      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@git_page}")

      assert has_element?(view, "#git-connection-form")
      refute has_element?(view, "#git-connection-test")

      view
      |> form("#git-connection-form", %{
        "git" => %{
          "repository" => "git@git.example.com:team/releases.git",
          "auth" => "ssh_key",
          "credential" => "-----BEGIN OPENSSH PRIVATE KEY-----"
        }
      })
      |> render_submit()

      html = render(view)
      refute html =~ "BEGIN OPENSSH PRIVATE KEY-----\""
      assert has_element?(view, "#git-connection-credential[placeholder^='Stored']")
      assert has_element?(view, "#git-connection-clear-credential")

      # A public repository on disk, which tests may reach.
      view
      |> form("#git-connection-form", %{
        "git" => %{"repository" => "file://" <> bare, "auth" => "none"}
      })
      |> render_submit()

      view |> element("#git-connection-test") |> render_click()
      render_async(view)
      assert has_element?(view, "#git-connection-test-result", "no branches yet")

      # Frozen tests go masked unless left out.
      assert has_element?(view, "#git-connection-frozen-tests option[value='masked'][selected]")

      view
      |> form("#git-connection-form", %{"git" => %{"frozen_tests" => "left_out"}})
      |> render_submit()

      assert {:ok, %{frozen_tests: :left_out}} =
               GitConnections.get(tenant.id, actor: user)

      # An unsaved change turns Test off, says why, and a test keeps it.
      view
      |> form("#git-connection-form", %{"git" => %{"poll_interval_seconds" => "300"}})
      |> render_change()

      assert has_element?(view, "#git-connection-test[disabled]")
      assert has_element?(view, "#git-connection-test-hint")
      assert has_element?(view, "#git-connection-poll-interval[value='300']")

      # Host keys show for an ssh address alone; they arrive from the
      # browser with CRLF and still read as saved.
      refute has_element?(view, "#git-connection-known-hosts")

      view
      |> form("#git-connection-form", %{
        "git" => %{"repository" => "git@git.example.com:team/releases.git"}
      })
      |> render_change()

      view
      |> form("#git-connection-form", %{
        "git" => %{"poll_interval_seconds" => "60", "known_hosts" => "a\r\nb"}
      })
      |> render_submit()

      assert {:ok, %{known_hosts: "a\nb"}} =
               GitConnections.get(tenant.id, authorize?: false)

      view
      |> form("#git-connection-form", %{"git" => %{"known_hosts" => "a\r\nb"}})
      |> render_change()

      refute has_element?(view, "#git-connection-test[disabled]")

      view |> element("#git-connection-remove") |> render_click()
      refute has_element?(view, "#git-connection-test")

      assert {:ok, nil} =
               GitConnections.get(tenant.id, authorize?: false)
    end

    test "an error names the field", %{conn: conn, user: user, tenant: tenant} do
      {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}#{@git_page}")

      html =
        view
        |> form("#git-connection-form", %{
          "git" => %{"repository" => "git@git.example.com:a.git", "auth" => "ssh_key"}
        })
        |> render_submit()

      assert html =~ "an SSH key is needed"
    end
  end

  # The rows after the built-in Saved one, which is always first.
  defp rows_shown(html) do
    ["environment-" <> _saved | rows] = all_rows(html)
    rows
  end

  defp all_rows(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#environments-list tbody tr")
    |> LazyHTML.attribute("id")
  end

  defp create_environment(tenant, attrs) do
    attrs = Map.merge(%{tenant_id: tenant.id}, attrs)

    Environment
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create(authorize?: false, tenant: tenant.id)
  end
end
