defmodule AlterneraProxy.Plugins.RespondDescribeTest do
  @moduledoc """
  `Respond.describe/1`, the line under a Respond card: the status and the
  answer's content type in a word a card fits, never the body's size.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugins.Respond

  test "names the content type by its short name" do
    assert Respond.describe(%{
             "status" => 200,
             "body" => "{}",
             "content_type" => "application/json"
           }) ==
             "Answers 200, JSON"

    assert Respond.describe(%{"status" => 200, "content_type" => "application/pdf"}) ==
             "Answers 200, PDF"

    assert Respond.describe(%{"status" => 200, "content_type" => "text/xml; charset=utf-8"}) ==
             "Answers 200, XML"
  end

  test "a Content-Type header wins over content_type, and +json is JSON" do
    settings = %{
      "status" => 502,
      "content_type" => "text/plain",
      "headers" => [%{"name" => "content-type", "value" => "application/problem+json"}]
    }

    assert Respond.describe(settings) == "Answers 502, JSON"
  end

  test "a body without a type, a template or an unknown type says no more than the status" do
    assert Respond.describe(%{"status" => 200, "body" => "hello"}) == "Answers 200"

    assert Respond.describe(%{"status" => 200, "content_type" => "${error.answer.content_type}"}) ==
             "Answers 200"

    assert Respond.describe(%{"status" => 200, "content_type" => "application/vnd.ms-excel"}) ==
             "Answers 200"
  end

  test "a body read from a location still says where" do
    assert Respond.describe(%{"status" => 200, "body_from" => %{"in" => "vars", "name" => "r"}}) ==
             "Answers 200, body from the variable r"
  end
end
