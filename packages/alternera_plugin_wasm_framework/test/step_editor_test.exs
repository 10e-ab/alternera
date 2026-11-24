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
  alias AlterneraProxy.PluginWasmFramework.TestModuleLanguage
  alias AlterneraProxy.PluginWasmFramework.Uses
  alias AlterneraProxy.Plugin.Provisional.Files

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
      # The find box over the source (the proxy's EditorFind hook).
      assert html =~ ~s(data-find="true")
      assert html =~ ~s(id="p-source-find")
      assert html =~ ~s(data-target-id="p-source")
      assert html =~ ~s(placeholder="Find in script")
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

  describe "a module uploaded into the step" do
    @tenant "t1"
    @uses %{
      "stores" => %{"sessions" => ["get", "put"]},
      "pipelines" => ["enrich"],
      "variables" => ["region"],
      "secrets" => ["api_key"]
    }

    defp plugin_id, do: TestModuleLanguage.__plugin__().id

    # A file the tenant stores, declaring `uses`: its hex digest.
    defp stored(uses \\ @uses) do
      {:ok, %{digest: hex}} =
        Files.put(@tenant, plugin_id(), "module bytes #{inspect(uses)}", %{"uses" => uses},
          uploaded_by: "u1"
        )

      hex
    end

    defp module_settings(hex, extra \\ %{}) do
      Map.merge(
        %{
          "direction" => "request",
          "source" => "",
          "module" => %{"digest" => "sha256:" <> hex, "name" => "transform.wasm"}
        },
        extra
      )
    end

    defp render_module(settings, extra \\ []) do
      render_component(
        TestModuleLanguage.Editor,
        [
          id: "language",
          prefix: @prefix,
          node_key: "n1",
          settings: settings,
          tenant_id: @tenant,
          current_user_id: "u1",
          store_names: ["real_sessions", "other"],
          pipelines: [%{id: "p1", name: "Enrich orders", private?: false}]
        ] ++ extra
      )
    end

    defp module_event(settings, event, params, extra \\ %{}) do
      StepEditor.handle_event(
        TestModuleLanguage.language(),
        event,
        params,
        socket(settings, Map.merge(%{tenant_id: @tenant, module_meta: %{}}, extra))
      )
    end

    test "a step-module language offers the drop zone; any other none" do
      html = render_module(%{"direction" => "request", "source" => ""})

      assert html =~ ~s(id="p-module-drop")
      assert html =~ "Drop a compiled .wasm module here, or pick one."
      assert html =~ ~s(id="p-module-pick")
      assert html =~ ~s(form="p-module-upload-form")
      assert html =~ ~s(id="p-module-upload-form")
      assert html =~ ~s(accept=".wasm")
      assert html =~ "At most 1 MB."
      assert html =~ "Configuration text (at most 64 KiB)"
      # Before a save, no "needs a module" under the drop zone.
      refute html =~ ~s(id="p-module-messages")
      refute html =~ ~s(id="p-module-card")

      html = render_with(@request)
      refute html =~ ~s(id="p-module")
      refute html =~ "p-module-upload-form"
      assert html =~ "Source (at most 64 KiB)"
    end

    test "read-only: no upload and no Replace, the pickers disabled" do
      hex = stored()
      html = render_module(module_settings(hex), read_only: true)

      refute html =~ ~s(id="p-module-replace")
      refute html =~ "p-module-upload-form"
      assert [select] = Regex.run(~r/<select[^>]*id="p-bind-stores-sessions"[^>]*>/, html)
      assert select =~ "disabled"
    end

    test "the module's card: name, size, short digest, who uploaded it, Replace" do
      hex = stored()
      html = render_module(module_settings(hex))

      assert html =~ ~s(id="p-module-card")
      assert html =~ "transform.wasm"
      assert html =~ ~s(id="p-module-size")
      assert html =~ "sha256:" <> String.slice(hex, 0, 8) <> "…"
      assert html =~ ~s(data-copy-text="sha256:#{hex}")
      assert html =~ "Uploaded by u1"
      assert html =~ ~s(id="p-module-replace")
      refute html =~ ~s(id="p-module-drop")
      refute html =~ ~s(id="p-module-missing")
    end

    test "a module the tenant does not store says so" do
      html = render_module(module_settings(String.duplicate("a", 64)))

      assert html =~ ~s(id="p-module-missing")
      assert html =~ "This module is not stored for this tenant; upload it again."
      assert html =~ ~s(id="p-bindings-unknown")
    end

    test "one binding row per declared parameter, each with its picker" do
      AlterneraProxy.Plugin.Test.Host.put_tenant_vars(%{
        "region" => "eu",
        "secret.api_key" => "k"
      })

      hex = stored()

      html =
        render_module(
          module_settings(hex, %{"bindings" => %{"stores" => %{"sessions" => "real_sessions"}}})
        )

      assert html =~ "Store sessions"
      assert html =~ "(get, put)"
      assert html =~ "Pipeline enrich"
      assert html =~ "Variable region"
      assert html =~ "Secret api_key"
      assert html =~ ~r/<option value="real_sessions" selected/
      assert html =~ ~s(<option value="Enrich orders">)
      assert html =~ ~s(<option value="region">)
      assert html =~ ~s(<option value="api_key">)
    end

    test "a module declaring nothing can only log" do
      hex = stored(%{})
      html = render_module(module_settings(hex))
      assert html =~ "The module declares no stores, pipelines, variables or secrets; it can only log."
    end

    test "a save's refusal for a parameter stands under its row" do
      hex = stored()

      html =
        render_module(module_settings(hex),
          errors: [
            "Test module: Store parameter sessions is not bound to a store",
            "Test module: Pipeline parameter gone is bound but the module does not declare it"
          ]
        )

      assert [row] =
               Regex.run(~r/<div[^>]*id="p-bind-row-stores-sessions".*?<\/div>\s*<p.*?<\/p>/s, html)

      assert row =~ "Store parameter sessions is not bound to a store"
      assert html =~ ~s(id="p-bindings-errors")
      assert html =~ "Pipeline parameter gone is bound but the module does not declare it"
    end

    test "a pick writes bindings, a blank one drops the name and an empty kind" do
      settings = module_settings(String.duplicate("b", 64))
      name = "#{@prefix}-bind-stores-sessions"

      {:noreply, socket} =
        module_event(settings, "bind", %{"_target" => [name], name => "real_sessions"})

      assert socket.assigns.settings["bindings"] == %{"stores" => %{"sessions" => "real_sessions"}}
      assert reported()["bindings"] == %{"stores" => %{"sessions" => "real_sessions"}}

      {:noreply, socket} =
        module_event(socket.assigns.settings, "bind", %{"_target" => [name], name => ""})

      refute Map.has_key?(socket.assigns.settings, "bindings")
    end

    test "an accepted upload pins the module and keeps only the bindings still declared" do
      settings =
        module_settings(String.duplicate("c", 64), %{
          "bindings" => %{
            "stores" => %{"sessions" => "real_sessions", "gone" => "x"},
            "secrets" => %{"old" => "y"}
          }
        })

      {:ok, uses} = Uses.parse([Jason.encode!(%{"stores" => %{"sessions" => ["get"]}})])
      hex = String.duplicate("d", 64)
      accepted = %{digest: hex, name: "new.wasm", size: 10, uses: uses, new?: true}
      info = {:ok, %{digest: hex, size: 10, meta: %{}, uploaded_by: "u1", inserted_at: nil}}

      {:noreply, socket} =
        StepEditor.handle_async(
          TestModuleLanguage.language(),
          :accept_module,
          {:ok, {{:ok, accepted}, info}},
          socket(settings, %{tenant_id: @tenant, module_meta: %{}, module_checking: "new.wasm"})
        )

      expected = %{
        "direction" => "request",
        "source" => "",
        "module" => %{"digest" => "sha256:" <> hex, "name" => "new.wasm"},
        "bindings" => %{"stores" => %{"sessions" => "real_sessions"}}
      }

      assert socket.assigns.settings == expected
      assert reported() == expected
      assert socket.assigns.module_checking == nil
      assert %{info: {:ok, _info}, uses: ^uses} = socket.assigns.module_meta[hex]
    end

    test "a refused upload is said in its own words and changes nothing" do
      settings = %{"direction" => "request", "source" => ""}
      sentence = "The module has a start function, which would run before any time limit applies."

      {:noreply, socket} =
        StepEditor.handle_async(
          TestModuleLanguage.language(),
          :accept_module,
          {:ok, {{:error, sentence}, nil}},
          socket(settings, %{tenant_id: @tenant, module_meta: %{}, module_checking: "x.wasm"})
        )

      assert socket.assigns.module_error == sentence
      assert socket.assigns.settings == settings
      assert reported() == nil
    end

    test "Use a stored module: beside Pick a module and beside Replace, never read-only" do
      html = render_module(%{"direction" => "request", "source" => ""})
      assert [drop] = Regex.run(~r/<div[^>]*id="p-module-drop".*?<\/div>\s*<\/div>/s, html)
      assert drop =~ ~s(id="p-stored-modules-toggle")
      assert drop =~ "Use a stored module"
      refute html =~ ~s(id="p-stored-modules")

      hex = stored()
      html = render_module(module_settings(hex))
      assert html =~ ~s(id="p-module-replace")
      assert html =~ ~s(id="p-stored-modules-toggle")

      html = render_module(module_settings(hex), read_only: true)
      refute html =~ "p-stored-modules"

      html =
        render_module(%{"direction" => "request", "source" => ""},
          read_only: true,
          stored_modules: {:ok, []}
        )

      refute html =~ "p-stored-modules"
    end

    test "the toggle lists the tenant's stored modules as their cards show them" do
      {:ok, %{digest: old}} =
        Files.put(@tenant, plugin_id(), "old bytes", %{"uses" => %{}, "name" => "old.wasm"},
          uploaded_by: "u1"
        )

      {:ok, %{digest: new}} =
        Files.put(@tenant, plugin_id(), "new bytes!", %{"uses" => @uses, "name" => "new.wasm"})

      {:ok, %{digest: unnamed}} = Files.put(@tenant, plugin_id(), "no meta", %{})

      settings = module_settings(old)

      {:noreply, socket} = module_event(settings, "stored_modules_toggle", %{})
      assert {:ok, rows} = socket.assigns.stored_modules
      assert Enum.map(rows, & &1.hex) |> Enum.sort() == Enum.sort([old, new, unnamed])

      html = render_module(settings, stored_modules: socket.assigns.stored_modules)
      assert html =~ ~s(id="p-stored-modules")

      row = fn hex ->
        [row] =
          Regex.run(~r/<li[^>]*id="p-stored-module-#{String.slice(hex, 0, 12)}".*?<\/li>/s, html)

        row
      end

      new_row = row.(new)
      assert new_row =~ "new.wasm"
      assert new_row =~ "10 bytes"
      assert new_row =~ "sha256:" <> String.slice(new, 0, 8) <> "…"
      assert new_row =~ ~s(data-copy-text="sha256:#{new}")
      assert new_row =~ "Store sessions (get, put)"
      assert new_row =~ "Pipeline enrich"
      assert new_row =~ "Not used by any pipeline"
      assert new_row =~ ~s(id="p-stored-module-#{String.slice(new, 0, 12)}-pick")

      old_row = row.(old)
      assert old_row =~ "old.wasm"
      assert old_row =~ "Uploaded by u1"
      assert old_row =~ "it can only log"
      assert old_row =~ "Current"
      refute old_row =~ "-pick"

      assert row.(unnamed) =~ "unnamed module"

      {:noreply, socket} = module_event(settings, "stored_modules_toggle", %{}, socket.assigns)
      assert socket.assigns.stored_modules == nil
    end

    test "with nothing stored the list says so" do
      {:noreply, socket} =
        module_event(%{"direction" => "request", "source" => ""}, "stored_modules_toggle", %{})

      assert socket.assigns.stored_modules == {:ok, []}

      html =
        render_module(%{"direction" => "request", "source" => ""},
          stored_modules: socket.assigns.stored_modules
        )

      assert html =~ "No modules are stored for this tenant yet."
    end

    test "picking a stored module pins it as an upload does and closes the list" do
      {:ok, %{digest: hex}} =
        Files.put(
          @tenant,
          plugin_id(),
          "picked bytes",
          %{"uses" => %{"stores" => %{"sessions" => ["get"]}}, "name" => "picked.wasm"},
          uploaded_by: "u1"
        )

      settings =
        module_settings(String.duplicate("c", 64), %{
          "bindings" => %{
            "stores" => %{"sessions" => "real_sessions", "gone" => "x"},
            "secrets" => %{"old" => "y"}
          }
        })

      {:noreply, socket} = module_event(settings, "stored_modules_toggle", %{})

      {:noreply, socket} =
        StepEditor.handle_event(
          TestModuleLanguage.language(),
          "stored_module_pick",
          %{"digest" => hex},
          socket
        )

      expected = %{
        "direction" => "request",
        "source" => "",
        "module" => %{"digest" => "sha256:" <> hex, "name" => "picked.wasm"},
        "bindings" => %{"stores" => %{"sessions" => "real_sessions"}}
      }

      assert socket.assigns.settings == expected
      assert reported() == expected
      assert socket.assigns.stored_modules == nil
      assert %{info: {:ok, %{size: 12}}, uses: %Uses{}} = socket.assigns.module_meta[hex]

      html = render_module(expected, module_meta: socket.assigns.module_meta)
      assert html =~ ~s(id="p-module-card")
      assert html =~ "picked.wasm"
      assert html =~ "12 bytes"
    end

    test "the pinned module and a digest not in the open list are not picked" do
      hex = stored()
      settings = module_settings(hex)

      {:noreply, socket} = module_event(settings, "stored_modules_toggle", %{})

      for digest <- [hex, String.duplicate("e", 64)] do
        {:noreply, after_pick} =
          StepEditor.handle_event(
            TestModuleLanguage.language(),
            "stored_module_pick",
            %{"digest" => digest},
            socket
          )

        assert after_pick.assigns.settings == settings
        assert reported() == nil
      end

      # Nor with the list closed.
      {:noreply, _socket} =
        module_event(settings, "stored_module_pick", %{"digest" => String.duplicate("e", 64)})

      assert reported() == nil
    end

    test "kept_bindings/2 drops undeclared names and empty kinds" do
      {:ok, uses} = Uses.parse([Jason.encode!(%{"pipelines" => ["enrich"]})])

      assert StepEditor.kept_bindings(
               %{"pipelines" => %{"enrich" => "a", "x" => "b"}, "stores" => %{"s" => "c"}},
               uses
             ) == %{"pipelines" => %{"enrich" => "a"}}

      assert StepEditor.kept_bindings(nil, uses) == %{}
    end
  end
end
