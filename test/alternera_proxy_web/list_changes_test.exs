defmodule AlterneraProxyWeb.ListChangesTest do
  @moduledoc """
  The live Tests and Pipelines lists (spec 061): change events gathered into
  one batch, the batch split into marks on the page, entries for the
  "not on this page" chip and delete toasts, a burst summarised, and marks
  that age out.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Changes.Meta
  alias AlterneraProxyWeb.ListChanges
  alias Phoenix.LiveView.Socket
  alias Phoenix.LiveView.Utils

  @t0 ~U[2026-10-19 12:00:00.000000Z]

  defp meta(attrs \\ []) do
    struct!(
      Meta,
      Keyword.merge(
        [action: :updated, name: "orders", actor_id: "bo", actor_name: "Bo", via: :user, at: @t0],
        attrs
      )
    )
  end

  defp batch(messages), do: Enum.reduce(messages, %{}, &ListChanges.fold(&2, &1))

  describe "fold/2" do
    test "one entry per record; created stays created, a delete wins, the latest meta wins" do
      later = meta(actor_name: "Cy", at: DateTime.add(@t0, 5))

      folded =
        batch([
          {:test_changed, "t", "a", meta(action: :created)},
          {:test_changed, "t", "a", later},
          {:pipeline_changed, "t", "b", meta()},
          {:pipelines_deleted, "t", ["b", "c"], later}
        ])

      assert %{"a" => %{kind: :created, meta: ^later}} = folded
      assert %{"b" => %{kind: :deleted}, "c" => %{kind: :deleted}} = folded
      assert map_size(folded) == 3
    end

    test "the page's own later write does not hide another user's change" do
      me = self()

      folded =
        batch([
          {:pipeline_changed, "t", "x", meta()},
          {:pipeline_changed, "t", "x", meta(actor_id: "anna", actor_name: "Anna", origin: me)}
        ])

      assert %{"x" => %{kind: :changed, meta: %Meta{actor_name: "Bo"}}} = folded

      classified =
        ListChanges.classify(folded,
          self: me,
          user_id: "anna",
          on_page: MapSet.new(["x"]),
          was_on_page: MapSet.new(["x"]),
          noun: "pipeline"
        )

      assert classified.marks["x"].text == "Changed by Bo"
    end

    test "the page's own delete after another user's change is the page's own" do
      me = self()

      folded =
        batch([
          {:pipeline_changed, "t", "x", meta()},
          {:pipelines_deleted, "t", ["x"], meta(actor_id: "anna", origin: me)}
        ])

      assert %{"x" => %{kind: :deleted, meta: %Meta{origin: ^me}}} = folded
    end

    test "a record created and deleted within one batch leaves nothing behind" do
      folded =
        batch([
          {:test_changed, "t", "brief", meta(action: :created)},
          {:test_changed, "t", "brief", meta()},
          {:tests_deleted, "t", ["brief"], meta()}
        ])

      assert folded == %{}
    end

    test "anything else on the topic is not a change" do
      assert ListChanges.fold(%{}, {:compilation_completed, %{}}) == %{}
    end
  end

  describe "classify/2" do
    test "own page skipped; on the page a mark; elsewhere the chip; deletes toasted" do
      me = self()

      classified =
        batch([
          {:test_changed, "t", "mine", meta(origin: me)},
          {:test_changed, "t", "here", meta()},
          {:test_changed, "t", "new", meta(action: :created)},
          {:test_changed, "t", "away", meta()},
          {:tests_deleted, "t", ["gone"], meta(name: "old one")},
          {:tests_deleted, "t", ["unseen"], meta(name: "never shown")}
        ])
        |> ListChanges.classify(
          self: me,
          user_id: "anna",
          on_page: MapSet.new(["here", "new", "mine"]),
          was_on_page: MapSet.new(["here", "gone", "mine"]),
          noun: "test"
        )

      assert Map.keys(classified.marks) |> Enum.sort() == ["here", "new"]
      assert classified.marks["here"].text == "Changed by Bo"
      assert classified.marks["new"].text == "Created by Bo"
      assert classified.marks["here"].at == @t0

      assert Map.keys(classified.off_page) |> Enum.sort() == ["away", "unseen"]
      assert classified.off_page["unseen"].kind == :deleted
      assert classified.off_page["unseen"].name == "never shown"

      assert classified.toasts == ["Bo deleted 'old one'"]
      refute classified.burst?
    end

    test "deletes by one actor in one batch: one toast" do
      classified =
        batch([{:tests_deleted, "t", ["a", "b", "c"], meta()}])
        |> ListChanges.classify(
          self: self(),
          user_id: "anna",
          on_page: MapSet.new(),
          was_on_page: MapSet.new(["a", "b", "c"]),
          noun: "test"
        )

      assert classified.toasts == ["Bo deleted 3 tests"]
    end

    test "more than 20 records: one summary, no marks, no chip" do
      messages = for i <- 1..21, do: {:pipeline_changed, "t", "p#{i}", meta()}

      classified =
        batch(messages)
        |> ListChanges.classify(
          self: self(),
          user_id: "anna",
          on_page: MapSet.new(["p1"]),
          was_on_page: MapSet.new(),
          noun: "pipeline"
        )

      assert classified.burst?
      assert classified.marks == %{}
      assert classified.off_page == %{}
      assert classified.toasts == ["21 pipelines changed by Bo"]
    end

    test "a burst by several people names none" do
      messages =
        for i <- 1..21,
            do: {:pipeline_changed, "t", "p#{i}", meta(actor_name: "P#{rem(i, 2)}")}

      classified =
        batch(messages)
        |> ListChanges.classify(
          self: self(),
          user_id: "anna",
          on_page: MapSet.new(),
          was_on_page: MapSet.new(),
          noun: "pipeline"
        )

      assert classified.toasts == ["21 pipelines changed"]
    end
  end

  describe "who/2" do
    test "another person, you elsewhere, your assistant, the system" do
      assert ListChanges.who(meta(), "anna") == "Bo"
      assert ListChanges.who(meta(actor_id: "anna"), "anna") == "you (another tab)"
      assert ListChanges.who(meta(actor_id: "anna", via: :assistant), "anna") == "you (assistant)"
      assert ListChanges.who(meta(actor_id: "anna", via: :api_key), "anna") == "you (API key)"

      assert ListChanges.who(meta(actor_id: nil, actor_name: nil, via: :system), "anna") ==
               "the system"
    end

    test "a toast starts with a capital" do
      classified =
        batch([{:tests_deleted, "t", ["a"], meta(actor_id: "anna", via: :assistant)}])
        |> ListChanges.classify(
          self: self(),
          user_id: "anna",
          on_page: MapSet.new(),
          was_on_page: MapSet.new(["a"]),
          noun: "test"
        )

      assert classified.toasts == ["You (assistant) deleted 'orders'"]
    end

    test "a person's own name keeps its case in a toast" do
      classified =
        batch([{:tests_deleted, "t", ["a"], meta(actor_name: "tenant_admin")}])
        |> ListChanges.classify(
          self: self(),
          user_id: "anna",
          on_page: MapSet.new(),
          was_on_page: MapSet.new(["a"]),
          noun: "test"
        )

      assert classified.toasts == ["tenant_admin deleted 'orders'"]

      # Not mistaken for `who/2`'s own "you (…)" either.
      classified =
        batch([{:tests_deleted, "t", ["a"], meta(actor_name: "young_admin")}])
        |> ListChanges.classify(
          self: self(),
          user_id: "anna",
          on_page: MapSet.new(),
          was_on_page: MapSet.new(["a"]),
          noun: "test"
        )

      assert classified.toasts == ["young_admin deleted 'orders'"]
    end
  end

  describe "tree_paths/2" do
    test "the groups above a record, deepest first; none when the tree lacks it" do
      tree = [
        {:group,
         %{
           path: "team:a",
           children: [
             {:group, %{path: "team:a.env:prod", children: [{:test, %{id: "x"}, "leaf-x"}]}}
           ]
         }},
        {:test, %{id: "y"}, "leaf-y"}
      ]

      assert ListChanges.tree_paths(tree, "x") == ["team:a.env:prod", "team:a"]
      assert ListChanges.tree_paths(tree, "y") == []
      assert ListChanges.tree_paths(tree, "z") == []
    end
  end

  describe "the page's state" do
    defp socket, do: ListChanges.init(%Socket{})

    test "each event pushes the timer back, but no further than a second after the first" do
      socket = ListChanges.enqueue(socket(), {:test_changed, "t", "a", meta()})
      first_at = socket.assigns.list_changes_first_at

      socket = %{
        socket
        | assigns: %{socket.assigns | list_changes_first_at: first_at - 900}
      }

      socket = ListChanges.enqueue(socket, {:test_changed, "t", "b", meta()})

      # 100 ms left of the second: the tick comes well before the usual 300 ms.
      assert Process.read_timer(socket.assigns.list_changes_timer) <= 100
      assert_receive :apply_list_changes, 500
    end

    test "a batch that folds to nothing lets its timer go" do
      socket =
        socket()
        |> ListChanges.enqueue({:test_changed, "t", "brief", meta(action: :created)})
        |> ListChanges.enqueue({:tests_deleted, "t", ["brief"], meta()})

      assert socket.assigns.list_changes_pending == %{}
      assert socket.assigns.list_changes_timer == nil
      assert socket.assigns.list_changes_first_at == nil
      refute_receive :apply_list_changes, 500
    end

    test "a summary toast replaces the previous one" do
      socket =
        Enum.reduce(1..21, socket(), fn i, acc ->
          ListChanges.enqueue(acc, {:test_changed, "t", "t#{i}", meta()})
        end)

      {batch, socket} = ListChanges.take_batch(socket)

      socket =
        ListChanges.apply_batch(socket, batch,
          user_id: "anna",
          on_page: MapSet.new(),
          was_on_page: MapSet.new(),
          noun: "test",
          paths: fn _ -> [] end
        )

      assert [["notification", %{id: "list-changes-summary"}]] = Utils.get_push_events(socket)
    end

    test "the first event arms the gathering timer, later ones join the batch" do
      socket =
        socket()
        |> ListChanges.enqueue({:test_changed, "t", "a", meta()})
        |> ListChanges.enqueue({:test_changed, "t", "b", meta()})

      assert is_reference(socket.assigns.list_changes_timer)
      assert_receive :apply_list_changes, 1_000
      refute_receive :apply_list_changes, 400

      {batch, socket} = ListChanges.take_batch(socket)
      assert Map.keys(batch) |> Enum.sort() == ["a", "b"]
      assert socket.assigns.list_changes_pending == %{}
      assert socket.assigns.list_changes_timer == nil
    end

    test "applying marks rows, fills the chip, pushes the pulse and the toasts" do
      socket =
        socket()
        |> ListChanges.enqueue({:test_changed, "t", "here", meta()})
        |> ListChanges.enqueue({:test_changed, "t", "away", meta()})
        |> ListChanges.enqueue({:tests_deleted, "t", ["gone"], meta(name: "old")})

      {batch, socket} = ListChanges.take_batch(socket)

      socket =
        ListChanges.apply_batch(socket, batch,
          user_id: "anna",
          on_page: MapSet.new(["here"]),
          was_on_page: MapSet.new(["here", "gone"]),
          noun: "test",
          paths: fn "here" -> ["orders/create", "orders"] end
        )

      assert Map.keys(socket.assigns.change_marks) == ["here"]
      assert Map.keys(socket.assigns.off_page_changes) == ["away"]
      assert is_reference(socket.assigns.list_changes_prune_timer)

      assert [
               ["list:pulse", %{items: [%{row: "here", paths: ["orders/create", "orders"]}]}],
               ["notification", %{type: "info", message: "Bo deleted 'old'"}]
             ] = Utils.get_push_events(socket)
    end

    test "a burst pushes the summary only" do
      socket =
        Enum.reduce(1..21, socket(), fn i, acc ->
          ListChanges.enqueue(acc, {:test_changed, "t", "t#{i}", meta()})
        end)

      {batch, socket} = ListChanges.take_batch(socket)

      socket =
        ListChanges.apply_batch(socket, batch,
          user_id: "anna",
          on_page: MapSet.new(["t1"]),
          was_on_page: MapSet.new(["t1"]),
          noun: "test",
          paths: fn _ -> [] end
        )

      assert socket.assigns.change_marks == %{}

      assert [["notification", %{message: "21 tests changed by Bo"}]] =
               Utils.get_push_events(socket)
    end

    test "reload_and_apply reloads once, judges the page before and after, and applies" do
      socket =
        socket()
        |> Phoenix.Component.assign(:current_user, %{id: "anna"})
        |> Phoenix.Component.assign(:shown, MapSet.new(["gone", "here"]))
        |> ListChanges.enqueue({:test_changed, "t", "here", meta()})
        |> ListChanges.enqueue({:tests_deleted, "t", ["gone"], meta(name: "old")})

      socket =
        ListChanges.reload_and_apply(socket,
          noun: "test",
          reload: &Phoenix.Component.assign(&1, :shown, MapSet.new(["here"])),
          visible_ids: & &1.assigns.shown,
          tree: fn _socket -> nil end
        )

      assert Map.keys(socket.assigns.change_marks) == ["here"]

      assert [["list:pulse", %{items: [%{row: "here", paths: []}]}], ["notification", _]] =
               Utils.get_push_events(socket)
    end

    test "reload_and_apply does nothing for an empty batch" do
      socket =
        ListChanges.reload_and_apply(socket(),
          noun: "test",
          reload: fn _ -> flunk("reloaded for nothing") end,
          visible_ids: fn _ -> MapSet.new() end,
          tree: fn _ -> nil end
        )

      assert Utils.get_push_events(socket) == []
    end

    test "defer keeps the batch for later and lets the next event re-arm" do
      socket =
        socket()
        |> ListChanges.enqueue({:test_changed, "t", "a", meta()})
        |> ListChanges.defer()

      assert socket.assigns.list_changes_timer == nil
      assert Map.keys(socket.assigns.list_changes_pending) == ["a"]
      assert ListChanges.pending?(socket)
    end

    test "seen and expired marks go; the chip resets; reset drops everything" do
      old = meta(at: DateTime.add(@t0, -6 * 60))

      socket =
        socket()
        |> ListChanges.enqueue({:test_changed, "t", "a", meta()})
        |> ListChanges.enqueue({:test_changed, "t", "b", old})
        |> ListChanges.enqueue({:test_changed, "t", "c", meta()})

      {batch, socket} = ListChanges.take_batch(socket)

      socket =
        ListChanges.apply_batch(socket, batch,
          user_id: "anna",
          on_page: MapSet.new(["a", "b"]),
          was_on_page: MapSet.new(),
          noun: "test",
          paths: fn _ -> [] end
        )

      assert Map.keys(socket.assigns.off_page_changes) == ["c"]

      socket = ListChanges.handle_prune(socket, @t0)
      assert Map.keys(socket.assigns.change_marks) == ["a"]
      assert is_reference(socket.assigns.list_changes_prune_timer)

      socket = ListChanges.seen(socket, "a")
      assert socket.assigns.change_marks == %{}

      socket = ListChanges.reset_off_page(socket)
      assert socket.assigns.off_page_changes == %{}

      socket =
        socket
        |> ListChanges.enqueue({:test_changed, "t", "z", meta()})
        |> ListChanges.reset()

      assert socket.assigns.list_changes_pending == %{}
      assert socket.assigns.list_changes_timer == nil
    end
  end
end
