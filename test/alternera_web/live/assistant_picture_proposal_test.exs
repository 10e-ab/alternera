defmodule AlterneraWeb.AssistantPictureProposalTest do
  @moduledoc """
  `propose_picture`: the assistant prepares a system's or a person's
  picture, the sidebar's card opens the record's page with the picture
  dialog filled in, an attached image is named for the browser to fetch
  and crop, and the dialog's Save is the only write. The tool is the
  assistant's own: another key may not call it.
  """

  # Async: the assistant folder is the test's own (`Alternera.ScopedEnv`),
  # which the conversation's server sees through `$callers`, and a test
  # stops only its own server.
  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Assistant.Attachment
  alias Alternera.Assistant.Conversation
  alias Alternera.Assistant.Conversations
  alias Alternera.Landscape.People
  alias Alternera.Landscape.Systems
  alias Alternera.Mcp.AssistantTools

  @png <<0x89, "PNG\r\n", 0x1A, "\n", 0::64>>
  @card "#assistant-sidebar [data-kind='proposal']"

  setup %{conn: conn} do
    dir = Path.join(System.tmp_dir!(), "assistant_picture_#{System.unique_integer([:positive])}")

    Alternera.ScopedEnv.put_test_override(
      :storage_paths,
      Keyword.put(Application.get_env(:alternera, :storage_paths), :assistant_dir, dir)
    )

    on_exit(fn -> File.rm_rf(dir) end)

    tenant = create_tenant()
    admin = create_user(%{is_super_admin: true, name: "Ada", current_tenant_id: tenant.id})

    admin =
      admin
      |> Ash.Changeset.for_update(:update_assistant_preferences, %{assistant_sidebar_open: true})
      |> Ash.update!(authorize?: false)

    {:ok, conversation} = Conversation.start(%{tenant_id: tenant.id}, actor: admin)
    {:ok, server} = Conversations.open(conversation.id)

    on_exit(fn ->
      if Process.alive?(server),
        do:
          DynamicSupervisor.terminate_child(
            Alternera.Assistant.ConversationSupervisor,
            server
          )
    end)

    {:ok, system} = Systems.create(tenant.id, admin, %{key: "search", name: "Search Engine"})
    {:ok, person} = People.create(tenant.id, admin, %{name: "Sam Cole"})

    {:ok,
     conn: log_in_user(conn, admin),
     admin: admin,
     tenant: tenant,
     conversation: conversation,
     system: system,
     person: person}
  end

  # The admin as the assistant's own key for this conversation.
  defp assistant(ctx, conversation_id \\ nil) do
    key = %{
      role: :tenant_admin,
      name: "assistant",
      tenant_id: ctx.tenant.id,
      conversation_id: conversation_id || ctx.conversation.id
    }

    %{ctx.admin | __metadata__: Map.put(ctx.admin.__metadata__ || %{}, :api_key, key)}
  end

  defp propose(ctx, args, actor \\ nil) do
    AssistantTools
    |> Ash.ActionInput.for_action(:propose_picture, args,
      actor: actor || assistant(ctx),
      tenant: ctx.tenant.id
    )
    |> Ash.run_action()
  end

  defp attach(conversation_id, name, data \\ @png, media_type \\ "image/png") do
    Attachment
    |> Ash.Changeset.for_create(:store, %{
      conversation_id: conversation_id,
      kind: :image,
      media_type: media_type,
      name: name,
      data: data
    })
    |> Ash.create!(authorize?: false)
  end

  defp open_card(ctx) do
    {:ok, view, _html} = live(ctx.conn, ~p"/monitor")
    render_async(view, 5_000)

    {:ok, page, _html} =
      view
      |> element("#{@card} a", "Open the picture with these values")
      |> render_click()
      |> follow_redirect(ctx.conn)

    page
  end

  test "an icon picture opens the system's dialog filled in; Save is the only write", ctx do
    assert {:ok, %{"proposed" => ["kind", "icon", "colour"]}} =
             propose(ctx, %{
               owner: "system",
               record: "search",
               kind: "icon",
               icon: "globe",
               colour: "sky"
             })

    page = open_card(ctx)

    assert has_element?(page, "#system-picture-setting-assistant", "The assistant prepared")
    assert has_element?(page, "#system-picture-setting [aria-checked='true']")
    refute has_element?(page, "#system-picture-setting-drop")

    # The card says it was opened; nothing is written yet.
    assert has_element?(page, "#{@card} [id^='assistant-proposal-opened-']", "picture dialog")

    assert Systems.get(ctx.tenant.id, ctx.admin, "search") |> elem(1) |> Map.get(:picture_kind) !=
             :icon

    page |> element("#system-picture-setting-save") |> render_click()

    {:ok, saved} = Systems.get(ctx.tenant.id, ctx.admin, "search")
    assert {saved.picture_kind, saved.picture_icon, saved.picture_colour} == {:icon, :globe, :sky}
  end

  test "an attached image is named for the browser, which sends the crop back", ctx do
    attach(ctx.conversation.id, "older.png")
    newest = attach(ctx.conversation.id, "logo.png")

    assert {:ok, %{"proposed" => ["kind", "image"]}} =
             propose(ctx, %{owner: "system", record: ctx.system.id, image: "latest"})

    {:ok, view, _html} = live(ctx.conn, ~p"/monitor")
    render_async(view, 5_000)
    assert has_element?(view, @card, "image: (none) → logo.png (cropped in your browser)")

    page = open_card(ctx)
    drop = "#system-picture-setting-drop[data-proposed-src='/assistant/attachments/#{newest.id}']"
    assert has_element?(page, drop)
    assert has_element?(page, "#system-picture-setting-assistant", "cropping the image")
    # Saving now would keep the old picture.
    assert has_element?(page, "#system-picture-setting-save[disabled]")

    # The hook's crop arrives as an upload does, and the address goes.
    page
    |> element("#system-picture-setting-drop")
    |> render_hook("image", %{"data" => Base.encode64(png(8))})

    refute has_element?(page, "#system-picture-setting-drop[data-proposed-src]")
    refute has_element?(page, "#system-picture-setting-save[disabled]")
    page |> element("#system-picture-setting-save") |> render_click()

    {:ok, saved} = Systems.get(ctx.tenant.id, ctx.admin, "search")
    assert saved.picture_kind == :image
    assert saved.picture_digest
  end

  test "Save comes back when the crop fails or another kind is picked", ctx do
    attach(ctx.conversation.id, "logo.png")
    save = "#system-picture-setting-save"
    drop = "#system-picture-setting-drop"

    for {event, params} <- [
          {"image_refused", %{"reason" => "The attached image could not be read."}},
          {"image", %{"data" => Base.encode64("not an image")}},
          {"image", %{"data" => "***"}},
          {"kind", %{"kind" => "icon"}},
          {"reset", %{}}
        ] do
      {:ok, _answer} = propose(ctx, %{owner: "system", record: "search", image: "latest"})
      page = open_card(ctx)
      assert has_element?(page, save <> "[disabled]")

      page |> element(drop) |> render_hook(event, params)
      assert has_element?(page, save)
      refute has_element?(page, save <> "[disabled]")
    end
  end

  test "a person's colour opens on their page", ctx do
    assert {:ok, _answer} =
             propose(ctx, %{owner: "person", record: "Sam Cole", kind: "initials", colour: "rose"})

    page = open_card(ctx)
    assert has_element?(page, "#person-picture-setting-assistant")
    page |> element("#person-picture-setting-save") |> render_click()

    {:ok, saved} = People.get(ctx.tenant.id, ctx.admin, ctx.person.id)
    assert saved.picture_colour == :rose
  end

  test "a proposal opens once, and only on its own record", ctx do
    {:ok, _answer} =
      propose(ctx, %{owner: "system", record: "search", kind: "icon", icon: "mail"})

    {:ok, view, _html} = live(ctx.conn, ~p"/monitor")
    render_async(view, 5_000)

    href =
      view
      |> element("#{@card} a")
      |> render()
      |> then(&Regex.run(~r/href="([^"]+)"/, &1))
      |> List.last()
      |> String.replace("&amp;", "&")

    fill =
      href
      |> URI.parse()
      |> Map.fetch!(:query)
      |> URI.decode_query()
      |> Map.fetch!("assistant_fill")

    {:ok, other} = Systems.create(ctx.tenant.id, ctx.admin, %{key: "other", name: "Other"})
    {:ok, page, _html} = live(ctx.conn, ~p"/systems/#{other.id}?#{[assistant_fill: fill]}")
    refute has_element?(page, "#system-picture-setting-assistant")

    # Handed out above (to the wrong page): gone for the right one too.
    {:ok, page, _html} = live(ctx.conn, ~p"/systems/#{ctx.system.id}?#{[assistant_fill: fill]}")
    refute has_element?(page, "#system-picture-setting-assistant")
  end

  test "the tool checks what it is given", ctx do
    assert {:error, error} = propose(ctx, %{owner: "system", record: "nope", kind: "icon"})
    assert Exception.message(error) =~ "there is no system"

    assert {:error, error} = propose(ctx, %{owner: "system", record: "search", icon: "rocket"})
    assert Exception.message(error) =~ "icon must be one of"

    assert {:error, error} = propose(ctx, %{owner: "person", record: "Sam Cole", kind: "icon"})
    assert Exception.message(error) =~ "kind must be one of initials, image"

    assert {:error, error} = propose(ctx, %{owner: "system", record: "search", kind: "image"})
    assert Exception.message(error) =~ ~s(an image picture needs image: "latest")

    assert {:error, error} = propose(ctx, %{owner: "system", record: "search", image: "latest"})
    assert Exception.message(error) =~ "no image is attached"

    attach(ctx.conversation.id, "logo.png")
    assert {:error, error} = propose(ctx, %{owner: "system", record: "search", image: "x.png"})
    assert Exception.message(error) =~ ~s(the attached images are "logo.png")
  end

  test "an image attached to another conversation is not found", ctx do
    {:ok, other} = Conversation.start(%{tenant_id: ctx.tenant.id}, actor: ctx.admin)
    attach(other.id, "theirs.png")

    assert {:error, error} = propose(ctx, %{owner: "system", record: "search", image: "latest"})
    assert Exception.message(error) =~ "no image is attached"
  end

  test "only the assistant's own key may call it", ctx do
    plain = with_api_key(ctx.admin, :tenant_admin)

    assert {:error, error} =
             propose(ctx, %{owner: "system", record: "search", kind: "icon"}, plain)

    assert Exception.message(error) =~ "only for the assistant's own key"
  end

  # A tiny valid PNG, `side` pixels square, as the browser's canvas makes.
  defp png(side) do
    row = <<0>> <> :binary.copy(<<200, 30, 30>>, side)
    raw = :binary.copy(row, side)

    chunk = fn type, data ->
      <<byte_size(data)::32, type::binary, data::binary, :erlang.crc32(type <> data)::32>>
    end

    <<0x89, "PNG\r\n", 0x1A, "\n">> <>
      chunk.("IHDR", <<side::32, side::32, 8, 2, 0, 0, 0>>) <>
      chunk.("IDAT", :zlib.compress(raw)) <> chunk.("IEND", <<>>)
  end
end
