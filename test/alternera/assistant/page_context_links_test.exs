defmodule Alternera.Assistant.PageContextLinksTest do
  @moduledoc """
  The `app:` links the system prompt offers the agent (spec 058, R3): the
  monitor and filtered lists of exchanges at every data-access level, since
  the agent builds them from the user's words and reads nothing; a link to
  one exchange only where it may read traffic, the only way it learns ids.
  """

  use ExUnit.Case, async: true

  alias Alternera.Assistant.PageContext

  defp prompt(data_access),
    do: PageContext.system_prompt(PageContext.new(tenant_id: "t"), data_access: data_access)

  test "at Configuration only: filtered lists and the monitor, no exchange link" do
    prompt = prompt(:config_only)

    assert prompt =~ "a filtered list of exchanges"
    assert prompt =~ "app:/monitor?monitor_tab=http"
    refute prompt =~ "exchange_id=<id>"
  end

  # Unmasked values of masked fields once read as "masking is broken".
  test "at Traffic, unmasked the prompt says masked values arrive unmasked on purpose" do
    assert prompt(:unmasked) =~ "plain text on purpose"
    refute prompt(:masked) =~ "on purpose"
  end

  test "where traffic may be read: the exchange link too" do
    for level <- [:masked, :unmasked] do
      prompt = prompt(level)
      assert prompt =~ "a filtered list of exchanges"
      assert prompt =~ "exchange_id=<id>"
    end
  end

  test "points the agent at the user guide at every level" do
    for level <- [:config_only, :masked, :unmasked] do
      assert prompt(level) =~ "read the user guide first (search_user_docs"
      assert prompt(level) =~ "[text](app:/docs/<slug>#<anchor>)"
    end
  end

  test "a migration's page names get_migration only where traffic may be read" do
    id = Ecto.UUID.generate()
    page = PageContext.new(tenant_id: "t", page: :migrations, path: "/migrations/#{id}")
    message = &inspect(PageContext.api_message(page, "How is it going?", data_access: &1))

    assert message.(:masked) =~ "get_migration (migration = #{id})"
    refute message.(:config_only) =~ "get_migration"
    assert message.(:config_only) =~ "list_migrations (id #{id})"
  end
end
