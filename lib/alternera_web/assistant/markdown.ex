defmodule AlterneraWeb.Assistant.Markdown do
  @moduledoc """
  The agent's answers in the sidebar, rendered from markdown (spec 058
  follow-up): paragraphs, emphasis, lists, code, quotes, headings and
  tables, with its `app:` links live.

  The agent's text can carry whatever recorded traffic talked it into, so
  it goes through the allowlist renderer the work module's prose uses,
  `AlterneraWeb.Markdown.to_html/2`, which serialises with
  `AlterneraWeb.UserDocs.Html`, escaping every text and attribute value:

    * only the allowlisted tags survive, and none of their attributes
      (the parser's table-cell `style`, a code block's language class);
    * raw HTML, which the parser passes through verbatim, is shown as the
      text it is, never as markup;
    * a link is live only when `AppLinks.agent_link/2` accepts its `app:`
      target for the conversation's tenant, and then it is the in-app link
      LiveView navigates (`data-phx-link="redirect"`). Any other link,
      external URLs included, is shown as the markdown the agent wrote,
      its target on one line and cut at 120 characters;
    * an image is shown as its markdown, so nothing is fetched;
    * headings become bold paragraphs: the sidebar is narrow.

  A table the agent writes straight after a line of text, with no blank
  line between, is given one (`table_breaks/1`): the parser only starts a
  table after a blank line and would otherwise show its rows as text with
  `|` in them.
  """

  alias AlterneraWeb.Assistant.AppLinks

  @link_class "text-blue-700 dark:text-blue-400 underline underline-offset-2 " <>
                "hover:text-blue-900 dark:hover:text-blue-300"

  @doc "The agent's `text` as safe HTML for the conversation of `tenant_id`."
  @spec to_html(String.t() | nil, String.t() | nil) :: Phoenix.HTML.safe()
  def to_html(text, tenant_id),
    do:
      AlterneraWeb.Markdown.to_html(text,
        headings: :bold,
        link: &agent_link(&1, tenant_id)
      )

  @doc false
  @spec table_breaks(String.t()) :: String.t()
  defdelegate table_breaks(text), to: AlterneraWeb.Markdown

  defp agent_link(href, tenant_id) do
    case AppLinks.agent_link(href, tenant_id) do
      {:ok, path} ->
        {:ok,
         [
           {"href", path},
           {"data-phx-link", "redirect"},
           {"data-phx-link-state", "push"},
           {"data-assistant-link", ""},
           {"class", @link_class}
         ]}

      :error ->
        :error
    end
  end
end
