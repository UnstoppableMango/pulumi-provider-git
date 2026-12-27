# The root VERSION file is the single source of truth. release-please rewrites
# it on every bump, and flake.nix reads the same file.
VERSION := $(shell tr -d '[:space:]' < VERSION)
LDFLAGS := -X github.com/UnstoppableMango/pulumi-provider-git/provider/pkg/version.Version=v$(VERSION)
TFGEN := ./bin/pulumi-tfgen-git

# Codegen targets need the pulumi CLI and its language plugins, so run them
# from `nix develop`. Their output is committed: the nix build reads the
# schema and every SDK out of the git-tracked source tree.
FAKE_GO_MOD = printf 'module fake_$(1)_module // Exclude this directory from Go tools\n\ngo 1.17\n' > sdk/$(1)/go.mod

build:
	nix build .#

update:
	nix flake update

check lint:
	nix flake check

format fmt:
	nix fmt

generate: tfgen generate_nodejs generate_python generate_go generate_dotnet

# VERSION is a prerequisite because it is baked into the binary through
# LDFLAGS, and from there into every SDK. Without it a stale binary left over
# from before a bump keeps emitting the old version and `make generate` looks
# like a no-op.
$(TFGEN): VERSION provider/*.go provider/go.* provider/cmd/pulumi-tfgen-git/*.go
	cd provider && go build -ldflags "$(LDFLAGS)" -o ../$(TFGEN) ./cmd/pulumi-tfgen-git

# Run from provider/ so the bridge can `go list -m` the upstream module and
# pull its docs and examples into the schema. The SDK targets below must run
# from the repo root instead, since they read provider/cmd/.../schema.json
# relative to the working directory.
tfgen: $(TFGEN)
	cd provider && ../$(TFGEN) schema --out ./cmd/pulumi-resource-git
	cd provider && VERSION=v$(VERSION) go generate ./cmd/pulumi-resource-git/...

# tfgen wipes sdk/nodejs before writing it (the bridge's cleanDir), lockfile
# included, so a plain `npm install --package-lock-only` afterwards re-resolves
# every transitive dependency against the live registry and the codegen CI job
# fails whenever upstream publishes anything. Carrying the committed lock across
# the regeneration keeps those pins: npm only re-resolves what package.json
# actually changed, and Renovate's lock file maintenance owns the rest.
generate_nodejs: $(TFGEN)
	lock=$$(mktemp) \
		&& { cp sdk/nodejs/package-lock.json "$$lock" 2>/dev/null || rm -f "$$lock"; } \
		&& $(TFGEN) nodejs --out sdk/nodejs \
		&& { [ ! -f "$$lock" ] || mv "$$lock" sdk/nodejs/package-lock.json; }
	$(call FAKE_GO_MOD,nodejs)
	cd sdk/nodejs && npm install --package-lock-only --no-audit --no-fund

generate_python: $(TFGEN)
	$(TFGEN) python --out sdk/python
	$(call FAKE_GO_MOD,python)
	# A symlink, not a copy: pyproject.toml points `readme` at this path and
	# PyPI renders the root README, but a copy silently goes stale whenever
	# README.md is edited alone, which the codegen CI job then fails on. tfgen
	# writes its own README.md here first, so this replaces it every run.
	ln -sfn ../../README.md sdk/python/README.md

generate_go: $(TFGEN)
	$(TFGEN) go --out sdk/go
	cd sdk && go mod tidy

generate_dotnet: $(TFGEN)
	$(TFGEN) dotnet --out sdk/dotnet
	$(call FAKE_GO_MOD,dotnet)

# Regenerates nix/dotnet-deps.json, the nuget lock buildDotnetModule consumes.
# Needed whenever the .NET SDK's package references change.
nuget_deps:
	nix build .#sdk-dotnet.passthru.fetch-deps
	./result nix/dotnet-deps.json

# Rewrites npmDepsHash in flake.nix. The hash covers sdk/nodejs/package-lock.json
# itself, not just the tarballs it resolves to, so a version bump alone changes
# it and `nix flake check` fails with a fixed-output hash mismatch. Run after
# anything that rewrites the lock file, `make generate` included.
npm_deps:
	hash=$$(prefetch-npm-deps sdk/nodejs/package-lock.json) \
		&& sed -i "s|npmDepsHash = \".*\";|npmDepsHash = \"$$hash\";|" flake.nix

# Rewrites the provider's vendorHash in flake.nix (the first, unprefixed one; the
# Go SDK's is `go.vendorHash`). It covers provider/go.sum, so every Go
# dependency bump changes it. An empty hash makes the build fail and report the
# real one.
vendor_hash:
	sed -i 's|^\(            vendorHash = \)".*";|\1"";|' flake.nix
	hash=$$(nix build .# 2>&1 | sed -n 's/^ *got: *//p' | head -1) \
		&& [ -n "$$hash" ] \
		&& sed -i "s|^\(            vendorHash = \)\"\";|\1\"$$hash\";|" flake.nix

# The Node.js SDK as an npm tarball, for consumers that can only `npm install`
# or `bun install` (the Pulumi Kubernetes Operator's workspace pod, for one).
# goreleaser runs this as a hook and attaches the result to the release next to
# the plugin archives, inside the signed checksum list. The package root is the
# compiled bin/, as with Pulumi's own SDKs.
sdk_nodejs_tarball:
	cd sdk/nodejs && npm ci --ignore-scripts && npm run build
	cp sdk/nodejs/package.json sdk/nodejs/README.md LICENSE THIRD_PARTY_NOTICES sdk/nodejs/bin/
	rm -rf sdk/nodejs/dist && mkdir -p sdk/nodejs/dist
	npm pack ./sdk/nodejs/bin --pack-destination sdk/nodejs/dist

.PHONY: build update check lint format fmt generate tfgen \
	generate_nodejs generate_python generate_go generate_dotnet \
	nuget_deps npm_deps vendor_hash sdk_nodejs_tarball
