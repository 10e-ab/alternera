defmodule ReactiveProxy.Testing.IgnoreRuleMatcherTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Testing.IgnoreRuleMatcher

  describe "should_ignore_candidate?/2" do
    test "returns false when no ignore rules are configured" do
      test = %{ignored_diff_patterns: %{}}

      diff_result = %{
        response_diff: "some diff",
        headers_diff: %{"content-type" => %{change: "changed"}},
        status_code_changed: true,
        diff_summary: %{content_type: "json"}
      }

      refute IgnoreRuleMatcher.should_ignore_candidate?(test, diff_result)
    end

    test "returns false when test has nil ignored_diff_patterns" do
      test = %{ignored_diff_patterns: nil}

      diff_result = %{
        response_diff: "some diff",
        headers_diff: %{},
        status_code_changed: false
      }

      refute IgnoreRuleMatcher.should_ignore_candidate?(test, diff_result)
    end

    test "returns true when all changes are covered by ignore rules" do
      test = %{
        ignored_diff_patterns: %{
          "body" => %{"ignore_all" => true},
          "headers" => %{
            "ignored" => [
              %{"name" => "x-request-id", "change_types" => ["added", "removed", "changed"]}
            ]
          },
          "status_code" => %{"ignore_changes" => true}
        }
      }

      diff_result = %{
        response_diff: "some diff",
        headers_diff: %{"x-request-id" => %{change: "added"}},
        status_code_changed: true,
        diff_summary: %{content_type: "json"}
      }

      assert IgnoreRuleMatcher.should_ignore_candidate?(test, diff_result)
    end

    test "returns false when body changes exist but are not ignored" do
      test = %{
        ignored_diff_patterns: %{
          "headers" => %{},
          "status_code" => %{}
        }
      }

      # Use proper diff format with + prefix to indicate actual changes
      diff_result = %{
        response_diff: "  unchanged line\n+ added line\n  another unchanged",
        headers_diff: %{},
        status_code_changed: false,
        diff_summary: %{content_type: "text"}
      }

      refute IgnoreRuleMatcher.should_ignore_candidate?(test, diff_result)
    end
  end

  describe "body_diff_ignored?/2" do
    test "returns true when ignore_all is set" do
      rules = %{"body" => %{"ignore_all" => true}}
      diff_result = %{response_diff: "lots of changes", diff_summary: %{}}

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "returns true when response_diff is empty" do
      rules = %{"body" => %{}}
      diff_result = %{response_diff: "", diff_summary: %{}}

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "returns true when response_diff is nil" do
      rules = %{"body" => %{}}
      diff_result = %{response_diff: nil, diff_summary: %{}}

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "returns true when binary content is unchanged" do
      rules = %{"body" => %{}}
      diff_result = %{response_diff: "Binary content unchanged", diff_summary: %{}}

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "returns true when size change is below threshold" do
      rules = %{"body" => %{"ignored_size_change_threshold" => 100}}
      diff_result = %{response_diff: "small change", diff_summary: %{size_change_bytes: 50}}

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "returns false when size change exceeds threshold" do
      rules = %{"body" => %{"ignored_size_change_threshold" => 100}}

      # Use proper diff format with + prefix to indicate actual changes
      diff_result = %{
        response_diff: "  context\n+ large change added",
        diff_summary: %{size_change_bytes: 500, content_type: "text"}
      }

      refute IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "returns false when no ignore rules match for text content" do
      rules = %{"body" => %{}}

      # Use proper diff format with + prefix to indicate actual changes
      diff_result = %{
        response_diff: "  context\n+ some text diff",
        diff_summary: %{content_type: "text", size_change_bytes: 100}
      }

      refute IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end
  end

  describe "granular_body_changes_ignored?/2" do
    test "returns true when ignore_value_changes is true and only value changes exist" do
      body_rules = %{"ignore_value_changes" => true}
      diff_summary = %{fields_added: 0, fields_removed: 0, fields_changed: 5}

      assert IgnoreRuleMatcher.granular_body_changes_ignored?(body_rules, diff_summary)
    end

    test "returns false when ignore_value_changes is true but structural changes also exist" do
      body_rules = %{"ignore_value_changes" => true}
      diff_summary = %{fields_added: 2, fields_removed: 0, fields_changed: 5}

      refute IgnoreRuleMatcher.granular_body_changes_ignored?(body_rules, diff_summary)
    end

    test "returns true when ignore_structural_changes is true and only structural changes exist" do
      body_rules = %{"ignore_structural_changes" => true}
      diff_summary = %{fields_added: 3, fields_removed: 2, fields_changed: 0}

      assert IgnoreRuleMatcher.granular_body_changes_ignored?(body_rules, diff_summary)
    end

    test "returns false when ignore_structural_changes is true but value changes also exist" do
      body_rules = %{"ignore_structural_changes" => true}
      diff_summary = %{fields_added: 3, fields_removed: 2, fields_changed: 5}

      refute IgnoreRuleMatcher.granular_body_changes_ignored?(body_rules, diff_summary)
    end

    test "returns true when both ignore_value_changes and ignore_structural_changes are true" do
      body_rules = %{"ignore_value_changes" => true, "ignore_structural_changes" => true}
      diff_summary = %{fields_added: 3, fields_removed: 2, fields_changed: 5}

      assert IgnoreRuleMatcher.granular_body_changes_ignored?(body_rules, diff_summary)
    end

    test "returns false when no granular options are enabled" do
      body_rules = %{}
      diff_summary = %{fields_added: 0, fields_removed: 0, fields_changed: 5}

      refute IgnoreRuleMatcher.granular_body_changes_ignored?(body_rules, diff_summary)
    end

    test "returns false when ignore_value_changes is true but no value changes exist" do
      body_rules = %{"ignore_value_changes" => true}
      diff_summary = %{fields_added: 3, fields_removed: 0, fields_changed: 0}

      # Not ignored because structural changes exist but only value_changes is set to ignore
      refute IgnoreRuleMatcher.granular_body_changes_ignored?(body_rules, diff_summary)
    end

    test "returns false when ignore_structural_changes is true but no structural changes exist" do
      body_rules = %{"ignore_structural_changes" => true}
      diff_summary = %{fields_added: 0, fields_removed: 0, fields_changed: 5}

      # Not ignored because value changes exist but only structural_changes is set to ignore
      refute IgnoreRuleMatcher.granular_body_changes_ignored?(body_rules, diff_summary)
    end

    test "returns true when ignore_array_length_changes covers all changes" do
      body_rules = %{"ignore_array_length_changes" => true}

      diff_summary = %{
        fields_added: 0,
        fields_removed: 0,
        fields_changed: 0,
        array_items_added: 5,
        array_items_removed: 2
      }

      assert IgnoreRuleMatcher.granular_body_changes_ignored?(body_rules, diff_summary)
    end

    test "returns false when ignore_array_length_changes is true but value changes also exist" do
      body_rules = %{"ignore_array_length_changes" => true}

      diff_summary = %{
        fields_added: 0,
        fields_removed: 0,
        fields_changed: 3,
        array_items_added: 5,
        array_items_removed: 0
      }

      refute IgnoreRuleMatcher.granular_body_changes_ignored?(body_rules, diff_summary)
    end

    test "returns true when combining ignore_array_length_changes and ignore_value_changes" do
      body_rules = %{"ignore_array_length_changes" => true, "ignore_value_changes" => true}

      diff_summary = %{
        fields_added: 0,
        fields_removed: 0,
        fields_changed: 3,
        array_items_added: 5,
        array_items_removed: 2
      }

      assert IgnoreRuleMatcher.granular_body_changes_ignored?(body_rules, diff_summary)
    end

    test "returns true when all three granular options cover mixed changes" do
      body_rules = %{
        "ignore_value_changes" => true,
        "ignore_structural_changes" => true,
        "ignore_array_length_changes" => true
      }

      diff_summary = %{
        fields_added: 2,
        fields_removed: 1,
        fields_changed: 3,
        array_items_added: 5,
        array_items_removed: 2
      }

      assert IgnoreRuleMatcher.granular_body_changes_ignored?(body_rules, diff_summary)
    end
  end

  describe "body_diff_ignored?/2 with granular options" do
    test "returns true when ignore_value_changes covers all body changes" do
      rules = %{"body" => %{"ignore_value_changes" => true}}

      diff_result = %{
        response_diff: "some value changes",
        diff_summary: %{
          content_type: "json",
          fields_added: 0,
          fields_removed: 0,
          fields_changed: 3
        }
      }

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "returns true when ignore_structural_changes covers all body changes" do
      rules = %{"body" => %{"ignore_structural_changes" => true}}

      diff_result = %{
        response_diff: "some structural changes",
        diff_summary: %{
          content_type: "json",
          fields_added: 2,
          fields_removed: 1,
          fields_changed: 0
        }
      }

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "returns false when granular option does not cover all changes" do
      rules = %{"body" => %{"ignore_value_changes" => true}}

      # Use proper diff format with + prefix to indicate actual changes
      diff_result = %{
        response_diff: "  context\n+ mixed changes added",
        diff_summary: %{
          content_type: "json",
          fields_added: 1,
          fields_removed: 0,
          fields_changed: 3
        }
      }

      refute IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end
  end

  describe "headers_diff_ignored?/2" do
    test "returns true when no header changes exist" do
      rules = %{"headers" => %{}}
      diff_result = %{headers_diff: %{}}

      assert IgnoreRuleMatcher.headers_diff_ignored?(rules, diff_result)
    end

    test "returns true when headers_diff is nil" do
      rules = %{"headers" => %{}}
      diff_result = %{headers_diff: nil}

      assert IgnoreRuleMatcher.headers_diff_ignored?(rules, diff_result)
    end

    test "returns true when changed header is explicitly ignored" do
      rules = %{
        "headers" => %{
          "ignored" => [
            %{"name" => "x-request-id", "change_types" => ["added", "removed", "changed"]}
          ]
        }
      }

      diff_result = %{headers_diff: %{"x-request-id" => %{change: "added", value: "abc123"}}}

      assert IgnoreRuleMatcher.headers_diff_ignored?(rules, diff_result)
    end

    test "returns false when changed header is not in ignored list" do
      rules = %{
        "headers" => %{
          "ignored" => [
            %{"name" => "x-request-id", "change_types" => ["added", "removed", "changed"]}
          ]
        }
      }

      diff_result = %{
        headers_diff: %{
          "content-type" => %{change: "changed", old: "text/html", new: "text/plain"}
        }
      }

      refute IgnoreRuleMatcher.headers_diff_ignored?(rules, diff_result)
    end

    test "returns true when header matches wildcard pattern" do
      rules = %{
        "headers" => %{
          "ignored_patterns" => [
            %{"pattern" => "x-trace-*", "reason" => "Trace headers are dynamic"}
          ]
        }
      }

      diff_result = %{
        headers_diff: %{
          "x-trace-id" => %{change: "changed"},
          "x-trace-parent" => %{change: "added"}
        }
      }

      assert IgnoreRuleMatcher.headers_diff_ignored?(rules, diff_result)
    end

    test "returns false when some headers match and some don't" do
      rules = %{
        "headers" => %{
          "ignored_patterns" => [
            %{"pattern" => "x-trace-*", "reason" => "Trace headers are dynamic"}
          ]
        }
      }

      diff_result = %{
        headers_diff: %{
          "x-trace-id" => %{change: "changed"},
          "content-type" => %{change: "changed"}
        }
      }

      refute IgnoreRuleMatcher.headers_diff_ignored?(rules, diff_result)
    end

    test "is case insensitive for header names" do
      rules = %{
        "headers" => %{
          "ignored" => [
            %{"name" => "X-Request-ID", "change_types" => ["added"]}
          ]
        }
      }

      diff_result = %{headers_diff: %{"x-request-id" => %{change: "added"}}}

      assert IgnoreRuleMatcher.headers_diff_ignored?(rules, diff_result)
    end

    test "respects change_types filter" do
      rules = %{
        "headers" => %{
          "ignored" => [
            %{"name" => "x-request-id", "change_types" => ["added"]}
          ]
        }
      }

      # "changed" is not in the allowed change_types
      diff_result = %{headers_diff: %{"x-request-id" => %{change: "changed"}}}

      refute IgnoreRuleMatcher.headers_diff_ignored?(rules, diff_result)
    end
  end

  describe "status_diff_ignored?/2" do
    test "returns true when status code did not change" do
      rules = %{"status_code" => %{}}
      diff_result = %{status_code_changed: false}

      assert IgnoreRuleMatcher.status_diff_ignored?(rules, diff_result)
    end

    test "returns true when ignore_changes is set" do
      rules = %{"status_code" => %{"ignore_changes" => true}}
      diff_result = %{status_code_changed: true, status_code_old: 200, status_code_new: 201}

      assert IgnoreRuleMatcher.status_diff_ignored?(rules, diff_result)
    end

    test "returns true when specific transition is ignored" do
      rules = %{
        "status_code" => %{
          "ignored_transitions" => [
            %{"from" => 200, "to" => 201, "reason" => "Both are success"}
          ]
        }
      }

      diff_result = %{status_code_changed: true, status_code_old: 200, status_code_new: 201}

      assert IgnoreRuleMatcher.status_diff_ignored?(rules, diff_result)
    end

    test "returns false when transition is not in ignored list" do
      rules = %{
        "status_code" => %{
          "ignored_transitions" => [
            %{"from" => 200, "to" => 201}
          ]
        }
      }

      diff_result = %{status_code_changed: true, status_code_old: 200, status_code_new: 404}

      refute IgnoreRuleMatcher.status_diff_ignored?(rules, diff_result)
    end

    test "returns false when status changed and no ignore rules match" do
      rules = %{"status_code" => %{}}
      diff_result = %{status_code_changed: true, status_code_old: 200, status_code_new: 500}

      refute IgnoreRuleMatcher.status_diff_ignored?(rules, diff_result)
    end
  end

  describe "add_ignore_rule/3" do
    test "adds body ignore_all rule" do
      test = %{ignored_diff_patterns: %{}}
      result = IgnoreRuleMatcher.add_ignore_rule(test, "body", %{"ignore_all" => true})

      assert result["body"]["ignore_all"] == true
    end

    test "adds body field pattern" do
      test = %{ignored_diff_patterns: %{}}

      result =
        IgnoreRuleMatcher.add_ignore_rule(test, "body", %{
          "path" => "$.metadata.timestamp",
          "reason" => "Dynamic field"
        })

      assert [%{"path" => "$.metadata.timestamp", "reason" => "Dynamic field"}] ==
               result["body"]["ignored_field_patterns"]
    end

    test "adds body size threshold" do
      test = %{ignored_diff_patterns: %{}}
      result = IgnoreRuleMatcher.add_ignore_rule(test, "body", %{"size_threshold" => 1000})

      assert result["body"]["ignored_size_change_threshold"] == 1000
    end

    test "adds body ignore_value_changes rule" do
      test = %{ignored_diff_patterns: %{}}
      result = IgnoreRuleMatcher.add_ignore_rule(test, "body", %{"ignore_value_changes" => true})

      assert result["body"]["ignore_value_changes"] == true
    end

    test "adds body ignore_structural_changes rule" do
      test = %{ignored_diff_patterns: %{}}

      result =
        IgnoreRuleMatcher.add_ignore_rule(test, "body", %{"ignore_structural_changes" => true})

      assert result["body"]["ignore_structural_changes"] == true
    end

    test "adds body ignore_array_length_changes rule" do
      test = %{ignored_diff_patterns: %{}}

      result =
        IgnoreRuleMatcher.add_ignore_rule(test, "body", %{"ignore_array_length_changes" => true})

      assert result["body"]["ignore_array_length_changes"] == true
    end

    test "adds header ignore rule by name" do
      test = %{ignored_diff_patterns: %{}}

      result =
        IgnoreRuleMatcher.add_ignore_rule(test, "headers", %{
          "name" => "x-request-id",
          "reason" => "Request-specific"
        })

      assert [
               %{
                 "name" => "x-request-id",
                 "change_types" => ["added", "removed", "changed"],
                 "reason" => "Request-specific"
               }
             ] == result["headers"]["ignored"]
    end

    test "adds header ignore pattern" do
      test = %{ignored_diff_patterns: %{}}

      result =
        IgnoreRuleMatcher.add_ignore_rule(test, "headers", %{
          "pattern" => "x-trace-*",
          "reason" => "Trace headers"
        })

      assert [%{"pattern" => "x-trace-*", "reason" => "Trace headers"}] ==
               result["headers"]["ignored_patterns"]
    end

    test "adds status code ignore_changes rule" do
      test = %{ignored_diff_patterns: %{}}
      result = IgnoreRuleMatcher.add_ignore_rule(test, "status_code", %{"ignore_changes" => true})

      assert result["status_code"]["ignore_changes"] == true
    end

    test "adds status code transition" do
      test = %{ignored_diff_patterns: %{}}

      result =
        IgnoreRuleMatcher.add_ignore_rule(test, "status_code", %{
          "from" => 200,
          "to" => 201,
          "reason" => "Both success"
        })

      assert [%{"from" => 200, "to" => 201, "reason" => "Both success"}] ==
               result["status_code"]["ignored_transitions"]
    end

    test "appends to existing rules" do
      test = %{
        ignored_diff_patterns: %{
          "headers" => %{
            "ignored" => [%{"name" => "x-existing", "change_types" => ["added"]}]
          }
        }
      }

      result =
        IgnoreRuleMatcher.add_ignore_rule(test, "headers", %{
          "name" => "x-new",
          "reason" => "New rule"
        })

      assert length(result["headers"]["ignored"]) == 2
    end
  end

  describe "remove_ignore_rule/3" do
    test "removes body ignore_all" do
      test = %{ignored_diff_patterns: %{"body" => %{"ignore_all" => true}}}
      result = IgnoreRuleMatcher.remove_ignore_rule(test, "body", "ignore_all")

      assert result["body"]["ignore_all"] == false
    end

    test "removes body ignore_value_changes" do
      test = %{ignored_diff_patterns: %{"body" => %{"ignore_value_changes" => true}}}
      result = IgnoreRuleMatcher.remove_ignore_rule(test, "body", "ignore_value_changes")

      assert result["body"]["ignore_value_changes"] == false
    end

    test "removes body ignore_structural_changes" do
      test = %{ignored_diff_patterns: %{"body" => %{"ignore_structural_changes" => true}}}
      result = IgnoreRuleMatcher.remove_ignore_rule(test, "body", "ignore_structural_changes")

      assert result["body"]["ignore_structural_changes"] == false
    end

    test "removes body ignore_array_length_changes" do
      test = %{ignored_diff_patterns: %{"body" => %{"ignore_array_length_changes" => true}}}
      result = IgnoreRuleMatcher.remove_ignore_rule(test, "body", "ignore_array_length_changes")

      assert result["body"]["ignore_array_length_changes"] == false
    end

    test "removes body field pattern by path" do
      test = %{
        ignored_diff_patterns: %{
          "body" => %{
            "ignored_field_patterns" => [
              %{"path" => "$.field1"},
              %{"path" => "$.field2"}
            ]
          }
        }
      }

      result = IgnoreRuleMatcher.remove_ignore_rule(test, "body", "$.field1")

      assert [%{"path" => "$.field2"}] == result["body"]["ignored_field_patterns"]
    end

    test "removes header by name" do
      test = %{
        ignored_diff_patterns: %{
          "headers" => %{
            "ignored" => [
              %{"name" => "x-header1"},
              %{"name" => "x-header2"}
            ]
          }
        }
      }

      result = IgnoreRuleMatcher.remove_ignore_rule(test, "headers", "x-header1")

      assert [%{"name" => "x-header2"}] == result["headers"]["ignored"]
    end

    test "removes header pattern" do
      test = %{
        ignored_diff_patterns: %{
          "headers" => %{
            "ignored_patterns" => [
              %{"pattern" => "x-trace-*"},
              %{"pattern" => "x-debug-*"}
            ]
          }
        }
      }

      result = IgnoreRuleMatcher.remove_ignore_rule(test, "headers", "x-trace-*")

      assert [%{"pattern" => "x-debug-*"}] == result["headers"]["ignored_patterns"]
    end

    test "removes status code transition" do
      test = %{
        ignored_diff_patterns: %{
          "status_code" => %{
            "ignored_transitions" => [
              %{"from" => 200, "to" => 201},
              %{"from" => 200, "to" => 204}
            ]
          }
        }
      }

      result = IgnoreRuleMatcher.remove_ignore_rule(test, "status_code", "200->201")

      assert [%{"from" => 200, "to" => 204}] == result["status_code"]["ignored_transitions"]
    end
  end

  describe "JSON path field matching" do
    test "ignores body when path pattern matches nested field via prefix" do
      rules = %{"body" => %{"ignored_field_patterns" => [%{"path" => "$.data"}]}}

      diff =
        "{\n    \"data\": {\n      \"languages\": [\n        {\n-         \"language\": \"ace\"\n+         \"language\": \"ab\"\n        }\n"

      diff_result = %{
        response_diff: diff,
        diff_summary: %{content_type: "json"}
      }

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "ignores body when path pattern matches nested field via prefix (string keys in diff_summary)" do
      rules = %{"body" => %{"ignored_field_patterns" => [%{"path" => "$.data"}]}}

      diff =
        "{\n    \"data\": {\n      \"languages\": [\n        {\n-         \"language\": \"ace\"\n+         \"language\": \"ab\"\n        }\n"

      diff_result = %{
        response_diff: diff,
        diff_summary: %{"content_type" => "json"}
      }

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "ignores body when exact nested path matches" do
      rules = %{
        "body" => %{
          "ignored_field_patterns" => [%{"path" => "$.data.languages.language"}]
        }
      }

      diff =
        "{\n    \"data\": {\n      \"languages\": [\n        {\n-         \"language\": \"ace\"\n+         \"language\": \"ab\"\n        }\n"

      diff_result = %{
        response_diff: diff,
        diff_summary: %{"content_type" => "json"}
      }

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "does not ignore body when path pattern does not match" do
      rules = %{"body" => %{"ignored_field_patterns" => [%{"path" => "$.other"}]}}

      diff =
        "{\n    \"data\": {\n      \"languages\": [\n        {\n-         \"language\": \"ace\"\n+         \"language\": \"ab\"\n        }\n"

      diff_result = %{
        response_diff: diff,
        diff_summary: %{"content_type" => "json"}
      }

      refute IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "ignores body when wildcard path matches" do
      rules = %{"body" => %{"ignored_field_patterns" => [%{"path" => "$.data.*.language"}]}}

      diff =
        "{\n    \"data\": {\n      \"languages\": [\n        {\n-         \"language\": \"ace\"\n+         \"language\": \"ab\"\n        }\n"

      diff_result = %{
        response_diff: diff,
        diff_summary: %{"content_type" => "json"}
      }

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "ignores body when top-level field matches" do
      rules = %{"body" => %{"ignored_field_patterns" => [%{"path" => "$.timestamp"}]}}

      diff = "{\n-   \"timestamp\": \"2026-01-01\"\n+   \"timestamp\": \"2026-03-29\"\n}"

      diff_result = %{
        response_diff: diff,
        diff_summary: %{"content_type" => "json"}
      }

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "partial match does not ignore when other fields also changed" do
      rules = %{"body" => %{"ignored_field_patterns" => [%{"path" => "$.timestamp"}]}}

      diff =
        "{\n-   \"timestamp\": \"2026-01-01\"\n+   \"timestamp\": \"2026-03-29\"\n-   \"name\": \"Alice\"\n+   \"name\": \"Bob\"\n}"

      diff_result = %{
        response_diff: diff,
        diff_summary: %{"content_type" => "json"}
      }

      refute IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "multiple path patterns cover all changed fields" do
      rules = %{
        "body" => %{
          "ignored_field_patterns" => [
            %{"path" => "$.timestamp"},
            %{"path" => "$.name"}
          ]
        }
      }

      diff =
        "{\n-   \"timestamp\": \"2026-01-01\"\n+   \"timestamp\": \"2026-03-29\"\n-   \"name\": \"Alice\"\n+   \"name\": \"Bob\"\n}"

      diff_result = %{
        response_diff: diff,
        diff_summary: %{"content_type" => "json"}
      }

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end
  end

  describe "wildcard pattern matching" do
    test "matches start wildcard" do
      rules = %{
        "headers" => %{
          "ignored_patterns" => [%{"pattern" => "*-request-id"}]
        }
      }

      diff_result = %{headers_diff: %{"x-request-id" => %{change: "added"}}}

      assert IgnoreRuleMatcher.headers_diff_ignored?(rules, diff_result)
    end

    test "matches end wildcard" do
      rules = %{
        "headers" => %{
          "ignored_patterns" => [%{"pattern" => "x-correlation-*"}]
        }
      }

      diff_result = %{headers_diff: %{"x-correlation-id" => %{change: "added"}}}

      assert IgnoreRuleMatcher.headers_diff_ignored?(rules, diff_result)
    end

    test "matches middle wildcard" do
      rules = %{
        "headers" => %{
          "ignored_patterns" => [%{"pattern" => "x-*-id"}]
        }
      }

      diff_result = %{headers_diff: %{"x-request-id" => %{change: "added"}}}

      assert IgnoreRuleMatcher.headers_diff_ignored?(rules, diff_result)
    end

    test "matches multiple wildcards" do
      rules = %{
        "headers" => %{
          "ignored_patterns" => [%{"pattern" => "*-*-*"}]
        }
      }

      diff_result = %{headers_diff: %{"x-request-id" => %{change: "added"}}}

      assert IgnoreRuleMatcher.headers_diff_ignored?(rules, diff_result)
    end
  end
end
