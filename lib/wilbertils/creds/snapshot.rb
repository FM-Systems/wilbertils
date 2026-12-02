module Wilbertils
  module Creds
    # The values read for one app, plus the _reload marker seen when they were read.
    # inspect and to_s never show values.
    class Snapshot
      attr_reader :marker

      def initialize(values, marker)
        @values = values.dup.freeze
        @marker = marker
        freeze
      end

      def fetch(name, &block)
        @values.fetch(name, &block)
      end

      def names
        @values.keys
      end

      def size
        @values.size
      end

      # newer's values and marker, plus any name only this snapshot has, at its value here.
      def merge(newer)
        Snapshot.new(@values.merge(newer.values), newer.marker)
      end

      def inspect
        "#<#{self.class.name} count=#{size}>"
      end
      alias to_s inspect

      protected

      attr_reader :values
    end
  end
end
