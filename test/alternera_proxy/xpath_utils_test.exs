defmodule AlterneraProxy.XPathUtilsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.XPathUtils

  describe "normalize_namespace_wildcards/1" do
    test "rewrites root namespace wildcard" do
      assert XPathUtils.normalize_namespace_wildcards("/*:identifier") ==
               "/*[local-name()='identifier']"
    end

    test "rewrites descendant namespace wildcard" do
      assert XPathUtils.normalize_namespace_wildcards("//*:identifier") ==
               "//*[local-name()='identifier']"
    end

    test "rewrites namespace wildcard nested in a longer path" do
      assert XPathUtils.normalize_namespace_wildcards("/envelope/*:body") ==
               "/envelope/*[local-name()='body']"
    end

    test "rewrites multiple occurrences" do
      assert XPathUtils.normalize_namespace_wildcards("//*:a/*:b") ==
               "//*[local-name()='a']/*[local-name()='b']"
    end

    test "supports hyphens, dots, and digits in element names" do
      assert XPathUtils.normalize_namespace_wildcards("//*:soap-envelope") ==
               "//*[local-name()='soap-envelope']"

      assert XPathUtils.normalize_namespace_wildcards("//*:ns.Part2") ==
               "//*[local-name()='ns.Part2']"
    end

    test "leaves unrelated expressions untouched" do
      assert XPathUtils.normalize_namespace_wildcards("//foo/bar") == "//foo/bar"

      assert XPathUtils.normalize_namespace_wildcards("//*[local-name()='x']") ==
               "//*[local-name()='x']"
    end

    test "passes non-binary input through unchanged" do
      assert XPathUtils.normalize_namespace_wildcards(nil) == nil
    end
  end
end
