require 'cgi'
require 'erb'
require 'json'
require 'uri'

module Wilbertils
  # Masks credentials in content that is about to be logged. It works on a copy.
  #
  #   LogRedactor.redact(content)
  #
  # masks by name: hash fields (e.g. password, Authorization), parameters in a URL or form
  # (e.g. ?token=abc) and headers in Net::HTTP's debug output.
  #
  #   LogRedactor.redact(content) { account.secret }
  #
  # also masks that value wherever it appears, for bodies that are already serialized (JSON, XML).
  # It is a block so that failing to look it up can't raise from the caller's own error handling.
  #
  #   LogRedactor.redact(content, ->(name, value) { name == 'pin' })
  #
  # also masks the fields and parameters that the app picks out itself.
  class LogRedactor
    MASK = '[FILTERED]'.freeze

    SENSITIVE_NAME = Regexp.union(
      /passw/i, /secret/i, /token/i, /authori[sz]ation/i, /credential/i, /shared[_-]?key/i, /api[_-]?key/i, /\Aauth\z/i,
      /\Aclient[_-]?id\z/i, /\Auser[_-]?id\z/i, # these are API keys for some providers
      /\A(?:set-)?cookie\z/i
    ).freeze

    # A parameter's name can be nested and encoded, e.g. user[password] or user%5Bpassword%5D.
    PARAM_NAME = /[\w.%\[\]-]+/.freeze
    # A form is either the whole string or a part in quotes, which has its own quotes and backslashes escaped, e.g. the
    # body of a request in Net::HTTP's debug output.
    FORM = /\A#{PARAM_NAME}=.*\z|(?<=")(?<!\\")#{PARAM_NAME}=(?:[^"\\]|\\.)*(?=")/m.freeze
    # A URL or form that is encoded itself, e.g. because it is a parameter. %3D is the = in it, or %253D when it is
    # encoded twice.
    ENCODED = /(?<![^&\s"\\<>=])[^&\s"\\<>=]*%(?:25)*3D[^&\s"\\<>]*/i.freeze

    # These capture a name, a separator and a value. In a form, or anything that was encoded, only & ends a value.
    # Elsewhere the parameter can be inside quotes, a sentence or an XML element. Only a closing tag ends the value
    # there, because a < or > can be part of it.
    FORM_PARAM = /(?<=\A|[?&;">])(#{PARAM_NAME})(=)(\s*[^&\s][^&]*)/.freeze
    PARAM = /(?<=\A|[?&;">])(#{PARAM_NAME})(=)((?:[^&\s"\\<]|<(?!\/))+)/.freeze
    # Net::HTTP prints line breaks escaped, and each header of a response by itself.
    HEADER = /(?<=\\n|-> ")([\w-]+)(: )(.+?)(?=\\r\\n|\z)/.freeze

    # Masking anything shorter wherever it appears would make the log unreadable.
    MIN_PART_LENGTH = 4

    # A parameter can hold a URL that has parameters of its own. What is nested deeper than this is masked without
    # looking at it, so that odd content can't take seconds or overflow the stack.
    MAX_NESTING = 5

    # No keyword arguments: with them, redact(password: 'x') would raise instead of taking the hash as the content.
    def self.redact(content, also = nil)
      new(block_given? ? yield : nil, also).mask(content)
    rescue StandardError, SystemStackError => e # content that contains itself is a SystemStackError
      # Logging must never stop the caller's work, nor fall back to the unmasked content.
      "[content not logged, redaction failed: #{e.class}]"
    end

    def initialize(secrets, also)
      @secrets = secrets_pattern(secrets)
      @also = also
    end

    def mask(value)
      case value
      when Hash   then value.to_h { |name, v| [mask(name), sensitive?(name, v) ? hide(v) : mask(v)] }
      when Array  then value.map { |v| mask(v) }
      when String then mask_text(value)
      else mask_object(value)
      end
    end

    private

    # The known secrets go first: masking by name would cut a secret with a & in it short, and leave its end visible.
    def mask_text(text)
      text = utf8(text)
      text = text.gsub(@secrets, MASK) if @secrets
      text = text.gsub(FORM) { |form| mask_named(form, FORM_PARAM) }
      mask_named(mask_named(mask_encoded(text), PARAM), HEADER)
    end

    # What is encoded stays exactly as it was when there is nothing to mask in it.
    def mask_encoded(text, nesting = 0)
      text.gsub(ENCODED) do |encoded|
        next MASK if nesting == MAX_NESTING
        decoded = utf8(CGI.unescape(encoded))
        masked = mask_encoded(mask_named(decoded, FORM_PARAM), nesting + 1)
        masked == decoded ? encoded : CGI.escape(masked).gsub(CGI.escape(MASK), MASK)
      end
    end

    def mask_named(text, pattern, nesting = 0)
      text.gsub(pattern) do
        name, separator, value = $1, $2, $3
        masked = nesting == MAX_NESTING || sensitive?(CGI.unescape(name), value)
        "#{name}#{separator}#{masked ? MASK : mask_named(value, PARAM, nesting + 1)}"
      end
    end

    # Anything else (e.g. a symbol) is logged as its inspect.
    def mask_object(value)
      return value unless @secrets
      text = utf8(value.inspect)
      text.match?(@secrets) ? text.gsub(@secrets, MASK) : value
    end

    def sensitive?(name, value)
      utf8(name.to_s).split(/[\[\]]+/).any? { |part| SENSITIVE_NAME.match?(part) || @also&.call(part, value) }
    end

    # Blank values and commas are left as they are, so the log shows when a credential, or a part of it, is missing.
    def hide(value)
      case value
      when Hash  then value.to_h { |name, v| [mask(name), hide(v)] }
      when Array then value.map { |v| hide(v) }
      when nil   then nil
      else utf8(value.to_s).gsub(/[^,\s][^,]*/, MASK)
      end
    end

    def secrets_pattern(secrets)
      values = Array(secrets).compact.flat_map { |secret| with_parts(utf8(secret.to_s).strip) }.reject(&:empty?)
      return if values.empty?
      # Longest first, so a secret is never left partly visible by a shorter one matching inside it.
      forms = values.flat_map { |value| encodings(value) }.uniq.sort_by { |form| -form.length }
      # %2F and %2f are the same character, and so are \u00E9 and \u00e9.
      Regexp.new(forms.map { |form| Regexp.escape(form).gsub(/%(?:25)*\h\h|\\\\u\h{4}/) { |code| "(?i:#{code})" } }.join('|'))
    end

    # One field can hold several credentials, separated by commas. A comma can also be part of the secret itself, which
    # can leave a part of only a letter or so.
    def with_parts(secret)
      [secret, *secret.split(',').map(&:strip).select { |part| part.length >= MIN_PART_LENGTH }]
    end

    # The forms a value can take once it is inside a JSON, XML or url encoded body.
    def encodings(value)
      url_encoded = [CGI.escape(value), ERB::Util.url_encode(value), URI.encode_www_form_component(value)]
      [
        value,
        value.to_json[1..-2],
        JSON.generate(value)[1..-2],
        JSON.generate(value, ascii_only: true)[1..-2],
        CGI.escapeHTML(value),
        CGI.escapeHTML(value).gsub('&#39;', '&apos;'),
        value.encode(xml: :text),
        *url_encoded,
        *url_encoded.map { |form| CGI.escape(form) } # in a URL that is encoded itself
      ]
    end

    # Content and secrets have to be valid and in the same encoding to be compared.
    def utf8(string)
      string = string.dup.force_encoding(Encoding::UTF_8) if string.encoding == Encoding::BINARY
      string.encode(Encoding::UTF_8, invalid: :replace, undef: :replace).scrub
    end

    # Wraps the IO given to Net::HTTP#set_debug_output, which prints whole requests, headers included.
    class DebugOutput
      def initialize(io)
        @io = io
      end

      def <<(text)
        @io << LogRedactor.redact(text)
        self
      end
    end
  end
end
