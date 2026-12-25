.PHONY: app debug test run cli clean

app:
	@bash scripts/build-app.sh release

debug:
	@bash scripts/build-app.sh debug

run: app
	@open build/WindowTap.app

test:
	@swift test

cli:
	@swift build -c release --product windowtap-cli

clean:
	@rm -rf .build build
