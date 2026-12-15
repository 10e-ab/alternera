defmodule AlterneraWeb.PipelinesLive.EditorPairedStepsTest do
  @moduledoc """
  A Throttle or Circuit breaker step that opens the rest of the exchange
  in Before, and its Close in After, in the pipeline editor's Parallel
  layout (`Editor.Sections`, `Editor.NodeCard`, `ExchangePairs`): the
  pickers offer the openers only where they may stand and never Close;
  adding one brings its Close at its mirror place; a pair is removed as
  one; a Close keeps to After's top level and never passes another; an
  opener moved or renamed carries its Close along; the cards show the
  pair and link its halves.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Editing.SessionSupervisor
  alias Alternera.Pipelines.FlowCheck
  alias Alternera.Pipelines.Pipeline
  alias AlterneraWeb.PipelinesLive.ExchangePairs

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Pairs Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "pairs_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  # Before: the breaker, a choice, the throttle, a For each; After: the
  # throttle's Close, a step, the breaker's Close (the mirror order).
  defp before_steps do
    [
      %{"id" => "erp-breaker", "plugin" => "circuit_breaker", "settings" => %{"failures" => 3}},
      %{
        "id" => "pick",
        "type" => "choice",
        "branches" => [
          %{
            "when" => [%{"type" => "method", "value" => "GET"}],
            "steps" => [
              %{"id" => "noop", "plugin" => "rewrite", "settings" => %{"rewrites" => []}}
            ]
          }
        ]
      },
      %{
        "id" => "erp-turn",
        "plugin" => "throttle",
        "settings" => %{"name" => "erp", "calls" => 10, "per_ms" => 5000}
      },
      %{
        "id" => "loop",
        "type" => "for_each",
        "settings" => %{
          "each" => %{"in" => "request_body", "path" => "$.items"},
          "targets" => []
        },
        "steps" => [%{"id" => "a", "plugin" => "return", "settings" => %{"value" => "a"}}]
      }
    ]
  end

  defp after_steps do
    [
      %{"id" => "erp-turn-close", "plugin" => "close", "settings" => %{"of" => "erp-turn"}},
      %{"id" => "mark", "plugin" => "rewrite", "settings" => %{"rewrites" => []}},
      %{"id" => "erp-breaker-close", "plugin" => "close", "settings" => %{"of" => "erp-breaker"}}
    ]
  end

  defp create_pipeline(tenant) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Pairs #{System.unique_integer([:positive])}",
        host_pattern: "pairs-#{tenant.id}.example.com",
        priority: 50,
        before: before_steps(),
        implementation: [%{"id" => "upstream", "type" => "upstream"}],
        after: after_steps()
      },
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp open(conn, tenant) do
    pipeline = create_pipeline(tenant)
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    view
  end

  defp list_key(view, list_dom),
    do: attribute(view, "#pipeline-list-#{list_dom}", "data-node-list")

  defp node_key(view, card_dom),
    do: attribute(view, "#pipeline-step-#{card_dom}", "data-node-key")

  defp attribute(view, selector, name) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute(name)
    |> List.first()
  end

  defp add_step(view, plugin, list_dom) do
    key = list_key(view, list_dom)
    assert is_binary(key)

    view
    |> element("#pipeline-add-step-#{list_dom}")
    |> render_change(%{"_target" => ["add_step", key], "add_step" => %{key => plugin}})
  end

  # The step ids of a list's cards, in order.
  defp ids(view, list_dom) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#pipeline-list-#{list_dom} > [data-pipeline-step]")
    |> LazyHTML.attribute("data-step-id")
  end

  defp drop(view, card_dom, list_dom, index) do
    view
    |> element("#pipeline-list-#{list_dom}")
    |> render_hook("drop_node", %{
      "key" => node_key(view, card_dom),
      "list" => list_key(view, list_dom),
      "index" => index
    })
  end

  describe "the pickers" do
    test "Before offers the openers by their own label and the containers as around steps",
         %{conn: conn, tenant: tenant} do
      view = open(conn, tenant)

      assert has_element?(
               view,
               "#pipeline-add-step-before option[value='throttle']",
               "Throttle: the rest of the exchange"
             )

      assert has_element?(
               view,
               "#pipeline-add-step-before option[value='circuit_breaker']",
               "Circuit breaker: the rest of the exchange"
             )

      assert has_element?(
               view,
               "#pipeline-add-step-before option[value='container:throttle']",
               "Throttle: around steps"
             )

      assert has_element?(
               view,
               "#pipeline-add-step-before option[value='container:circuit_breaker']",
               "Circuit breaker: around steps"
             )

      # Inside a choice in Before too.
      assert has_element?(view, "#pipeline-add-step-before-1-branch-0 option[value='throttle']")
    end

    test "no opener in a For each, After or On error; no Close anywhere",
         %{conn: conn, tenant: tenant} do
      view = open(conn, tenant)

      for dom <- ~w(before-3-each after on_error) do
        refute has_element?(view, "#pipeline-add-step-#{dom} option[value='throttle']"),
               "Throttle offered in #{dom}"

        refute has_element?(view, "#pipeline-add-step-#{dom} option[value='circuit_breaker']")
      end

      refute has_element?(view, "option[value='close']")

      # Outside Before the containers keep their plain names.
      assert has_element?(
               view,
               "#pipeline-add-step-after option[value='container:throttle']",
               ~r/^\s*Throttle\s*$/
             )
    end

    test "an opener sent for a For each, or a Close, is refused", %{conn: conn, tenant: tenant} do
      view = open(conn, tenant)

      add_step(view, "throttle", "before-3-each")
      assert ids(view, "before-3-each") == ["a"]

      add_step(view, "close", "after")
      assert ids(view, "after") == ["erp-turn-close", "mark", "erp-breaker-close"]
    end
  end

  describe "adding an opener" do
    test "brings its Close into After at the mirror place", %{conn: conn, tenant: tenant} do
      view = open(conn, tenant)

      # Between the breaker and the throttle in walk order: its Close goes
      # below the throttle's, above the breaker's.
      add_step(view, "throttle", "before-1-branch-0")
      assert ["noop", added] = ids(view, "before-1-branch-0")

      assert ids(view, "after") == [
               "erp-turn-close",
               "#{added}-close",
               "mark",
               "erp-breaker-close"
             ]

      assert has_element?(
               view,
               "#pipeline-step-after-1[data-plugin='close'] #pipeline-step-after-1-pair",
               added
             )

      # Last in Before: its Close opens After.
      add_step(view, "circuit_breaker", "before")
      last = List.last(ids(view, "before"))

      assert ids(view, "after") ==
               ["#{last}-close", "erp-turn-close", "#{added}-close", "mark", "erp-breaker-close"]
    end
  end

  test "the editing session's draft gets the pair too", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant)
    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(SessionSupervisor, pid)
    end)

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_step(view, "throttle", "before-1-branch-0")
    ["noop", added] = ids(view, "before-1-branch-0")

    doc =
      key
      |> Sessions.lookup()
      |> Session.snapshot()
      |> Map.fetch!(:document)

    assert Enum.map(doc["after"], & &1["id"]) ==
             ["erp-turn-close", "#{added}-close", "mark", "erp-breaker-close"]

    assert %{"plugin" => "close", "settings" => %{"of" => ^added}} = Enum.at(doc["after"], 1)
  end

  describe "a pair goes as one" do
    test "removing an opener removes its Close", %{conn: conn, tenant: tenant} do
      view = open(conn, tenant)

      view |> element("#pipeline-step-before-2-remove") |> render_click()

      refute "erp-turn" in ids(view, "before")
      assert ids(view, "after") == ["mark", "erp-breaker-close"]
    end

    test "removing a Close removes its opener", %{conn: conn, tenant: tenant} do
      view = open(conn, tenant)

      assert view
             |> element("#pipeline-step-after-2-remove")
             |> render()
             |> String.contains?("Remove this Close and its step erp-breaker in Before?")

      view |> element("#pipeline-step-after-2-remove") |> render_click()

      assert ids(view, "before") == ["pick", "erp-turn", "loop"]
      assert ids(view, "after") == ["erp-turn-close", "mark"]
    end
  end

  describe "moves" do
    test "a Close moves among After's steps but never past another Close",
         %{conn: conn, tenant: tenant} do
      view = open(conn, tenant)

      # Up from the top, and down past "mark" then the breaker's Close.
      assert has_element?(view, "#pipeline-step-after-0-move-up[disabled]")
      view |> element("#pipeline-step-after-0-move-down") |> render_click()
      assert ids(view, "after") == ["mark", "erp-turn-close", "erp-breaker-close"]

      assert has_element?(view, "#pipeline-step-after-1-move-down[disabled]")
      assert has_element?(view, "#pipeline-step-after-2-move-up[disabled]")

      # Sent anyway, it is refused.
      view
      |> element("#pipeline-list-after")
      |> render_hook("move_node", %{"key" => node_key(view, "after-1"), "direction" => "down"})

      assert ids(view, "after") == ["mark", "erp-turn-close", "erp-breaker-close"]

      # Dragged past the other Close, or out of After's top level: refused.
      drop(view, "after-1", "after", 3)
      assert ids(view, "after") == ["mark", "erp-turn-close", "erp-breaker-close"]
      drop(view, "after-1", "before", 0)
      assert ids(view, "after") == ["mark", "erp-turn-close", "erp-breaker-close"]
    end

    test "an opener moved in Before takes its Close's place in the mirror order",
         %{conn: conn, tenant: tenant} do
      view = open(conn, tenant)

      drop(view, "before-2", "before", 0)
      assert ids(view, "before") == ["erp-turn", "erp-breaker", "pick", "loop"]
      # The Closes keep their places and swap: the breaker opened last now.
      assert ids(view, "after") == ["erp-breaker-close", "mark", "erp-turn-close"]
    end

    test "an opener does not move into a For each or out of Before", %{conn: conn, tenant: tenant} do
      view = open(conn, tenant)

      drop(view, "before-2", "before-3-each", 0)
      assert ids(view, "before-3-each") == ["a"]
      drop(view, "before-2", "after", 0)
      assert ids(view, "before") == ["erp-breaker", "pick", "erp-turn", "loop"]
    end
  end

  test "renaming an opener renames its Close", %{conn: conn, tenant: tenant} do
    view = open(conn, tenant)
    key = node_key(view, "before-2")

    view
    |> element("#pipeline-step-before-2-id")
    |> render_change(%{"_target" => ["step_id", key], "step_id" => %{key => "erp-slot"}})

    assert ids(view, "after") == ["erp-slot-close", "mark", "erp-breaker-close"]
    assert has_element?(view, "#pipeline-step-after-0-pair", "erp-slot")
    assert has_element?(view, "#pipeline-step-after-0-close", "erp-slot")
  end

  describe "cards" do
    test "the halves of a pair share a badge, say what they do and link each other",
         %{conn: conn, tenant: tenant} do
      view = open(conn, tenant)

      assert has_element?(view, "#pipeline-step-before-2-pair", "erp-turn")
      assert has_element?(view, "#pipeline-step-after-0-pair", "erp-turn")
      assert has_element?(view, "#pipeline-step-before-0-pair", "erp-breaker")
      assert has_element?(view, "#pipeline-step-after-2-pair", "erp-breaker")
      refute has_element?(view, "#pipeline-step-after-1-pair")

      assert has_element?(
               view,
               "#pipeline-step-before-2-pair-line",
               "Holds until its Close in After"
             )

      assert has_element?(view, "#pipeline-step-after-0-pair-line", "gives the turn back")
      assert has_element?(view, "#pipeline-step-after-2-pair-line", "counts the response status")

      close_key = node_key(view, "after-0")
      view |> element("#pipeline-step-before-2-pair-link") |> render_click()
      assert_push_event(view, "pipeline_scroll_to_node", %{key: ^close_key, flash: true})

      opener_key = node_key(view, "before-2")
      view |> element("#pipeline-step-after-0-pair-link") |> render_click()
      assert_push_event(view, "pipeline_scroll_to_node", %{key: ^opener_key, flash: true})
    end

    test "an opener edits a container's settings; a Close says what it closes",
         %{conn: conn, tenant: tenant} do
      view = open(conn, tenant)

      assert has_element?(view, "#pipeline-step-before-2-f-calls[value='10']")
      assert has_element?(view, "#pipeline-step-before-2-f-per_ms[value='5000']")
      assert has_element?(view, "#pipeline-step-before-2-f-max_wait_ms[placeholder='10000']")
      assert has_element?(view, "#pipeline-step-before-0-guard-on-5xx")

      id = "pipeline-step-before-2-f-calls"
      name = "pipeline-step-before-2-f"

      view
      |> element("##{id}")
      |> render_change(%{"_target" => [name, "calls"], name => %{"calls" => "20"}})

      assert has_element?(view, "##{id}[value='20']")

      # Calls without a period: what the save would refuse, said at the
      # field the rule lands on.
      view
      |> element("#pipeline-step-before-2-f-per_ms")
      |> render_change(%{"_target" => [name, "per_ms"], name => %{"per_ms" => ""}})

      assert has_element?(
               view,
               "#pipeline-step-before-2-f-per_ms-error",
               "Calls and per_ms go together"
             )

      assert has_element?(view, "#pipeline-step-after-0-close", "Closes erp-turn")
      refute has_element?(view, "#pipeline-step-after-0 input[name*='of']")
    end
  end

  describe "On refusal" do
    test "Skip to After writes on_refusal into the draft, Fail takes it out; the Close says where refusals land",
         %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      key = Sessions.key(tenant.id, :pipeline, pipeline.id)

      on_exit(fn ->
        if pid = Sessions.lookup(key),
          do: DynamicSupervisor.terminate_child(SessionSupervisor, pid)
      end)

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      # A pick reaches the draft by the step editor's `send_update` to the
      # page, handled after the click returns: a render waits for it (the
      # page's mailbox holds it first) before the draft is read.
      throttle_settings = fn ->
        _ = render(view)

        key
        |> Sessions.lookup()
        |> Session.snapshot()
        |> Map.fetch!(:document)
        |> Map.fetch!("before")
        |> Enum.find(&(&1["id"] == "erp-turn"))
        |> Map.fetch!("settings")
      end

      fail = "#pipeline-step-before-2-guard-on_refusal-fail"
      skip = "#pipeline-step-before-2-guard-on_refusal-skip_to_after"

      # Untouched: Fail, and no key.
      assert has_element?(view, "#{fail}[aria-checked='true']")
      assert has_element?(view, "#{skip}[aria-checked='false']")

      assert has_element?(
               view,
               "#pipeline-step-before-2-guard-on_refusal-help",
               "Raises throttled"
             )

      assert has_element?(
               view,
               "#pipeline-step-before-0-guard-on_refusal-help",
               "Raises circuit_open"
             )

      refute has_element?(view, "#pipeline-step-after-0-close-lands")
      refute has_element?(view, "#pipeline-step-after-0-pair-line", "Refused exchanges")

      # Both fail on a refusal: On error's list names their errors.
      assert has_element?(view, "#pipeline-on_error-raises-type-throttled", "429")
      assert has_element?(view, "#pipeline-on_error-raises-type-throttled-from-before-2")
      assert has_element?(view, "#pipeline-on_error-raises-type-circuit_open", "503")
      assert has_element?(view, "#pipeline-on_error-raises-type-circuit_open-from-before-0")

      # Fail on a step without the key changes nothing.
      view |> element(fail) |> render_click()
      refute Map.has_key?(throttle_settings.(), "on_refusal")

      view |> element(skip) |> render_click()

      assert %{"on_refusal" => "skip_to_after", "calls" => 10, "per_ms" => 5000} =
               throttle_settings.()

      assert has_element?(view, "#{skip}[aria-checked='true']")
      assert has_element?(view, "#pipeline-step-before-2-guard-on_refusal-help", "Answers 429")

      assert has_element?(
               view,
               "#pipeline-step-after-0-close-lands",
               "Refused exchanges skip to here: the steps below it run on the 429."
             )

      assert has_element?(view, "#pipeline-step-after-0-pair-line", "gives the turn back")

      assert has_element?(
               view,
               "#pipeline-step-after-0-pair-line",
               "Refused exchanges skip to here"
             )

      # The breaker's Close is not the throttle's.
      refute has_element?(view, "#pipeline-step-after-2-close-lands")

      # Skipping to After: its refusals no longer reach On error.
      refute has_element?(view, "#pipeline-on_error-raises-type-throttled")
      assert has_element?(view, "#pipeline-on_error-raises-type-circuit_open-from-before-0")

      view |> element(fail) |> render_click()
      refute Map.has_key?(throttle_settings.(), "on_refusal")
      assert throttle_settings.() == %{"name" => "erp", "calls" => 10, "per_ms" => 5000}
      refute has_element?(view, "#pipeline-step-after-0-close-lands")
      assert has_element?(view, "#pipeline-on_error-raises-type-throttled-from-before-2")
    end

    test "an opener has no On failure select; other steps keep theirs", %{
      conn: conn,
      tenant: tenant
    } do
      view = open(conn, tenant)

      refute has_element?(view, "#pipeline-step-before-2-on-error")
      refute has_element?(view, "#pipeline-step-before-0-on-error")
      assert has_element?(view, "#pipeline-step-before-2-timeout")
      assert has_element?(view, "#pipeline-step-after-1-on-error")
      assert has_element?(view, "#pipeline-step-after-0-on-error")
    end

    test "a breaker skipping to After lands on the 503", %{conn: conn, tenant: tenant} do
      view = open(conn, tenant)

      view |> element("#pipeline-step-before-0-guard-on_refusal-skip_to_after") |> render_click()

      assert has_element?(view, "#pipeline-step-before-0-guard-on_refusal-help", "Answers 503")
      assert has_element?(view, "#pipeline-step-after-2-close-lands", "run on the 503")
      assert has_element?(view, "#pipeline-step-after-2-pair-line", "counts the response status")
    end
  end

  describe "ExchangePairs" do
    test "the openers are FlowCheck's" do
      assert ExchangePairs.opener_plugins() ==
               FlowCheck.opener_plugins()
    end

    test "where an opener may stand, by the flow's list" do
      assert ExchangePairs.opener_place?("before")
      assert ExchangePairs.opener_place?("before/1/branch:0")
      assert ExchangePairs.opener_place?("before/1/catch:0")
      assert ExchangePairs.opener_place?("before/1/otherwise/0/circuit_breaker")
      assert ExchangePairs.opener_place?("w0:before/2/try")

      refute ExchangePairs.opener_place?("before/0/each")
      refute ExchangePairs.opener_place?("before/0/each/1/throttle")
      refute ExchangePairs.opener_place?("before/0/cache")
      refute ExchangePairs.opener_place?("implementation")
      refute ExchangePairs.opener_place?("after")
      refute ExchangePairs.opener_place?("on_error")
    end

    test "on_refusal reads the default for anything but skip_to_after; a Close says where refusals land" do
      assert ExchangePairs.on_refusal(%{}) == "fail"
      assert ExchangePairs.on_refusal(nil) == "fail"
      assert ExchangePairs.on_refusal(%{"on_refusal" => "later"}) == "fail"
      assert ExchangePairs.on_refusal(%{"on_refusal" => "skip_to_after"}) == "skip_to_after"

      assert ExchangePairs.close_lands("throttle", "fail") == nil
      assert ExchangePairs.close_lands("throttle", "skip_to_after") =~ "run on the 429"
      assert ExchangePairs.close_lands("circuit_breaker", "skip_to_after") =~ "run on the 503"
    end

    test "an opener offers On failure only to put back a value other than fail" do
      refute ExchangePairs.on_error_offered?("throttle", nil)
      refute ExchangePairs.on_error_offered?("circuit_breaker", "fail")
      assert ExchangePairs.on_error_offered?("throttle", "continue")
      assert ExchangePairs.on_error_offered?("rewrite", nil)
      assert ExchangePairs.on_error_offered?("close", "fail")
    end

    test "a new Close's id is free" do
      assert ExchangePairs.close_id("a", []) == "a-close"
      assert ExchangePairs.close_id("a", ["a-close", "a-close-2"]) == "a-close-3"
    end
  end
end
