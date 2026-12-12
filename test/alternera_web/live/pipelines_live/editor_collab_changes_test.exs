defmodule AlterneraWeb.PipelinesLive.EditorCollabChangesTest do
  @moduledoc """
  Two pipeline editors on one editing session (feature 055, phase 2):
  what another participant's change looks like here (a flash, a toast, a value
  pushed into a focused field), and agents, the page's user's own
  assistant among them (spec 057).

  The rest is in
  `AlterneraWeb.PipelinesLive.EditorCollabTest`,
  `AlterneraWeb.PipelinesLive.EditorCollabActivityTest` and
  `AlterneraWeb.PipelinesLive.EditorCollabSignalsTest`; the four
  files share `AlterneraWeb.EditorCollabHelpers` and run side by side.
  Ada and Bob are tenant admins, Vic a log viewer.
  """

  # Each test's session is keyed by its own pipeline, and it carries its
  # opener's `$callers` (sandbox connection, gate override, settings-cache
  # instance), so the application's supervisor and registry are shared
  # without one test seeing another's.
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import AlterneraWeb.EditorCollabHelpers

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.Pipeline

  # Cards of the steps, in Before.

  setup :setup_editor_collab

  describe "what another participant does, seen in the editor" do
    test "a person's change flashes with their name and raises no toast", ctx do
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)
      set_host(b, "flash.example.com")
      settle(ctx)
      _ = render(a)

      assert_push_event(a, "editing:flash", %{
        targets: [%{node: "meta", field: "host_pattern"}],
        name: "Bob"
      })

      refute_push_event(a, "notification", %{id: "editing-changed-" <> _})
    end

    test "an agent's note stays as a toast until its change, which flashes and raises one",
         ctx do
      a = open(ctx.ada, ctx)
      settle(ctx)
      session = Sessions.lookup(ctx.key)

      agent =
        Ash.get!(Alternera.Accounts.User, ctx.ada_user.id, authorize?: false)
        |> then(
          &%{
            &1
            | __metadata__:
                Map.put(&1.__metadata__ || %{}, :api_key, %{
                  role: :tenant_admin,
                  name: "dev-agent"
                })
          }
        )

      {:ok, agent_id, snap} = Session.join(session, agent, lease: true)
      :ok = Session.working_on(session, agent_id, "tag", "settings", "adding a header")
      settle(ctx)

      assert_push_event(a, "notification", %{
        id: "editing-note-" <> ^agent_id,
        persist: true,
        message: "dev-agent is working on the settings of tag: adding a header"
      })

      {:ok, %{results: [:applied]}} =
        Session.apply_many(
          session,
          agent_id,
          [%{"type" => "set_meta", "field" => "description", "value" => "from the agent"}],
          snap.rev
        )

      settle(ctx)
      _ = render(a)

      assert_push_event(a, "notification", %{
        id: "editing-changed-" <> ^agent_id,
        message: "dev-agent changed the description"
      })

      assert_push_event(a, "notification-dismiss", %{id: "editing-note-" <> ^agent_id})
    end
  end

  describe "a field the other changed while it had the focus here" do
    # In a browser the focused input keeps the old text (LiveView never
    # patches a focused input), and the form posts it with every change and
    # on Save. Bob's page is driven as that browser would.
    defp ada_sets_description(a) do
      a
      |> form("#pipeline-editor-form", %{"pipeline" => %{"description" => "from ada"}})
      |> render_change(%{"_target" => ["pipeline", "description"]})
    end

    test "the new value is pushed into it; a change elsewhere does not write the old one back",
         ctx do
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)
      focus(b, "meta", "description")

      ada_sets_description(a)
      settle(ctx)

      assert_push_event(b, "editing:field-value", %{
        values: [%{node: "meta", field: "description", input: 0, from: "", to: "from ada"}]
      })

      b
      |> form("#pipeline-editor-form", %{
        "pipeline" => %{"name" => "Bob's name", "description" => ""}
      })
      |> render_change(%{"_target" => ["pipeline", "name"]})

      settle(ctx)
      assert draft(ctx).document["description"] == "from ada"
      assert draft(ctx).document["name"] == "Bob's name"
    end

    test "a Save does not take it either, unless it has the focus", ctx do
      a = open(ctx.ada, ctx)
      b = open(ctx.bob, ctx)
      focus(b, "meta", "description")
      ada_sets_description(a)
      settle(ctx)

      focus(b, "meta", "name")

      b
      |> form("#pipeline-editor-form", %{"pipeline" => %{"description" => ""}})
      |> render_submit()

      settle(ctx)

      assert Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id).description ==
               "from ada"

      focus(b, "meta", "description")

      b
      |> form("#pipeline-editor-form", %{"pipeline" => %{"description" => "bob's own"}})
      |> render_submit()

      settle(ctx)

      assert Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id).description ==
               "bob's own"
    end
  end

  describe "agents" do
    test "an agent shows by its key's name in the heading, the changes and the activity", ctx do
      a = open(ctx.ada, ctx)

      owner = create_user(%{name: "Key Owner"})
      create_membership(owner, ctx.tenant, "tenant_admin")

      agent = %{
        owner
        | __metadata__:
            Map.put(owner.__metadata__ || %{}, :api_key, %{role: :tenant_admin, name: "dev-agent"})
      }

      session = Sessions.lookup(ctx.key)
      {:ok, id, _snap} = Session.join(session, agent, lease: true)
      settle(ctx)

      # The session has handled the join, but the presence reaches the view
      # by a message of its own, which a loaded CI runner can deliver later.
      assert eventually(fn ->
               has_element?(a, "#editing-presence [data-editing-participant]", "dev-agent")
             end)

      assert has_element?(a, "#editing-presence .hero-cpu-chip")

      {:ok, _rev} =
        Session.apply(session, id, %{
          "type" => "set_node",
          "id" => "tag",
          "field" => "description",
          "value" => "from the agent"
        })

      settle(ctx)

      assert eventually(fn ->
               has_element?(a, "#editing-draft-changes", "dev-agent") and
                 has_element?(a, "#editing-activity", "dev-agent")
             end)

      assert step(ctx, "tag")["description"] == "from the agent"
      assert render(a) =~ "from the agent"

      :ok = Session.leave(session, id)
      settle(ctx)

      assert eventually(fn ->
               not has_element?(a, "#editing-presence [data-editing-participant]", "dev-agent")
             end)
    end
  end

  describe "the page's user's own assistant (spec 057)" do
    # A super admin whose assistant sidebar is open: their own assistant's
    # changes are reported in the sidebar, so the editor raises no toast
    # for them. Every other agent's still do.
    setup ctx do
      %{sam: create_user(%{name: "Sam", is_super_admin: true, current_tenant_id: ctx.tenant.id})}
    end

    defp sidebar_open(user, open?) do
      user
      |> Ash.Changeset.for_update(:update_assistant_preferences, %{assistant_sidebar_open: open?},
        actor: user
      )
      |> Ash.update!()
    end

    defp key_actor(user, key) do
      %{user | __metadata__: Map.put(user.__metadata__ || %{}, :api_key, key)}
    end

    defp agent_sets_description(ctx, actor, value) do
      session = Sessions.lookup(ctx.key)
      {:ok, agent_id, snap} = Session.join(session, actor, lease: true)

      {:ok, %{results: [:applied]}} =
        Session.apply_many(
          session,
          agent_id,
          [%{"type" => "set_meta", "field" => "description", "value" => value}],
          snap.rev
        )

      settle(ctx)
      agent_id
    end

    # A conversation key's metadata, as CachedApiKeyAuth leaves it.
    defp assistant(_user),
      do: %{role: :tenant_admin, name: "assistant:c1", conversation_id: Ecto.UUID.generate()}

    test "with the sidebar open, the own assistant's change flashes but raises no toast", ctx do
      sam = sidebar_open(ctx.sam, true)
      page = open(log_in_user(build_conn(), sam), ctx)
      settle(ctx)

      agent_id = agent_sets_description(ctx, key_actor(sam, assistant(sam)), "from the assistant")
      _ = render(page)

      assert_push_event(page, "editing:flash", %{name: "Assistant for Sam"})
      refute_push_event(page, "notification", %{id: "editing-changed-" <> ^agent_id})
    end

    test "another agent of the same user still raises a toast", ctx do
      sam = sidebar_open(ctx.sam, true)
      page = open(log_in_user(build_conn(), sam), ctx)
      settle(ctx)

      other = key_actor(sam, %{role: :tenant_admin, name: "dev-agent"})
      agent_id = agent_sets_description(ctx, other, "from the other agent")
      _ = render(page)

      assert_push_event(page, "notification", %{
        id: "editing-changed-" <> ^agent_id,
        message: "dev-agent changed the description"
      })
    end

    test "with the sidebar closed, the own assistant's change raises a toast", ctx do
      sam = sidebar_open(ctx.sam, false)
      page = open(log_in_user(build_conn(), sam), ctx)
      settle(ctx)

      agent_id = agent_sets_description(ctx, key_actor(sam, assistant(sam)), "from the assistant")
      _ = render(page)

      assert_push_event(page, "notification", %{
        id: "editing-changed-" <> ^agent_id,
        message: "Assistant for Sam changed the description"
      })
    end

    test "someone else's assistant raises a toast", ctx do
      sam = sidebar_open(ctx.sam, true)
      page = open(log_in_user(build_conn(), sam), ctx)
      settle(ctx)

      ada = Ash.get!(Alternera.Accounts.User, ctx.ada_user.id, authorize?: false)

      agent_id =
        agent_sets_description(ctx, key_actor(ada, assistant(ada)), "from Ada's assistant")

      _ = render(page)

      assert_push_event(page, "notification", %{
        id: "editing-changed-" <> ^agent_id,
        message: "Assistant for Ada changed the description"
      })
    end
  end
end
