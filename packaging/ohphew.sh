#!/bin/sh
# The "ohphew" command of the Homebrew package. "ohphew ui" puts the app into ~/Applications, where Spotlight finds it and
# where it stays in one place across updates (Open at Login needs that), and opens it. Everything else is the command line.
src="@APP@"
[ "$1" = ui ] || exec "$src/Contents/MacOS/ohphew" "$@"
app="$HOME/Applications/OhPhew.app"
if ! cmp -s "$src/Contents/MacOS/ohphew" "$app/Contents/MacOS/ohphew"; then
  if [ -e "$app" ]; then osascript -e 'quit app id "local.ohphew"' >/dev/null 2>&1; sleep 1; fi
  mkdir -p "$HOME/Applications" && rm -rf "$app" && ditto "$src" "$app" || exit 1
fi
exec open "$app"
