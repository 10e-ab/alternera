defmodule AlterneraProxy.Pipelines.PluginAnalysisCallbacksTest do
  @moduledoc """
  A plugin from another project says which parts of the exchange its step
  writes (`writes/2`) and whether it makes the response
  (`produces_response?/1`), both `Plugin.Provisional.Analysis` callbacks,
  and the proxy's secret parts (`Pipelines.SecretParts`) and response check
  (`Pipelines.StepAnalysis`) take its answer.

  async: false: switches the global `:plugins` key.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.SecretParts
  alias AlterneraProxy.Pipelines.StepAnalysis
  alias AlterneraProxy.Plugin.Provisional.Analysis

  defmodule Writes do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "writes_its_rows",
      name: "Writes its rows",
      description: "Writes where its To rows say."

    @behaviour AlterneraProxy.Plugin.Provisional.Analysis

    def init(settings), do: {:ok, settings}
    def describe(_settings), do: "writes"
    def editor, do: __MODULE__

    @impl Analysis
    def writes(settings, _direction), do: Analysis.target_parts(settings)

    @impl Analysis
    def secret_references?(settings), do: Map.get(settings, "secret") == true

    @impl Analysis
    def produces_response?(settings), do: Analysis.rows_write_response?(settings)
  end

  defmodule Malformed do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "writes_nonsense",
      name: "Writes nonsense",
      description: "Answers writes/2 out of shape."

    def init(settings), do: {:ok, settings}
    def describe(_settings), do: "nonsense"
    def editor, do: __MODULE__
    def writes(_settings, _direction), do: [:url, :everything]
  end

  @none %{plain: [], secret: []}
  @secret %{plain: [], secret: ["TOKEN"]}
  @rows %{
    "targets" => [
      %{"to" => %{"in" => "request_headers", "name" => "x"}},
      %{"to" => %{"in" => "vars", "name" => "v"}}
    ]
  }

  setup do
    previous = Application.get_env(:alternera_proxy, :plugins)
    Application.put_env(:alternera_proxy, :plugins, [Writes, Malformed])
    Logger.put_module_level(StepAnalysis, :warning)

    on_exit(fn ->
      Logger.delete_module_level(StepAnalysis)

      if previous,
        do: Application.put_env(:alternera_proxy, :plugins, previous),
        else: Application.delete_env(:alternera_proxy, :plugins)
    end)
  end

  describe "writes/2" do
    test "names the parts the step writes, and only those" do
      assert SecretParts.of("writes_its_rows", @rows, "request", @none) == %{
               secret: [],
               writes: [:request_headers, :variables]
             }
    end

    test "every part it names may hold a secret once its settings reference one" do
      assert SecretParts.of("writes_its_rows", @rows, "request", @secret).secret ==
               [:request_headers, :variables]

      # The plugin's own secret_references?/1, for a secret no template shows.
      assert SecretParts.of("writes_its_rows", Map.put(@rows, "secret", true), "request", @none).secret ==
               [:request_headers, :variables]

      # Settings whose references cannot be read.
      assert SecretParts.of("writes_its_rows", @rows, "request", :unknown).secret ==
               [:request_headers, :variables]
    end

    test "an answer that names no part is logged and counts every part" do
      log =
        capture_log(fn ->
          assert SecretParts.of("writes_nonsense", %{}, "response", @none) == %{
                   secret: [:response_headers, :response_body, :variables],
                   writes: [:response_headers, :response_body, :variables]
                 }
        end)

      assert log =~ "writes_nonsense plugin answered writes/2"
    end
  end

  describe "produces_response?/1" do
    test "asks the plugin, and a plugin that does not say makes none" do
      response_rows = %{"targets" => [%{"to" => %{"in" => "response_body"}}]}

      assert StepAnalysis.produces_response?(%{
               "plugin" => "writes_its_rows",
               "settings" => response_rows
             })

      refute StepAnalysis.produces_response?(%{
               "plugin" => "writes_its_rows",
               "settings" => @rows
             })

      refute StepAnalysis.produces_response?(%{"plugin" => "writes_nonsense", "settings" => %{}})
    end

    test "the proxy's own answering steps say so, even stored without settings" do
      assert StepAnalysis.produces_response?(%{"plugin" => "respond"})
      assert StepAnalysis.produces_response?(%{"plugin" => "fail", "settings" => %{}})

      refute StepAnalysis.produces_response?(%{
               "plugin" => "script",
               "settings" => %{"target" => %{"in" => "vars", "name" => "x"}}
             })

      assert StepAnalysis.produces_response?(%{
               "plugin" => "script",
               "settings" => %{"code" => "x"}
             })
    end
  end
end
