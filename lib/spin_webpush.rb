# frozen_string_literal: true

module SpinWebpush
  VERSION = "0.1.0"

  @init_count = (@init_count || 0) + 1

  def self.init_count
    @init_count
  end

  # Format a trimmed label with an exclamation mark.
  # Raises ArgumentError when the input is nil or blank.
  def self.label(name)
    raise ArgumentError, "name must be a non-empty String" unless name.is_a?(String)

    trimmed = name.strip
    raise ArgumentError, "name must not be blank" if trimmed.empty?

    trimmed.upcase + "!"
  end

  # Join non-empty tokens with a separator while preserving Unicode characters.
  def self.join_tags(tags, separator = " · ")
    raise ArgumentError, "tags must be an Array" unless tags.is_a?(Array)

    cleaned = []
    tags.each do |tag|
      next if tag.nil?

      text = tag.to_s.strip
      cleaned << text unless text.empty?
    end
    cleaned.join(separator)
  end
end
