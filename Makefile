# Resolve the GitHub token from a per-identity env var derived from the
# local git identity (e.g. "alexander-gesinn" -> GH_TOKEN_ALEXANDER_GESINN),
# falling back to GH_API_TOKEN for contributors who haven't migrated yet.
GH_USER := $(shell git config user.name)
GH_TOKEN_VAR := GH_TOKEN_$(shell echo $(GH_USER) | tr '[:lower:]-' '[:upper:]_')
GH_TOKEN := $(or $($(GH_TOKEN_VAR)),$(GH_API_TOKEN))

.PHONY: all
all:

compose = docker compose $(COMPOSE_ARGS)
compose-run = $(compose) run --rm
compose-exec = $(compose) exec -T
compose-cp = docker compose cp
wiki-exec = $(compose-exec) wiki

# ======== Build ========

.PHONY: build
build:
	$(compose) build

# ======== Develop ========

.PHONY: bash
bash:
	$(compose) exec wiki bash

# ======== Run ========

.PHONY: sqlite-up
sqlite-up:
	$(compose) up -d

.PHONY: mysql-up up
mysql-up up:
	MYSQL_HOST=mysql $(compose) --profile mysql up -d

.PHONY: wait-for-wiki
wait-for-wiki:
	$(compose-run) wait-for-wiki

.PHONY: show-status
show-status:
	$(compose) ps

.PHONY: show-logs
show-logs:
	$(compose) logs -f || exit 0

.PHONY: stop
stop:
	$(compose) stop

.PHONY: down
down:
	$(compose) down

.PHONY: destroy
destroy:
	$(compose) down --volumes --remove-orphans

# ======== ELN adapter (local test setup, see README) ========

# Sandbox accounts of the local test wiki only (same values as in docker-compose.yml). MediaWiki requires bot passwords
# of at least 32 characters from [0-9a-w].
ELN_BOT_PASSWORD ?= 0123456789abcdef0123456789abcdef
ELN_TESTER_PASSWORD ?= sandbox-eln-tester-pw-0123

.PHONY: eln-sandbox
eln-sandbox: wait-for-wiki
	$(wiki-exec) php maintenance/createAndPromote.php ElnBot $(ELN_BOT_PASSWORD) --bot || true
	$(wiki-exec) php maintenance/createAndPromote.php ElnTester $(ELN_TESTER_PASSWORD) || true
	$(wiki-exec) php maintenance/createBotPassword.php --appid adapter \
		--grants basic,highvolume,editpage,createeditmovepage ElnBot $(ELN_BOT_PASSWORD) || true

# ======== Backstop ========

backstop = $(compose-run) backstop --config backstop.config.js

.PHONY: backstop-test
backstop-test: wait-for-wiki
	$(backstop) test

.PHONY: backstop-approve
backstop-approve:
	$(backstop) approve

# ======== Backup ========

backup = $(compose) pull backup && $(compose-run) backup

.PHONY: create-backup
create-backup: wait-for-wiki
	$(backup) create

.PHONY: restore-backup
restore-backup: wait-for-wiki
	$(backup) restore

# ======== Lint ========

# Pinned so that new linter rules arrive as a reviewable update, not by surprise.
# renovate: datasource=docker depName=koalaman/shellcheck-alpine
SHELLCHECK_IMAGE := koalaman/shellcheck-alpine:v0.12.0

.PHONY: lint
lint: lint-dockerfile lint-sh lint-compose

.PHONY: lint-dockerfile
lint-dockerfile:
	docker run --rm -i hadolint/hadolint:v2.15.1 < context/Dockerfile

.PHONY: lint-sh
lint-sh:
	docker run --rm -v $(PWD):/mnt:ro $(SHELLCHECK_IMAGE) shellcheck \
	  /mnt/dev-helpers/outdated.sh

.PHONY: lint-compose
lint-compose:
	docker compose -f docker-compose.yml config --quiet

# ======== Dependencies ========

# Lists pinned dependencies (extensions, composer packages, images) of
# context/Dockerfile and docker-compose.yml that have a newer upstream version.
# Options via OUTDATED_ARGS, e.g. make outdated OUTDATED_ARGS="--all".
OUTDATED_ARGS ?=
.PHONY: outdated
outdated: require-GH_TOKEN
	@GH_TOKEN="$(GH_TOKEN)" ./dev-helpers/outdated.sh $(OUTDATED_ARGS)

.PHONY: require-GH_TOKEN
require-GH_TOKEN:
ifndef GH_TOKEN
	$(error No GitHub token found. Set $(GH_TOKEN_VAR) (derived from git config user.name "$(GH_USER)") or GH_API_TOKEN as a fallback.)
endif

# ======== CI ========

.PHONY: ci
ci: lint down build
	$(MAKE) with-ci destroy mysql-up disable-opcache restore-backup backstop-test
	$(MAKE) with-ci destroy
	$(eval COMPOSE_ARGS = )

.PHONY: with-ci
with-ci:
	$(eval COMPOSE_ARGS = -p docker-smw-lablsk-ci)

.PHONY: disable-opcache
disable-opcache:
	$(wiki-exec) disable-opcache.sh

