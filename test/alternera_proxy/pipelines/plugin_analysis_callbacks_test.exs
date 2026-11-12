defmodule AlterneraProxy.Pipelines.PluginAnalysisCallbacksTest do
  @moduledoc """
  A plugin from another project says which parts of the exchange its step
  writes through its signature (`signature/2`, from which the call adapter
  derives `writes/2` and `secret_references?/1`) and whether it makes the
  response (`produces_response?/1`, a `Plugin.Provisional.Analysis`
  callback), and the proxy's secret parts (`Pipelines.SecretParts`) and
  response check (`Pipelines.StepAnalysis`) take its answer.

  async: false: switches the global `:plugins` key.
  """
  use ExUnit.Case, async: false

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

    alias AlterneraProxy.Plugin.Location

    def init(settings), do: {:ok, settings}
    def describe(_settings), do: "writes"
    def call(_inputs, _opts, _context), do: {:ok, []}
    def editor, do: __MODULE__

    # Each To row is a write; `"secret"` stands for a secret no template
    # shows, which the signature says itself.
    def signature(settings, derived) do
      writes =
        for %{"to" => to} <- Map.get(settings, "targets", []),
            {:ok, location} = Location.parse(to),
            do: %{location: location, at: []}

      %{
        derived
        | writes: derived.writes ++ writes,
          secret_references: derived.secret_references or Map.get(settings, "secret") == true
      }
    end

    @impl Analysis
    def produces_response?(settings), do: Analysis.rows_write_response?(settings)
  end

  defmodule Silent do
    use AlterneraProxy.Plugin,
      sdk: 1,
      id: "writes_nothing",
      name: "Writes nothing",
      description: "Says nothing of what it writes."

    def init(settings), do: {:ok, settings}
    def describe(_settings), do: "nothing"
    def call(_inputs, _opts, _context), do: {:ok, []}
    def editor, do: __MODULE__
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
    Application.put_env(:alternera_proxy, :plugins, [Writes, Silent])
    Logger.put_module_level(StepAnalysis, :warning)

    on_exit(fn ->
      Logger.delete_module_level(StepAnalysis)

      if previous,
        do: Application.put_env(:alternera_proxy, :plugins, previous),
        else: Application.delete_env(:alternera_proxy, :plugins)
    end)
  end

  describe "the signature's writes" do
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

      refute StepAnalysis.produces_response?(%{"plugin" => "writes_nothing", "settings" => %{}})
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
