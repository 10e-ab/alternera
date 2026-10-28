defmodule AlterneraProxy.ScopedVarsPipelines do
  @moduledoc """
  The pipelines the scoped variables door tests share
  (`PipelineScopedVarsH1Test`, `PipelineScopedVarsH2Test`, spec 063 S3):
  `outer` (10, a Continue) and `inner` (100, answers itself) each write
  the variable `x` in Before, and copy `${var.x}` into a response header
  in After, `x-outer` and `x-inner`. Each header carries its own
  pipeline's value. Attributes as `PipelineFactory.insert_pipeline/1`
  takes them, without the tenant and host.
  """

  @doc "The two pipelines."
  @spec all() :: [map()]
  def all, do: [outer(), inner()]

  defp write(value),
    do: %{
      "id" => "write-x",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => ~s|return "#{value}"|,
        "target" => %{"in" => "vars", "name" => "x"}
      }
    }

  defp copy(header),
    do: %{
      "id" => "copy-x",
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{header => "${var.x}"}}]}
    }

  defp outer do
    %{
      name: "outer",
      priority: 10,
      conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => "/scoped"}],
      before: [write("from-outer")],
      implementation: [%{"id" => "next", "plugin" => "continue"}],
      after: [copy("x-outer")]
    }
  end

  defp inner do
    %{
      name: "inner",
      priority: 100,
      conditions: [%{"type" => "path", "operator" => "equals", "pattern" => "/scoped/a"}],
      before: [write("from-inner")],
      implementation: [
        %{
          "id" => "answer",
          "plugin" => "respond",
          "settings" => %{"status" => 200, "body" => "ok", "content_type" => "text/plain"}
        }
      ],
      after: [copy("x-inner")]
    }
  end
end
