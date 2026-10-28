#!/usr/bin/env bash
#
# Renames the `reactive_*` UI component library to `alternera_*`, the part
# of the product rename that scripts/rename_to_alternera.sh leaves behind
# (docs/RENAME_TO_ALTERNERA.md): `<.reactive_button>` becomes
# `<.alternera_button>`, `ReactiveCoreComponents` becomes
# `AlterneraCoreComponents`, and every tracked file whose name starts with
# `reactive_` is moved to the `alternera_` name.
#
# Idempotent: a second run finds nothing to move and nothing to replace.
# A branch cut before both renames is brought across by running the two
# scripts in order on each commit:
#
#   git rebase --exec 'scripts/rename_to_alternera.sh && scripts/rename_reactive_components.sh && git commit -a --amend --no-edit' <pre-rename-main>
#
# What it leaves alone, on purpose:
#
#   * The old product name in any spelling (`Reactive` followed by `Proxy`,
#     `reactive_` followed by `proxy`, `reactive-`): rename_to_alternera.sh
#     owns it, and what is left of it is history the rename keeps on
#     purpose.
#   * Any line carrying the marker `rename:keep`, the line right after it,
#     and every line from `rename:keep-begin` to `rename:keep-end`, as in
#     rename_to_alternera.sh.
#   * This script, the plan and the two scripts' tests.
#   * Files git does not track (deps, _build, node_modules, .specify).
#
# Afterwards run `mix format` and `mix precommit`.

set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

KEEP_FILES=(
  scripts/rename_reactive_components.sh
  scripts/rename_to_alternera.sh
  docs/RENAME_TO_ALTERNERA.md
  test/scripts/rename_reactive_components_test.exs
  test/scripts/rename_to_alternera_test.exs
)

is_kept() {
  local file="$1" keep

  for keep in "${KEEP_FILES[@]}"; do
    [ "$file" = "$keep" ] && return 0
  done

  return 1
}

# --- 1. Paths -------------------------------------------------------------

git ls-files -z | while IFS= read -r -d '' file; do
  base="$(basename "$file")"

  case "$base" in
    reactive_proxy*) continue ;;
    reactive_*) ;;
    *) continue ;;
  esac

  to="$(dirname "$file")/alternera_${base#reactive_}"

  if [ -e "$to" ]; then
    echo "rename_reactive_components: both $file and $to exist; resolve by hand" >&2
    exit 1
  fi

  git mv -- "$file" "$to"
done

# --- 2. Text --------------------------------------------------------------

files=()
while IFS= read -r -d '' file; do
  is_kept "$file" || files+=("$file")
done < <(git grep -zlIP '\breactive_(?!proxy)|Reactive(?!Proxy)[A-Z]' || true)

if [ "${#files[@]}" -eq 0 ]; then
  echo "rename_reactive_components: nothing left to rename"
  exit 0
fi

for file in "${files[@]}"; do
  perl -pi -e '
    $block = 1 if /rename:keep-begin/;
    $kept = $block || $marked || /rename:keep/;
    $marked = /rename:keep(?!-)/;
    $block = 0 if /rename:keep-end/;
    next if $kept;

    s/\breactive_(?!proxy)/alternera_/g;
    s/Reactive(?!Proxy)(?=[A-Z])/Alternera/g;
  ' -- "$file"
done

# --- 3. Alias order -------------------------------------------------------

# `AlterneraProxyWeb.ReactiveButton` sorted after `AlterneraProxyWeb.Layouts`;
# `AlterneraButton` sorts before it, so `credo --strict`
# (Readability.AliasOrder) would refuse a block that was in order. Re-sort
# each run of consecutive `alias` statements in the files rewritten above,
# the same way rename_to_alternera.sh does.
for file in "${files[@]}"; do
  case "$file" in
    *.ex | *.exs) ;;
    *) continue ;;
  esac

  perl -0777 -pi -e '
    sub key {
      my ($stmt) = @_;
      my ($base, $first) = $stmt =~ /alias\s+([\w.]+?)(?:\.\{\s*([\w.]+)|[\s,]|$)/;
      return lc(defined $first ? "$base.$first" : $base);
    }

    my @lines = split /(?<=\n)/;
    my @out;
    my $i = 0;

    while ($i < @lines) {
      if ($lines[$i] =~ /^(\s*)alias\s/) {
        my $indent = $1;
        my @group;

        while ($i < @lines && $lines[$i] =~ /^\Q$indent\Ealias\s/) {
          my $stmt = $lines[$i++];
          my $depth = ($stmt =~ tr/{//) - ($stmt =~ tr/}//);

          while ($i < @lines && ($depth > 0 || $stmt =~ /,[ \t]*\n\z/)) {
            my $line = $lines[$i++];
            $stmt .= $line;
            $depth += ($line =~ tr/{//) - ($line =~ tr/}//);
          }

          push @group, $stmt;
        }

        push @out, sort { key($a) cmp key($b) } @group;
      } else {
        push @out, $lines[$i++];
      }
    }

    $_ = join "", @out;
  ' -- "$file"
done

echo "rename_reactive_components: scanned ${#files[@]} files"
