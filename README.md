# Wilbertils

Wilberforce project utility belt

## Installation

Add this line to your application's Gemfile:

    gem 'wilbertils'

And then execute:

    $ bundle

Or install it yourself as:

    $ gem install wilbertils

## Live Local Wilbertils Updates in Docker
Builds will pickup the current dev wilbertils with the COPY command, no changes required.
Run docker commands with local wilbertils rather than the gem add `--env DEVELOPMENT=true` to commands (bundling local updates to wilbertils versions for example):
`docker compose run --env DEVELOPMENT=true wilberforce bundle lock --conservative --update aws-sdk`

## Usage

TODO: Write usage instructions here

## Masking credentials in logs (`Wilbertils::LogRedactor`)

`Wilbertils::LogRedactor.redact(content)` returns a copy of a hash, array or string that is safe to
log. Credentials become `[FILTERED]` and everything else stays as it is.

- By name: hash fields such as `password`, `client_secret` and `Authorization`, and parameters in a
  URL or form, also when that is encoded itself.
- By value: return a secret from a block and it is masked wherever it appears, e.g. in a JSON or XML
  body: `redact(body) { account.secret }`.
- Fields only your app has: pass a callable, e.g. `redact(content, ->(name, value) { name == 'pin' })`.

It never raises: if the content can't be masked, it returns a placeholder.

For `Net::HTTP` debug output, use
`http.set_debug_output(Wilbertils::LogRedactor::DebugOutput.new($stdout))`. It masks by name only, so a
credential in a JSON or XML body still shows.

## Credentials (`Wilbertils::Creds`)

Credentials live in AWS SSM Parameter Store, not in git. Each value is a SecureString at
`<prefix>/<app>/<group>/<credential>/<field>`, and config files hold refs:

```yaml
ACME:
  transport: ftp
  username: "ssm:/example/creds/myapp/carriers/acme/username"
  password: "ssm:/example/creds/myapp/carriers/acme/password"
```

- `Wilbertils::Creds.configure(app:, prefix:, region:, logger:, ref_files:)` in the app's initializer,
  e.g. `configure(app: 'myapp', prefix: '/example/creds')`.
- `Wilbertils::Creds.resolve(config)` returns a copy with every ref replaced by its value, all
  from the same read; `Wilbertils::Creds.get(name)` returns one value. Both hand out copies, so a
  caller that changes a value changes it for no one else.
- Each process reads its app's parameters once (`load!`, called at boot by long-running processes)
  and keeps them. To make running processes re-read without a restart, change
  `<prefix>/<app>/_reload` to any new value in the console. A process checks the marker on its
  first use of a credential once `reload_check_interval` (default 15 minutes) has passed since its
  last check, and re-reads only if the marker changed.
  - The check runs in the caller, which waits for the marker read (about a tenth of a second) and,
    when the marker changed, the re-read (several seconds for a few hundred parameters, which are
    read 10 per call). Any other thread that needs a credential meanwhile waits for it too, so
    every answer after a check falls due comes from a checked read, however long the process was
    idle.
  - So every process uses the new values from its first use after the interval. When rotating,
    keep the old credential working at least `reload_check_interval` plus a few minutes (20
    minutes with the default interval).
  - A re-read that doesn't return a name the process has loaded (deleted, moved or no longer
    readable) keeps that value, logs a warning and calls `on_error`.
  - `on_error` is called after the check has finished; an error raised by the hook is logged,
    never passed to the caller.

  Forking servers call `Wilbertils::Creds.after_fork!` in each child (e.g. unicorn's `after_fork`).
  A child forked more than an interval after the parent loaded checks on its first use.
- `rake creds:verify` checks every ref in the `ref_files` given to `configure` exists in Parameter Store
  (names only, never values). Load it with `load Wilbertils::Creds::TASKS` in the app's `Rakefile` or
  `lib/tasks/*.rake`; it runs after the app's `:environment` task, which must call `configure`.
  With no `ref_files` it checks nothing and passes. It scans the files' text, so an `ssm:/…` in a
  comment is checked too; write refs as full literal paths, since built ones (`"ssm:#{x}/…"`) are skipped.
- The first `load!` in each process makes the same check against what it just read, so a parameter
  deleted or renamed since the deploy is reported when a process starts, not when a job first needs
  it. Missing names (never values) are logged at error and passed to `on_error` as a
  `Wilbertils::Creds::Missing`; the process still starts, and only resolving a missing ref raises.
- Calls to Parameter Store time out after 2 seconds to connect and 5 to read, with up to 3
  attempts (adaptive retries, which also back off if Parameter Store throttles), so an
  unreachable Parameter Store fails a `load!` in under 20 seconds rather than hanging for minutes.
  `_reload` checks and their re-reads, which a caller waits on, use a client that gives up sooner:
  2 attempts of up to 0.5 seconds to connect and 0.5 to read, so each call fails within about 3
  seconds (`SsmStore::CHECK_CLIENT`).
- A process that has loaded keeps its values whenever a later read fails: a failed `_reload`
  check logs, calls `on_error` and retries at the next check, and `load!` never reads again once
  loaded (so a forking server's master keeps its copy for every worker it starts). While Parameter
  Store is unreachable, the call that runs a check waits up to about 3 seconds for it to fail,
  once per process per interval, then carries on with those values.
- The gem only reads; give the key the app runs with read access only.
- In specs, pass `configure(store:)` an object with `fetch_path(path)` (name => value under path), `fetch_value(name)` (nil if absent) and `missing(name)` (raise or return a stand-in), so they never call AWS.

Adding a credential: put each value in Parameter Store (console or
`aws ssm put-parameter --type SecureString --name <name> --value <value>`), then add the ref
to the config. Never commit a literal value.

## Contributing

1. Fork it
2. Create your feature branch (`git checkout -b my-new-feature`)
3. Commit your changes (`git commit -am 'Add some feature'`)
4. Push to the branch (`git push origin my-new-feature`)
5. Create new Pull Request

## Ruby Version

Wilbertils should work with any version of Ruby from the other MF repositories. We can not pin it's version down exactly as sometimes the projects are slightly out of sync.
