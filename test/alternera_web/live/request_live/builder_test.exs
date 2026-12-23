defmodule AlterneraWeb.RequestLive.BuilderTest do
  use ExUnit.Case, async: true

  alias AlterneraWeb.RequestLive.Builder

  describe "markdown_lines/1" do
    test "a table's rows are things asked for, its header, rule and headings are not" do
      text = """
      ## Operations

      | Call | What it does |
      |---|:--|
      | `GET /customers` | Returns the **records** |
      | PUT /customers/{id} | Writes one |

      - Batches reach Shofia
      1. Reports go back
      """

      assert Builder.markdown_lines(text) == [
               "GET /customers: Returns the records",
               "PUT /customers/{id}: Writes one",
               "Batches reach Shofia",
               "Reports go back"
             ]
    end

    test "code blocks are left out" do
      text = """
      Send the order
      ```
      | not | a table |
      ```
      """

      assert Builder.markdown_lines(text) == ["Send the order"]
    end
  end

  describe "parse_estimate/1" do
    test "reads working days, weeks and months, and hours and minutes" do
      assert Builder.parse_estimate("1 week") == {:ok, 2400}
      assert Builder.parse_estimate("2 Months") == {:ok, 19_200}
      assert Builder.parse_estimate("3 working days") == {:ok, 1440}
      assert Builder.parse_estimate("1,5 d") == {:ok, 720}
      assert Builder.parse_estimate("4 h") == {:ok, 240}
      assert Builder.parse_estimate("1 h 30") == {:ok, 90}
      assert Builder.parse_estimate("45 min") == {:ok, 45}
    end

    test "refuses what it cannot read, nothing and nought" do
      assert Builder.parse_estimate("soon") == :error
      assert Builder.parse_estimate("") == :error
      assert Builder.parse_estimate("0 days") == :error
      assert Builder.parse_estimate("2 fortnights") == :error
    end
  end
end
