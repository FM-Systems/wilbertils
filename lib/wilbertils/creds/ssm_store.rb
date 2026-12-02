require 'aws-sdk-ssm'

module Wilbertils
  module Creds
    # Reads parameters in AWS SSM Parameter Store. Credentials come from
    # the SDK's default chain (AWS_ACCESS_KEY_ID/AWS_SECRET_ACCESS_KEY, AWS_PROFILE, ...).
    class SsmStore
      PAGE_SIZE = 10 # the most GetParametersByPath returns per call

      # For load! and reload!, which read everything for an app.
      # Fail in seconds rather than hang for minutes when Parameter Store can't be reached
      # (the SDK defaults allow 15s to connect and 60s to read, per attempt). Three attempts
      # ride out a dropped connection or a 5xx. Adaptive retries also slow down if Parameter
      # Store throttles, which at the default throughput (40 calls/sec for the whole account)
      # can happen when many processes start together.
      CLIENT_DEFAULTS = {
        retry_mode: 'adaptive',
        max_attempts: 3,
        http_open_timeout: 2,
        http_read_timeout: 5
      }.freeze

      # For _reload checks and the re-reads they start, which a caller waits on: each
      # call gives up within about 3 seconds (2 attempts of up to 0.5s to connect and
      # 0.5s to read, with up to 1s between them) rather than about 24. A normal call
      # takes well under 0.5s, and the second attempt rides out a single blip.
      CHECK_CLIENT = {
        max_attempts: 2,
        http_open_timeout: 0.5,
        http_read_timeout: 0.5
      }.freeze

      def initialize(region: nil, client: nil, client_options: {})
        @region = region
        @client = client
        @client_pid = Process.pid if client
        @client_options = client_options
      end

      # name => decrypted value for every parameter under path.
      def fetch_path(path)
        values = {}
        next_token = nil
        loop do
          request = { path: path, recursive: true, with_decryption: true, max_results: PAGE_SIZE }
          request[:next_token] = next_token if next_token
          response = client.get_parameters_by_path(request)
          response.parameters.each { |parameter| values[parameter.name] = parameter.value }
          next_token = response.next_token
          break if next_token.nil? || next_token.empty?
        end
        values
      end

      # One parameter's value, or nil if it doesn't exist.
      def fetch_value(name)
        client.get_parameter(name: name, with_decryption: true).parameter.value
      rescue Aws::SSM::Errors::ParameterNotFound
        nil
      end

      def missing(name)
        raise Missing, "#{name} is not in Parameter Store (or not readable by this AWS user)"
      end

      # A forked process must not share the parent's HTTP connections.
      def reset_client!
        @client = nil
      end

      def client
        if @client.nil? || @client_pid != Process.pid
          @client = Aws::SSM::Client.new(client_config)
          @client_pid = Process.pid
        end
        @client
      end

      def inspect
        "#<#{self.class.name} region=#{@region.inspect}>"
      end
      alias to_s inspect

      private

      def client_config
        CLIENT_DEFAULTS
          .merge(@region ? { region: @region } : {})
          .merge(@client_options)
      end
    end
  end
end
