# Needs only the Xcode Command Line Tools (`xcode-select --install`).
BIN := .build/release/applewtf

.PHONY: build install uninstall status clean

build:
	swift build -c release
	codesign --force --sign - --identifier local.applewtf $(BIN)

install: build
	$(BIN) install

uninstall:
	"$(HOME)/Library/Application Support/applewtf/applewtf" uninstall

status:
	"$(HOME)/Library/Application Support/applewtf/applewtf" status

clean:
	rm -rf .build
