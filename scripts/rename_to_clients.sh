#!/usr/bin/env bash
#
# Renames "proxy user" to "client" across the tracked tree, as laid out in
# docs/CLIENTS_NAMING.md, in three stages that each make one commit:
#
#   scripts/rename_to_clients.sh participants   # editing "clients" -> participants
#   scripts/rename_to_clients.sh entity         # ProxyUser -> Client
#   scripts/rename_to_clients.sh caller         # the request's caller -> client
#
# `participants` runs first: once an editing session's `client_id` is
# `participant_id`, the entity's new `client_id` meets nothing of that name.
#
# Each stage is the `git mv` of the paths carrying a name, then text
# substitutions from an explicit list of identifiers, longest first. No
# stage works from the bare word "caller", which mostly means a calling
# process or pipeline, and only `participants` works from the bare word
# "client", inside the files of the editing and review sessions.
#
# Idempotent: a second run of a stage finds nothing to move or replace.
#
# What every stage leaves alone:
#
#   * `priv/repo/migrations` and `priv/resource_snapshots`: history. The
#     schema and data migration is written apart (`mix ash.codegen`).
#   * This script, its test and docs/CLIENTS_NAMING.md.
#   * Files git does not track.
#
# The script does the bulk; what it cannot tell apart is fixed by hand
# afterwards and is in the same commit. Afterwards: `mix format`,
# `mix compile --warnings-as-errors`, the tests.

set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

stage="${1:-}"

move() {
  local from="$1" to="$2"

  if git ls-files --error-unmatch -- "$from" >/dev/null 2>&1; then
    if [ -e "$to" ]; then
      echo "rename_to_clients: both $from and $to exist; resolve by hand" >&2
      exit 1
    fi

    mkdir -p "$(dirname "$to")"
    git mv -- "$from" "$to"
  fi
}

