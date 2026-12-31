defmodule AlterneraWeb.AssistantSidebarTest do
  @moduledoc """
  The assistant sidebar in the layout (spec 057, R8,
  contracts/sidebar-events.md), driven by the fake coding agent: who sees
  it, the toggle, a turn's rows and streamed text, one turn at a time, Stop,
  a permission card, the conversation list, a navigation mid-turn, and the
  page context reaching the agent's system prompt.

  The conversation's server is opened by the test before the view mounts,
  with the fake agent's fixture; `Conversations.open/2` is lookup-or-start,
  so the sidebar gets that server.
  """

  # Async: the argv sink, the MCP url and the assistant folder are the
  # test's own (`Alternera.ScopedEnv`), which the conversation's server and
  # its turn see through `$callers`; the endpoint the fake agent calls is
  # served on a port of the test's own (`Alternera.SandboxedEndpoint`); and
  # a test stops only its own servers.
  use AlterneraWeb.ConnCase, async: true

  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Accounts.User
  alias Alternera.Assistant.Attachment
  alias Alternera.Assistant.Backends
  alias Alternera.Assistant.Conversation
  alias Alternera.Assistant.Conversations
  alias Alternera.Assistant.ConversationServer
  alias Alternera.Assistant.Message
  alias Alternera.Assistant.Permissions
  alias Alternera.Assistant.TenantConfig
  alias Alternera.FakeAgent
  alias Alternera.Search.QueryHelper
  alias Alternera.Search.SavedSearch
  alias Alternera.SystemSettings
  alias AlterneraWeb.Components.AssistantSidebar

  @sidebar "#assistant-sidebar"
  @toggle "#assistant-toggle"

  setup %{conn: conn} do
    dir = Path.join(System.tmp_dir!(), "assistant_sidebar_#{System.unique_integer([:positive])}")

    put_env(
      :storage_paths,
      Keyword.put(Application.get_env(:alternera, :storage_paths), :assistant_dir, dir)
    )

    # The servers' turns go first: one still starting would `cd` into the
    # removed folder (`FakeAgent.stop_conversations/1`).
    test = self()

    on_exit(fn ->
      FakeAgent.stop_conversations(test)
      File.rm_rf(dir)
    end)

    tenant = create_tenant()
    admin = create_user(%{is_super_admin: true, name: "Ada", current_tenant_id: tenant.id})

    {:ok, conn: log_in_user(conn, admin), admin: admin, tenant: tenant}
  end

  defp put_env(key, value), do: Alternera.ScopedEnv.put_test_override(key, value)

  defp open_sidebar!(user) do
    user
    |> Ash.Changeset.for_update(:update_assistant_preferences, %{assistant_sidebar_open: true})
    |> Ash.update!(authorize?: false)
  end

  # A conversation with a running server on the fake agent's fixture,
  # started before the view so the sidebar gets this server.
  defp conversation_with_server(ctx, fixture, fake_opts \\ []) do
    {:ok, conversation} = Conversation.start(%{tenant_id: ctx.tenant.id}, actor: ctx.admin)

    {:ok, server} =
      Conversations.open(conversation.id,
        turn_opts: [batch_ms: 20, grace_ms: 500],
        extra_env: FakeAgent.fixture_env(fixture, Keyword.put(fake_opts, :delay_ms, 0))
      )

    stop_servers_on_exit()
    Phoenix.PubSub.subscribe(Alternera.PubSub, ConversationServer.topic(conversation.id))
    {conversation, server}
  end

  # The OpenAI API backend as the only usable one, its default level "none"
  # (Off). The address goes nowhere: a turn fails rather than reach the
  # real API.
  defp put_openai_backend do
    SystemSettings.put_test_override(:assistant, %{
      backends: %{
        "openai_api" => %{
          "enabled" => true,
          "model" => "test-model",
          "effort" => "none",
          "base_url" => "http://127.0.0.1:1"
        }
      },
      default_backend: "openai_api",
      openai_api_key_set?: true
    })

    on_exit(fn -> SystemSettings.delete_test_override(:assistant) end)
  end

  # The servers and their turns, which they do not stop for us.
  # The test's own servers, once it has exited (`on_exit` runs in another
  # process, so the test's pid is taken here).
  defp stop_servers_on_exit do
    test = self()
    on_exit(fn -> FakeAgent.stop_conversations(test) end)
  end

  defp send_message(view, text) do
    view |> form("#assistant-form", %{"assistant" => %{"text" => text}}) |> render_submit()
  end

  # A user row written as the conversation's server writes it, `seconds`
  # from now (so before or after the rows of this test's turns).
  defp append_user_row(conversation, text, seconds) do
    {:ok, row} =
      Message.append(
        %{conversation_id: conversation.id, kind: :user, text: text},
        authorize?: false
      )

    at = DateTime.add(DateTime.utc_now(), seconds * 60, :second)

    Alternera.Repo.query!(
      "UPDATE assistant_messages SET inserted_at = $1 WHERE id = $2",
      [at, Ecto.UUID.dump!(row.id)]
    )
  end

  # A row written as the conversation's server writes it.
  defp append_row(conversation, attrs) do
    {:ok, row} =
      Message.append(Map.put(attrs, :conversation_id, conversation.id), authorize?: false)

    row
  end

  # The DOM ids of the rows drawn, in the order they stand in the stream's
  # container.
  defp drawn_rows(view) do
    view
    |> element("#assistant-rows")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#assistant-rows > *")
    |> LazyHTML.attribute("id")
  end

  defp row_ids(rows), do: Enum.map(rows, &"assistant-msg-#{&1.id}")

  defp await_turn(timeout \\ 10_000) do
    receive do
      {:assistant, _, {:turn_finished, _turn, row}} -> row
    after
      timeout -> flunk("the turn did not finish")
    end
  end

  # The view handles the same broadcast the test just received; give it a
  # moment rather than racing it. A `render/1` first: it is served after
  # every message already in the view's mailbox, which is most often all it
  # takes. Then short waits, growing to 50 ms, for work the view does
  # asynchronously.
  defp eventually(view, selector, text \\ nil, tries \\ 100) do
    present? = fn ->
      if text, do: has_element?(view, selector, text), else: has_element?(view, selector)
    end

    poll(view, present?, tries, "#{selector} did not appear")
  end

  defp refute_eventually(view, selector, tries \\ 100) do
    gone? = fn -> not has_element?(view, selector) end
    poll(view, gone?, tries, "#{selector} did not go away")
  end

  defp poll(view, done?, tries, message, wait_ms \\ 0) do
    cond do
      done?.() ->
        true

      tries == 0 ->
        flunk(message)

      wait_ms == 0 ->
        _ = render(view)
        poll(view, done?, tries, message, 5)

      true ->
        Process.sleep(wait_ms)
        poll(view, done?, tries - 1, message, min(wait_ms * 2, 50))
    end
  end

  test "an answer is cut into its code blocks, each copied on its own" do
    text = "Paste this:\n\n```\nIt runs.\n\n**Good to know**\n```\n\nThen hand over.\n"

    assert [
             {:prose, "Paste this:\n\n"},
             {:code, "```\nIt runs.\n\n**Good to know**\n```", "It runs.\n\n**Good to know**"},
             {:prose, "\n\nThen hand over.\n"}
           ] = AssistantSidebar.answer_parts(text)

    assert [{:prose, "No code."}] =
             AssistantSidebar.answer_parts("No code.")
  end

  describe "the tenant's switch" do
    # The page looks at the switches again 300 ms after one changed
    # (`AlterneraWeb.FeatureGate`).
    defp until(check, tries \\ 40) do
      cond do
        check.() -> :ok
        tries == 0 -> flunk("the page did not follow the switch")
        true -> Process.sleep(50) && until(check, tries - 1)
      end
    end

    test "an open page drops the button and the sidebar, and gets them back", ctx do
      put_openai_backend()
      open_sidebar!(ctx.admin)
      {:ok, view, _html} = live(ctx.conn, "/tests")
      assert has_element?(view, @toggle)
      assert has_element?(view, @sidebar)

      {:ok, _} = TenantConfig.put(ctx.tenant.id, %{enabled: false}, ctx.admin)
      until(fn -> not has_element?(view, @toggle) end)
      refute has_element?(view, @sidebar)

      {:ok, _} = TenantConfig.put(ctx.tenant.id, %{enabled: true}, ctx.admin)
      until(fn -> has_element?(view, @toggle) end)
    end

    test "the button works on a page opened while the assistant was off", ctx do
      put_openai_backend()
      {:ok, _} = TenantConfig.put(ctx.tenant.id, %{enabled: false}, ctx.admin)
      {:ok, view, _html} = live(ctx.conn, "/tests")
      refute has_element?(view, @toggle)

      {:ok, _} = TenantConfig.put(ctx.tenant.id, %{enabled: true}, ctx.admin)
      until(fn -> has_element?(view, @toggle) end)
      view |> element(@toggle) |> render_click()
      assert has_element?(view, "#{@toggle}[aria-pressed='true']")
    end
  end

  describe "who sees it" do
    test "a super admin sees the toggle and the panel element", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/search")
      render_async(view, 5_000)
      assert has_element?(view, @toggle)
      assert has_element?(view, @sidebar <> "[data-state='closed']")
    end

    test "a member does not", %{conn: conn, tenant: tenant} do
      member = create_user(%{current_tenant_id: tenant.id})
      {:ok, view, _html} = live(log_in_user(conn, member), ~p"/search")
      render_async(view, 5_000)
      refute has_element?(view, @toggle)
      refute has_element?(view, @sidebar)
    end

    test "a member does once the installation shares a backend", %{conn: conn, tenant: tenant} do
      SystemSettings.put_test_override(:assistant, %{
        backends: %{"claude_code" => %{"shared" => true}}
      })

      member = create_user(%{current_tenant_id: tenant.id})
      {:ok, view, _html} = live(log_in_user(conn, member), ~p"/search")
      render_async(view, 5_000)
      assert has_element?(view, @toggle)
    end

    test "nobody does while the assistant is switched off", %{conn: conn} do
      SystemSettings.put_test_override(:assistant, %{enabled: false})
      {:ok, view, _html} = live(conn, ~p"/search")
      render_async(view, 5_000)
      refute has_element?(view, @toggle)
      refute has_element?(view, @sidebar)
    end
  end

  test "the toggle opens the panel and persists the state", %{conn: conn, admin: admin} do
    {:ok, view, _html} = live(conn, ~p"/search")
    render_async(view, 5_000)

    view |> element(@toggle) |> render_click()

    assert has_element?(view, @sidebar <> "[data-state='open']")
    assert has_element?(view, "#assistant-form")
    assert Ash.get!(User, admin.id, authorize?: false).assistant_sidebar_open

    view |> element("#assistant-close") |> render_click()
    assert has_element?(view, @sidebar <> "[data-state='closed']")
    refute Ash.get!(User, admin.id, authorize?: false).assistant_sidebar_open
  end

  describe "with the sidebar open" do
    setup ctx do
      %{admin: open_sidebar!(ctx.admin)}
    end

    test "a turn: the user row, streamed text, then the assistant and result rows", ctx do
      {_conversation, _server} = conversation_with_server(ctx, "simple_text")
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      send_message(view, "hello")

      assert_push_event(view, "assistant:stream", %{html: html}, 5_000)
      # The answer so far, rendered from markdown.
      assert html =~ "<p>"
      assert %{kind: :result} = await_turn()

      eventually(view, "#assistant-transcript [data-kind='user']", "hello")

      # The bubble is pre-wrap: nothing but the message between its tags,
      # or the template's indentation shows as a gap before the first word.
      assert view
             |> element("#assistant-transcript [data-kind='user'] > div")
             |> render() =~ ~r{>hello</div>$}

      eventually(view, "#assistant-transcript [data-kind='assistant']", "Hello")

      assert has_element?(
               view,
               "#assistant-transcript [data-kind='assistant'] button[title='Copy the answer']"
             )

      eventually(view, "#assistant-transcript [data-kind='result'][data-outcome='success']")
      eventually(view, "#assistant-context", "Context")
      refute has_element?(view, "#assistant-working")
    end

    test "a pasted picture uploads, shows above the box and goes with the message", ctx do
      log = Path.join(System.tmp_dir!(), "sidebar_argv_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm(log) end)
      {_conversation, _server} = conversation_with_server(ctx, "simple_text", argv_log: log)
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      png = <<0x89, "PNG\r\n", 0x1A, "\n", 0::64>>

      input =
        file_input(view, "#assistant-attachments-form", :assistant_attachments, [
          %{name: "pasted-120000.png", content: png, type: "image/png"},
          %{name: "notes.txt", content: "a note", type: "text/plain"}
        ])

      render_upload(input, "pasted-120000.png")
      render_upload(input, "notes.txt")
      assert has_element?(view, "#assistant-attachments [data-attachment-entry]", "notes.txt")

      send_message(view, "what is this?")
      assert %{kind: :result} = await_turn()

      eventually(view, "#assistant-transcript [data-kind='user'] ul img[alt='pasted-120000.png']")
      assert has_element?(view, "#assistant-transcript [data-kind='user'] ul a", "notes.txt")
      # Sent: the box has none left.
      refute has_element?(view, "#assistant-attachments")

      stdin = File.read!(log)
      assert stdin =~ ~s("type":"image")
      assert stdin =~ ~s(<attachment name=\\"notes.txt\\">\\na note\\n</attachment>)
    end

    test "a file that is no image, PDF or text is refused, and holds the message back", ctx do
      {_conversation, _server} = conversation_with_server(ctx, "simple_text")
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      input =
        file_input(view, "#assistant-attachments-form", :assistant_attachments, [
          %{name: "tool.bin", content: <<0, 1, 2, 255>>, type: "application/octet-stream"}
        ])

      render_upload(input, "tool.bin")

      assert has_element?(
               view,
               "#assistant-attachments [data-attachment-entry][data-error='true']",
               "tool.bin"
             )

      assert has_element?(view, "#assistant-attachments", "Only images (PNG, JPEG, GIF, WebP)")

      send_message(view, "hello")
      assert has_element?(view, "#assistant-error-notice", "Remove the files")
      refute has_element?(view, "#assistant-transcript [data-kind='user']")

      view
      |> element("#assistant-attachments button[aria-label='Remove tool.bin']")
      |> render_click()

      refute has_element?(view, "#assistant-attachments")
    end

    test "a large file that is not text is refused as unsupported, not as too large", ctx do
      {_conversation, _server} = conversation_with_server(ctx, "simple_text")
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      zip = "PK" <> :binary.copy(<<0, 1, 2, 255>>, 100_000)

      input =
        file_input(view, "#assistant-attachments-form", :assistant_attachments, [
          %{name: "big.zip", content: zip, type: "application/zip"}
        ])

      render_upload(input, "big.zip")
      assert has_element?(view, "#assistant-attachments", "Only images (PNG, JPEG, GIF, WebP)")
      refute has_element?(view, "#assistant-attachments", "can be at most")
    end

    test "an attachment opens for its user only", ctx do
      {conversation, _server} = conversation_with_server(ctx, "simple_text")

      {:ok, attachment} =
        Attachment.store(
          %{
            conversation_id: conversation.id,
            kind: :image,
            media_type: "image/png",
            name: "shot.png",
            data: <<0x89, "PNG">>
          },
          authorize?: false
        )

      conn = get(ctx.conn, ~p"/assistant/attachments/#{attachment.id}")
      assert response(conn, 200) == <<0x89, "PNG">>
      assert get_resp_header(conn, "content-type") == ["image/png"]
      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
      assert [disposition] = get_resp_header(conn, "content-disposition")
      assert disposition =~ ~s(filename="shot.png")

      other = create_user(%{current_tenant_id: ctx.tenant.id})

      conn =
        build_conn() |> log_in_user(other) |> get(~p"/assistant/attachments/#{attachment.id}")

      assert response(conn, 404)

      assert build_conn()
             |> log_in_user(ctx.admin)
             |> get(~p"/assistant/attachments/not-a-uuid")
             |> response(404)
    end

    test "the conversation heading names its backend", ctx do
      {_conversation, _server} = conversation_with_server(ctx, "simple_text")
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      eventually(view, "#assistant-conversation-heading")

      assert has_element?(
               view,
               "#assistant-backend[data-backend='claude_code']",
               Backends.label("claude_code")
             )
    end

    test "a tool result that is JSON shows in the body viewer, marked as JSON", ctx do
      # The fake agent calls the proxy's real MCP endpoint for the tool.
      port = Alternera.SandboxedEndpoint.start()
      put_env(:assistant_mcp_url, "http://127.0.0.1:#{port}/mcp")

      conversation_with_server(ctx, "tool_call")
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      send_message(view, "list my pipelines")
      assert %{kind: :result} = await_turn()

      eventually(view, "#assistant-transcript pre[id^='assistant-result-'][data-is-json='true']")
    end

    test "Show tool calls hides the tool cards, keeps the choice, and shows them again", ctx do
      port = Alternera.SandboxedEndpoint.start()
      put_env(:assistant_mcp_url, "http://127.0.0.1:#{port}/mcp")

      conversation_with_server(ctx, "tool_call")
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)
      send_message(view, "list my pipelines")
      assert %{kind: :result} = await_turn()
      eventually(view, "#assistant-transcript [data-kind='tool_call']")

      view |> element("#assistant-show-tools") |> render_click()
      refute_eventually(view, "#assistant-transcript [data-kind='tool_call']")
      refute Ash.get!(User, ctx.admin.id, authorize?: false).assistant_show_tools

      view |> element("#assistant-show-tools") |> render_click()
      eventually(view, "#assistant-transcript [data-kind='tool_call']")
      assert Ash.get!(User, ctx.admin.id, authorize?: false).assistant_show_tools
    end

    for {fixture, wrote?} <- [{"tool_call", false}, {"write_call", true}] do
      test "a turn that ran #{fixture} #{if wrote?, do: "refreshes", else: "leaves"} the page at its end",
           ctx do
        port = Alternera.SandboxedEndpoint.start()
        put_env(:assistant_mcp_url, "http://127.0.0.1:#{port}/mcp")

        Phoenix.PubSub.subscribe(
          Alternera.PubSub,
          ConversationServer.user_topic(ctx.admin.id)
        )

        # `PipelinesLive` has no `assistant_refresh/1`: the browser mounts it again.
        {_conversation, server} = conversation_with_server(ctx, unquote(fixture))
        {:ok, view, _html} = live(ctx.conn, ~p"/pipelines")
        render_async(view, 5_000)
        send_message(view, "go")
        assert %{kind: :result} = await_turn()

        if unquote(wrote?) do
          # The write really ran (the fake agent calls the proxy's MCP).
          assert_receive {:assistant_wrote, tenant_id}, 2_000
          assert tenant_id == ctx.tenant.id
          assert_push_event(view, "assistant:refresh", %{}, 2_000)

          assert [%{name: "Fixture search"}] =
                   Ash.read!(Alternera.Search.SavedSearch,
                     authorize?: false,
                     tenant: ctx.tenant.id
                   )
        else
          # The server announces a write in the callback that broadcast the
          # turn's end; this call is served after it, so the announcement
          # would be in the mailbox already. The render is served after the
          # view handled it, and a push it made is forwarded before.
          _ = :sys.get_state(server)
          refute_received {:assistant_wrote, _}
          _ = render(view)
          refute_push_event(view, "assistant:refresh", %{}, 0)
        end
      end
    end

    test "a write in another tenant does not refresh the page", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/pipelines")
      render_async(view, 5_000)

      Phoenix.PubSub.broadcast(
        Alternera.PubSub,
        ConversationServer.user_topic(ctx.admin.id),
        {:assistant_wrote, Ecto.UUID.generate()}
      )

      # Served after the view handled the broadcast; a push it made then is
      # forwarded before the render's answer.
      _ = render(view)
      refute_push_event(view, "assistant:refresh", %{}, 0)
    end

    test "a page with assistant_refresh/1 refreshes itself: Search loads the search written",
         ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      # Saved while the page is open, as the assistant's tool would.
      {:ok, saved} =
        SavedSearch.create(
          %{
            name: "Saved by the assistant",
            query_structure: QueryHelper.default_query(),
            search_mode: "advanced",
            search_type: "http",
            tenant_id: ctx.tenant.id,
            user_id: ctx.admin.id
          },
          actor: ctx.admin,
          tenant: ctx.tenant.id
        )

      wrote = fn ->
        Phoenix.PubSub.broadcast(
          Alternera.PubSub,
          ConversationServer.user_topic(ctx.admin.id),
          {:assistant_wrote, ctx.tenant.id}
        )

        _ = render(view)
        :sys.get_state(view.pid).socket.assigns
      end

      assigns = wrote.()
      refute_push_event(view, "assistant:refresh", %{}, 0)
      assert saved.id in Enum.map(assigns.saved_searches, & &1.id)
      assert assigns.current_saved_search.id == saved.id

      # A later turn changes it: the page loads its new conditions.
      query = %{
        "type" => "group",
        "operator" => "AND",
        "conditions" => [
          %{"type" => "condition", "field" => "method", "operator" => "equals", "value" => "GET"}
        ]
      }

      {:ok, _} =
        SavedSearch.update(saved, %{query_structure: query},
          actor: ctx.admin,
          tenant: ctx.tenant.id
        )

      assigns = wrote.()
      assert assigns.query_structure["conditions"] |> hd() |> Map.get("field") == "method"
    end

    test "a tool call card shows the input the agent sent, folded", ctx do
      port = Alternera.SandboxedEndpoint.start()
      put_env(:assistant_mcp_url, "http://127.0.0.1:#{port}/mcp")

      conversation_with_server(ctx, "propose_form")
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)
      send_message(view, "lower the rate limit")
      assert %{kind: :result} = await_turn()

      input = "#assistant-transcript [data-kind='tool_call'] details[data-part='input']"
      eventually(view, input, "tenant_settings.rate_limits")
      refute has_element?(view, input <> "[open]")
      assert has_element?(view, input <> " pre[data-is-json='true']")
    end

    test "the model picker lists the offered models and saves the pick on the conversation",
         ctx do
      SystemSettings.put_test_override(:assistant, %{
        backends: %{"claude_code" => %{"enabled" => true, "models" => ["opus", "sonnet"]}}
      })

      on_exit(fn -> SystemSettings.delete_test_override(:assistant) end)

      {conversation, _server} = conversation_with_server(ctx, "simple_text")
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)
      eventually(view, "#assistant-model option[value='sonnet']")

      view |> form("#assistant-model-form", %{"model" => "sonnet"}) |> render_change()

      assert_receive {:assistant, _, {:conversation_changed, %{model: "sonnet"}}}, 5_000
      assert Ash.get!(Conversation, conversation.id, authorize?: false).model == "sonnet"
    end

    test "the reasoning picker lists the backend's levels and saves the pick on the conversation",
         ctx do
      put_openai_backend()

      {:ok, conversation} =
        Conversation.start(%{tenant_id: ctx.tenant.id, backend: "openai_api"}, actor: ctx.admin)

      {:ok, _server} = Conversations.open(conversation.id, turn_opts: [batch_ms: 20])
      stop_servers_on_exit()
      Phoenix.PubSub.subscribe(Alternera.PubSub, ConversationServer.topic(conversation.id))

      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)
      eventually(view, "#assistant-effort option[value='high']")

      for {value, label} <- [{"", "Default (Off)"}, {"none", "Off"}, {"low", "Low"}] do
        assert has_element?(view, "#assistant-effort option[value='#{value}']", label)
      end

      view |> form("#assistant-effort-form", %{"effort" => "high"}) |> render_change()

      assert_receive {:assistant, _, {:conversation_changed, %{effort: "high"}}}, 5_000
      assert Ash.get!(Conversation, conversation.id, authorize?: false).effort == "high"
    end

    test "a claude_code conversation has no reasoning picker", ctx do
      conversation_with_server(ctx, "simple_text")
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      eventually(view, "#assistant-conversation-heading")
      refute has_element?(view, "#assistant-effort")
    end

    test "a reasoning level picked before the first message is the new conversation's", ctx do
      put_openai_backend()

      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)
      assert has_element?(view, "#assistant-new-heading #assistant-effort option[value='low']")

      view |> form("#assistant-effort-form", %{"effort" => "low"}) |> render_change()
      send_message(view, "hi")

      stop_servers_on_exit()
      eventually(view, "#assistant-conversation-heading")
      assert [%{backend: "openai_api", effort: "low"}] = Conversations.list_mine(ctx.admin)
    end

    test "the permission mode picker lists the modes and saves the pick on the conversation",
         ctx do
      {conversation, _server} = conversation_with_server(ctx, "simple_text")
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)
      eventually(view, "#assistant-permission-mode option[value='plan']")

      for {value, label} <- [
            {"manual", "Ask"},
            {"acceptEdits", "Accept edits"},
            {"plan", "Plan"},
            {"auto", "Auto"}
          ] do
        assert has_element?(view, "#assistant-permission-mode option[value='#{value}']", label)
      end

      assert has_element?(view, "#assistant-permission-mode option[value='manual'][selected]")

      view
      |> form("#assistant-permission-mode-form", %{"permission_mode" => "plan"})
      |> render_change()

      assert_receive {:assistant, _, {:conversation_changed, %{permission_mode: "plan"}}}, 5_000

      assert Ash.get!(Conversation, conversation.id, authorize?: false).permission_mode == "plan"
    end

    test "an API backend has no permission mode picker", ctx do
      put_openai_backend()

      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)
      assert has_element?(view, "#assistant-new-heading #assistant-effort")
      refute has_element?(view, "#assistant-permission-mode")

      {:ok, conversation} =
        Conversation.start(%{tenant_id: ctx.tenant.id, backend: "openai_api"}, actor: ctx.admin)

      {:ok, _server} = Conversations.open(conversation.id, turn_opts: [batch_ms: 20])
      stop_servers_on_exit()

      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)
      eventually(view, "#assistant-conversation-heading #assistant-effort")
      refute has_element?(view, "#assistant-permission-mode")
    end

    test "a permission mode picked before the first message is the new conversation's", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      assert has_element?(
               view,
               "#assistant-new-heading #assistant-permission-mode option[value='acceptEdits']"
             )

      view
      |> form("#assistant-permission-mode-form", %{"permission_mode" => "acceptEdits"})
      |> render_change()

      send_message(view, "hi")

      stop_servers_on_exit()
      eventually(view, "#assistant-conversation-heading")
      assert [%{permission_mode: "acceptEdits"}] = Conversations.list_mine(ctx.admin)
    end

    test "a mode picked before the backend changed to one without modes is dropped quietly",
         ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      view
      |> form("#assistant-permission-mode-form", %{"permission_mode" => "acceptEdits"})
      |> render_change()

      put_openai_backend()
      stop_servers_on_exit()

      # The sent message clears the notice, so the warning is what shows it.
      raise_module_level(AssistantSidebar, :warning)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send_message(view, "hi")
          eventually(view, "#assistant-conversation-heading")
        end)

      assert [%{backend: "openai_api", permission_mode: nil}] = Conversations.list_mine(ctx.admin)
      refute log =~ "picked permission mode"
    end

    test "Clear context draws the separator and resets the context share", ctx do
      conversation_with_server(ctx, "simple_text")
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)
      send_message(view, "hello")
      assert %{kind: :result} = await_turn()
      eventually(view, "#assistant-context")

      view |> element("#assistant-clear-context") |> render_click()

      eventually(view, "#assistant-transcript [data-kind='context_cleared']", "Context cleared")
      refute_eventually(view, "#assistant-context")
    end

    test "a second message mid-turn is queued and can be removed", ctx do
      conversation_with_server(ctx, "simple_text", sleep_before_result: 30)
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      send_message(view, "first")
      assert_receive {:assistant, _, {:turn_started, _, _}}, 5_000
      send_message(view, "second")

      eventually(view, "#assistant-queue [id^='assistant-queued-remove-']")
      view |> element("#assistant-queue [id^='assistant-queued-remove-']") |> render_click()
      refute_eventually(view, "#assistant-queue")
    end

    test "Up's history: what the user sent, newest first, across conversations, once", ctx do
      {_conversation, _server} = conversation_with_server(ctx, "simple_text")
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      send_message(view, "hello")
      await_turn()
      send_message(view, "again")
      await_turn()
      send_message(view, "hello")
      await_turn()

      # Another of the user's conversations, and someone else's.
      {:ok, other} = Conversation.start(%{tenant_id: ctx.tenant.id}, actor: ctx.admin)
      append_user_row(other, "from the other conversation", -1)
      stranger = create_user(%{is_super_admin: true})
      {:ok, theirs} = Conversation.start(%{tenant_id: ctx.tenant.id}, actor: stranger)
      append_user_row(theirs, "not mine", 1)
      # A pasted log is left out of the history.
      append_user_row(other, String.duplicate("x", 16_385), 0)

      view |> element("#assistant-input") |> render_hook("history", %{})

      assert_reply(view, %{entries: ["hello", "again", "from the other conversation"]})
    end

    test "a suggested next message goes to the box, and the hint names Tab", ctx do
      {conversation, _server} = conversation_with_server(ctx, "simple_text")
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)
      send_message(view, "hello")
      await_turn()

      refute has_element?(view, "#assistant-suggestion-hint")
      send(view.pid, {:assistant, conversation.id, {:suggestion, "Run it again"}})
      assert_push_event(view, "assistant:suggestion", %{text: "Run it again"})
      assert has_element?(view, "#assistant-suggestion-hint", "Tab")

      send_message(view, "next")
      assert_push_event(view, "assistant:suggestion", %{text: nil}, 5_000)
      await_turn()
      refute has_element?(view, "#assistant-suggestion-hint")
    end

    test "queued messages join into one, and Edit moves it back into the box", ctx do
      conversation_with_server(ctx, "simple_text", sleep_before_result: 30)
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      send_message(view, "first")
      assert_receive {:assistant, _, {:turn_started, _, _}}, 5_000
      send_message(view, "second")
      send_message(view, "third")

      eventually(view, "#assistant-queue", "third")
      assert view |> element("#assistant-queue p") |> render() =~ "second\n\nthird"

      view |> element("#assistant-queue [id^='assistant-queued-edit-']") |> render_click()
      assert_push_event(view, "assistant:edit", %{text: "second\n\nthird"})
      refute_eventually(view, "#assistant-queue")
    end

    test "Edit keeps a queued message's attachments here, beside the box", ctx do
      log = Path.join(System.tmp_dir!(), "sidebar_argv_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm(log) end)
      hold = FakeAgent.hold()
      conversation_with_server(ctx, "simple_text", hold: hold, argv_log: log)
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      send_message(view, "first")
      assert_receive {:assistant, _, {:turn_started, _, _}}, 5_000

      input =
        file_input(view, "#assistant-attachments-form", :assistant_attachments, [
          %{name: "notes.txt", content: "a note", type: "text/plain"}
        ])

      render_upload(input, "notes.txt")
      send_message(view, "")
      eventually(view, "#assistant-queue", "notes.txt")

      view |> element("#assistant-queue [id^='assistant-queued-edit-']") |> render_click()
      assert_push_event(view, "assistant:edit", payload)
      assert payload == %{text: ""}
      assert has_element?(view, "#assistant-held-attachment-0", "notes.txt")

      # Sent again once the turn is over: the held file goes with it.
      FakeAgent.release(hold)
      assert %{kind: :result} = await_turn(15_000)
      send_message(view, "now")
      assert %{kind: :result} = await_turn()
      refute has_element?(view, "#assistant-attachments")
      assert File.read!(log) =~ ~s(now\\n\\n<attachment name=\\"notes.txt\\">)
    end

    test "Stop ends the turn with a stopped result", ctx do
      conversation_with_server(ctx, "simple_text", sleep_before_result: 30)
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      send_message(view, "go")
      assert_receive {:assistant, _, {:turn_started, turn_id, _}}, 5_000
      assert_receive {:assistant, _, {:message, _, %{kind: :assistant}}}, 5_000
      eventually(view, "#assistant-working-#{turn_id} #assistant-stop")
      view |> element("#assistant-stop") |> render_click()

      # The click names the turn it was drawn for, and the server stops that one.
      assert_receive {:assistant, _, {:turn_stopping, ^turn_id}}, 5_000
      assert %{outcome: :stopped} = await_turn()
      eventually(view, "#assistant-transcript [data-kind='result']")
      refute has_element?(view, "#assistant-working")

      eventually(
        view,
        "#assistant-transcript [data-kind='result'][data-outcome='stopped']",
        "Stopped"
      )
    end

    test "a turn being stopped reads Stopping… with the button disabled", ctx do
      {conversation, server} =
        conversation_with_server(ctx, "simple_text", sleep_before_result: 30)

      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      send_message(view, "go")
      assert_receive {:assistant, _, {:turn_started, turn_id, _}}, 5_000
      eventually(view, "#assistant-working-#{turn_id}")
      refute has_element?(view, "#assistant-working-#{turn_id}[data-stopping]")

      # What another sidebar's Stop broadcasts, without stopping the agent
      # here, so the line can be read before the turn ends.
      send(view.pid, {:assistant, conversation.id, {:turn_stopping, turn_id}})
      eventually(view, "#assistant-working-#{turn_id}[data-stopping]")
      assert has_element?(view, "#assistant-stop[disabled]")

      ConversationServer.stop_turn(server)
      assert %{outcome: :stopped} = await_turn()
    end

    # The turn goes on while a subagent works in the background: the
    # working line names it until its end comes.
    test "a background agent shows under the working line until it ends", ctx do
      {conversation, server} =
        conversation_with_server(ctx, "simple_text", sleep_before_result: 30)

      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      send_message(view, "go")
      assert_receive {:assistant, _, {:turn_started, turn_id, _}}, 5_000
      eventually(view, "#assistant-working-#{turn_id}")
      refute has_element?(view, "#assistant-background")

      task = %{
        task_id: "task-1",
        description: "Fix the checker",
        subagent_type: "general-purpose",
        started_at: DateTime.utc_now()
      }

      send(view.pid, {:assistant, conversation.id, {:background, turn_id, [task]}})
      eventually(view, "#assistant-background-task-1", "Fix the checker")

      # Another turn's tasks are not this one's.
      send(view.pid, {:assistant, conversation.id, {:background, "other-turn", []}})
      assert has_element?(view, "#assistant-background-task-1")

      send(view.pid, {:assistant, conversation.id, {:background, turn_id, []}})
      refute_eventually(view, "#assistant-background")

      ConversationServer.stop_turn(server)
      await_turn()
    end

    test "Stop on a conversation whose server is gone opens it again", ctx do
      {_conversation, server} =
        conversation_with_server(ctx, "simple_text", sleep_before_result: 30)

      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      send_message(view, "go")
      assert_receive {:assistant, _, {:turn_started, _turn_id, _}}, 5_000
      eventually(view, "#assistant-stop")

      ref = Process.monitor(server)
      Process.exit(server, :kill)
      assert_receive {:DOWN, ^ref, :process, _, _}, 5_000

      view |> element("#assistant-stop") |> render_click()
      refute has_element?(view, "#assistant-working")
    end

    test "a permission card shows tool, target and change, and Allow answers it", ctx do
      {conversation, _server} = conversation_with_server(ctx, "simple_text")
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      asker =
        Task.async(fn ->
          Permissions.ask(conversation.id, %{
            tool_name: "Edit",
            input: %{
              "file_path" => "/tmp/project/lib/a.ex",
              "old_string" => "old line",
              "new_string" => "new line"
            },
            tool_use_id: "toolu_1",
            user_id: ctx.admin.id
          })
        end)

      assert_receive {:assistant, _, {:permission_requested, _card}}, 5_000
      eventually(view, "#assistant-permission-card")
      assert has_element?(view, "#assistant-permission-title", "Edit a file")
      assert has_element?(view, "#assistant-permission-tool", "Edit")
      assert has_element?(view, "#assistant-permission-target", "/tmp/project/lib/a.ex")
      assert has_element?(view, "#assistant-permission-diff", "old line")
      assert has_element?(view, "#assistant-permission-diff", "new line")
      assert has_element?(view, "#assistant-permission-card time[data-countdown]")

      view |> element("#assistant-permission-allow") |> render_click()

      assert {:ok, :allowed} = Task.await(asker, 5_000)
      eventually(view, "#assistant-transcript [data-kind='permission'][data-outcome='allowed']")
      refute has_element?(view, "#assistant-permission-card")
    end

    test "a card that is asked every time offers no Allow in this session", ctx do
      {conversation, _server} = conversation_with_server(ctx, "simple_text")
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      ask = fn tool ->
        Task.async(fn ->
          Permissions.ask(conversation.id, %{
            tool_name: "mcp__alternera__" <> tool,
            input: %{"input" => %{"migration" => "None"}},
            tool_use_id: nil,
            user_id: ctx.admin.id
          })
        end)
      end

      for {tool, offered?} <- [{"switch_migration", false}, {"update_migration", true}] do
        asker = ask.(tool)
        assert_receive {:assistant, _, {:permission_requested, _card}}, 5_000
        eventually(view, "#assistant-permission-card")
        assert has_element?(view, "#assistant-permission-allow")
        assert has_element?(view, "#assistant-permission-allow-session") == offered?
        view |> element("#assistant-permission-deny") |> render_click()
        assert {:ok, :denied} = Task.await(asker, 5_000)
      end
    end

    test "a question card shows the questions and options, and Answer sends the picks", ctx do
      {conversation, _server} = conversation_with_server(ctx, "simple_text")
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      asker =
        Task.async(fn ->
          Permissions.ask(conversation.id, %{
            tool_name: "AskUserQuestion",
            input: %{
              "questions" => [
                %{
                  "header" => "Headers",
                  "question" => "How should watched headers compare?",
                  "multiSelect" => false,
                  "options" => [
                    %{"label" => "Presence only", "description" => "Values may change."},
                    %{"label" => "Presence and value"}
                  ]
                },
                %{
                  "question" => "Which answers?",
                  "multiSelect" => true,
                  "options" => [%{"label" => "200"}, %{"label" => "404"}]
                }
              ]
            },
            tool_use_id: "toolu_q",
            user_id: ctx.admin.id
          })
        end)

      assert_receive {:assistant, _, {:permission_requested, _card}}, 5_000
      eventually(view, "#assistant-question-form")
      assert has_element?(view, "#assistant-permission-title", "Answer 2 questions")
      assert has_element?(view, "#assistant-question-0 legend", "How should watched headers")
      assert has_element?(view, "#assistant-question-0", "Values may change.")
      assert has_element?(view, "#assistant-question-1-1[type='checkbox']")
      refute has_element?(view, "#assistant-permission-allow")

      # A crafted submit with maps where the form sends strings answers
      # nothing and keeps the card open.
      view
      |> element("#assistant-question-form")
      |> render_submit(%{
        "answers" => %{"0" => %{"x" => "y"}, "1" => [%{"x" => "y"}]},
        "other" => %{"0" => %{"x" => "y"}}
      })

      assert has_element?(view, "#assistant-question-form")

      view
      |> form("#assistant-question-form", %{
        "answers" => %{"0" => "Presence only", "1" => ["200", "404"]},
        "other" => %{"1" => "301"}
      })
      |> render_submit()

      assert {:ok, {:answered, answers}} = Task.await(asker, 5_000)

      assert answers == %{
               "How should watched headers compare?" => "Presence only",
               "Which answers?" => "200, 404, 301"
             }

      eventually(view, "#assistant-transcript [data-kind='permission'][data-outcome='allowed']")
      refute has_element?(view, "#assistant-permission-card")
    end

    test "a question card with nothing readable offers Deny alone", ctx do
      {conversation, _server} = conversation_with_server(ctx, "simple_text")
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      asker =
        Task.async(fn ->
          Permissions.ask(conversation.id, %{
            tool_name: "AskUserQuestion",
            input: %{"questions" => [%{"header" => "No question text"}]},
            tool_use_id: "toolu_q_empty",
            user_id: ctx.admin.id
          })
        end)

      assert_receive {:assistant, _, {:permission_requested, _card}}, 5_000
      eventually(view, "#assistant-question-unreadable")
      refute has_element?(view, "#assistant-question-answer")
      refute has_element?(view, "#assistant-permission-allow")

      view |> element("#assistant-permission-deny") |> render_click()

      assert {:ok, :denied} = Task.await(asker, 5_000)
    end

    test "the conversation list: new, switch and delete", ctx do
      {conversation, _server} = conversation_with_server(ctx, "simple_text")
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      assert has_element?(view, "#assistant-stream-#{conversation.id}")

      view |> element("#assistant-new-conversation") |> render_click()
      assert has_element?(view, "#assistant-empty")
      refute has_element?(view, "#assistant-stream-#{conversation.id}")

      view |> element("#assistant-conversations-toggle") |> render_click()
      view |> element("#assistant-conversation-#{conversation.id}") |> render_click()
      assert has_element?(view, "#assistant-stream-#{conversation.id}")

      view |> element("#assistant-conversations-toggle") |> render_click()
      view |> element("#assistant-delete-#{conversation.id}") |> render_click()
      refute has_element?(view, "#assistant-conversation-#{conversation.id}")
      assert has_element?(view, "#assistant-empty")
      assert {:error, _} = Ash.get(Conversation, conversation.id, authorize?: false)
    end

    test "New conversation holds on the next page until a conversation is used", ctx do
      {conversation, _server} = conversation_with_server(ctx, "simple_text")
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)
      assert has_element?(view, "#assistant-stream-#{conversation.id}")

      view |> element("#assistant-new-conversation") |> render_click()
      assert has_element?(view, "#assistant-empty")

      # Another page: still the new conversation, not the latest one.
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)
      assert has_element?(view, "#assistant-empty")
      refute has_element?(view, "#assistant-stream-#{conversation.id}")

      # Closed and opened again on this page: the same.
      view |> element("#assistant-close") |> render_click()
      view |> element(@toggle) |> render_click()
      render_async(view, 5_000)
      assert has_element?(view, "#assistant-empty")

      # Opening it uses it, so the next page shows it again.
      view |> element("#assistant-conversations-toggle") |> render_click()
      view |> element("#assistant-conversation-#{conversation.id}") |> render_click()

      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)
      assert has_element?(view, "#assistant-stream-#{conversation.id}")
    end

    test "a message without a conversation starts one", ctx do
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)
      assert has_element?(view, "#assistant-empty")

      # No fixture for the server the sidebar starts, so the turn fails; the
      # conversation is what this checks.
      send_message(view, "hi")

      stop_servers_on_exit()
      eventually(view, "#assistant-conversation-heading")
      assert [%{title: "hi"}] = Conversations.list_mine(ctx.admin)
    end

    test "on the page of a tenant that does not offer it, the message says so", ctx do
      other = create_tenant()

      {:ok, _} =
        TenantConfig.put(other.id, %{enabled: false}, ctx.admin)

      {:ok, view, _html} = live(ctx.conn, ~p"/tenants/#{other.id}")
      render_async(view, 5_000)
      send_message(view, "hi")
      stop_servers_on_exit()

      # It starts in the tab's tenant, which the heading named, and stays
      # there: the page's tenant refuses it.
      eventually(view, "#assistant-error-notice", "does not let you use the assistant")
      assert [%{tenant_id: tenant_id}] = Conversations.list_mine(ctx.admin)
      assert tenant_id == ctx.tenant.id
    end

    test "a model picked before the first message is the new conversation's", ctx do
      SystemSettings.put_test_override(:assistant, %{
        backends: %{"claude_code" => %{"enabled" => true, "models" => ["opus", "sonnet"]}}
      })

      on_exit(fn -> SystemSettings.delete_test_override(:assistant) end)

      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)
      assert has_element?(view, "#assistant-new-heading #assistant-model option[value='sonnet']")

      view |> form("#assistant-model-form", %{"model" => "sonnet"}) |> render_change()
      send_message(view, "hi")

      stop_servers_on_exit()
      eventually(view, "#assistant-conversation-heading")
      assert [%{model: "sonnet"}] = Conversations.list_mine(ctx.admin)
    end

    test "a navigation mid-turn keeps the turn on the new page", ctx do
      hold = FakeAgent.hold()
      {conversation, _server} = conversation_with_server(ctx, "simple_text", hold: hold)

      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      send_message(view, "go")
      assert_receive {:assistant, _, {:message, _, %{kind: :assistant}}}, 5_000

      {:ok, next, _html} = live(ctx.conn, ~p"/pipelines")
      render_async(next, 5_000)
      assert has_element?(next, "#assistant-stream-#{conversation.id}")
      assert has_element?(next, "#assistant-working")
      assert has_element?(next, "#assistant-transcript [data-kind='assistant']", "Hello")

      FakeAgent.release(hold)
      assert %{kind: :result} = await_turn()
      eventually(next, "#assistant-transcript [data-kind='result']")
    end

    test "the page context reaches the agent with the message", ctx do
      put_env(:assistant_argv_sink, self())
      conversation_with_server(ctx, "simple_text")
      {:ok, view, _html} = live(ctx.conn, ~p"/monitor")
      render_async(view, 5_000)

      # What the monitor's HTTP tab tells its LiveView when a row is expanded.
      exchange_id = Ecto.UUID.generate()
      send(view.pid, {:palette_exchange_selected, exchange_id})
      send_message(view, "why did this one not match?")

      assert_receive {:assistant_message, message}, 5_000
      assert message =~ "tenant #{ctx.tenant.id}"
      assert message =~ "page monitor"
      assert message =~ "path /monitor"
      assert message =~ "selected exchange #{exchange_id}"
      assert message =~ ~r/\]\n\nwhy did this one not match\?\z/
      await_turn()
    end

    test "the place in an editor reaches the agent and shows under the message", ctx do
      put_env(:assistant_argv_sink, self())
      conversation_with_server(ctx, "simple_text")
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      # What the AssistantPlace hook writes into the form on submit.
      place =
        Jason.encode!(%{
          key: nil,
          crumbs: [%{t: "Flow · orders", p: false}, %{t: "Script", p: false}],
          field: %{t: "Source", p: false},
          ids: ["step:respond"],
          lines: %{from: 3, to: 5}
        })

      # Hidden, so given at submit as the hook's value is.
      view
      |> form("#assistant-form", %{"assistant" => %{"text" => "what does this do?"}})
      |> render_submit(%{"assistant" => %{"place" => place}})

      assert_receive {:assistant_message, message}, 5_000

      assert message =~
               ~s(The user was last at: "Flow · orders" > "Script", field "Source", ) <>
                 ~s(lines 3-5 \(step:respond\).)

      await_turn()

      eventually(
        view,
        "#assistant-transcript [data-kind='user'] [id$='-place']",
        "Flow · orders › Script › Source · lines 3–5"
      )
    end

    test "a place that is not what the browser writes is dropped", ctx do
      put_env(:assistant_argv_sink, self())
      conversation_with_server(ctx, "simple_text")
      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      view
      |> form("#assistant-form", %{"assistant" => %{"text" => "hi"}})
      |> render_submit(%{"assistant" => %{"place" => ~s({"crumbs": "x", "ids": ["a b"]})}})

      assert_receive {:assistant_message, message}, 5_000
      refute message =~ "was last at"
      await_turn()
      refute has_element?(view, "#assistant-transcript [data-kind='user'] [id$='-place']")
    end
  end

  # The rows are drawn through a stream (the sidebar's moduledoc, "The
  # transcript's rows"): what shows, and where, is kept right by the
  # component rather than by a comprehension over the list.
  describe "the transcript's rows, a stream" do
    setup ctx do
      %{admin: open_sidebar!(ctx.admin)}
    end

    test "the rows are the children of a stream container, in the transcript's order", ctx do
      {conversation, _server} = conversation_with_server(ctx, "simple_text")

      rows = [
        append_row(conversation, %{kind: :user, text: "first"}),
        append_row(conversation, %{kind: :tool_call, tool_name: "Read", input_summary: "a.ex"}),
        append_row(conversation, %{kind: :assistant, text: "answer"})
      ]

      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      assert has_element?(view, "#assistant-transcript > #assistant-rows[phx-update='stream']")
      assert drawn_rows(view) == row_ids(rows)
      # Nothing but the rows in the container, and no row outside it.
      refute has_element?(view, "#assistant-transcript > [data-kind]")
    end

    test "Show tool calls takes the tool rows out and puts them back in their places", ctx do
      {conversation, _server} = conversation_with_server(ctx, "simple_text")

      [user, tool, answer] =
        rows = [
          append_row(conversation, %{kind: :user, text: "first"}),
          append_row(conversation, %{kind: :tool_call, tool_name: "Read", input_summary: "a.ex"}),
          append_row(conversation, %{kind: :assistant, text: "answer"})
        ]

      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)
      assert drawn_rows(view) == row_ids(rows)

      view |> element("#assistant-show-tools") |> render_click()
      assert drawn_rows(view) == row_ids([user, answer])

      # A tool row that arrives while they are hidden is not drawn, and one
      # that changes does not come back.
      late = append_row(conversation, %{kind: :tool_call, tool_name: "Grep"})
      send(view.pid, {:assistant, conversation.id, {:message, nil, late}})

      send(
        view.pid,
        {:assistant, conversation.id, {:message_updated, nil, %{tool | result_preview: "done"}}}
      )

      _ = render(view)
      assert drawn_rows(view) == row_ids([user, answer])

      view |> element("#assistant-show-tools") |> render_click()
      assert drawn_rows(view) == row_ids([user, tool, answer, late])
      assert has_element?(view, "#assistant-result-#{tool.id}")
    end

    test "a permission row is not drawn while its card is open, and returns to its place", ctx do
      {conversation, _server} = conversation_with_server(ctx, "simple_text")

      [user, permission, answer] =
        rows = [
          append_row(conversation, %{kind: :user, text: "first"}),
          append_row(conversation, %{kind: :permission, tool_name: "Edit", outcome: :pending}),
          append_row(conversation, %{kind: :assistant, text: "answer"})
        ]

      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)
      assert drawn_rows(view) == row_ids(rows)

      card = %{
        req_id: "req-1",
        tool: "Edit",
        title: "Edit a file",
        target: "/tmp/a.ex",
        change: nil,
        expires_at: DateTime.add(DateTime.utc_now(), 60, :second),
        message_id: permission.id,
        questions: nil
      }

      send(view.pid, {:assistant, conversation.id, {:permission_requested, card}})
      eventually(view, "#assistant-permission-card")
      assert drawn_rows(view) == row_ids([user, answer])

      # The row changing meanwhile does not draw it.
      send(
        view.pid,
        {:assistant, conversation.id, {:message_updated, nil, %{permission | input_summary: "a"}}}
      )

      _ = render(view)
      assert drawn_rows(view) == row_ids([user, answer])

      resolved = %{permission | outcome: :allowed}

      send(
        view.pid,
        {:assistant, conversation.id, {:permission_resolved, "req-1", :allowed, resolved}}
      )

      refute_eventually(view, "#assistant-permission-card")
      # Between the rows it stood between, not after the last one.
      assert drawn_rows(view) == row_ids([user, permission, answer])
      assert has_element?(view, "#assistant-msg-#{permission.id}[data-outcome='allowed']")
    end

    test "a turn's end closes the card and draws its row in its place", ctx do
      {conversation, _server} = conversation_with_server(ctx, "simple_text")

      permission =
        append_row(conversation, %{kind: :permission, tool_name: "Edit", outcome: :pending})

      answer = append_row(conversation, %{kind: :assistant, text: "answer"})

      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      card = %{
        req_id: "req-1",
        tool: "Edit",
        title: nil,
        target: nil,
        change: nil,
        expires_at: DateTime.add(DateTime.utc_now(), 60, :second),
        message_id: permission.id,
        questions: nil
      }

      send(view.pid, {:assistant, conversation.id, {:permission_requested, card}})
      eventually(view, "#assistant-permission-card")
      assert drawn_rows(view) == row_ids([answer])

      result = append_row(conversation, %{kind: :result, outcome: :stopped})
      send(view.pid, {:assistant, conversation.id, {:turn_finished, "turn-1", result}})

      refute_eventually(view, "#assistant-permission-card")
      assert drawn_rows(view) == row_ids([permission, answer, result])
    end

    test "a row that is updated changes where it is, once", ctx do
      {conversation, _server} = conversation_with_server(ctx, "simple_text")

      [first, _second] =
        rows = [
          append_row(conversation, %{kind: :user, text: "first"}),
          append_row(conversation, %{kind: :user, text: "second"})
        ]

      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)
      assert has_element?(view, "#assistant-msg-#{first.id}", "first")

      send(
        view.pid,
        {:assistant, conversation.id, {:message_updated, nil, %{first | text: "rewritten"}}}
      )

      eventually(view, "#assistant-msg-#{first.id}", "rewritten")
      assert drawn_rows(view) == row_ids(rows)

      # A new row goes after the last one.
      third = append_row(conversation, %{kind: :user, text: "third"})
      send(view.pid, {:assistant, conversation.id, {:message, nil, third}})
      eventually(view, "#assistant-msg-#{third.id}", "third")
      assert drawn_rows(view) == row_ids(rows ++ [third])
    end

    test "another conversation shows its own rows only, and a new one none", ctx do
      {older, _server} = conversation_with_server(ctx, "simple_text")
      older_row = append_row(older, %{kind: :user, text: "in the older one"})
      {newer, _server} = conversation_with_server(ctx, "simple_text")
      newer_row = append_row(newer, %{kind: :user, text: "in the newer one"})

      {:ok, view, _html} = live(ctx.conn, ~p"/search")
      render_async(view, 5_000)

      # Whichever was used last shows first; the other is opened from the list.
      {shown, shown_row, other, other_row} =
        if has_element?(view, "#assistant-stream-#{newer.id}"),
          do: {newer, newer_row, older, older_row},
          else: {older, older_row, newer, newer_row}

      assert drawn_rows(view) == row_ids([shown_row])

      view |> element("#assistant-conversations-toggle") |> render_click()
      view |> element("#assistant-conversation-#{other.id}") |> render_click()
      assert has_element?(view, "#assistant-stream-#{other.id}")
      assert drawn_rows(view) == row_ids([other_row])

      # An event of the conversation left behind draws nothing here.
      late = append_row(shown, %{kind: :user, text: "late"})
      send(view.pid, {:assistant, shown.id, {:message, nil, late}})
      _ = render(view)
      assert drawn_rows(view) == row_ids([other_row])

      view |> element("#assistant-new-conversation") |> render_click()
      assert has_element?(view, "#assistant-empty")
      assert drawn_rows(view) == []
      # Nothing at all inside, so `empty:hidden` takes it out of the column.
      assert view |> element("#assistant-rows") |> render() =~ ~r{^<div[^>]*></div>$}
    end
  end
end
