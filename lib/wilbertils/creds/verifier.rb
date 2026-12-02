module Wilbertils
  module Creds
    # Checks that every ssm: ref in the given files exists for this app.
    # Prints parameter names only, never values.
    class Verifier
      def initialize(files)
        @files = files
      end

      def names
        @files.flat_map { |file| File.read(file).scan(REF_IN_TEXT).flatten }.uniq.sort
      end

      # Returns true when every ref is present.
      def run(io = $stdout)
        Creds.reload!
        snapshot_names = Creds.names
        app_prefix = "#{Creds.app_path}/"
        problems = 0
        names.each do |name|
          status = if !name.start_with?(app_prefix) then 'WRONG APP'
                   elsif snapshot_names.include?(name) then 'OK'
                   else 'MISSING'
                   end
          problems += 1 unless status == 'OK'
          io.puts "#{status.ljust(9)} #{name}"
        end
        io.puts "#{names.size} refs checked in #{@files.size} files, #{problems} problem(s)"
        problems.zero?
      end
    end
  end
end