is_kept() {
  case "$1" in
    scripts/rename_to_clients.sh | test/scripts/rename_to_clients_test.exs) return 0 ;;
    docs/CLIENTS_NAMING.md | docs/RENAME_TO_ALTERNERA.md) return 0 ;;
    scripts/rename_to_alternera.sh | test/scripts/rename_to_alternera_test.exs) return 0 ;;
    priv/repo/migrations/* | priv/resource_snapshots/*) return 0 ;;
    priv/static/* | *.lock | *.svg | *.min.js) return 0 ;;
  esac

  return 1
}

# The tracked text files matching the extended regexp $1, NUL-separated,
# without the kept ones.
files_matching() {
  local file

  git ls-files -z |
    { xargs -0 grep -Il --null -E -- "$1" 2>/dev/null || true; } |
    while IFS= read -r -d '' file; do
      is_kept "$file" || printf '%s\0' "$file"
    done
}

# --- participants -----------------------------------------------------------

# The files of the editing and review sessions themselves: in these every
# "client" is a participant, but for the names in PARTICIPANT_KEEP.
is_session_file() {
  case "$1" in
    lib/alternera/editing.ex | lib/alternera/editing/* | lib/alternera/review/*) return 0 ;;
    lib/alternera/mcp/editing_tools.ex | lib/alternera/mcp/review_tools.ex) return 0 ;;
    lib/alternera/mcp/draft_guard.ex) return 0 ;;
    lib/alternera_web/live/editing_*.ex) return 0 ;;
    lib/alternera_web/live/pipelines_live/editing_*.ex) return 0 ;;
    lib/alternera_web/live/pipelines_live/editor/session_bridge.ex) return 0 ;;
    assets/js/hooks/editing_focus.js) return 0 ;;
    test/alternera/editing/* | test/alternera/review/*) return 0 ;;
    test/support/editing_session_helpers.ex | test/support/*collab_helpers.ex) return 0 ;;
    test/alternera/mcp/editing_tools*_test.exs | test/alternera/mcp/review_tools_test.exs) return 0 ;;
  esac

  return 1
}

# What a file outside those must mention to have its `client`, `clients`
# and `client_id` in code read as an editing session's.
SESSION_CUE='Editing\.|Review\.Sessions?|editing_(clients|participants)|review_(client|participant)|EditingPresence|EditingFeedback|EditingSessionHelpers|CollabHelpers|editing: %|\.editing[^_a-z]|collab|Session\.(join|leave|apply|snapshot)'

participants() {
  local file

  move lib/alternera/editing/client.ex lib/alternera/editing/participant.ex
  move lib/alternera/editing/client_token.ex lib/alternera/editing/participant_token.ex
  move test/alternera/editing/client_test.exs test/alternera/editing/participant_test.exs

  files_matching '[Cc]lient' | while IFS= read -r -d '' file; do
    if is_session_file "$file"; then
      perl -pi -e '
        s{([A-Za-z0-9_]*[Cc]lient[A-Za-z0-9_]*)(?!-side| IP)}{
          my $t = $1;
          if ($t =~ /^(client_(ip|cert\w*|port|protocol|name|size|type)|clientHeight|clientWidth|clientX|clientY|getBoundingClientRect|getClientRects|external_client_failure|\w*client_response\w*|client_(expanded|collapsed)_\w+|McpClient|mcp_client|InternalHttpClient)$/) { $t }
          else { $t =~ s/client/participant/g; $t =~ s/Client/Participant/g; $t }
        }ge;
      ' -- "$file"
    else
      # Names that are an editing session's wherever they stand.
      perl -pi -e '
        s/Editing\.ClientToken/Editing.ParticipantToken/g;
        s/(?<![A-Za-z0-9_.])ClientToken(?![A-Za-z0-9_])/ParticipantToken/g;
        s/Editing\.ClientTest/Editing.ParticipantTest/g;
        s/Editing\.Client(?![A-Za-z])/Editing.Participant/g;
        s/editing_clients/editing_participants/g;
        s/editing-clients/editing-participants/g;
        s/editing:clients/editing:participants/g;
        s/data-editing-client/data-editing-participant/g;
        s/editingClient/editingParticipant/g;
        s/review_clients/review_participants/g;
        s/review_client_id/review_participant_id/g;
        s/review-presence-clients/review-presence-participants/g;
        s/(?<![A-Za-z_])client_kind(?![A-Za-z_])/participant_kind/g;
        s/clients_inside/participants_inside/g;
        s/clients_of_process/participants_of_process/g;
        s/frame_clients/frame_participants/g;
        s/(?<![A-Za-z_])client_of(?![A-Za-z_])/participant_of/g;
      ' -- "$file"

      # The resource by its alias.
      if grep -qE -- 'alias Alternera\.Editing\.(Participant$|\{[^}]*Participant[,}])' "$file"; then
        perl -pi -e 's/(?<![A-Za-z0-9_.])Client(?![A-Za-z0-9_])/Participant/g' -- "$file"
      fi

      # The bare word, in code only, and only in a file that works with a
      # session: prose there may mean the HTTP client.
      case "$file" in
        lib/* | test/* | assets/js/*)
          if grep -qE -- "$SESSION_CUE" "$file"; then
            perl -pi -e '
              no warnings "experimental::vlb";
              next if /^\s*(#|\/\/|\*|<%!--)/;
              s/(?<![A-Za-z0-9_"-])client_id(s?)(?![A-Za-z0-9_])/participant_id$1/g;
              s/(?<=[\@:(\[{&!]|\.\.)client(s?)(?![A-Za-z0-9_-]| IP)/participant$1/g;
              s/(?<=[a-z_]\.)clients(?![A-Za-z0-9_(])/participants/g;
              s/(?<=<- |fn |, |= |\| |in )client(s?)(?=[.\[),:\]}]| <-| ->| \|>| =| !=| ==|$)/participant$1/g;
              s/(?<![A-Za-z0-9_"-])client(s?)(?=\.(id|name|mode|kind|focus|note|instance_id|typing|participant_kind)\b|\[:)/participant$1/g;
              s/(?<![A-Za-z0-9_"-])clients(?=[:=] |\) do| <-| \|\||, me\b)/participants/g;
              s/(?<![A-Za-z0-9_"-])clients=\{/participants={/g;
              s/(?<=for |fn )client(s?)(?= <-| ->)/participant$1/g;
              s/(?<=: )client(s?)(?=[,)}\]]|$)/participant$1/g;
              s/other_client(s?)(?![A-Za-z0-9_])/other_participant$1/g;
            ' -- "$file"

            # Prose that can only mean a session's participant.
            perl -pi -e '
              s/\b((?:[Aa]n|[Nn]o )?[Oo]ther|[Tt]his|own|editor\x27s|page\x27s|session|last|[Ee]very|its|flow\x27s) client(s?)(?![A-Za-z0-9_-])/$1 participant$2/g;
              s/\b([Aa]) client (of|in|on|to write|joined|that saved|that writes)\b/$1 participant $2/g;
              s/\bclient (it joined|that saved|that writes|up again|joined again)\b/participant $1/g;
              s/\bclients in the review\b/participants in the review/g;
            ' -- "$file"
          fi
          ;;
      esac
    fi
  done
}

# --- entity -----------------------------------------------------------------

# Where `proxy_user_id` is not the entity's key but "the client a call or a
# run is made as": a step's setting, a trigger's attribute, the call built
# from either. There it becomes `as_client_id` (a bare `client_id` beside a
# step's upstream credentials reads as one of them).
is_as_file() {
  case "$1" in
    packages/alternera_plugin_request/*) return 0 ;;
    lib/alternera/pipelines/constructs/async.ex | lib/alternera/pipelines/constructs/async/*) return 0 ;;
    lib/alternera/pipelines/async_run.ex | lib/alternera/pipelines/outbound_call.ex) return 0 ;;
    lib/alternera/pipelines/trigger.ex | lib/alternera/pipelines/triggers/*) return 0 ;;
    lib/alternera/mcp/trigger_tools.ex | lib/alternera_web/workbench/trigger_item.ex) return 0 ;;
    lib/alternera_web/live/pipelines_live/plugins/call_editor.ex) return 0 ;;
    lib/alternera_web/live/pipelines_live/plugins/request_editor.ex) return 0 ;;
    lib/alternera/proxy/forward_call.ex) return 0 ;;
    test/alternera/pipelines/trigger* | test/alternera/pipelines/async* ) return 0 ;;
    test/alternera/pipelines/constructs/async* | test/alternera/mcp/trigger_tools_test.exs) return 0 ;;
    test/alternera/proxy/forward_call* | test/alternera/plugin/provisional_outbound_test.exs) return 0 ;;
    test/alternera_web/live/pipelines_live/triggers_tab*) return 0 ;;
  esac

  return 1
}

# A test or guide file where the string key `"proxy_user_id"` is an API
# attribute of the entity's own resources, not a step's setting.
keeps_string_key() {
  case "$1" in
    *certificate* | *proxy_user* | *proxy_ip* | *test_controller* | *test_identities*) return 0 ;;
    *usage_plan* | *caller* | *admin_tools* | *json_api* | *trusted_issuer*) return 0 ;;
    lib/*) return 0 ;;
  esac

  return 1
}

# Files that read or write a step's settings by string key, among other
# things: there the quoted and the back-quoted key are the step's.
has_step_keys() {
  case "$1" in
    lib/alternera/export_import/*) return 0 ;;
    lib/alternera/pipelines/changes/validate_sections.ex) return 0 ;;
    lib/alternera/pipelines/plugin_registry.ex) return 0 ;;
    lib/alternera/testing/pipeline_profiles.ex | lib/alternera/mcp/pipeline_guide.ex) return 0 ;;
    test/alternera/export_import/proxy_user_name_test.exs) return 0 ;;
    test/alternera/export_import/client_name_test.exs) return 0 ;;
  esac

  return 1
}

entity() {
  local file new as string_key

  # Paths, files first so a directory never moves under a file's old path.
  git ls-files -z | { grep -zE 'proxy[_-]users?' || true; } | while IFS= read -r -d '' file; do
    is_kept "$file" && continue
    new=$(printf '%s' "$file" | sed -E 's/proxy_users/clients/g; s/proxy_user/client/g; s/proxy-users/clients/g; s/proxy-user/client/g')
    move "$file" "$new"
  done

  files_matching '[Pp]roxy[ _-]?[Uu]sers?|PROXY_USER|[Pp]roxy[[:space:]]*$' | while IFS= read -r -d '' file; do
    if is_as_file "$file"; then as=1; else as=0; fi
    if keeps_string_key "$file"; then string_key=0; else string_key=1; fi

    # The runner hands the Async construct's options on to `AsyncRun`.
    if [ "$file" = lib/alternera/pipelines/runner.ex ]; then
      perl -pi -e 's/proxy_user_id: user,/as_client_id: user,/; s/opts: %\{proxy_user_id: id\}/opts: %{as_client_id: id}/; s/made as \(proxy_user_id\)/made as (as_client_id)/; s/^(\s+)%\{proxy_user_id: id\} when is_binary\(id\) -> \{id, nil\}/$1%{as_client_id: id} when is_binary(id) -> {id, nil}/' -- "$file"
    fi

    if has_step_keys "$file"; then
      perl -pi -e 's/(["`])proxy_user_(id|name)\1/$1as_client_$2$1/g' -- "$file"
    fi

    AS_FILE="$as" STRING_KEY="$string_key" perl -pi -e '
      s/as_proxy_user_id/as_client_id/g;
      s/proxy_user_plugin_ids/as_client_plugin_ids/g;

      if ($ENV{AS_FILE}) {
        # A field name put together from its stem (`field <> "_id"`).
        s/pick_by_name\(params, "proxy_user"/pick_by_name(params, "as_client"/;
        s/state\.errors, "proxy_user", /state.errors, "as_client", /;
        s/proxy_user_id/as_client_id/g;
        s/proxy_user_name(?!s)/as_client_name/g;
      }

      if ($ENV{STRING_KEY}) {
        s/"proxy_user_id"/"as_client_id"/g;
        s/proxy_user_id is required/as_client_id is required/g;
      }

      s/ProxyUsers/Clients/g;
      s/ProxyUser/Client/g;
      s/PROXY_USER/CLIENT/g;
      s/proxy_users/clients/g;
      s/proxy_user/client/g;
      s/(?<![Xx]-)([Pp])roxy-[Uu]sers/($1 eq "P" ? "Clients" : "clients")/ge;
      s/(?<![Xx]-)([Pp])roxy-[Uu]ser/($1 eq "P" ? "Client" : "client")/ge;
      s/\b([Aa])n? proxy user(?!s)/$1 client/g;
      s/Proxy [Uu]sers/Clients/g;
      s/Proxy [Uu]ser/Client/g;
      s/proxy users/clients/g;
      s/proxy user/client/g;
    ' -- "$file"

    # Prose wraps "proxy user" across a line break, which the line-by-line
    # pass above cannot see: the word moves to the second line.
    case "$file" in
      *.md | *.adoc | *.ex | *.exs | *.heex)
        perl -0777 -pi -e 's/ ?([Pp])roxy([ \t]*\n[ \t#*>\/-]*)users\b/$2 . ($1 eq "P" ? "Clients" : "clients")/ge; s/ ?([Pp])roxy([ \t]*\n[ \t#*>\/-]*)user\b/$2 . ($1 eq "P" ? "Client" : "client")/ge' -- "$file"
        ;;
    esac
  done
}

# --- caller -----------------------------------------------------------------

# "caller" stays where it is the generic word: a pipeline that calls
# another, the process that called, the code that called.
CALLER_GENERIC='Pipelines\.Callers|Callers\.|callers_of|callers_in|callers_reaching|ScopedEnv|CallHarness|caller_pid|caller_ref|caller_monitor|send_caller|dispatch_to_caller|__CALLER__|caller_env|caller_module|trigger_caller|message_caller|async_caller|caller_chain|caller_override|walk_callers|indirect_callers|run_callers|called by|GenServer\.(call|reply)|callee'

# What marks a file as being about who sent the request.
CALLER_SENDER='auth_info|C(aller|lient)Limits|(caller_key|client_ref)|C(aller|lient)Groups|C(aller|lient)Networks|Recorded(Caller|Client)|(caller|client)_group|(caller|client)_scope|caller_name|signed[ -]in|sign-in|usage plan|CallerAssertion|ClientIdentityToken|AssertCaller|PassClientIdentity|\$\{(caller|client)\.|req\.(caller|client)|(caller|client)_sign_in|C(aller|lient)Usage'

# The bare word is renamed in a file that is about the sender and holds
# (next to) nothing of the generic meaning.
is_sender_file() {
  local generic sender

  sender=$(grep -cE -- "$CALLER_SENDER" "$1" || true)
  generic=$(grep -cE -- "$CALLER_GENERIC" "$1" || true)

  [ "$sender" -gt 0 ] || return 1
  [ "$generic" -eq 0 ] && return 0
  [ "$generic" -le 3 ] && [ "$sender" -ge $((generic * 5)) ]
}

caller() {
  local file new

  git ls-files -z | { grep -zEi 'caller' || true; } | while IFS= read -r -d '' file; do
    is_kept "$file" && continue
    case "$file" in */callers.ex | */callers_test.exs | */pipelines/callers/*) continue ;; esac

    new=$(printf '%s' "$file" | sed -E '
      s/caller_assertion_keys_tab/signing_keys_tab/g
      s/caller_keys_controller/token_keys_controller/g
      s/caller_signing_key/token_signing_key/g
      s/caller_assertion/client_identity_token/g
      s/assert_caller/pass_client_identity/g
      s/caller_key/client_ref/g
      s/recorded_caller/recorded_client/g
      s/caller_types/client_types/g
      s/caller_(limits|groups?|networks|conditions|usage|facts|scope|sign_in)/client_\1/g
      s/query_builder_caller/query_builder_client/g
    ')
    move "$file" "$new"
  done

  files_matching '[Cc]aller' | while IFS= read -r -d '' file; do
    case "$file" in docs/design/* | docs/RENAME_* | docs/CONFORMANCE_FINDINGS.md) continue ;; esac

    perl -pi -e '
      # The step and its token.
      s/CallerAssertionKeysTab/SigningKeysTab/g;
      s/caller_assertion_keys_tab/signing_keys_tab/g;
      s/caller-assertion-keys-tab/signing-keys-tab/g;
      s/CallerKeysController/TokenKeysController/g;
      s/CallerSigningKey/TokenSigningKey/g;
      s/caller_signing_key/token_signing_key/g;
      s/caller_assertion_keys/token_signing_keys/g;
      s/CallerAssertion/ClientIdentityToken/g;
      s/caller_assertion/client_identity_token/g;
      s/caller-assertion/client-identity-token/g;
      s/AssertCaller/PassClientIdentity/g;
      s/assert_caller/pass_client_identity/g;
      s/assert-caller/pass-client-identity/g;
      s/Assert caller/Pass client identity/g;
      s/Alternera-Caller/Alternera-Client/g;
      s/alternera-caller/alternera-client/g;
      s/(?<![A-Za-z_])sign_caller(?![A-Za-z_])/sign_client_identity/g;

      # The reference a client is counted by, in templates first.
      s/\$\{caller\.key\}/\${client.ref}/g;
      s/caller\.key(?![A-Za-z0-9_])/client.ref/g;
      s/(?<![A-Za-z])caller_key(?![a-z])/client_ref/g;
      s/caller-key/client-ref/g;
      s/CallerKey/ClientRef/g;
      s/\$\{caller\./\${client./g;
      s/(?<=["`])caller\.(id|name|method|subject|issuer|groups|scopes|usage_plan_id|nope|<field>)(?![A-Za-z0-9_(])/client.$1/g;
      s/req\.caller(?![A-Za-z0-9_])/req.client/g;

      # The modules, their functions and settings.
      s/Caller(Limits|Groups|Networks|Conditions|Usage|Facts|Fields|Details|Types|Scope|Group)/Client$1/g;
      s/RecordedCaller/RecordedClient/g;
      s/(?<![A-Za-z])caller_(limits?|limited|groups?|networks?|conditions|usage|facts|fields|labels?|scopes?|sign_in|quota|name|claims|match|term|column|types)(?![a-z])/client_$1/g;
      s/caller-(limits?|groups?|scopes?|usage|sign-in|quota)(?![a-z])/client-$1/g;
      s/(apply|create|recorded|request|refused|proxy|query_builder)_caller(s?)(?![a-z])/$1_client$2/g;
      s/([Pp])er-caller/$1er-client/g;
      s/Caller (group|scope|sign-in|usage|limits)/Client $1/g;
      s/caller (group|scope|sign-in)(?![a-z])/client $1/g;
    ' -- "$file"

    if is_sender_file "$file"; then
      perl -pi -e '
        # The generic word, where a sender file still uses it.
        next if /callers? of\b|callers? (must|should|decides|passes|supplies|handles|owns|is responsible|already|needs to)\b|(returned?|returns|back|up) to (the|its) caller|the caller.s (process|responsibility|mailbox|stack)|calling process/;
        s/(?<![A-Za-z0-9_\$\{])caller\.(id|name|method|subject|issuer|groups|scopes|usage_plan_id|<field>)(?![A-Za-z0-9_(])/client.$1/g;
        # A quoted "caller" is a value (the search field of the recorded
        # sender, the name of a pipeline in a test) and is left.
        s/\.\.callers\b/..clients/g;
        s/(?<![A-Za-z0-9_:.\@\$-])callers(?![A-Za-z0-9_(-])/clients/g;
        s/(?<![A-Za-z0-9_:.@-])(?<!")caller(?![A-Za-z0-9_(-])(?!")/client/g;
        s/(?<![A-Za-z0-9_.])Callers(?![A-Za-z0-9_.])/Clients/g;
        s/(?<![A-Za-z0-9_.])Caller(?![A-Za-z0-9_.])/Client/g;
        s/\b([Aa])n client\b/$1 client/g;
        s/:caller(?![A-Za-z0-9_])/:client/g;
      ' -- "$file"
    fi
  done
}

case "$stage" in
  participants) participants ;;
  entity) entity ;;
  caller) caller ;;
  *)
    echo "usage: scripts/rename_to_clients.sh participants|entity|caller" >&2
    exit 2
    ;;
esac
