defmodule AlterneraProxy.Testing.AuthHeaderValueTest do
  @moduledoc """
  An auth profile's header prefix could never be empty: the tab and the
  fetcher both turned a blank into `Bearer`. Empty now means the bare token.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.AuthHeaderWriter

  test "a prefix is joined with one space" do
    assert AuthHeaderWriter.header_value("Bearer", "tok") == "Bearer tok"
    assert AuthHeaderWriter.header_value("Token", "tok") == "Token tok"
  end

  test "an empty prefix sends the bare token" do
    assert AuthHeaderWriter.header_value("", "tok") == "tok"
  end

  test "nil still means the default" do
    assert AuthHeaderWriter.header_value(nil, "tok") == "Bearer tok"
  end
end
