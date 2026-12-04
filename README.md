# capistrano-hgpacker

Glue between a Rails app and the hg-packer AMI it is deployed to with Capistrano.

The AMI provides the baseline every app shares: Ruby, the Postgres client, Passenger
and `passenger@.service`, the `deployer` user, and (via first-boot `rails-host-init`)
the `/var/www/<app>` skeleton, credentials, logrotate and CloudWatch. This gem lets
the app declare what it needs on top of that baseline (system packages, systemd
units and drop-ins for its own processes, which services to restart) and applies
it on every deploy.

Anything every app needs belongs in hg-packer, not in this gem's defaults.

Requires Capistrano 3 and Ruby 3.1+ on the machine running `cap`.

## Install

```ruby
# Gemfile
group :development do
  gem "capistrano-hgpacker", github: "mercuryanalytics/capistrano-hgpacker", tag: "v0.12.1", require: false
end
```

In the Capfile, add the require alongside the other plugin requires, where the
Capfile that `cap install` generated keeps them:

```ruby
# Capfile
require "capistrano/setup"
require "capistrano/deploy"
# ...

require "capistrano/bundler"
require "capistrano/rails/migrations"
require "whenever/capistrano"
require "capistrano/hgpacker"

# Load custom tasks from `lib/capistrano/tasks` if you have any defined
Dir.glob("lib/capistrano/tasks/*.rake").each {|r| import r }
```

Anywhere after `require "capistrano/deploy"` works: the gem hooks tasks that
file defines, and fails to load before them. Grouping it with the other plugins
keeps the app's changes to the generated Capfile in one place.

The gem restarts Passenger itself through `deploy:restart`. Remove
`require "capistrano/passenger"` from the Capfile: it adds its own action to
`deploy:restart`, so keeping it (even with `passenger_restart_*` settings pointed
at systemd) restarts Passenger twice. Remove any local `deploy:restart` actions
that restart the same services.

### Roles

The gem acts on three roles: `:web` (Passenger), `:resque` (the resque pool), and
every release host (packages, and any host file or service with `roles: :all`).
Give the `resque` role only to hosts that should run workers.

### Servers from the deploy workflow

Hosts are EC2 instances, and their Capistrano roles come from each instance's `Roles`
tag (role names joined with `+`, e.g. `web+app+db`; tag values cannot contain commas).
`hgpacker_servers` looks the tags up and declares the servers:

```ruby
# config/deploy/production.rb
hgpacker_servers host_suffix: ".us-east-1", user: "deployer"
```

It picks the instances one of two ways, and reads tags the same way in both:

- **`DEPLOY_HOSTS` set** (instance ids, comma-separated; what hg-terraform's deploy
  workflow exports): those instances, with the instance id as the host. `DEPLOY_ROLES`
  is no longer read.
- **Otherwise** (a developer running `cap production deploy`): instances tagged
  `Application=<:application>` and `Environment=<stage>`, or those whose `Name` tag is in
  `names: %w[aws0 aws1]`. The host is the `Name` tag plus `host_suffix`, so it matches
  your `~/.ssh/config` alias (`aws0-next` becomes `aws0-next.us-east-1`).

Lookups run the `aws` CLI, so a laptop needs it installed and signed in (SSO). It fails
if no instance is found, a matching instance isn't running (stopped, stopping or pending;
terminated ones are ignored), a named instance isn't found, an instance has no `Name` tag
(laptop path), or an instance has no `Roles` tag and `default_roles` is empty.

An instance with no `Roles` tag gets `web`, `app` and `db`, Capistrano's base roles,
which suits a single box that runs everything. Roles from other gems or the app
(`resque`, `cron`, ...) are never defaulted: put them on the `Roles` tag, or a stage can
pass `default_roles: %w[web app db resque]`. `default_roles: []` makes the tag mandatory.
Server options such as `user:` pass through.

Because the roles live on the instance, changing what a box does (say, adding
`resque`) is a tag change followed by a deploy, not an app commit.

## What runs when

| Hook | Task | Does |
|---|---|---|
| `before deploy` | `hgpacker:resque:check_stale` | Fails the deploy if a resque-pool master on a `:resque` host is older than the last release cutover |
| `after deploy:check` | `hgpacker:setup` | `required_packages`, then `host_files` |
| `after deploy:publishing` | `deploy:restart` → `hgpacker:restart` | `systemctl enable` and the configured verb for each service |
| `after deploy:failed` | `hgpacker:resque:start` | `systemctl start resque-pool@<app>` on its hosts, unless removed from `:hgpacker_services` |

Every task can also be run by hand:

