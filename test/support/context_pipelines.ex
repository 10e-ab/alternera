defmodule AlterneraProxy.ContextPipelines do
  @moduledoc """
  The pipelines the context door tests share (`PipelineContextH1Test`,
  `PipelineContextH2Test`, spec 063): `outer` (5, a Continue) reads
  `request_id` in its After into `x-outer-id`; `request context` (10, a
  Continue) declares it, writes it in Before from the request header
  `x-id` and reads it in its After into `x-wrapper-id`; the endpoint
  (100) answers `id=${context.request_id}` and reads it in its After into
  `x-endpoint-id`. A reader that reads nothing writes `none`. Each is the
  attributes `PipelineFactory.insert_pipeline/1` takes, without the tenant
  and host.
  """

  @continue %{"id" => "next", "plugin" => "continue"}

  @doc "The three pipelines, in the order they are saved (the owner first)."
  @spec all() :: [map()]
  def all, do: [owner(), outer(), endpoint()]

  defp prefix(pattern),
    do: [%{"type" => "path", "operator" => "starts_with", "pattern" => pattern}]

  defp read_into(id, header),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => ~s|return context.request_id or "none"|,
        "targets" => [
          %{"output" => "body", "to" => %{"in" => "response_headers", "name" => header}}
        ]
      }
    }

  defp outer do
    %{
      name: "outer",
      priority: 5,
      conditions: prefix("/ctx"),
      before: [],
      implementation: [@continue],
      after: [read_into("outer-reads", "x-outer-id")]
    }
  end

  defp owner do
    %{
      name: "request context",
      priority: 10,
      conditions: prefix("/ctx"),
      context: [%{"name" => "request_id", "type" => "text"}],
      before: [
        %{
          "id" => "request-id",
          "plugin" => "script",
          "settings" => %{
            "language" => "lua",
            "source" => ~s|return req.headers["x-id"]|,
            "targets" => [
              %{"output" => "body", "to" => %{"in" => "context", "name" => "request_id"}}
            ]
          }
        }
      ],
      implementation: [@continue],
      after: [read_into("wrapper-reads", "x-wrapper-id")]
    }
  end

  defp endpoint do
    %{
      name: "endpoint",
      priority: 100,
      conditions: [%{"type" => "path", "operator" => "equals", "pattern" => "/ctx/a"}],
      before: [],
      implementation: [
        %{
          "id" => "answer",
          "plugin" => "respond",
          "settings" => %{
            "status" => 200,
            "body" => "id=${context.request_id}",
            "content_type" => "text/plain"
          }
        }
      ],
      after: [read_into("endpoint-reads", "x-endpoint-id")]
    }
  end
end
