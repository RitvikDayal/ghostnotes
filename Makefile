.PHONY: setup test test-slow test-app selftest lint app install uninstall fixtures

setup:
	cd worker && uv sync
	@command -v ffmpeg >/dev/null || echo "WARNING: ffmpeg missing — brew install ffmpeg"

test:
	cd worker && uv run pytest -v

test-slow:
	cd worker && uv run pytest -v -m slow

test-app:
	bash app/scripts/test.sh

# Records 8 s through the installed app and prints both sides' levels.
selftest:
	open -n -W ~/Applications/GhostNotes.app --args --selftest /tmp/ghostnotes-selftest.json && cat /tmp/ghostnotes-selftest.json

lint:
	cd worker && uv run ruff check ghostnotes_worker tests && uv run ruff format --check ghostnotes_worker tests

fixtures:
	cd worker && uv run python tests/fixtures/make_fixture.py

app:
	bash app/scripts/build.sh

install: app
	bash app/scripts/bundle.sh

# Quits the app and moves it and its relaunch agent to the Trash; recordings and notes stay.
uninstall:
	bash app/scripts/uninstall.sh
