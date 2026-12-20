# frozen_string_literal: true

require "fileutils"
require "open3"
require "tmpdir"

class IndexConsumer
  class Failure < StandardError; end

  def self.verify
    Dir.mktmpdir("spin-index-", "/tmp") { |dir| new(File.realpath(dir)).verify }
  end

  def initialize(dir)
    @root = dir
    @index = File.join(dir, "index")
    @env = {
      "PATH" => ENV.fetch("PATH").split(File::PATH_SEPARATOR).select { |path| path.start_with?("/") }.join(File::PATH_SEPARATOR),
      "HOME" => File.join(dir, "home"),
      "TMPDIR" => dir,
      "LC_ALL" => "C",
      "GIT_CONFIG_GLOBAL" => File::NULL,
      "GIT_CONFIG_NOSYSTEM" => "1",
      "GIT_ALLOW_PROTOCOL" => "file",
      "GIT_AUTHOR_NAME" => "Spin index fixture",
      "GIT_AUTHOR_EMAIL" => "fixture@example.invalid",
      "GIT_COMMITTER_NAME" => "Spin index fixture",
      "GIT_COMMITTER_EMAIL" => "fixture@example.invalid",
      "SPIN_INDEX" => "file://#{@index}",
    }
    FileUtils.mkdir_p(@env.fetch("HOME"))
    repository(@index)
  end

  def verify
    leaf = File.join(@root, "index-leaf")
    package = File.join(@root, "index-example")
    repository(leaf)
    repository(package)
    leaf_ref = release(leaf, "1.0.0", "index_leaf", 'def index_leaf = "from leaf"')
    high_ref = release(package, "1.2.0", "index_example",
                       "require \"index_leaf\"\ndef index_example = \"high \" + index_leaf",
                       'index-leaf = "1.0.0"')
    register(leaf, {"1.0.0" => leaf_ref})
    register(package, {"1.2.0" => high_ref})
    commit(@index)

    warm = consumer("warm")
    lock = verify_lock(warm, high_ref, "1.2.0", leaf_ref)
    run(warm, "spin", "build")
    expect_output(warm, "high from leaf")
    run(warm, "spin", "clean")
    expect_output(warm, "high from leaf", env: {"SPIN_OFFLINE" => "1"})
    check(File.read(lock_path(warm)) == lock, "repeat build changed its lock")

    low_ref = release(package, "1.1.0", "index_example",
                      "require \"index_leaf\"\ndef index_example = \"low \" + index_leaf",
                      'index-leaf = "1.0.0"')
    register(package, {"1.2.0" => high_ref, "1.1.0" => low_ref})
    commit(@index)
    stale = consumer("stale", add: false)
    File.write(File.join(stale, "spin.toml"), "[package]\nname = \"stale\"\n\n[dependencies]\nindex-example = \"1.1.0\"\n")
    run(stale, "spin", "lock", env: {"SPIN_OFFLINE" => "1"}, error: /no release of index-example/)
    run(stale, "spin", "search", "index-example")
    verify_lock(stale, low_ref, "1.1.0", leaf_ref)

    @env["HOME"] = File.join(@root, "cold-home")
    FileUtils.mkdir_p(@env.fetch("HOME"))
    cold = consumer("cold")
    verify_lock(cold, low_ref, "1.1.0", leaf_ref)
    expect_output(cold, "low from leaf")
    warm_lock = File.read(lock_path(warm))
    expect_output(warm, "high from leaf")
    check(File.read(lock_path(warm)) == warm_lock, "a new release moved a compatible lock")

    missing = release(package, "2.0.0")
    transitive = release(package, "3.0.0", "index_example",
                         'require "index_absent"', 'index-absent = "*"')
    register(package, {"2.0.0" => missing, "3.0.0" => transitive})
    commit(@index)
    broken = consumer("broken", version: "2.0.0")
    run(broken, "spin", "build", error: /cannot load such file -- index_example/)
    absent = consumer("absent", version: "3.0.0", add: false)
    run(absent, "spin", "add", "index-example", "--version", "3.0.0",
        error: /not in the index: index-absent/)

    begin
      register(package, {"4.0.0" => transitive})
    rescue Failure => error
      raise unless error.message.include?("manifest disagrees with index")
    else
      raise Failure, "accepted an index version that disagrees with the release manifest"
    end

    puts "PASS isolated spin-index resolution, lock replay, stale cache, and release diagnostics"
  end

  private

  def run(dir, *command, env: {}, error: nil)
    out, err, status = Open3.capture3(@env.merge(env), *command, chdir: dir, unsetenv_others: true)
    if error
      check(!status.success? && error.match?(out + err), "#{command.join(' ')} should fail with #{error}:\n#{out}#{err}")
    else
      check(status.success?, "#{command.join(' ')} failed:\n#{out}#{err}")
    end
    out
  end

  def check(condition, message)
    raise Failure, message unless condition
  end

  def repository(dir)
    FileUtils.mkdir_p(dir)
    run(dir, "git", "init", "-q")
  end

  def commit(dir)
    run(dir, "git", "add", "-A")
    run(dir, "git", "commit", "-qm", "fixture")
    run(dir, "git", "rev-parse", "HEAD").strip
  end

  def manifest(name, version)
    "[package]\nname = \"#{name}\"\nversion = \"#{version}\"\n"
  end

  def release(dir, version, feature = nil, code = nil, dependency = nil)
    body = manifest(File.basename(dir), version)
    body += "\n[dependencies]\n#{dependency}\n" if dependency
    File.write(File.join(dir, "spin.toml"), body)
    FileUtils.rm_f(Dir.glob(File.join(dir, "*.rb")))
    File.write(File.join(dir, "#{feature}.rb"), "#{code}\n") if feature
    commit(dir)
  end

  def register(dir, releases)
    name = File.basename(dir)
    entry = "name = \"#{name}\"\nrepo = \"file://#{dir}\"\n"
    releases.each do |version, ref|
      check(/\A[0-9a-f]{40}\z/.match?(ref), "expected a full revision for #{name}")
      body = run(dir, "git", "show", "#{ref}:spin.toml")
      check(body.start_with?(manifest(name, version)), "#{name} #{version}: manifest disagrees with index at #{ref}")
      entry += "\n[[release]]\nversion = \"#{version}\"\nref = \"#{ref}\"\n"
    end
    FileUtils.mkdir_p(File.join(@index, "packages"))
    File.write(File.join(@index, "packages", "#{name}.toml"), entry)
  end

  def consumer(name, version: ">= 1.0.0", add: true)
    run(@root, "spin", "new", name)
    dir = File.join(@root, name)
    repository(dir)
    File.write(File.join(dir, "bin", "#{name}.rb"), "require \"index_example\"\nputs index_example\n")
    run(dir, "spin", "add", "index-example", "--version", version) if add
    dir
  end

  def lock_path(dir)
    %w[spin.lock gem.lock].map { |name| File.join(dir, name) }.find { |path| File.file?(path) } ||
      raise(Failure, "spin did not write a lockfile")
  end

  def verify_lock(dir, package_ref, version, leaf_ref)
    expected = {"index-example" => [version, package_ref], "index-leaf" => ["1.0.0", leaf_ref]}
    run(dir, "spin", "lock")
    lock = File.read(lock_path(dir))
    entries = lock.split(/^\[lock\./).drop(1).to_h do |section|
      name = section.lines.first.strip.delete_suffix("]")
      [name, [section[/^version = "([^"]+)"$/, 1], section[/^ref = "([^"]+)"$/, 1]]]
    end
    check(entries == expected, "expected exact release and transitive pins #{expected.inspect}, got #{entries.inspect}")
    lock
  end

  def expect_output(dir, expected, env: {})
    out = run(dir, "spin", "run", env: env)
    check(out.lines.last&.chomp == expected, "expected #{expected.inspect}, got #{out.inspect}")
  end
end
