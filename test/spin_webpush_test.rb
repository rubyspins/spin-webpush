# frozen_string_literal: true

require "spin_webpush"

puts "version=#{SpinWebpush::VERSION}"
puts "init_count=#{SpinWebpush.init_count}"
puts "ascii=#{SpinWebpush.label("ruby")}"
puts "trimmed=#{SpinWebpush.label("  spinel  ")}"
puts "unicode=#{SpinWebpush.label("ルビー ruby")}"
puts "tags=#{SpinWebpush.join_tags(["ruby", "", "  ", "ルビー", nil, "native"])}"
puts "empty_tags=#{SpinWebpush.join_tags([])}"

begin
  SpinWebpush.label("   ")
  puts "blank_error=missed"
rescue ArgumentError => e
  puts "blank_error=#{e.message}"
end

begin
  SpinWebpush.label(nil)
  puts "nil_error=missed"
rescue ArgumentError => e
  puts "nil_error=#{e.message}"
end
