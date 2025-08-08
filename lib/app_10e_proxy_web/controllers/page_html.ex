defmodule App10eProxyWeb.PageHTML do
  @moduledoc """
  This module contains pages rendered by PageController.

  See the `page_html` directory for all templates available.
  """
  use App10eProxyWeb, :html

  embed_templates "page_html/*"
end
