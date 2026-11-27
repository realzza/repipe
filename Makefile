PREFIX ?= $(HOME)/.local

repipe: repipe.swift
	swiftc -O repipe.swift -o repipe

# Copies the binary to $(PREFIX)/bin and starts `repipe watch` at login from there.
install: repipe
	mkdir -p $(PREFIX)/bin
	cp repipe $(PREFIX)/bin/repipe
	$(PREFIX)/bin/repipe install

uninstall:
	-$(PREFIX)/bin/repipe uninstall
	rm -f $(PREFIX)/bin/repipe

clean:
	rm -f repipe

.PHONY: install uninstall clean
