require 'logger'
require 'wilbertils/creds/snapshot'
require 'wilbertils/creds/ssm_store'
require 'wilbertils/creds/verifier'

module Wilbertils
  # Credentials kept in AWS SSM Parameter Store.
  #
  # Config files hold references such as
  #   password: "ssm:/example/creds/myapp/carriers/acme/password"
  # and code calls Wilbertils::Creds.resolve(config) to swap them for values.
  #
  # Each process reads every parameter under <prefix>/<app>/ once (load!)
  # and keeps them in memory. To make running processes re-read without a
  # deploy or restart, change <prefix>/<app>/_reload to any new value. A
  # process checks it on its first use of a credential once
  # reload_check_interval seconds have passed since its last check. The check
  # runs in that caller, and any other thread that needs a credential
  # meanwhile waits for it, so every answer after a check falls due comes from
  # a checked read.
  module Creds
    REF = %r{\Assm:(/[A-Za-z0-9_.\-/]+)\z}.freeze
    REF_IN_TEXT = %r{ssm:(/[A-Za-z0-9_.\-/]+)}.freeze
    MARKER_SEGMENT = '_reload'.freeze
    TASKS = File.expand_path('tasks/creds.rake', __dir__)

    class Error < StandardError; end
    class Missing < Error; end
    class NotConfigured < Error; end

    @load_mutex = Mutex.new

    class << self
      attr_reader :app, :prefix, :logger, :reload_check_interval, :ref_files

      # prefix:                root of every app's parameters, e.g. '/example/creds'
      # app:                   this app's path segment under prefix
      # region:                AWS region for the SSM clients (defaults to the SDK's own lookup)
      # reload_check_interval: seconds between checks of the _reload marker
      # ref_files:             files that hold ssm: refs, checked by `rake creds:verify` and by the first load!
      # on_error:              optional callable, given errors from _reload checks and their re-reads
      # store:                 anything with fetch_path, fetch_value and missing; specs pass an in-memory one
      def configure(app:, prefix:, region: nil, logger: nil, reload_check_interval: 900, ref_files: [], on_error: nil, store: nil)
        @app = app.to_s
        @prefix = prefix.to_s.chomp('/')
        @logger = logger
        @reload_check_interval = reload_check_interval
        @ref_files = Array(ref_files)
        @on_error = on_error
        @store = store || SsmStore.new(region: region)
        # A caller waits on every _reload check, so checks use a client that gives up sooner.
        @check_store = store || SsmStore.new(region: region, client_options: SsmStore::CHECK_CLIENT)
        @snapshot = @next_check_at = nil
        self
      end

      def store
        @store or raise NotConfigured, 'Wilbertils::Creds.configure has not been called'
      end

      # Replaces the store that load! and the _reload checks read from.
      def store=(store)
        @store = @check_store = store
        @snapshot = @next_check_at = nil
      end

      def configured?
        !@app.nil? && !@prefix.nil? && !@store.nil?
      end

      def loaded?
        !@snapshot.nil?
      end

      def ref?(value)
        value.is_a?(String) && REF.match?(value)
      end

      def marker_name(for_app = app)
        "#{app_path(for_app)}/#{MARKER_SEGMENT}"
      end

      # Reads every parameter for this app. Safe to call more than once; only the
      # first call reads. Raises if AWS can't be reached, so a process fails at
      # start rather than on its first despatch. A ref in ref_files that the read
      # didn't return is reported (see check_refs) but doesn't stop the start.
      def load!
        ensure_configured!
        loaded = nil
        @load_mutex.synchronize do
          next if @snapshot

          @snapshot = loaded = read_snapshot(store)
          schedule_next_check
          log(:info, "loaded #{loaded.size} creds for #{app}")
        end
        check_refs(loaded) if loaded
        self
      end

      # Re-reads now, whatever the marker says.
      def reload!
        ensure_configured!
        @load_mutex.synchronize do
          @snapshot = read_snapshot(store)
          schedule_next_check
          log(:info, "reloaded #{@snapshot.size} creds for #{app}")
        end
        self
      end

      # Returns a copy of obj with every "ssm:<name>" string replaced by its value.
      # Hashes and arrays are walked; anything else is returned as is. Every ref
      # in one call is answered from the same read, so a re-read landing midway
      # can't pair an old username with a new password.
      def resolve(obj)
        snapshot = nil
        substitute(obj) { |name| value_from(snapshot ||= current_snapshot, name) }
      end

      # The value of one parameter, e.g. get('/example/creds/myapp/carriers/acme/password').
      # Only this app's parameters are loaded; any other name raises Missing.
      # Each call returns a fresh copy, so a caller that changes it changes it for no one else.
      def get(name)
        value_from(current_snapshot, name)
      end
      alias [] get

      # Names of every loaded parameter (no values).
      def names
        load! unless loaded?
        @snapshot.names
      end

      # Call in a forked child (e.g. unicorn after_fork). Keeps the snapshot and the
      # parent's next check time, so a child forked after that time has passed checks
      # on its first use. Drops the parent's SSM connections and lock.
      def after_fork!
        @load_mutex = Mutex.new
        [store, check_store].uniq.each { |s| s.reset_client! if s.respond_to?(:reset_client!) }
        self
      end

      # Clears state between specs.
      def reset!
        @app = @prefix = @logger = @store = @check_store = @snapshot = @on_error = @next_check_at = nil
        @reload_check_interval = 900
        @ref_files = []
        @load_mutex = Mutex.new
        self
      end

      # <prefix>/<app>, the path this app's parameters live under.
      def app_path(for_app = app)
        "#{prefix}/#{for_app}"
      end

      # A one-line summary for logs and consoles; never includes values.
      def status
        "app=#{@app.inspect} loaded=#{loaded?} count=#{@snapshot&.size || 0}"
      end

      private

      def ensure_configured!
        raise NotConfigured, 'Wilbertils::Creds.configure has not been called' unless configured?
      end

      def check_store
        @check_store || store
      end

      def substitute(obj, &lookup)
        case obj
        when Hash then obj.transform_values { |value| substitute(value, &lookup) }
        when Array then obj.map { |value| substitute(value, &lookup) }
        when String
          match = REF.match(obj)
          match ? yield(match[1]) : obj
        else obj
        end
      end

      def value_from(snapshot, name)
        snapshot.fetch(name) { store.missing(name) }.dup
      end

      # The snapshot to answer from: loads it on first use and runs the _reload
      # check once one is due.
      def current_snapshot
        load! unless loaded?
        check_marker if check_due?
        @snapshot
      end

      # Runs once per process, after the first read. A parameter deleted or renamed
      # since the deploy's creds:verify would otherwise surface only when a job
      # first needs it, so the names missing from the read are logged and passed
      # to on_error (names only). It doesn't raise: one missing credential
      # shouldn't stop a process that every other credential works for, and
      # resolving the missing ref still raises Missing in the caller that needs it.
      # Runs after the lock is released, so an on_error hook that uses
      # credentials can't deadlock, and against the snapshot load! just read, so
      # a reload! landing during the scan can't mix two reads into one report.
      def check_refs(snapshot)
        return if ref_files.empty?

        missing = Verifier.new(ref_files).names.reject { |name| resolvable?(snapshot, name) }
        return if missing.empty?

        error = Missing.new("#{missing.size} ssm: ref(s) in #{app}'s ref_files were not in the read " \
                            "(deleted, moved or not readable): #{missing.join(', ')}")
        log(:error, error.message)
        notify(error)
      rescue StandardError => e
        log(:error, "creds ref check for #{app} failed: #{e.class}: #{e.message}")
      end

      # Whether resolving name from snapshot would answer rather than raise Missing;
      # asks the store too, so a test store that stands in for absent names passes.
      def resolvable?(snapshot, name)
        value_from(snapshot, name)
        true
      rescue Missing
        false
      end

      # The marker is read before the values, so a marker change made while the
      # values are being read triggers another reload later rather than being missed.
      def read_snapshot(from)
        marker = from.fetch_value(marker_name)
        values = from.fetch_path(app_path)
        values.reject! { |name, _| name.split('/').last.start_with?('_') }
        Snapshot.new(values, marker)
      end

      # Runs in the caller that finds a check due. Any other thread that needs a
      # credential meanwhile waits on the lock, then finds the check done. On
      # failure the values in memory stay in use and the next check is an interval
      # away. on_error hears of problems only once the lock is released and the
      # next check is scheduled, so a hook that uses credentials can't deadlock.
      def check_marker
        failure = gone = nil
        @load_mutex.synchronize do
          next unless check_due? # another thread checked while this one waited

          begin
            gone = reload_if_marker_changed
          rescue StandardError => e
            failure = e
            log(:error, "creds reload check for #{app} failed, keeping current values: #{e.class}: #{e.message}")
          ensure
            schedule_next_check
          end
        end
        notify(failure) if failure
        report_gone(gone) if gone&.any?
      end

      # Re-reads when the marker differs from the one seen at the last read. A
      # name the re-read doesn't return (deleted, moved or no longer readable)
      # keeps the value already loaded, so a running process never loses a
      # credential it has; returns those names.
      def reload_if_marker_changed
        return if check_store.fetch_value(marker_name) == @snapshot.marker

        fresh = read_snapshot(check_store)
        gone = @snapshot.names - fresh.names
        @snapshot = gone.empty? ? fresh : @snapshot.merge(fresh)
        log(:info, "#{marker_name} changed; reloaded #{fresh.size} creds for #{app}")
        gone
      end

      def report_gone(gone)
        error = Missing.new("the re-read after #{marker_name} changed did not return #{gone.size} of the loaded creds " \
                            "for #{app}; keeping their loaded values (e.g. #{gone.first})")
        log(:warn, error.message)
        notify(error)
      end

      # A failing on_error hook is logged, not raised: its caller is answering
      # from memory and mustn't fail because of the hook.
      def notify(error)
        @on_error&.call(error)
      rescue StandardError => e
        log(:error, "creds on_error hook failed: #{e.class}: #{e.message}")
      end

      def check_due?
        @next_check_at.nil? || now >= @next_check_at
      end

      def schedule_next_check
        @next_check_at = now + reload_check_interval
      end

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def log(level, message)
        logger&.public_send(level, "[Wilbertils::Creds] #{message}")
      end
    end
  end
end
