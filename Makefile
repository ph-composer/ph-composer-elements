.PHONY: ci syntax lint test surfaces rbz integration integration-composer composer

# `.ruby-version` pins 3.2.2; CI runs the same targets on 2.7.2 (SketchUp 2023, the floor) too.
RUBY := $(shell rbenv which ruby 2>/dev/null || command -v ruby)
BUNDLE := $(shell dirname $(RUBY))/bundle
RUBY_FILES := ph_composer_elements.rb $(shell find ph_composer_elements tests tools -name '*.rb')

ci: syntax lint surfaces test

syntax:
	@for f in $(RUBY_FILES); do $(RUBY) -wc $$f >/dev/null || exit 1; done; echo "syntax: ok"

# Rubocop is a developer tool; without bundler it prints a named skip. CI installs it.
lint:
	@if [ -x "$(BUNDLE)" ] && $(BUNDLE) check >/dev/null 2>&1; then \
	  $(BUNDLE) exec rubocop; \
	else \
	  echo "lint: skipped, rubocop is not installed (run 'bundle install')"; \
	fi

# Shipped code writes nothing to the Ruby Console but its one load diagnostic.
surfaces:
	@$(RUBY) tools/check_surfaces.rb

test:
	@$(RUBY) -w -Itests tests/all_tests.rb

# Inside PH-Composer's own code, from a ph-composer-skp checkout (AGPL, never vendored here):
#   make composer COMPOSER=../ph-composer-skp
composer:
	@test -n "$(COMPOSER)" || { echo "composer: set COMPOSER to a ph-composer-skp checkout"; exit 1; }
	@COMPOSER="$(COMPOSER)" $(RUBY) -Itests tests/composer/seam_test.rb

# Against a running local PH-Elements stack; see tests/integration/local_stack.rb. Not part of `ci`.
integration:
	@$(RUBY) -w tests/integration/local_stack.rb

# The same stack through PH-Composer's own code; see tests/integration/composer_stack.rb.
integration-composer:
	@test -n "$(COMPOSER)" || { echo "integration-composer: set COMPOSER to a ph-composer-skp checkout"; exit 1; }
	@COMPOSER="$(COMPOSER)" $(RUBY) tests/integration/composer_stack.rb

# A local `.rbz` for Extension Manager > Install Extension. Not a release.
rbz:
	@rm -rf build && mkdir -p build
	@zip -qr build/ph_composer_elements.rbz ph_composer_elements.rb ph_composer_elements -x '*.DS_Store'
	@echo "build/ph_composer_elements.rbz"
