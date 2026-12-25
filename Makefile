EMACS ?= emacs
GO ?= go
PYTHON ?= python3
VERSION := 0.4.0
PKG := wa4e-$(VERSION)
LISP := wa4e-metrics.el wa4e-bridge.el wa4e-bidi.el wa4e-media.el wa4e-outbox.el wa4e-compose.el wa4e-snooze.el wa4e-attention.el wa4e-threads.el wa4e-reader.el wa4e-headers.el wa4e-open.el wa4e-diagnostics.el wa4e-ai.el wa4e.el
ERT := $(sort $(wildcard tests/*-tests.el))
# Release allowlist. Keep site loaders, settings, caches and test code out.
SOURCE := $(LISP) wa4e-pkg.el Makefile README.md LICENSE wa4e-ssh
HELPERS := $(addprefix python/wa4e_,attention.py cache.py client.py keyboard.py media.py server.py)
BRIDGE := $(addprefix bridge/,LICENSE go.mod go.sum cache.go extract.go fixture.go lock.go main.go media.go proto.go search.go store.go wa.go)
PACKAGE_DIR ?= dist
BATCH := $(EMACS) -Q --batch -L . --eval '(setq load-prefer-newer t)'

.PHONY: all build check test test-el test-go test-python demo package test-package
all: build
build: bin/wa-bridge

bin/wa-bridge: Makefile $(wildcard bridge/*.go) bridge/go.mod bridge/go.sum
	mkdir -p bin
	cd bridge && CGO_ENABLED=1 $(GO) build -buildvcs=false -trimpath -ldflags "-s -w -X main.version=$(VERSION)" -o ../$@ .

check:
	$(BATCH) --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile $(LISP)

test: test-go test-python test-el test-package
test-python:
	$(PYTHON) -B -m unittest discover -s tests -p 'test_*.py'
test-go:
	cd bridge && CGO_ENABLED=1 $(GO) test -buildvcs=false ./...

test-el: build check
	$(BATCH) $(foreach f,$(ERT),-l $(f)) -f ert-run-tests-batch-and-exit

demo: build
	$(EMACS) -Q -L . -l wa4e -f wa4e-demo

package: $(SOURCE) $(HELPERS) $(BRIDGE) test/fixtures/synthetic.json
	$(PYTHON) -I -B build_package.py "$(PACKAGE_DIR)/$(PKG).tar" $^

test-package: package
	$(PYTHON) -B tests/package_smoke.py "$(PACKAGE_DIR)/$(PKG).tar" "$(EMACS)"
