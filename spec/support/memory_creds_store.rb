# In-memory stand-in for Parameter Store, for these specs only (apps keep their own).
# put changes a value, to fake a rotation or a _reload marker change; delete removes one.
class MemoryCredsStore
  def initialize(values = {})
    @values = values.dup
  end

  def fetch_path(path)
    @values.select { |name, _| name.start_with?("#{path}/") }
  end

  def fetch_value(name)
    @values[name]
  end

  def put(name, value)
    @values[name] = value.to_s
  end

  def delete(name)
    @values.delete(name)
  end

  def missing(name)
    raise Wilbertils::Creds::Missing, "#{name} is not in the MemoryCredsStore"
  end

  def inspect
    "#<#{self.class.name} count=#{@values.size}>"
  end
  alias to_s inspect
end