| Task | Does |
|---|---|
| `hgpacker:setup` | `hgpacker:required_packages` then `hgpacker:host_files` |
| `hgpacker:required_packages` | Install any missing `:required_packages` |
| `hgpacker:host_files` | Install changed host files, `daemon-reload` if needed, rewrite the manifest |
| `hgpacker:restart` | Enable each service and apply its verb |
| `hgpacker:resque:check_stale` | The stale-master check |
| `hgpacker:resque:start` | Start `resque-pool@<app>` on `:resque` hosts |
| `hgpacker:check` | Compare the configured files, each host's manifest, and the files on the host; print every disagreement and fail if there is any |
| `hgpacker:doctor` | The config checks above; hooked after Capistrano's `doctor` |
| `hgpacker:verify` | The smoke test below: `hgpacker:verify:checks`, then `hgpacker:verify:report` |

`hgpacker:check` compares content digests only; a changed mode or owner is not
reported (the next deploy fixes it anyway).

## Settings

### `:required_packages`

The system packages the app needs beyond the AMI's baseline (e.g. `libvips`,
`imagemagick`). Default `[]`. Installed on every release host with `apt-get`, and
only when one is missing (`apt-get update` runs first in that case):

```ruby
append :required_packages, "libvips", "poppler-utils"
```

Packages are never removed; taking one off the list leaves it installed.

### `:hgpacker_host_files`

A hash of `destination => { source:, mode: "0644", owner: "root:root", roles: :all }`.
`source` is an absolute path, or is looked up in the app's `config/hgpacker/`
first, then the gem's `files/`; a source found in neither fails the deploy.
Only `.erb` sources are rendered; they can call `fetch` for any setting. A file is installed
only when its digest, mode, or owner differs on the host; `daemon-reload` follows
when anything under `/etc/systemd/` changed.

App entries merge over the gem's defaults by destination; an app entry set to
`nil` removes the default. Wrap the hash in a lambda when it needs another
setting, such as the app name in a drop-in path:

```ruby
set :hgpacker_host_files, -> {
  {
    "/etc/systemd/system/caduceus@.service" => { source: "caduceus@.service.erb", roles: :app },
    "/etc/systemd/system/passenger@#{fetch(:application)}.service.d/10-env.conf" => { source: "passenger-env.conf", roles: :web },
    "/etc/systemd/system/resque-pool-watchdog@.timer" => nil
  }
}
```

Defaults:

| Destination | Roles |
|---|---|
| `/etc/systemd/system/resque-pool@.service` | `:resque` |
| `/usr/local/bin/resque-pool-app` (0755) | `:resque` |
| `/etc/systemd/system/resque-pool-watchdog@.service` and `.timer` | `:resque` |
| `/etc/systemd/system/resque-pool@<app>.service.d/10-memory.conf`, only when `:hgpacker_resque_memory` is set | `:resque` |
| `/etc/systemd/system/user-<uid>.slice.d/10-memory.conf`, only when `:hgpacker_user_memory` is set | its `roles:` |

### `:hgpacker_resque_memory`

`set :hgpacker_resque_memory, high: "3G", max: "4G"` installs a drop-in on `:resque`
hosts setting `MemoryHigh`/`MemoryMax` for `resque-pool@<app>`. Either key may be
left out. Unset (the default), no drop-in is installed.

### `:hgpacker_user_memory`

`set :hgpacker_user_memory, high: "6G", roles: :cron` installs
`/etc/systemd/system/user-<uid>.slice.d/10-memory.conf` on the hosts in `roles:` (default
`:all`), setting `MemoryHigh`/`MemoryMax` on the deploy user's slice. That slice holds the
user's SSH sessions and cron jobs, not services, so it limits operator consoles and
scheduled rake tasks. `uid:` is the deploy user's uid (default 1001, the `deployer` on the
hg-packer AMI). Either limit may be left out; prefer `high:` alone, which throttles and
never kills. Unset (the default), nothing is installed.

### `:hgpacker_services`

A hash of `unit => { roles: :all, verb: "reload-or-restart", enable: true, in:, wait: }`,
merged over the defaults the same way as host files. `in:`/`wait:` go to SSHKit's
`on` (e.g. `in: :sequence, wait: 5`). Services run one at a time, in order: the
defaults first, then the app's additions; each finishes on all its hosts before
the next starts. Defaults:

| Unit | Roles | Verb |
|---|---|---|
| `resque-pool@<app>` | `:resque` | `reload-or-restart` |
| `resque-pool-watchdog@<app>.timer` | `:resque` | `start` |
| `passenger@<app>` | `:web`, in sequence, 5 s apart | `reload-or-restart` |

The resque pool restarts first, so a failed Passenger restart cannot leave the
old pool running a release that `deploy:cleanup` may later prune.
The cost: a failed Passenger restart leaves new-release workers behind old-release
web processes until the next deploy.

