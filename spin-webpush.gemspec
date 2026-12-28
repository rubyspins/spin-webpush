# frozen_string_literal: true

require_relative "lib/spin_webpush"

Gem::Specification.new do |spec|
  spec.name = "spin-webpush"
  spec.version = SpinWebPush::VERSION
  spec.authors = ["SpinWebPush contributors"]
  spec.summary = "Web Push for CRuby and Spinel"
  spec.description = "Web Push message encryption (RFC 8291), VAPID (RFC 8292) and delivery over " \
                     "Net::HTTP. No dependencies. Compiles natively with Spinel."
  spec.license = "MIT"
  spec.homepage = "https://github.com/rubyspins/spin-webpush"
  spec.metadata = { "rubygems_mfa_required" => "true",
                   "changelog_uri" => "https://github.com/rubyspins/spin-webpush/blob/main/CHANGELOG.md",
                   "source_code_uri" => "https://github.com/rubyspins/spin-webpush" }
  spec.required_ruby_version = ">= 3.2"

  # Explicit file list works before the first git commit and ships both require spellings.
  spec.files = [
    "CHANGELOG.md",
    "LICENSE",
    "README.md",
    "spin.toml",
    "spin-webpush.rb",
    "spin_webpush.rb",
    *Dir.glob("lib/**/*.rb", base: __dir__).sort,
    *Dir.glob("sig/**/*.rbs", base: __dir__).sort
  ].uniq
  spec.require_paths = ["lib"]
  # rbs -I sig validate checks the signatures in sig/ (bin/verify runs it).
  spec.add_development_dependency "rbs", ">= 3.4", "< 5"
end
