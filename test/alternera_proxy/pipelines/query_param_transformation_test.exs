defmodule AlterneraProxy.Pipelines.QueryParamTransformationTest do
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Plugins.Transform

  # Applies each map's `request_transformations` in turn, prepared the way a
  # Rewrite step prepares them (`Transform.Head.prepare/1`).
  defp apply_request_rules(request, rules) do
    Enum.reduce(rules, request, fn rule, acc ->
      Transform.Head.apply_request(acc, Transform.Head.prepare(rule.request_transformations))
    end)
  end

  describe "query parameter transformations" do
    test "adds new query parameters" do
      pipeline = %{
        request_transformations: [
          %{
            "type" => "query",
            "add" => %{"api_key" => "secret123", "format" => "json"}
          }
        ]
      }

      request = %{
        url: "http://example.com/path?existing=value",
        query_string: "existing=value"
      }

      result = apply_request_rules(request, [pipeline])

      assert result.query_string =~ "api_key=secret123"
      assert result.query_string =~ "format=json"
      assert result.query_string =~ "existing=value"
      assert result.url =~ "api_key=secret123"
      assert result.url =~ "format=json"
    end

    test "removes query parameters" do
      pipeline = %{
        request_transformations: [
          %{
            "type" => "query",
            "remove" => ["secret", "debug"]
          }
        ]
      }

      request = %{
        url: "http://example.com/path?public=yes&secret=hidden&debug=true",
        query_string: "public=yes&secret=hidden&debug=true"
      }

      result = apply_request_rules(request, [pipeline])

      assert result.query_string == "public=yes"
      refute result.query_string =~ "secret"
      refute result.query_string =~ "debug"
      assert result.url == "http://example.com/path?public=yes"
    end

    test "modifies existing query parameters" do
      pipeline = %{
        request_transformations: [
          %{
            "type" => "query",
            "modify" => %{"page" => "2", "limit" => "50"}
          }
        ]
      }

      request = %{
        url: "http://example.com/path?page=1&limit=10&sort=name",
        query_string: "page=1&limit=10&sort=name"
      }

      result = apply_request_rules(request, [pipeline])

      assert result.query_string =~ "page=2"
      assert result.query_string =~ "limit=50"
      assert result.query_string =~ "sort=name"
      assert result.url =~ "page=2"
      assert result.url =~ "limit=50"
    end

    test "handles all query operations together" do
      pipeline = %{
        request_transformations: [
          %{
            "type" => "query",
            "add" => %{"new_param" => "new_value"},
            "modify" => %{"existing" => "updated"},
            "remove" => ["to_remove"]
          }
        ]
      }

      request = %{
        url: "http://example.com/path?existing=old&to_remove=yes&keep=this",
        query_string: "existing=old&to_remove=yes&keep=this"
      }

      result = apply_request_rules(request, [pipeline])

      assert result.query_string =~ "new_param=new_value"
      assert result.query_string =~ "existing=updated"
      assert result.query_string =~ "keep=this"
      refute result.query_string =~ "to_remove"
      refute result.query_string =~ "existing=old"
    end

    test "handles empty query string" do
      pipeline = %{
        request_transformations: [
          %{
            "type" => "query",
            "add" => %{"first" => "param"}
          }
        ]
      }

      request = %{
        url: "http://example.com/path",
        query_string: nil
      }

      result = apply_request_rules(request, [pipeline])

      assert result.query_string == "first=param"
      assert result.url == "http://example.com/path?first=param"
    end

    test "clears query string when all params are removed" do
      pipeline = %{
        request_transformations: [
          %{
            "type" => "query",
            "remove" => ["param1", "param2"]
          }
        ]
      }

      request = %{
        url: "http://example.com/path?param1=a&param2=b",
        query_string: "param1=a&param2=b"
      }

      result = apply_request_rules(request, [pipeline])

      assert result.query_string == ""
      assert result.url == "http://example.com/path"
    end

    test "handles multiple query transformation pipelines" do
      pipelines = [
        %{
          request_transformations: [
            %{
              "type" => "query",
              "add" => %{"api_key" => "key1"}
            }
          ]
        },
        %{
          request_transformations: [
            %{
              "type" => "query",
              "add" => %{"version" => "v2"},
              "modify" => %{"api_key" => "key2"}
            }
          ]
        }
      ]

      request = %{
        url: "http://example.com/path",
        query_string: nil
      }

      result = apply_request_rules(request, pipelines)

      # Second pipeline should override first pipeline's api_key
      assert result.query_string =~ "api_key=key2"
      assert result.query_string =~ "version=v2"
      refute result.query_string =~ "api_key=key1"
    end
  end
end