```ruby
set :hgpacker_services, -> { { "caduceus@#{fetch(:application)}" => { roles: :app } } }
```

Only `deploy:restart` is hooked, plus `hgpacker:resque:start` on `deploy:failed`.
That start follows this hash: removing `resque-pool@<app>` skips it, and its
`roles` pick the hosts. A failed start warns rather than raising, so the app's own
`deploy:failed` hooks still run.
Any other service that must stop around migrations or start again on
`deploy:failed` keeps those hooks in the app. Removing a service
from the hash does not stop or disable it on the host.
### `:hgpacker_manifest_path`

Default `/etc/hgpacker/<app>.manifest`, in `sha256sum` format (`sha256sum --check`
reads it). Each deploy rewrites it to list the files configured for that host.
A file dropped from the configuration is left on the host, not deleted; the deploy
that drops it warns once, and after that the manifest no longer mentions it.
Remove such a file by hand.

## Resque pool

`resque-pool@<app>` is a oneshot unit: `up` starts a new manager that INTs any
old one (hot swap), and `down` sends QUIT and returns, so in-flight jobs finish.
`OOMPolicy=continue` keeps one OOM-killed worker from draining the pool.
Because a oneshot cannot use `Restart=`, `resque-pool-watchdog@<app>.timer`
reloads the unit every minute when it is active but `resque-pool-app <app> status`
exits 3. Status exit codes: 0 running, 3 not running, 4 no `config/resque-pool.yml`
(nothing expected).

To use it, an app needs the `resque-pool` gem in its bundle, a
`config/resque-pool.yml`, and the `resque` role on its worker hosts. Logs go to
`shared/log/resque-pool.{stdout,stderr}.log`. Run `resque-pool-app <app> status`
on a host to see the managers.

The wrapper finds Ruby through `/usr/local/bin/rails-ruby`, which hg-packer AMIs
from Phase 2 on provide. On an older AMI, create it once (adjust the Ruby version
to the one installed):

```sh
sudo ln -s /usr/lib/fullstaq-ruby/versions/3.3.4-jemalloc/bin/ruby /usr/local/bin/rails-ruby
```

## Doctor

`cap <stage> doctor` runs Capistrano's own report, then `hgpacker:doctor`, which checks
that the deploy config suits an AMI built by hg-packer. `cap <stage> hgpacker:doctor`
runs it alone. It is read-only: no SSH, no release needed. It calls the `aws` CLI to find
the stage's hosts, and says so if credentials are missing. It needs only the stage that
you name, so run it once per stage (CI can).

Output follows `cap doctor`'s format: a blue `hgpacker (N checks)` title, a table indented
four spaces with one row per check (name, then `PASS`, `WARN` in yellow or `FAIL` in red, then the reason), the fix for
each warning or failure, then the counts. Every check runs even if another fails. The exit
status is 1 if any check is `FAIL`; `WARN` leaves it 0.

```
hgpacker (12 checks)

    names           PASS application and stages are plain names
    deploy_to       FAIL is "/srv/talaria"
    linked log      WARN log is not in linked_dirs, so it is lost on each release

    deploy_to: remove your :deploy_to, or set it to "/var/www/talaria"
    linked log: append :linked_dirs, "log"

    10 passed, 1 warning(s), 1 failed
```

| Check | `FAIL` (unless noted) when |
|---|---|
| `names` | `:application` or any stage name isn't `[A-Za-z0-9_-]+` |
| `deploy_to` | it isn't `/var/www/<application>` |
| `deploy user` | a server's user isn't `deployer` (or none is set) |
| `passenger` | `capistrano/passenger` is loaded: `passenger:restart` is defined, or a `:passenger_*` setting exists |
| `servers` | the stage has `server`/`role` lines that `hgpacker_servers` didn't declare, or doesn't call it |
| `discovery`, `web role`, `db role` | discovery finds no host, or no host has `web`, or none has `db` (migrations run there; an untagged box defaults to `web`, `app`, `db`) |
| `host names` | a discovered host's `Name` tag isn't a plain hostname |
| `linked log` | `WARN`: `log` isn't in `:linked_dirs` |
| `hard-coded hosts` | `WARN`: an instance id or IP appears in `config/deploy.rb` or the stage file |
| `resque restart` | `WARN`: the app's own config or `lib/capistrano/tasks` restarts `resque-pool@`; the gem already does on `:resque` hosts |

The checks that scan files read `config/deploy.rb`, the stage file and
`lib/capistrano/tasks/*.rake` as text, and skip comment lines. Checks that need a release
(such as `.ruby-version` being left out of it) or the app's code aren't here.

An app that installs its own systemd unit can add its own functioning-check to the smoke
test with a plain Capistrano hook:

