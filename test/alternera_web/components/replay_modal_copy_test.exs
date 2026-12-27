defmodule AlterneraWeb.Components.ReplayModalCopyTest do
  @moduledoc """
  The Replay dialog with no exchange to read: opened on a pipeline's stored
  copy of its connected exchange (`open_copy`), whose redacted and cut values
  must not go out as they stand, and on a new request (`open_request`). A
  send that starts notes how it is routed in `replay_summary` before the
  request leaves; a refused send clears it, so the assertions read that.
  """

  use AlterneraWeb.ConnCase, async: true

  import AlterneraWeb.ReplayHost, only: [open_replay: 4, replay_assigns: 1]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.DataRedactor
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.ExchangeSnapshot
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Repo
  alias Alternera.SettingsCache
  alias Alternera.Testing.AuthProfile

  @redacted DataRedactor.redacted_value()
  @card "4111-2222-3333"
  @url "https://copy.example.test/parts/7?page=2"

  setup do
    tenant = create_tenant(%{mask_body_patterns: [~s("card":\\s*"[^"]*")]})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    user = MaskingFixtures.member(tenant, "developer")

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Copy replay",
          host_pattern: "copy.example.test",
          priority: 100,
          enabled: true,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, tenant: tenant, user: user, pipeline: pipeline}
  end

  # The pipeline keeps a copy, as `build_for_pipeline/1` builds it, of an
  # exchange that is not stored.
  defp keep_copy(ctx, attrs \\ %{}) do
    id = Uniq.UUID.uuid7()

    copy =
      Map.merge(
        %{
          id: id,
          method: "POST",
          url: @url,
          status_code: 200,
          requested_at: DateTime.utc_now(),
          request_headers: %{"host" => "copy.example.test", "x-kept" => "yes"},
          response_headers: %{},
          request_text_body: nil,
          request_storage_type: nil
        },
        attrs
      )
      |> ExchangeSnapshot.build_for_pipeline()

    Repo.query!(
      "UPDATE pipelines SET source_exchange_id = $1, linked_exchange_snapshot = $2, " <>
        "linked_exchange_snapshot_at = now() WHERE id = $3",
      [Ecto.UUID.dump!(id), copy, Ecto.UUID.dump!(ctx.pipeline.id)]
    )

    id
  end

  defp open_copy(ctx, id, copy \\ %{}) do
    copy = Map.merge(%{pipeline_id: to_string(ctx.pipeline.id), exchange_id: id}, copy)
    open_on(ctx, open_copy: copy)
  end

  defp open_request(ctx, method, url, direction \\ :forward),
    do: open_on(ctx, open_request: %{method: method, url: url, direction: direction})

  defp open_on(ctx, opening) do
    open_replay(ctx.tenant, ctx.user, opening,
      settings: SettingsCache.instance_pdict_entries(),
      pipeline: %{
        id: to_string(ctx.pipeline.id),
        name: ctx.pipeline.name,
        revision: ctx.pipeline.revision
      },
      masking: %{
        masking_enabled: true,
        masking_permitted: false,
        mask_headers: ["x-secret"],
        mask_query_params: ["token"]
      }
    )
  end

  defp send_replay(view) do
    html = view |> form("#replay-modal-form") |> render_submit()
    {replay_assigns(view).replay_summary != nil, html}
  end

  defp change(view, params) do
    view |> element("#replay-modal-form") |> render_change(params)
  end

  # Sets the rows named, leaving the rest as they stand.
  defp check_row(view, field, key, value \\ nil) do
    rows =
      for {row, index} <- Enum.with_index(Map.fetch!(replay_assigns(view), field)),
          row.enabled or row.key == key,
          into: %{} do
        {Integer.to_string(index),
         %{
           "enabled" => "true",
           "key" => row.key,
           "value" => (row.key == key && value) || row.value
         }}
      end

    change(view, %{"_target" => [to_string(field)], to_string(field) => rows})
  end

  describe "the stored copy" do
    test "fills the form as the exchange would, and the title says where from", ctx do
      id =
        keep_copy(ctx, %{
          request_text_body: ~s({"qty":1}),
          request_storage_type: "inline_text"
        })

      view = open_copy(ctx, id)
      assigns = replay_assigns(view)

      assert assigns.load_error == nil
      assert assigns.method == "POST"
      assert assigns.url == @url
      assert assigns.client_protocol == "HTTP/1.1"
      assert assigns.body == ~s({"qty":1})
      assert assigns.exchange_id == id
      assert Enum.map(assigns.params, &{&1.key, &1.value}) == [{"page", "2"}]
      assert "x-kept" in Enum.map(assigns.headers, & &1.key)
      assert has_element?(view, "#replay-pipeline-source", "from the stored copy of")
    end

    test "says so when the copy has gone", ctx do
      view = open_copy(ctx, Uniq.UUID.uuid7())

      assert render(view) =~ "no longer holds"
      assert replay_assigns(view).load_error
    end

    test "a member who may not replay gets nothing of it", ctx do
      id = keep_copy(ctx)
      viewer = MaskingFixtures.member(ctx.tenant, "log_viewer")

      view = open_copy(%{ctx | user: viewer}, id)

      assert replay_assigns(view).load_error
      assert replay_assigns(view).url == ""
    end

    test "a reverse site's copy goes back through the site", ctx do
      id = keep_copy(ctx)

      view = open_copy(ctx, id, %{direction: :reverse})

      assert has_element?(view, "option[value=proxy]", "Through the reverse site")
      refute has_element?(view, "input[name=record_exchange]")
    end

    test "masked values stay masked, and go only where they were recorded for", ctx do
      id =
        keep_copy(ctx, %{
          request_headers: %{"host" => "copy.example.test", "x-secret" => "real-secret"}
        })

      view = open_copy(ctx, id)
      html = render(view)

      refute html =~ "real-secret"

      change(view, %{"_target" => ["url"], "url" => "https://elsewhere.example.test/x"})

      assert {false, html} = send_replay(view)
      assert html =~ "https://copy.example.test"
      refute html =~ "real-secret"
    end

    test "a body with masked content stays locked", ctx do
      body = ~s({"card": "#{@card}"})

      id = keep_copy(ctx, %{request_text_body: body, request_storage_type: "inline_text"})

      view = open_copy(ctx, id)

      assert replay_assigns(view).body_lock == :masked
      refute render(view) =~ @card
    end
  end

  describe "a redacted header" do
    setup ctx do
      id =
        keep_copy(ctx, %{
          request_headers: %{"authorization" => @redacted, "x-kept" => "yes"}
        })

      {:ok, id: id, view: open_copy(ctx, id)}
    end

    defp header(view, key), do: Enum.find(replay_assigns(view).headers, &(&1.key == key))

    test "starts unchecked with a note", %{view: view} do
      assert header(view, "authorization").enabled == false
      assert header(view, "x-kept").enabled == true
      assert has_element?(view, "[id$='-headers-1-redacted'], [id$='-headers-0-redacted']")
    end

    test "is not sent while it holds the token", %{view: view} do
      check_row(view, :headers, "authorization")

      assert header(view, "authorization").enabled
      assert {false, html} = send_replay(view)
      assert html =~ "authorization"
      assert replay_assigns(view).response_error =~ "redacted"
    end

    test "goes once a value is typed", %{view: view} do
      check_row(view, :headers, "authorization", "Bearer fresh")

      assert {true, _html} = send_replay(view)
    end

    test "unchecked, the rest goes", %{view: view} do
      assert {true, _html} = send_replay(view)
    end
  end

  describe "a redacted Authorization with a matching auth profile" do
    test "re-authorize supplies it", ctx do
      AuthProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "Copy profile",
          host_pattern: "copy.example.test",
          grant_type: :static_token,
          static_token: "tok-copy"
        },
        tenant: ctx.tenant.id
      )
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      id = keep_copy(ctx, %{request_headers: %{"authorization" => @redacted}})
      view = open_copy(ctx, id)

      assert replay_assigns(view).reauthorize

      change(view, %{
        "reauthorize" => "true",
        "headers" => %{
          "0" => %{
            "enabled" => "true",
            "key" => "authorization",
            "value" => @redacted
          }
        }
      })

      assert {true, _html} = send_replay(view)
    end
  end

  describe "a redacted query param" do
    test "starts unchecked, out of the URL, and cannot come back as the token", ctx do
      id = keep_copy(ctx, %{url: "https://copy.example.test/p?key=#{@redacted}&page=2"})

      view = open_copy(ctx, id)

      assert [%{key: "key", enabled: false}, %{key: "page", enabled: true}] =
               replay_assigns(view).params

      assert replay_assigns(view).url == "https://copy.example.test/p?page=2"
      assert has_element?(view, "[id$='-params-0-redacted']")

      check_row(view, :params, "key")

      assert {false, _html} = send_replay(view)
      assert replay_assigns(view).response_error =~ "redacted"
    end
  end

  describe "a body the copy does not hold whole" do
    defp cut_copy(ctx) do
      keep_copy(ctx, %{
        request_text_body: String.duplicate("a", ExchangeSnapshot.max_body_size() + 10),
        request_storage_type: "inline_text"
      })
    end

    test "a cut body says so and is not sent as it stands", ctx do
      view = open_copy(ctx, cut_copy(ctx))

      assert has_element?(view, "#replay-copy-body-callout", "cut")
      assert {false, _html} = send_replay(view)
      assert replay_assigns(view).response_error =~ "cut"
    end

    test "edited, it goes", ctx do
      view = open_copy(ctx, cut_copy(ctx))

      change(view, %{"body" => "short"})

      refute has_element?(view, "#replay-copy-body-callout")
      assert {true, _html} = send_replay(view)
    end

    test "cleared, it goes without a body", ctx do
      view = open_copy(ctx, cut_copy(ctx))

      view |> element("#replay-copy-body-clear") |> render_click()

      assert replay_assigns(view).body == ""
      assert {true, _html} = send_replay(view)
    end

    test "a redacted body keeps being refused until the token is gone", ctx do
      id =
        keep_copy(ctx, %{
          request_text_body: ~s({"pin":"#{@redacted}"}),
          request_storage_type: "inline_text"
        })

      view = open_copy(ctx, id)

      assert has_element?(view, "#replay-copy-body-callout", "redacted")

      change(view, %{"body" => ~s({"pin":"#{@redacted}","more":1})})
      assert {false, _html} = send_replay(view)

      change(view, %{"body" => ~s({"pin":"1234"})})
      assert {true, _html} = send_replay(view)
    end

    test "a body the copy kept none of is not sent as empty unasked", ctx do
      id = keep_copy(ctx, %{request_storage_type: "file", request_body_file_path: "/x/y"})

      view = open_copy(ctx, id)

      assert has_element?(view, "#replay-copy-body-callout", "does not hold")
      assert {false, _html} = send_replay(view)

      view |> element("#replay-copy-body-clear") |> render_click()
      assert {true, _html} = send_replay(view)
    end

    test "a masked body that was cut cannot be edited blind, only cleared", ctx do
      body = ~s({"card": "#{@card}", "pad": "#{String.duplicate("a", 70_000)}"})

      id = keep_copy(ctx, %{request_text_body: body, request_storage_type: "inline_text"})

      view = open_copy(ctx, id)

      assert replay_assigns(view).body_lock == :masked
      assert has_element?(view, "#replay-copy-body-callout", "cut")
      assert {false, _html} = send_replay(view)

      view |> element("#replay-copy-body-clear") |> render_click()

      assert replay_assigns(view).body_lock == nil
      assert {true, _html} = send_replay(view)
    end
  end

  describe "a new request" do
    test "opens empty on the values given, with no source", ctx do
      view = open_request(ctx, "PUT", "https://copy.example.test/parts")
      assigns = replay_assigns(view)

      assert assigns.load_error == nil
      assert assigns.method == "PUT"
      assert assigns.url == "https://copy.example.test/parts"
      assert assigns.client_protocol == "HTTP/1.1"
      assert assigns.headers == []
      assert assigns.params == []
      assert assigns.body == ""
      assert assigns.exchange_id == nil
      assert assigns.exchange_record == nil
      assert has_element?(view, "#replay-pipeline-pill", ctx.pipeline.name)
      refute has_element?(view, "#replay-pipeline-source")
    end

    test "editing works, and a reverse direction goes through the site", ctx do
      view =
        open_request(ctx, "GET", "https://copy.example.test/a", :reverse)

      assert has_element?(view, "option[value=proxy]", "Through the reverse site")

      change(view, %{"_target" => ["url"], "url" => "https://copy.example.test/a?x=1"})
      assert [%{key: "x", value: "1"}] = replay_assigns(view).params

      view |> element("#replay-modal-form button", "Add header") |> render_click()
      assert [%{key: ""}] = replay_assigns(view).headers
    end

    test "sends once the URL is real", ctx do
      view = open_request(ctx, "GET", "https://copy.example.test/a")

      assert {true, _html} = send_replay(view)
    end

    test "a placeholder host is refused and shown, until it is filled", ctx do
      view = open_request(ctx, "GET", "https://<host>/parts")

      assert {false, html} = send_replay(view)
      assert html =~ "Fill in"

      change(view, %{"_target" => ["url"], "url" => "https://real.example.test/parts"})
      assert {true, _html} = send_replay(view)
    end

    test "a {param} left in the path is refused", ctx do
      view = open_request(ctx, "GET", "https://copy.example.test/parts/{id}")

      assert replay_assigns(view).url =~ "{id}"
      assert {false, html} = send_replay(view)
      assert html =~ "Fill in"
    end

    test "a member who may not replay gets nothing", ctx do
      viewer = MaskingFixtures.member(ctx.tenant, "log_viewer")

      view = open_request(%{ctx | user: viewer}, "GET", "https://copy.example.test/a")

      assert replay_assigns(view).load_error
      assert replay_assigns(view).url == ""
    end
  end
end
