# Load from an app's Rakefile or lib/tasks with:
#   load Wilbertils::Creds::TASKS
# The app's :environment task must call Wilbertils::Creds.configure.
namespace :creds do
  desc 'Check every ssm: ref in this app resolves in Parameter Store (prints names only)'
  task verify: :environment do
    ok = Wilbertils::Creds::Verifier.new(Wilbertils::Creds.ref_files).run($stdout)
    abort 'creds:verify failed' unless ok
  end
end
