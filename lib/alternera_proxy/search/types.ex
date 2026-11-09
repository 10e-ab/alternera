defmodule AlterneraProxy.Search.Types do
  @moduledoc """
  The traffic types search covers, in the Search page's tab order: for each,
  the `search_type` value that names it, its label, the resource and table
  it reads and its field catalogue (`AlterneraProxy.Search.Fields.*`).

  The first entry is the default. The Search page's target modules
  (`AlterneraProxyWeb.Search.Targets`) take these facts from here and add the
  page's own: filters, loaders, rows. The saved-search tools
  (`Mcp.SavedSearchTools`) need only these.
  """

  alias AlterneraProxy.Proxy.{
    CertificateError,
    HttpExchange,
    InboundConnection,
    OutboundConnection,
    WebSocketMessage,
    WebSocketSession
  }

  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.Search.Fields

  @typedoc "One searchable traffic type."
  @type t :: %{
          id: String.t(),
          label: String.t(),
          resource: module(),
          table: String.t(),
          catalogue: module()
        }

  @doc "Every type, in tab order."
  @spec all() :: [t()]
  # Built in the body rather than a module attribute, so the resources and
  # catalogues are runtime references and do not recompile this module.
  def all do
    [
      %{
        id: "http",
        label: "HTTP",
        resource: HttpExchange,
        table: "http_exchanges",
        catalogue: Fields.HttpExchange
      },
      %{
        id: "websocket_sessions",
        label: "WebSocket Sessions",
        resource: WebSocketSession,
        table: "websocket_sessions",
        catalogue: Fields.WebSocketSession
      },
      %{
        id: "websocket_messages",
        label: "WebSocket Messages",
        resource: WebSocketMessage,
        table: "websocket_messages",
        catalogue: Fields.WebSocketMessage
      },
      %{
        id: "inbound_connections",
        label: "Inbound Connections",
        resource: InboundConnection,
        table: "inbound_connections",
        catalogue: Fields.InboundConnection
      },
      %{
        id: "outbound_connections",
        label: "Outbound Connections",
        resource: OutboundConnection,
        table: "outbound_connections",
        catalogue: Fields.OutboundConnection
      },
      %{
        id: "ssl_errors",
        label: "SSL Errors",
        resource: CertificateError,
        table: "certificate_errors",
        catalogue: Fields.CertificateError
      },
      %{
        id: "pipeline_executions",
        label: "Pipeline Executions",
        resource: PipelineExecution,
        table: "pipeline_executions",
        catalogue: Fields.PipelineExecution
      }
    ]
  end

  @doc "The type a search without `search_type` covers."
  @spec default() :: t()
  def default, do: hd(all())

  @doc "Looks a type up by its `search_type` value."
  @spec fetch(String.t() | nil) :: {:ok, t()} | :error
  def fetch(id) when is_binary(id) do
    case Enum.find(all(), &(&1.id == id)) do
      nil -> :error
      type -> {:ok, type}
    end
  end

  def fetch(_id), do: :error

  @doc "The type `id` names; raises when none does."
  @spec fetch!(String.t()) :: t()
  def fetch!(id) do
    {:ok, type} = fetch(id)
    type
  end
end
