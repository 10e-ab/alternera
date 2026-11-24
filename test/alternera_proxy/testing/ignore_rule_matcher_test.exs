defmodule AlterneraProxy.Testing.IgnoreRuleMatcherTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.IgnoreRuleMatcher

  describe "add_ignore_rule/3 beside a one-sided header rule" do
    defp one_sided(type) do
      %{
        ignored_diff_patterns: %{
          "headers" => %{
            "ignored" => [%{"name" => "X-Request-Id", "type" => type, "reason" => "every run"}]
          }
        }
      }
    end

    test "Ignore with no side widens it to both sides" do
      rules =
        IgnoreRuleMatcher.add_ignore_rule(one_sided("response_header"), "headers", %{
          "name" => "X-Request-Id"
        })

      assert [rule] = rules["headers"]["ignored"]
      refute Map.has_key?(rule, "type")
      assert rule["reason"] == "every run"
    end

    test "Ignore for the side it already covers changes nothing" do
      test = one_sided("response_header")

      rules =
        IgnoreRuleMatcher.add_ignore_rule(test, "headers", %{
          "name" => "X-Request-Id",
          "type" => "response_header"
        })

      assert rules == test.ignored_diff_patterns
    end
  end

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

  describe "strip_whitespace_only_changes/1" do
    test "collapses an indentation-only pair into a context line" do
      diff = "  <root>\n-   <name>Ada</name>\n+     <name>Ada</name>\n  </root>"

      assert IgnoreRuleMatcher.strip_whitespace_only_changes(diff) ==
               "  <root>\n      <name>Ada</name>\n  </root>"
    end

    test "collapses internal spacing and trailing whitespace differences" do
      diff = "- <a foo=\"1\"  bar=\"2\" />\n+ <a foo=\"1\" bar=\"2\" />\t"

      assert IgnoreRuleMatcher.strip_whitespace_only_changes(diff) ==
               "  <a foo=\"1\" bar=\"2\" />\t"
    end

    test "keeps pairs whose non-whitespace characters differ" do
      diff = "- <name>Ada</name>\n+   <name>Grace</name>"

      assert IgnoreRuleMatcher.strip_whitespace_only_changes(diff) == diff
    end

    test "keeps a real change that follows a whitespace-only pair" do
      diff = "-   <a>1</a>\n+ <a>1</a>\n- <b>2</b>\n+ <b>3</b>"

      assert IgnoreRuleMatcher.strip_whitespace_only_changes(diff) ==
               "  <a>1</a>\n- <b>2</b>\n+ <b>3</b>"
    end

    test "drops lone blank added and removed lines" do
      diff = "  <root>\n+ \n  <a>1</a>\n- \t\n  </root>"

      assert IgnoreRuleMatcher.strip_whitespace_only_changes(diff) ==
               "  <root>\n  <a>1</a>\n  </root>"
    end

    test "leaves a diff without whitespace-only changes untouched" do
      diff = "  keep\n- gone\n+ new"

      assert IgnoreRuleMatcher.strip_whitespace_only_changes(diff) == diff
    end

    test "pairs across grouped removal/insertion runs" do
      # The Myers differ emits every removal of a change block before its
      # insertions, so the two sides are not adjacent line by line.
      diff = "-   <a>1</a>\n-   <b>2</b>\n+ <a>1</a>\n+ <b>2</b>"

      assert IgnoreRuleMatcher.strip_whitespace_only_changes(diff) ==
               "  <a>1</a>\n  <b>2</b>"
    end

    test "keeps the real change inside a grouped run and collapses the rest" do
      diff = "-   <a>1</a>\n-   <b>2</b>\n+ <a>1</a>\n+ <b>3</b>"

      assert IgnoreRuleMatcher.strip_whitespace_only_changes(diff) ==
               "  <a>1</a>\n-   <b>2</b>\n+ <b>3</b>"
    end

    test "keeps unpaired removals when a run has more removals than insertions" do
      diff = "-   <a>1</a>\n-   <b>2</b>\n+ <a>1</a>"

      assert IgnoreRuleMatcher.strip_whitespace_only_changes(diff) ==
               "  <a>1</a>\n-   <b>2</b>"
    end
  end

  describe "body_diff_ignored?/2 with ignore_whitespace" do
    test "returns true when every body change is whitespace-only" do
      rules = %{"body" => %{"ignore_whitespace" => true}}

      diff_result = %{
        response_diff: "  <root>\n-   <name>Ada</name>\n+       <name>Ada</name>\n  </root>",
        diff_summary: %{
          content_type: "xml",
          fields_added: 1,
          fields_removed: 1,
          fields_changed: 0,
          size_change_bytes: 4
        }
      }

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "returns false for the same diff when the rule is not enabled" do
      rules = %{"body" => %{}}

      diff_result = %{
        response_diff: "  <root>\n-   <name>Ada</name>\n+       <name>Ada</name>\n  </root>",
        diff_summary: %{
          content_type: "xml",
          fields_added: 1,
          fields_removed: 1,
          fields_changed: 0,
          size_change_bytes: 4
        }
      }

      refute IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "returns false when a real change accompanies the whitespace changes" do
      rules = %{"body" => %{"ignore_whitespace" => true}}

      diff_result = %{
        response_diff:
          "-   <name>Ada</name>\n+ <name>Ada</name>\n- <age>36</age>\n+ <age>37</age>",
        diff_summary: %{
          content_type: "xml",
          fields_added: 2,
          fields_removed: 2,
          fields_changed: 0,
          size_change_bytes: 0
        }
      }

      refute IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "combines with ignored text line patterns for the remaining changes" do
      rules = %{
        "body" => %{
          "ignore_whitespace" => true,
          "ignored_text_line_patterns" => [%{"regex" => "^Disallow: "}]
        }
      }

      diff_result = %{
        response_diff:
          "  User-agent: *\n-   Allow: /\n+ Allow: /\n- Disallow: /a\n+ Disallow: /b",
        diff_summary: %{
          content_type: "text",
          fields_added: 2,
          fields_removed: 2,
          fields_changed: 0,
          size_change_bytes: 0
        }
      }

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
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

    test "adds body ignore_whitespace rule" do
      test = %{ignored_diff_patterns: %{}}

      result = IgnoreRuleMatcher.add_ignore_rule(test, "body", %{"ignore_whitespace" => true})

      assert result["body"]["ignore_whitespace"] == true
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

    test "removes body ignore_whitespace" do
      test = %{ignored_diff_patterns: %{"body" => %{"ignore_whitespace" => true}}}
      result = IgnoreRuleMatcher.remove_ignore_rule(test, "body", "ignore_whitespace")

      assert result["body"]["ignore_whitespace"] == false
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

  describe "XML element path matching" do
    @xml_diff """
      <root>
        <user>
    -     <id>123</id>
    +     <id>456</id>
        </user>
      </root>
    """

    test "ignores all XML changes when single element path matches" do
      rules = %{
        "body" => %{
          "ignored_xml_element_patterns" => [%{"path" => "root.user.id"}]
        }
      }

      diff_result = %{
        response_diff: @xml_diff,
        diff_summary: %{content_type: "xml", fields_added: 1, fields_removed: 1}
      }

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "supports wildcard XML element paths" do
      rules = %{
        "body" => %{
          "ignored_xml_element_patterns" => [%{"path" => "$.*.user.id"}]
        }
      }

      diff_result = %{
        response_diff: @xml_diff,
        diff_summary: %{content_type: "xml", fields_added: 1, fields_removed: 1}
      }

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "does not ignore when XML element path does not match" do
      rules = %{
        "body" => %{
          "ignored_xml_element_patterns" => [%{"path" => "root.user.name"}]
        }
      }

      diff_result = %{
        response_diff: @xml_diff,
        diff_summary: %{content_type: "xml", fields_added: 1, fields_removed: 1}
      }

      refute IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "matches attribute changes inside a multi-line opening tag" do
      # Mirrors the diff format produced by ResponseDiffer when an XML element
      # spans multiple lines (each attribute on its own line).
      diff = """
        <slideshow
      -     title="Sample Slide XXXX"
      +     title="Sample Slide Show"
            date="Date of publication"
            author="Yours Truly"
            >
        </slideshow>
      """

      rules = %{
        "body" => %{"ignored_xml_element_patterns" => [%{"path" => "$.slideshow.title"}]}
      }

      diff_result = %{
        response_diff: diff,
        diff_summary: %{content_type: "xml", fields_added: 1, fields_removed: 1}
      }

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "matches namespaced XML element paths (e.g. soap:Envelope)" do
      diff = """
        <soap:Envelope>
          <soap:Body>
      -     <ns:id>123</ns:id>
      +     <ns:id>456</ns:id>
          </soap:Body>
        </soap:Envelope>
      """

      rules = %{
        "body" => %{
          "ignored_xml_element_patterns" => [%{"path" => "soap:Envelope.soap:Body.ns:id"}]
        }
      }

      diff_result = %{
        response_diff: diff,
        diff_summary: %{content_type: "xml", fields_added: 1, fields_removed: 1}
      }

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "self-closing tag changes are matched by element path" do
      diff = """
        <root>
      -   <flag enabled="true"/>
      +   <flag enabled="false"/>
        </root>
      """

      rules = %{
        "body" => %{"ignored_xml_element_patterns" => [%{"path" => "root.flag"}]}
      }

      diff_result = %{
        response_diff: diff,
        diff_summary: %{content_type: "xml", fields_added: 1, fields_removed: 1}
      }

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end
  end

  describe "text line/regex pattern matching" do
    @text_diff """
      header line
    - timestamp=2026-01-01
    + timestamp=2026-04-18
      stable line
    - request_id=abc
    + request_id=xyz
    """

    test "ignores text changes matching a regex pattern" do
      rules = %{
        "body" => %{
          "ignored_text_line_patterns" => [
            %{"regex" => "^timestamp="},
            %{"regex" => "^request_id="}
          ]
        }
      }

      diff_result = %{
        response_diff: @text_diff,
        diff_summary: %{content_type: "text", fields_added: 2, fields_removed: 2}
      }

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "does not ignore when regex covers only some changed lines" do
      rules = %{
        "body" => %{
          "ignored_text_line_patterns" => [%{"regex" => "^timestamp="}]
        }
      }

      diff_result = %{
        response_diff: @text_diff,
        diff_summary: %{content_type: "text", fields_added: 2, fields_removed: 2}
      }

      refute IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "ignores text changes matching specific line numbers" do
      diff = "  unchanged\n- old line\n+ new line"

      rules = %{
        "body" => %{
          "ignored_text_line_patterns" => [
            %{"line" => 2},
            %{"line" => 3}
          ]
        }
      }

      diff_result = %{
        response_diff: diff,
        diff_summary: %{content_type: "text", fields_added: 1, fields_removed: 1}
      }

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "trailing empty changed line does not block ignore" do
      # Mirrors the trailing-newline diff seen in the modal:
      # `- old\n+ new\n+ ` — the trailing `+ ` (empty added line) should not
      # prevent the matcher from ignoring when all real changes are covered.
      diff = "  User-agent: *\n- Disallow: /denyxxx\n+ Disallow: /deny\n+ "

      rules = %{
        "body" => %{"ignored_text_line_patterns" => [%{"regex" => "^Disallow:"}]}
      }

      diff_result = %{
        response_diff: diff,
        diff_summary: %{content_type: "text", fields_added: 2, fields_removed: 1}
      }

      assert IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end

    test "invalid regex is treated as non-match" do
      rules = %{
        "body" => %{
          "ignored_text_line_patterns" => [%{"regex" => "[invalid"}]
        }
      }

      diff_result = %{
        response_diff: "- changed",
        diff_summary: %{content_type: "text", fields_added: 0, fields_removed: 1}
      }

      refute IgnoreRuleMatcher.body_diff_ignored?(rules, diff_result)
    end
  end

  describe "add_ignore_rule/3 for new body pattern types" do
    test "adds an XML element pattern" do
      test = %{ignored_diff_patterns: %{}}
      result = IgnoreRuleMatcher.add_ignore_rule(test, "body", %{"xml_path" => "root.id"})

      assert [%{"path" => "root.id"}] =
               get_in(result, ["body", "ignored_xml_element_patterns"])
    end

    test "adds a text line pattern" do
      test = %{ignored_diff_patterns: %{}}
      result = IgnoreRuleMatcher.add_ignore_rule(test, "body", %{"text_line" => 5})

      assert [%{"line" => 5}] = get_in(result, ["body", "ignored_text_line_patterns"])
    end

    test "adds a text regex pattern" do
      test = %{ignored_diff_patterns: %{}}
      result = IgnoreRuleMatcher.add_ignore_rule(test, "body", %{"text_regex" => "^ts="})

      assert [%{"regex" => "^ts="}] = get_in(result, ["body", "ignored_text_line_patterns"])
    end
  end

  describe "remove_ignore_rule/3 for new body pattern types" do
    test "removes an XML element pattern by xml: prefix" do
      test = %{
        ignored_diff_patterns: %{
          "body" => %{
            "ignored_xml_element_patterns" => [%{"path" => "root.id"}, %{"path" => "root.name"}]
          }
        }
      }

      result = IgnoreRuleMatcher.remove_ignore_rule(test, "body", "xml:root.id")

      assert [%{"path" => "root.name"}] =
               get_in(result, ["body", "ignored_xml_element_patterns"])
    end

    test "removes a text line pattern by text_line: prefix" do
      test = %{
        ignored_diff_patterns: %{
          "body" => %{"ignored_text_line_patterns" => [%{"line" => 5}, %{"line" => 7}]}
        }
      }

      result = IgnoreRuleMatcher.remove_ignore_rule(test, "body", "text_line:5")

      assert [%{"line" => 7}] = get_in(result, ["body", "ignored_text_line_patterns"])
    end

    test "removes a text regex pattern by text_regex: prefix" do
      test = %{
        ignored_diff_patterns: %{
          "body" => %{
            "ignored_text_line_patterns" => [%{"regex" => "^ts="}, %{"regex" => "^id="}]
          }
        }
      }

      result = IgnoreRuleMatcher.remove_ignore_rule(test, "body", "text_regex:^ts=")

      assert [%{"regex" => "^id="}] = get_in(result, ["body", "ignored_text_line_patterns"])
    end
  end

  describe "merge_ignore_rules/2 for new body pattern types" do
    test "merges xml and text patterns from tenant into test rules" do
      test = %{
        ignored_diff_patterns: %{
          "body" => %{
            "ignored_xml_element_patterns" => [%{"path" => "root.a"}],
            "ignored_text_line_patterns" => [%{"regex" => "^a="}]
          }
        }
      }

      tenant = %{
        ignored_diff_patterns: %{
          "body" => %{
            "ignored_xml_element_patterns" => [%{"path" => "root.b"}],
            "ignored_text_line_patterns" => [%{"regex" => "^b="}, %{"line" => 3}]
          }
        }
      }

      merged = IgnoreRuleMatcher.merge_ignore_rules(test, tenant)
      xml_paths = Enum.map(merged["body"]["ignored_xml_element_patterns"], & &1["path"])

      text_keys =
        Enum.map(merged["body"]["ignored_text_line_patterns"], &(&1["regex"] || &1["line"]))

      assert "root.a" in xml_paths and "root.b" in xml_paths
      assert "^a=" in text_keys and "^b=" in text_keys and 3 in text_keys
    end

    test "merges tenant-level ignore_whitespace into test rules" do
      test = %{ignored_diff_patterns: %{"body" => %{"ignore_value_changes" => true}}}
      tenant = %{ignored_diff_patterns: %{"body" => %{"ignore_whitespace" => true}}}

      merged = IgnoreRuleMatcher.merge_ignore_rules(test, tenant)

      assert merged["body"]["ignore_whitespace"] == true
      assert merged["body"]["ignore_value_changes"] == true
    end
  end

  describe "body_path_ignored?/2 - array path vocabularies" do
    # Three vocabularies write into the same `ignored_field_patterns` list and
    # all mean the same field:
    #
    #   * the diff modal's per-field rules  -> "data.languages.language"
    #     (`extract_changed_fields_from_diff/1` walks the pretty-printed key
    #     stack, so arrays contribute no segment at all)
    #   * `Testing.BodyPaths` drift paths   -> "$.data.languages[].language"
    #   * hand-typed JSONPath               -> "$.data.languages[0].language"
    #
    # They have to match each other, or an "Ignore this path" click in one
    # place leaves the same field firing in the other.
    defp rules_for(path) do
      %{"body" => %{"ignored_field_patterns" => [%{"path" => path, "reason" => "noise"}]}}
    end

    @drift_path "$.data.languages[].language"

    test "a rule written from the diff modal covers the drift finding's path" do
      assert IgnoreRuleMatcher.body_path_ignored?(
               @drift_path,
               rules_for("data.languages.language")
             )
    end

    test "a rule written from a drift finding covers the diff modal's field" do
      assert IgnoreRuleMatcher.body_path_ignored?(
               "data.languages.language",
               rules_for(@drift_path)
             )
    end

    test "an indexed JSONPath rule covers the collapsed drift path" do
      assert IgnoreRuleMatcher.body_path_ignored?(
               @drift_path,
               rules_for("$.data.languages[0].language")
             )
    end

    test "a prefix rule still covers everything beneath it" do
      assert IgnoreRuleMatcher.body_path_ignored?(@drift_path, rules_for("$.data"))
    end

    test "an unrelated path is still not covered" do
      refute IgnoreRuleMatcher.body_path_ignored?(
               @drift_path,
               rules_for("$.data.languages[].code")
             )

      refute IgnoreRuleMatcher.body_path_ignored?(@drift_path, rules_for("$.other"))
    end

    test "structural blankets cover any path" do
      assert IgnoreRuleMatcher.body_path_ignored?(@drift_path, %{
               "body" => %{"ignore_all" => true}
             })

      assert IgnoreRuleMatcher.body_path_ignored?(@drift_path, %{
               "body" => %{"ignore_structural_changes" => true}
             })
    end

    test "no rules means nothing is covered" do
      refute IgnoreRuleMatcher.body_path_ignored?(@drift_path, nil)
      refute IgnoreRuleMatcher.body_path_ignored?(@drift_path, %{})
    end
  end

  describe "dotted keys in body ignore paths" do
    # The staleness box and the assertion box sit next to each other and both
    # say "JSON path", so they share one parse. A quoted segment names ONE key
    # whose own dot belongs to the name.
    defp path_rules(path), do: %{"body" => %{"ignored_field_patterns" => [%{"path" => path}]}}

    test "every quoted form covers the dotted field" do
      for path <- [
            ~s($.["@odata.etag"]),
            ~s($.['@odata.etag']),
            "$.'@odata.etag'",
            "$.@odata.etag",
            "@odata.etag"
          ] do
        assert IgnoreRuleMatcher.body_path_ignored?("@odata.etag", path_rules(path)),
               "#{path} should cover @odata.etag"
      end
    end

    test "an unrelated field is still reported" do
      refute IgnoreRuleMatcher.body_path_ignored?("PartNo", path_rules(~s($.["@odata.etag"])))
    end

    test "the shapes that already worked are unchanged" do
      assert IgnoreRuleMatcher.body_path_ignored?("data.languages.language", path_rules("$.data"))
      assert IgnoreRuleMatcher.body_path_ignored?("a.timestamp", path_rules("$.*.timestamp"))
      assert IgnoreRuleMatcher.body_path_ignored?("items.price", path_rules("$.items[0].price"))
      assert IgnoreRuleMatcher.body_path_ignored?("id", path_rules("$[*].id"))
    end
  end

  describe "body_value_path_ignored?/2" do
    test "covered by a field pattern, ignore_value_changes or ignore_all" do
      assert IgnoreRuleMatcher.body_value_path_ignored?("$.a.b", path_rules("$.a"))
      refute IgnoreRuleMatcher.body_value_path_ignored?("$.a.b", path_rules("$.b"))

      assert IgnoreRuleMatcher.body_value_path_ignored?("$.x", %{
               "body" => %{"ignore_value_changes" => true}
             })

      assert IgnoreRuleMatcher.body_value_path_ignored?("$.x", %{
               "body" => %{"ignore_all" => true}
             })
    end

    test "a structural blanket does not cover a value change" do
      refute IgnoreRuleMatcher.body_value_path_ignored?("$.x", %{
               "body" => %{"ignore_structural_changes" => true}
             })
    end
  end

  describe "ignored_json_diff_lines/2" do
    @diff Enum.join(
            [
              "  {",
              "    \"current\": {",
              "-     \"temperature_2m\": 13.8,",
              "-     \"time\": \"09:00\"",
              "+     \"temperature_2m\": 17.4,",
              "+     \"time\": \"13:00\"",
              "    },",
              "-   \"generationtime_ms\": 13.7,",
              "+   \"generationtime_ms\": 0.03,",
              "    \"latitude\": 59.3",
              "  }"
            ],
            "\n"
          )

    test "marks the changed lines whose full path a pattern covers" do
      rules = %{
        "body" => %{
          "ignored_field_patterns" => [
            %{"path" => "$.generationtime_ms"},
            %{"path" => "$.current.time"}
          ]
        }
      }

      assert IgnoreRuleMatcher.ignored_json_diff_lines(@diff, rules) == MapSet.new([3, 5, 7, 8])
    end

    test "a root-level pattern does not cover the same key nested deeper" do
      assert IgnoreRuleMatcher.ignored_json_diff_lines(@diff, path_rules("$.temperature_2m")) ==
               MapSet.new()
    end

    test "uncovered_json_diff_paths/2 offers each uncovered field once, by full path" do
      assert IgnoreRuleMatcher.uncovered_json_diff_paths(@diff, path_rules("$.temperature_2m")) ==
               ["$.current.temperature_2m", "$.current.time", "$.generationtime_ms"]

      assert IgnoreRuleMatcher.uncovered_json_diff_paths(@diff, path_rules("$.current")) ==
               ["$.generationtime_ms"]

      assert IgnoreRuleMatcher.uncovered_json_diff_paths(nil, %{}) == []
    end

    test "no patterns, no lines" do
      assert IgnoreRuleMatcher.ignored_json_diff_lines(@diff, %{}) == MapSet.new()
      assert IgnoreRuleMatcher.ignored_json_diff_lines(nil, path_rules("$.a")) == MapSet.new()
    end
  end
end
