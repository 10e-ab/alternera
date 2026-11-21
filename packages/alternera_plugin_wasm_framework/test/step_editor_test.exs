defmodule AlterneraProxy.PluginWasmFramework.StepEditorTest do
  # The shared language step editor, without a LiveView around it: what it
  # shows (`render_component/2`, or `update/3` and `render/2` on a bare
  # socket for a language other than the test plugin's), and what it
  # stores and reports (`handle_event/4` on a bare socket, the report read
  # back as the `send_update` message it sends to this process).
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias AlterneraProxy.PluginWasmFramework.MemoryLimit
  alias AlterneraProxy.PluginWasmFramework.StepEditor
  alias AlterneraProxy.PluginWasmFramework.TestLanguage

  defmodule Endpoint do
    @moduledoc false
    # What `static_path/2` asks of an endpoint, and nothing else.
    def static_path(path), do: path
  end

  @endpoint Endpoint
  @prefix "p"

  defp render_with(settings, extra \\ []) do
    render_component(
      TestLanguage.Editor,
      [id: "language", prefix: @prefix, node_key: "n1", settings: settings] ++ extra
    )
  end

  # The editor as `update/3` leaves it for `lang`, rendered.
  defp render_lang(lang, settings) do
    {:ok, socket} =
      StepEditor.update(
        lang,
        %{id: "language", prefix: @prefix, node_key: "n1", settings: settings},
        %Phoenix.LiveView.Socket{endpoint: Endpoint}
      )

    socket.assigns
    |> Map.put(:myself, %Phoenix.LiveComponent.CID{cid: 1})
    |> then(&StepEditor.render(lang, &1))
    |> rendered_to_string()
  end

  defp socket(settings, extra \\ %{}) do
    %Phoenix.LiveView.Socket{
      endpoint: Endpoint,
      assigns:
        Map.merge(
          %{
            __changed__: %{},
            prefix: @prefix,
            settings: settings,
            errors: [],
            read_only: false,
            check: nil,
            checked_settings: nil,
            compile: nil,
            compiled_for: nil,
            notify: %Phoenix.LiveComponent.CID{cid: 1},
            node_key: "n1"
          },
          extra
        )
    }
  end

  defp event(settings, event, params, extra \\ %{}) do
    StepEditor.handle_event(TestLanguage.language(), event, params, socket(settings, extra))
  end

  # The settings the editor reported, nil when it reported none.
  defp reported do
    receive do
      {:phoenix, :send_update, {_cid, %{step_settings_changed: {"n1", settings}}}} -> settings
    after
      0 -> nil
    end
  end

  @request %{"direction" => "request", "source" => "body request"}

  describe "render" do
    test "the default view: Full body, Flat at the node's ceiling, the language" do
      html = render_with(@request)

      assert html =~ ~s(data-step-editor="language")
      assert html =~ ~s(id="p-help-section")
      assert html =~ "on the request."
      assert html =~ ~s(id="p-code-toggle")
      assert html =~ ~s(id="p-reads-body-true" role="radio" aria-checked="true")
      assert html =~ ~s(id="p-reads-body-false" role="radio" aria-checked="false")
      assert html =~ "Holds the body:"
      assert html =~ ~s(id="p-memory-mode-flat" role="radio" aria-checked="true")
      assert html =~ ~s(id="p-memory-mib")
      refute html =~ ~s(id="p-memory-factor")
      assert html =~ "At most #{MemoryLimit.ceiling_mib()} MiB per call on this node."
      assert html =~ ~s(<span class="font-mono">Test language</span>)
      assert html =~ "Source (at most 64 KiB)"
      assert html =~ ~s(phx-hook="LuaEditor")
      assert html =~ ~s(data-language="plain")
      assert html =~ ~s(data-editor-src="/assets/js/lua_editor.js")
      assert html =~ ~s(data-diagnostics="[]")
      refute html =~ "data-error-line"
      refute html =~ "data-fields"
    end

    test "Head only disables Body × and says why" do
      html = render_with(Map.put(@request, "reads_body", false))

      assert html =~ ~s(id="p-reads-body-false" role="radio" aria-checked="true")
      assert html =~ "Head only:"
      assert [button] = Regex.run(~r/<button[^>]*id="p-memory-mode-body"[^>]*>/, html)
      assert button =~ "disabled"
      assert button =~ ~s(title="Body × needs the step to hold its body")
    end

    test "Body × shows its multiple and the floor and ceiling" do
      html =
        render_with(Map.put(@request, "memory_limit", %{"mode" => "body", "factor" => 6}))

      assert html =~ ~s(id="p-memory-mode-body" role="radio" aria-checked="true")
      assert html =~ ~s(id="p-memory-factor")
      refute html =~ ~s(id="p-memory-mib")

      assert html =~
               "6 × the body this step holds, at least #{MemoryLimit.floor_mib()} MiB and at most #{MemoryLimit.ceiling_mib()} MiB per call on this node."
    end

    test "a refused memory limit is shown under its control, not under the source" do
      html =
        render_with(Map.put(@request, "memory_limit", %{"mode" => "flat", "mib" => "lots"}))

      assert [list] = Regex.run(~r/<ul[^>]*id="p-memory-error".*?<\/ul>/s, html)
      assert list =~ "Memory limit: a Flat limit is a whole number of MiB"
      refute html =~ ~s(id="p-check")
    end

    test "the Format button and its worker only with a format_worker" do
      html = render_with(@request)
      assert html =~ ~s(id="p-source-format")
      assert html =~ ~s(title="Format the Test language source")
      assert html =~ ~s(data-format-worker-src="/assets/js/js_format_worker.js")

      html = render_lang(%{TestLanguage.language() | format_worker: nil, help: nil}, @request)
      refute html =~ ~s(id="p-source-format")
      refute html =~ "data-format-worker-src"
      refute html =~ ~s(id="p-help-section")
    end

    test "no Format button while read-only" do
      refute render_with(@request, read_only: true) =~ ~s(id="p-source-format")
    end

    test "data-language is the language's editor mode" do
      html = render_lang(%{TestLanguage.language() | editor_mode: "javascript"}, @request)
      assert html =~ ~s(data-language="javascript")
    end

    test "the save's errors mark their lines in data-diagnostics" do
      html =
        render_with(@request,
          errors: [
            "Test language does not compile: line 3: Unexpected token",
            "Test language does not compile: line 7: missing )",
            "Test language: something else"
          ]
        )

      assert [_all, json] = Regex.run(~r/data-diagnostics="([^"]*)"/, html)

      assert Jason.decode!(String.replace(json, "&quot;", "\"")) == [
               %{"line" => 3, "message" => "Unexpected token"},
               %{"line" => 7, "message" => "missing )"}
             ]
    end

    test "a refused To row is said in the section's words" do
      html =
        render_with(
          Map.put(@request, "targets", [
            %{"output" => "body", "to" => %{"in" => "request_body"}},
            %{"output" => "body", "to" => %{"in" => "vars", "name" => "x"}}
          ])
        )

      assert html =~ ~s(id="p-to-errors")
      assert html =~ "one Result row"
    end
  end

  describe "events" do
    test "Head only drops Body × in the same change" do
      settings = Map.put(@request, "memory_limit", %{"mode" => "body", "factor" => 8})

      assert {:noreply, socket} =
               event(settings, "set_reads_body", %{"reads_body" => "false"})

      assert socket.assigns.settings == Map.put(@request, "reads_body", false)
      assert reported() == Map.put(@request, "reads_body", false)
    end

    test "Full body drops the key" do
      {:noreply, socket} =
        event(Map.put(@request, "reads_body", false), "set_reads_body", %{"reads_body" => "true"})

      assert socket.assigns.settings == @request
    end

    test "Body × starts at the default multiple and Flat goes back to the default" do
      {:noreply, socket} = event(@request, "set_memory_mode", %{"mode" => "body"})

      assert socket.assigns.settings["memory_limit"] ==
               %{"mode" => "body", "factor" => MemoryLimit.default_factor()}

      {:noreply, socket} =
        event(socket.assigns.settings, "set_memory_mode", %{"mode" => "flat"})

      assert socket.assigns.settings == @request
    end

    test "Body × is refused while Head only" do
      settings = Map.put(@request, "reads_body", false)
      {:noreply, socket} = event(settings, "set_memory_mode", %{"mode" => "body"})
      assert socket.assigns.settings == settings
      assert reported() == nil
    end

    test "a typed memory value is stored as typed, and Flat 4 drops the key" do
      name = "#{@prefix}-memory-mib"
      params = &%{"_target" => [name], name => &1}

      {:noreply, socket} = event(@request, "memory_value", params.("64"))
      assert socket.assigns.settings["memory_limit"] == %{"mode" => "flat", "mib" => 64}

      {:noreply, socket} = event(@request, "memory_value", params.("6x"))
      assert socket.assigns.settings["memory_limit"] == %{"mode" => "flat", "mib" => "6x"}
      assert [message] = socket.assigns.check
      assert message =~ "Memory limit: a Flat limit is a whole number of MiB"

      {:noreply, socket} =
        event(
          Map.put(@request, "memory_limit", %{"mode" => "flat", "mib" => 64}),
          "memory_value",
          params.("4")
        )

      assert socket.assigns.settings == @request

      factor = "#{@prefix}-memory-factor"

      {:noreply, socket} =
        event(
          Map.put(@request, "memory_limit", %{"mode" => "body", "factor" => 8}),
          "memory_value",
          %{"_target" => [factor], factor => "12"}
        )

      assert socket.assigns.settings["memory_limit"] == %{"mode" => "body", "factor" => 12}
    end

    test "only the framework's keys go back, and nothing when nothing changed" do
      settings = Map.merge(@request, %{"direction" => "answer", "stray" => 1})
      {:noreply, _socket} = event(settings, "set_reads_body", %{"reads_body" => "false"})

      assert reported() ==
               %{"direction" => "answer", "source" => "body request", "reads_body" => false}

      {:noreply, _socket} = event(@request, "set_reads_body", %{"reads_body" => "true"})
      assert reported() == nil
    end

    test "Don't write it and Write it" do
      {:noreply, socket} = event(@request, "remove_target", %{"row" => "0"})
      assert socket.assigns.settings["targets"] == []

      {:noreply, socket} = event(socket.assigns.settings, "add_result", %{})
      assert socket.assigns.settings == @request
    end

    test "a read-only editor refuses every event" do
      for {name, params} <- [
            {"set_reads_body", %{"reads_body" => "false"}},
            {"set_memory_mode", %{"mode" => "body"}},
            {"add_named", %{}}
          ] do
        {:noreply, socket} = event(@request, name, params, %{read_only: true})
        assert socket.assigns.settings == @request
      end

      assert reported() == nil
    end

    test "the guest's compile check marks its line and stands under the source" do
      lang = TestLanguage.language()
      source = "return x\n!bad"
      settings = Map.put(@request, "source", source)
      outcome = AlterneraProxy.PluginWasmFramework.Language.check(lang, source)
      assert {:error, [_message]} = outcome

      {:noreply, socket} =
        StepEditor.handle_async(lang, :check_source, {:ok, {source, outcome}}, socket(settings))

      html =
        socket.assigns
        |> Map.merge(%{id: "language", myself: %Phoenix.LiveComponent.CID{cid: 1}})
        |> Map.merge(%{editor_src: "/e.js", format_worker_src: nil, json_paths: %{}})
        |> Map.merge(%{name_hints: %{}, step_id: nil})
        |> then(&StepEditor.render(lang, &1))
        |> rendered_to_string()

      assert [_all, json] = Regex.run(~r/data-diagnostics="([^"]*)"/, html)
      assert [%{"line" => 2}] = Jason.decode!(String.replace(json, "&quot;", "\""))
      assert html =~ ~s(id="p-check")
    end

    test "a compile check that crashed says so" do
      {:noreply, socket} =
        StepEditor.handle_async(
          TestLanguage.language(),
          :check_source,
          {:exit, :killed},
          socket(@request)
        )

      assert socket.assigns.compile == ["The source could not be checked."]
    end

    test "a compile result for a source no longer current is dropped" do
      lang = TestLanguage.language()
      socket = socket(@request)

      {:noreply, socket} =
        StepEditor.handle_async(
          lang,
          :check_source,
          {:ok, {"old", {:error, ["line 1: x"]}}},
          socket
        )

      assert socket.assigns.compile == nil

      {:noreply, socket} =
        StepEditor.handle_async(
          lang,
          :check_source,
          {:ok, {"body request", {:error, ["line 2: !bad"]}}},
          socket
        )

      assert socket.assigns.compile == ["Test language does not compile: line 2: !bad"]
    end
  end
end
