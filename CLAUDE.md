# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A Capistrano 3 plugin gem providing server-setup and deploy tasks for Rails apps running on EC2 hosts built from Mercury's hg-packer images (Passenger under systemd, CloudWatch agent, logrotate). Consumers add it to their Capfile with `require "capistrano/hgpacker"`.

## Commands

```sh
bundle install
bundle exec rspec            # ~2s; includes cap --dry-run subprocesses
bundle exec rubocop
gem build capistrano-hgpacker.gemspec
```

`spec.files` comes from `git ls-files`, so new files (including `files/`) must be committed (or at least staged) before they ship in a built gem.

Specs come in four layers:
- `spec/capistrano/hgpacker/` — the plain-Ruby helpers.
- `spec/tasks_spec.rb` — runs `cap --dry-run` in a subprocess against `spec/fixtures/app` (stages `production`, every setting used; `plain`, nothing set; `poolless`, a resque host with the pool service removed) via `spec/support/cap.rb`, and asserts on hook order and the commands each host gets. Dry-run `capture` returns "", so every host looks empty: the "already current, skip" paths can only be tested in the helper specs.
- `spec/verify_app_spec.rb` — runs `files/verify_app.rb` under `ruby -e` with a prelude that fakes ActiveRecord, Redis and Resque, and parses the output with `Verify.parse_app_output`.
- `spec/resque_pool_app_spec.rb` — runs `files/resque-pool-app` under bash with a temp `APPS_ROOT` and a fake `ps` on `PATH`.

Nothing tests the systemd unit files themselves; `systemd-analyze verify` needs Linux.

## Architecture

Boundary: this gem is glue between an app and the hg-packer AMI. The AMI owns the baseline every app shares (Ruby, Postgres client, Passenger, the `deployer` user) and its first-boot `rails-host-init` owns credentials, logrotate, CloudWatch and the `/var/www/<app>` skeleton. This gem owns only what the app declares on top (packages, systemd units/drop-ins for the app's own processes, service restarts). Don't ship app-agnostic defaults or duplicate `rails-host-init`; collect anything that belongs in the AMI in `../planning/rails-fleet-ami/hg-packer-changes.md` instead of changing hg-packer from here.

- `lib/capistrano/hgpacker.rb` is the real entry point: it requires the helpers and `load`s each rake file under `lib/capistrano/tasks/`. A new task file does nothing until it is added there. (`lib/capistrano-hgpacker.rb` is deliberately empty; Bundler.require loads it in the app.)
- Plain-Ruby logic (merging settings, rendering/locating sources, remote-state parsing, manifest and drift) lives in `lib/capistrano/hgpacker/*.rb` so it can be specced without SSH. Keep the rake files thin.
- `hgpacker/servers.rb` + `hgpacker_servers` (top of `tasks/hgpacker.rake`) — stage-file helper that looks up EC2 instances with the `aws` CLI and turns each one's `Roles` tag (roles joined with `+`) into a `server` call. `DEPLOY_HOSTS` (instance ids, from the deploy workflow) selects them, with the id as host; otherwise it discovers by Name or Application/Environment tags, with host = Name + `host_suffix` (the developer's ssh alias). `DEPLOY_ROLES` is not read. Cap specs put `spec/support/fake_aws/aws` on `PATH`.
- `tasks/hgpacker.rake` — defaults, `hgpacker:setup` (`required_packages` + `host_files`, hooked after `deploy:check`), `hgpacker:check`.
- `tasks/services.rake` — `hgpacker:restart`, hooked via `deploy:restart` after `deploy:publishing`.
- `tasks/resque.rake` — `hgpacker:resque:check_stale`, hooked `before :deploy`, and `hgpacker:resque:start`, hooked `after "deploy:failed"`.
- `tasks/verify.rake` — `hgpacker_check` and `hgpacker:verify` (`checks`, `report`); `hgpacker/verify.rb` holds the Recorder and parsing. The in-app checks are `files/verify_app.rb`, piped to `bin/rails runner -` because consumers have the gem in the development group; it must stay read-only. `/up`, ALB and `/cable` checks belong to the deploy workflow, not here.
- `tasks/doctor.rake` + `hgpacker/doctor.rb` — `hgpacker:doctor`, hooked `after "doctor"`: read-only config checks over a `Context` snapshot (so they spec without Capistrano), exit 1 on any FAIL. `hgpacker_servers` records its call in `Servers.call`/`Servers.declared` (not `set`: cap's doctor flags unknown settings) and, only when a doctor task was requested, swallows a lookup error so doctor can report it.
- `files/` — default host-file sources. `resque-pool@.service` and `resque-pool-app` came from thoth's hosts (commit 9ed6cdd); keep later changes to them minimal and deliberate, since thoth's adoption is checked by diffing against that baseline.
- Helpers are `def`s inside namespace blocks, which makes them global methods on the Rake DSL; prefix them `hgpacker_`.
- Defaults are set in tasks hooked `after "load:defaults"`. Host files and services each have a gem default setting (`hgpacker_default_*`) and an app setting (`hgpacker_*`) merged over it by key, with `nil` removing a default.

## Configurable settings

See README.md: `:required_packages`, `:hgpacker_host_files`, `:hgpacker_resque_memory`, `:hgpacker_user_memory`, `:hgpacker_services`, `:hgpacker_manifest_path`, and the `:hgpacker_verify_*` settings.

## Conventions

Rubocop config (`.rubocop.yml`): double-quoted strings, `%r{}` regexps, `# frozen_string_literal: true`, no block-param spacing (`{|f| ... }`), Metrics and line-length cops disabled.
