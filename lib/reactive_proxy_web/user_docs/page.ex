defmodule ReactiveProxyWeb.UserDocs.Page do
  @moduledoc "One rendered page of the user guide; see `ReactiveProxyWeb.UserDocs`."

  @enforce_keys [:slug, :title, :section, :order, :summary, :html, :toc]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          slug: String.t(),
          title: String.t(),
          section: String.t(),
          order: integer(),
          summary: String.t(),
          html: String.t(),
          toc: [{2 | 3, String.t(), String.t()}]
        }
end
