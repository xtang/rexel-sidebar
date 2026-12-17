EMACS      ?= emacs
EMACSFLAGS ?=

XDG_CACHE_HOME ?= $(HOME)/.cache
COMPAT_DIR     ?= $(firstword $(wildcard $(HOME)/.emacs.d/lib/compat) $(XDG_CACHE_HOME)/compat)
GHOSTEL_DIR    ?= $(firstword $(wildcard $(HOME)/.emacs.d/lib/ghostel) $(XDG_CACHE_HOME)/ghostel)
WEBSOCKET_DIR  ?= $(firstword $(wildcard $(HOME)/.emacs.d/lib/websocket) $(XDG_CACHE_HOME)/emacs-websocket)
REXEL_DIR      ?= $(firstword $(wildcard $(HOME)/.emacs.d/lib/rexel) $(XDG_CACHE_HOME)/rexel)
LINT_ELPA_DIR  ?= $(XDG_CACHE_HOME)/rexel-sidebar-lint-elpa
LINT_DEPS_STAMP := $(LINT_ELPA_DIR)/.deps-installed

LOAD_PATH = -L "$(COMPAT_DIR)" -L "$(WEBSOCKET_DIR)" -L "$(GHOSTEL_DIR)/lisp" -L "$(REXEL_DIR)/lisp" -L .
PKG       = rexel-sidebar

.PHONY: all byte-compile test lint package-lint checkdoc internals clean

all: byte-compile test lint

$(COMPAT_DIR):
	git clone --depth 1 https://github.com/emacs-compat/compat.git "$@"

$(GHOSTEL_DIR):
	git clone --depth 1 https://github.com/dakra/ghostel.git "$@"

$(WEBSOCKET_DIR):
	git clone --depth 1 https://github.com/ahyatt/emacs-websocket.git "$@"

$(REXEL_DIR):
	git clone --depth 1 https://github.com/dakra/rexel.git "$@"

$(PKG).elc: $(PKG).el | $(COMPAT_DIR) $(GHOSTEL_DIR) $(WEBSOCKET_DIR) $(REXEL_DIR)
	$(EMACS) --batch $(EMACSFLAGS) -Q $(LOAD_PATH) \
		--eval "(setq byte-compile-error-on-warn t)" -f batch-byte-compile $<

byte-compile: $(PKG).elc

test: $(PKG).elc
	$(EMACS) --batch $(EMACSFLAGS) -Q $(LOAD_PATH) -L test \
		-l ert -l test/$(PKG)-test.el \
		-f ert-run-tests-batch-and-exit

lint: byte-compile package-lint checkdoc internals

$(LINT_DEPS_STAMP): Makefile | $(GHOSTEL_DIR) $(REXEL_DIR)
	$(EMACS) --batch $(EMACSFLAGS) -Q \
		--eval "(setq package-user-dir \"$(LINT_ELPA_DIR)\")" \
		--eval "(require 'package)" \
		--eval "(add-to-list 'package-archives '(\"melpa\" . \"https://melpa.org/packages/\") t)" \
		--eval "(package-initialize)" \
		--eval "(package-refresh-contents)" \
		--eval "(package-install 'package-lint)" \
		--eval "(package-install 'websocket)" \
		--eval "(package-install-file (expand-file-name \"$(GHOSTEL_DIR)/lisp/ghostel.el\"))" \
		--eval "(package-install-file (expand-file-name \"$(REXEL_DIR)/lisp/rexel.el\"))"
	@touch $@

package-lint: $(LINT_DEPS_STAMP) $(PKG).el
	$(EMACS) --batch $(EMACSFLAGS) -Q \
		--eval "(setq package-user-dir \"$(LINT_ELPA_DIR)\")" \
		--eval "(package-initialize)" \
		--eval "(require 'package-lint)" \
		-f package-lint-batch-and-exit $(PKG).el

checkdoc: $(PKG).el
	$(EMACS) --batch $(EMACSFLAGS) -Q \
		--eval "(require 'checkdoc)" \
		--eval "(let ((sentence-end-double-space nil) \
		              (checkdoc-verb-check-experimental-flag nil) \
		              (ok t)) \
		  (ignore-errors (kill-buffer \"*Warnings*\")) \
		  (let ((inhibit-message t)) \
		    (checkdoc-file \"$(PKG).el\")) \
		  (when (get-buffer \"*Warnings*\") \
		    (setq ok nil) \
		    (with-current-buffer \"*Warnings*\" (message \"%s\" (buffer-string)))) \
		  (unless ok (kill-emacs 1)))"

internals: $(PKG).el test/$(PKG)-test.el
	@found=$$(grep -noE '(rexel|ghostel)(-[a-z0-9]+)*--[A-Za-z0-9*?/<>=!+_:%&~^-]+' $^ \
	    | grep -vE ':(rexel-sidebar(-test)?--)'); \
	if [ -n "$$found" ]; then \
	  printf '%s\n' "$$found" "internal rexel/ghostel symbols in use"; \
	  exit 1; \
	fi

clean:
	rm -f $(PKG).elc test/$(PKG)-test.elc
