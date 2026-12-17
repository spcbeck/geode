SHARDS_ENV := $(if $(wildcard shard.override.yml),SHARDS_OVERRIDE=shard.override.yml,)

.PHONY: dev-install build build-dev test watch watch-release check-updates verify-deps sync sync-local install-hooks uninstall-hooks bench bench-small

dev-install:
	@if [ ! -f shard.override.yml ] && [ -f shard.override.yml.example ]; then \
		cp shard.override.yml.example shard.override.yml; \
	fi
	SHARDS_OVERRIDE=shard.override.yml shards install

build:
	$(SHARDS_ENV) shards build --release

build-dev:
	$(SHARDS_ENV) shards build

test:
	$(SHARDS_ENV) crystal spec

watch:
	crystal run scripts/watch_dev.cr

watch-release:
	crystal run scripts/watch_dev.cr -- --release

check-updates:
	crystal run scripts/sync_subpackages.cr -- --check

verify-deps:
	crystal run scripts/sync_subpackages.cr -- --verify

sync:
	crystal run scripts/sync_subpackages.cr

sync-local:
	crystal run scripts/sync_subpackages.cr -- --local

install-hooks:
	./scripts/install_sibling_hooks.sh --install

uninstall-hooks:
	./scripts/install_sibling_hooks.sh --uninstall

bench:
	crystal run --release benchmarks/run.cr -- --scale medium

bench-small:
	crystal run --release benchmarks/run.cr -- --scale small --warmup 1 --runs 3