```ruby
after "hgpacker:verify:checks", "app:verify_unit"
```

## Smoke test

`cap <stage> hgpacker:verify` checks the infrastructure and platform glue on each
host after an AMI roll. It never touches app behaviour, has no side effects beyond
a ping, and prints no secrets (the in-app script boots the app, so its credentials
are loaded). Run it from a checkout of the deployed ref: otherwise
`checkout matches the deployed release` fails, and `manifest matches` fails too,
with a `skipped:` detail, rather than report false drift. It does not run `deploy:check`.

`hgpacker:verify:checks` runs these on every host, scoped by the host's roles
(its `Roles` tag, or the stage's `default_roles`):

| Check | Passes when |
|---|---|
| `reachable` | the host answers over SSH (an unreachable host fails and skips its remaining checks; other hosts still run) |
| `checkout matches the deployed release` | `git rev-parse HEAD` equals `current/REVISION` |
| `deployer is uid 1001` | `id -u deployer` is 1001 |
| `<unit> is active` / `<unit> is absent` | each `:hgpacker_services` unit for the host's roles is active, and each unit for a role it lacks is not |
| `manifest matches` | `hgpacker:check` finds no drift |
| `no errors in the journal since boot` | `journalctl -b -p err` for the host's units has no lines outside `:hgpacker_verify_journal_ignore` (passes without checking when the host has no units) |
| `database select 1` | `select 1` through the app's own ActiveRecord connection |
| `redis ping` | the app's Redis answers (only if `:hgpacker_verify_redis` is set) |
| `resque workers registered` | a worker on this host is in `Resque.workers` (`:resque` hosts only; enqueues nothing) |

The last three run in the release as one script, `files/verify_app.rb`, piped to
`bin/rails runner -` (the gem is usually in the `development` group, so nothing of
it is on the box). If the script prints no results, one `in-app checks ran` failure
records why. A clean run records a passing `in-app checks ran` row as well.

Checks record a result and carry on; nothing raises. Add your own with
`hgpacker_check` inside `on`, and hook the task in:

```ruby
namespace :thoth do
  task :verify_caduceus do
    on roles(:app) do
      hgpacker_check("caduceus answers", role: "app", timeout: 10) do
        capture(:curl, "-fsS", "http://localhost:4000/ping")
      end
    end
  end
end
after "hgpacker:verify:checks", "thoth:verify_caduceus"
```

The block passes unless it returns `false`/`nil` or raises; a returned String is the
detail. A check that outlasts its timeout fails.

`hgpacker:verify:report` runs last: pretty JSON (one entry per check: `name`,
`host`, `role`, `status`, `detail`, `duration`), then a summary, and exit status 1 if
any check failed or none ran. `HGPACKER_VERIFY_REPORT=<path>` (or
`:hgpacker_verify_report_path`) also writes the JSON to a file.

Left to the deploy workflow, which tests from outside the box: `/up`, ALB target
health, `/cable`, and log delivery to CloudWatch or SigNoz.

| Setting | Default | |
|---|---|---|
| `:hgpacker_verify_timeout` | `30` | seconds per check. The in-app script has three limits: each of its checks gets 1x, the remote `timeout` kills it at 2x, and the `in-app checks ran` check gives up at 3x |
| `:hgpacker_verify_skip` | `[]` | check names to leave out, including the in-app ones. Skipping `reachable` runs the other checks without the SSH gate |
| `:hgpacker_verify_redis` | `nil` | a Ruby expression, evaluated in the app, for an object that answers `ping`, e.g. `"Resque.redis"` |
| `:hgpacker_verify_journal_ignore` | `[]` | regexps for known journal noise |
| `:hgpacker_verify_report_path` | `$HGPACKER_VERIFY_REPORT` | where to write the JSON |

## Host contract

The deploy user needs passwordless sudo for:

- `apt-get update` and `env DEBIAN_FRONTEND=noninteractive apt-get install`
- `install` into every configured destination: by default `/etc/systemd/system`
  (including `*.service.d/` drop-in directories) and `/usr/local/bin`, plus
  `/etc/hgpacker` for the manifest
- `systemctl daemon-reload`, `systemctl enable`, and each configured verb
  (by default `reload-or-restart` and `start`)
- `journalctl` (for `hgpacker:verify`)

It also needs a writable home directory (files are uploaded there before
`install` moves them) and read access to the installed files (`sha256sum`, `stat`).
Narrowing `deployer`'s sudoers in hg-packer must keep these.

## Development

```sh
bundle install
bundle exec rspec
bundle exec rubocop
```

The specs cover the Ruby helpers, the tasks (via `cap --dry-run` against the app in
`spec/fixtures/app`), and `resque-pool-app` (under bash with a fake `ps`).
